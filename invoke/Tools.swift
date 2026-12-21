import Foundation
import Darwin

enum Utility: String, CaseIterable, Sendable { case fd, rg, dust, code }

enum Utilities {
    static func find(_ tool: Utility, override: String? = nil, home: String = NSHomeDirectory(),
                     path: String? = ProcessInfo.processInfo.environment["PATH"]) -> URL? {
        if let override, !override.isEmpty {
            let candidate = FileSearch.expand(override, home: home)
            return executable(candidate) ? URL(fileURLWithPath: candidate) : nil
        }
        let defaults = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin",
                        "\(home)/.cargo/bin", "\(home)/.local/bin", "\(home)/bin"]
        let inherited = (path ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        let candidates = (defaults + inherited).map { $0 + "/" + tool.rawValue }
            + (tool == .code ? ["/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"] : [])
        return candidates.first(where: executable).map { URL(fileURLWithPath: $0) }
    }

    private static func executable(_ path: String) -> Bool {
        var directory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            && !directory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }
}

enum ChildProcess {
    struct Outcome {
        let pid: pid_t
        let status: Int32
        let stderr: String
        let reason: Stop?
    }

    enum Stop: Equatable { case cancelled, timeout, limit }

    // Spawn directly in a fresh process group. Read both pipes together and reap
    // the leader before returning. Keep the PID reserved while cancelling its group.
    static func run(_ executable: URL, _ arguments: [String], token: Cancellation,
                    timeout: TimeInterval = 5, stdout: (Data) -> Bool) throws -> Outcome {
        if token.isCancelled { return Outcome(pid: 0, status: 0, stderr: "", reason: .cancelled) }
        var output = [Int32](repeating: -1, count: 2)
        var errors = output
        defer {
            for descriptor in output + errors where descriptor >= 0 { close(descriptor) }
        }
        guard pipe(&output) == 0, pipe(&errors) == 0 else { throw posix(errno) }
        for descriptor in output + errors {
            guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1 else { throw posix(errno) }
        }
        for descriptor in [output[0], errors[0]] {
            guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else { throw posix(errno) }
        }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, output[1], STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, errors[1], STDERR_FILENO))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))

        var argv = ([executable.path] + arguments).map { strdup($0) }
        let environmentValues: [String] = ["PATH=/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin",
                                           "HOME=\(NSHomeDirectory())", "LANG=en_US.UTF-8"]
        var environment = environmentValues.map { $0.withCString { strdup($0) } }
        defer { for value in argv + environment { free(value) } }
        guard !argv.contains(nil), !environment.contains(nil) else { throw POSIXError(.ENOMEM) }
        argv.append(nil)
        environment.append(nil)
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &environment))
        close(output[1])
        output[1] = -1
        close(errors[1])
        errors[1] = -1

        var status: Int32 = 0
        var reason: Stop?
        var termination: UInt64?
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
        var stderr = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var fds = [pollfd(fd: output[0], events: Int16(POLLIN), revents: 0),
                   pollfd(fd: errors[0], events: Int16(POLLIN), revents: 0)]

        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            if reason == nil && token.isCancelled { reason = .cancelled }
            if reason == nil && now >= deadline { reason = .timeout }
            if reason != nil {
                if let termination {
                    // Observe exit without releasing the leader's PID. Any
                    // surviving members of its group can still be killed safely.
                    var information = siginfo_t()
                    let exited = waitid(P_PID, id_t(pid), &information, WEXITED | WNOHANG | WNOWAIT) == 0
                        && information.si_pid == pid
                    if now >= termination || exited {
                        _ = kill(-pid, SIGKILL)
                        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                        break
                    }
                } else {
                    _ = kill(-pid, SIGTERM)
                    termination = now + 120_000_000
                }
            } else if fds.allSatisfy({ $0.fd < 0 }) {
                let reaped = waitpid(pid, &status, WNOHANG)
                if reaped == pid { break }
                if reaped < 0 && errno != EINTR { throw posix(errno) }
            }
            let available = poll(&fds, nfds_t(fds.count), 20)
            if available < 0 {
                if errno != EINTR { reason = .limit }
                continue
            }
            for index in fds.indices where fds[index].revents != 0 {
                let count = read(fds[index].fd, &buffer, buffer.count)
                if count > 0 {
                    if index == 1 {
                        stderr.append(contentsOf: buffer.prefix(min(count, 4_096 - stderr.count)))
                    } else if reason == nil && !stdout(Data(buffer.prefix(count))) {
                        reason = .limit
                    }
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    fds[index].fd = -1
                }
            }
        }
        let exitCode = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return Outcome(pid: pid, status: exitCode,
                       stderr: String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                       reason: reason)
    }

    private static func check(_ status: Int32) throws {
        if status != 0 { throw posix(status) }
    }

    private static func posix(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

// The decoder keeps at most one partial record and can skip a single huge
// line without losing the following records.
struct RecordStream {
    let delimiter: UInt8
    var maxRecord = 262_144
    private var partial = Data()
    private var dropping = false
    private(set) var dropped = false

    mutating func append(_ data: Data, emit: (Data) -> Bool) -> Bool {
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: delimiter)
            let part = data[start..<(end ?? data.endIndex)]
            if !dropping {
                if partial.count + part.count <= maxRecord {
                    partial.append(contentsOf: part)
                } else {
                    partial.removeAll(keepingCapacity: true)
                    dropping = true
                    dropped = true
                }
            }
            guard let end else { break }
            if !dropping && !partial.isEmpty && !emit(partial) { return false }
            partial.removeAll(keepingCapacity: true)
            dropping = false
            start = data.index(after: end)
        }
        return true
    }

    mutating func finish(emit: (Data) -> Void) {
        if !dropping && !partial.isEmpty { emit(partial) }
        partial.removeAll()
    }
}

enum ToolSearch {
    static func filenames(_ pattern: String, all: Bool, roots: [URL], excludes: [String], executable: URL?,
                          token: Cancellation, first: ([SearchResult]) -> Void) -> ProviderOutput {
        guard let executable else {
            return FileSearch.recursive(pattern, roots: roots, all: all, excludes: excludes, token: token, first: first)
        }
        let glob = FileSearch.isGlob(pattern)
        let cap = 600
        var arguments = ["--absolute-path", "--color", "never", "--print0", "--ignore-case", "--show-errors",
                         "--threads", "2", "--max-results", String(cap), glob ? "--glob" : "--fixed-strings"]
        if all { arguments.append("--unrestricted") }
        if !all { arguments += excludes.flatMap { ["--exclude", $0] } }
        arguments += roots.flatMap { ["--search-path", $0.path] }
        arguments += ["--", pattern]
        var decoder = RecordStream(delimiter: 0, maxRecord: 16_384)
        var hits: [SearchResult] = []

        func ranked() -> [SearchResult] {
            glob ? Ranking.ordered(hits) : Ranking.ranked(hits, for: pattern)
        }

        do {
            let result = try ChildProcess.run(executable, arguments, token: token) { bytes in
                decoder.append(bytes) { record in
                    guard let path = String(data: record, encoding: .utf8), path.hasPrefix("/") else { return true }
                    var isDirectory = ObjCBool(false)
                    _ = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                    hits.append(.item(URL(fileURLWithPath: path, isDirectory: false), directory: isDirectory.boolValue))
                    if hits.count == 12 { first(ranked()) }
                    return hits.count < cap
                }
            }
            if result.reason == .cancelled { return ProviderOutput() }
            let note = issue(result, accepted: [0]) ?? (hits.count >= cap ? .bounded("Scan reached \(cap) candidates. Narrow your search.") : nil)
            return ProviderOutput(results: ranked(), issue: note)
        } catch {
            let fallback = FileSearch.recursive(pattern, roots: roots, all: all, excludes: excludes, token: token, first: first)
            return ProviderOutput(results: fallback.results, issue: .failed("fd could not start. Used the slower built-in search."))
        }
    }

    static func contents(_ pattern: String, regex: Bool, roots: [URL], excludes: [String], executable: URL?,
                         token: Cancellation, first: ([SearchResult]) -> Void) -> ProviderOutput {
        guard let executable else { return ProviderOutput(issue: .missingTool("ripgrep")) }
        let cap = 120
        var arguments = ["--no-config", "--json", "--threads", "2", "--max-count", "12", "--max-filesize", "32M"]
        if !regex { arguments.append("--fixed-strings") }
        arguments += excludes.flatMap { ["--glob", "!\($0)"] }
        arguments += ["--", pattern] + roots.map(\.path)
        var decoder = RecordStream(delimiter: 10)
        var hits: [SearchResult] = []
        do {
            let result = try ChildProcess.run(executable, arguments, token: token) { bytes in
                decoder.append(bytes) { record in
                    guard let hit = contentLine(record) else { return true }
                    hits.append(hit)
                    if hits.count == 8 { first(Ranking.ordered(hits)) }
                    return hits.count < cap
                }
            }
            if result.reason == .cancelled { return ProviderOutput() }
            let note = issue(result, accepted: [0, 1])
                ?? (decoder.dropped ? .bounded("Skipped a match record larger than 256 KiB.") : nil)
            return ProviderOutput(results: Ranking.ordered(hits), issue: note)
        } catch {
            return ProviderOutput(issue: .failed("ripgrep could not start: \(error.localizedDescription)"))
        }
    }

    private struct ContentRecord: Decodable {
        let type: String
        let data: Match?
        struct Match: Decodable {
            let path: Bytes?
            let lines: Bytes?
            let line_number: Int?
        }
        struct Bytes: Decodable {
            let text: String?
            let bytes: String?
            var decoded: String? {
                text ?? bytes.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) }
            }
            var path: String? {
                text ?? bytes.flatMap { Data(base64Encoded: $0) }.flatMap { String(data: $0, encoding: .utf8) }
            }
        }
    }

    private static func contentLine(_ record: Data) -> SearchResult? {
        guard let event = try? JSONDecoder().decode(ContentRecord.self, from: record), event.type == "match",
              let data = event.data, let path = data.path?.path, path.hasPrefix("/"), let line = data.line_number else { return nil }
        let url = URL(fileURLWithPath: path)
        let preview = data.lines?.decoded?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SearchResult(name: "\(url.lastPathComponent):\(line)", detail: url.path, kind: .match, url: url,
                            preview: String(preview.prefix(220)), badge: url.deletingLastPathComponent().lastPathComponent, line: line)
    }

    private struct UsageNode: Decodable {
        let size: String
        let name: String
        let children: [UsageNode]
    }

    static func usage(_ path: String, executable: URL?, token: Cancellation) -> ProviderOutput {
        guard let executable else { return ProviderOutput(issue: .missingTool("dust")) }
        let root = FileSearch.expand(path)
        var payload = Data()
        do {
            let result = try ChildProcess.run(executable, ["-P", "-j", "-n", "50", "-d", "5", "--", root],
                                              token: token, timeout: 15) { bytes in
                guard payload.count + bytes.count <= 262_144 else { return false }
                payload.append(bytes)
                return true
            }
            if result.reason == .cancelled { return ProviderOutput() }
            if let note = issue(result, accepted: [0]) { return ProviderOutput(issue: note) }
            let tree = try JSONDecoder().decode(UsageNode.self, from: payload)
            var hits: [(UInt64, SearchResult)] = []
            func collect(_ node: UsageNode) {
                guard node.name.hasPrefix("/") else { return }
                let url = URL(fileURLWithPath: node.name)
                hits.append((size(node.size), SearchResult(name: url.lastPathComponent, detail: node.name, kind: .storage,
                                                            url: url, badge: node.size)))
                node.children.forEach(collect)
            }
            collect(tree)
            hits.sort { lhs, rhs in
                if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
                return lhs.1.detail < rhs.1.detail
            }
            return ProviderOutput(results: hits.map(\.1))
        } catch {
            return ProviderOutput(issue: .failed(error is DecodingError ? "dust returned an unreadable report."
                                                                        : "dust could not start: \(error.localizedDescription)"))
        }
    }

    private static func size(_ value: String) -> UInt64 {
        let digits = value.prefix { $0.isNumber || $0 == "." }
        let number = Double(digits) ?? 0
        let unit = value.dropFirst(digits.count).uppercased().first ?? "B"
        let power = "BKMGTPE".firstIndex(of: unit).map { "BKMGTPE".distance(from: "BKMGTPE".startIndex, to: $0) } ?? 0
        return UInt64(min(Double(UInt64.max / 2), max(0, number * pow(1_024, Double(power)))))
    }

    private static func issue(_ result: ChildProcess.Outcome, accepted: Set<Int32>) -> ProviderIssue? {
        if result.reason == .timeout { return .timeout }
        if result.reason == .limit { return .bounded("Search reached the output limit. Narrow your search.") }
        let text = result.stderr
        if text.contains("regex parse error") || text.contains("error parsing glob") {
            let reason = text.split(separator: "\n").last { $0.hasPrefix("error:") }?.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return .invalidPattern(reason ?? "check the expression.")
        }
        if text.localizedCaseInsensitiveContains("permission denied") || text.localizedCaseInsensitiveContains("operation not permitted") {
            return .permission("Some folders could not be read.")
        }
        if !text.isEmpty { return .failed(String(text.prefix(260))) }
        if !accepted.contains(result.status) { return .failed("Utility exited with status \(result.status).") }
        return nil
    }
}
