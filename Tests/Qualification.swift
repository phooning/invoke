import Foundation
import Dispatch
import Darwin

@main @MainActor struct Qualification {
    private var passed = 0
    private var failed = 0
    private var skipped = 0

    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0) // Keep completed results if a test crashes.
        var suite = Qualification()
        let start = DispatchTime.now().uptimeNanoseconds
        do {
            if CommandLine.arguments.contains("--soak") {
                try await Self.soak()
                return
            }
            if CommandLine.arguments.contains("--catalog") {
                try Self.catalogCost()
                return
            }
            if CommandLine.arguments.contains("--indexed") { try await suite.indexed() }
            else if CommandLine.arguments.contains("--stress") { try await suite.load() }
            else {
                try await suite.run()
                try suite.discovery()
                try suite.relevance()
                suite.interaction()
                suite.deferredActivation()
                try await suite.publication()
                try await suite.catalogPublication()
                try await suite.files()
            }
        } catch { print("FATAL: \(error)"); exit(1) }
        print("TOTAL \(suite.passed) passed, \(suite.failed) failed, \(suite.skipped) skipped, \(String(format: "%.3f", milliseconds(since: start) / 1_000)) seconds")
        exit(suite.failed == 0 ? 0 : 1)
    }

    mutating func test(_ name: String, _ run: () throws -> Void) {
        do { try run(); passed += 1; print("PASS \(name)") }
        catch let skip as Skip { skipped += 1; print("SKIP \(name): \(skip.reason)") }
        catch { failed += 1; print("FAIL \(name): \(error)") }
    }

    mutating func asyncTest(_ name: String, _ run: @MainActor () async throws -> Void) async {
        do { try await run(); passed += 1; print("PASS \(name)") }
        catch { failed += 1; print("FAIL \(name): \(error)") }
    }

    static func app(_ name: String, aliases: [String] = [], root: String = "/Applications") -> SearchResult {
        SearchResult(name: name, detail: root + "/" + name + ".app", kind: .application,
                     url: URL(fileURLWithPath: root + "/" + name + ".app"), names: aliases)
    }

    nonisolated static func spawn(_ executable: String, _ arguments: [String], token: Cancellation = Cancellation(),
                              timeout: Double = 4, stdout: (Data) -> Bool) throws -> ChildProcess.Outcome {
        try ChildProcess.run(URL(fileURLWithPath: executable), arguments, token: token, timeout: timeout, stdout: stdout)
    }

    private mutating func run() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let manager = FileManager.default
        let root = fixture.root
        let finderFile = try fixture.file("src/Finder.h", text: "CaptureEngine ⌘\n")
        let odd = try fixture.file("src/café line\nname.swift", text: "zero\nCaptureEngine matches\n")
        let hidden = try fixture.file("src/.hidden.swift")
        let ignored = try fixture.file("src/node_modules/cache.swift")
        let broken = root.appendingPathComponent("src/broken-link")
        try manager.createSymbolicLink(atPath: broken.path, withDestinationPath: root.path + "/missing")
        let alias = root.appendingPathComponent("alias")
        try manager.createSymbolicLink(atPath: alias.path, withDestinationPath: root.path + "/src")
        let trailing = try fixture.file("src/ends with space ")
        let roots = [root.appendingPathComponent("src", isDirectory: true)]
        let exclusions = ["node_modules"]

        test("query routes and explicit modes") {
            try require(SearchIntent.parse("FINDER") == .launcher("FINDER"))
            try require(SearchIntent.parse("f *.swift") == .filenames("*.swift", all: false))
            try require(SearchIntent.parse("f! .env") == .filenames(".env", all: true))
            try require(SearchIntent.parse("rg CaptureEngine") == .contents("CaptureEngine", regex: false))
            try require(SearchIntent.parse("rg/ Cap.*") == .contents("Cap.*", regex: true))
            try require(SearchIntent.parse(" /Applications/") == .path("/Applications/"))
            try require(SearchIntent.parse("~/test/ends ") == .path("~/test/ends "))
            try require(SearchIntent.parse("> pwd") == .launcher("> pwd"))
            try require(SearchIntent.parse("128 * 256") == .arithmetic("128 * 256"))
            try require(SearchIntent.parse("https://github.com") == .url(URL(string: "https://github.com")!))
            try require(SearchIntent.parse("du ~/Downloads") == .usage("~/Downloads"))
        }
        test("empty, oversized, and malformed queries") {
            try require(SearchIntent.parse("   ") == .empty)
            for invalid in ["a\0b", String(repeating: "é", count: 2_049), "rg ", "f!  "] {
                guard case .invalid = SearchIntent.parse(invalid) else { throw Failure("accepted invalid input") }
            }
        }
        test("Finder ranks above headers, directories, and settings") {
            let app = Self.app("Finder")
            let candidates = [SearchResult.item(finderFile, directory: false),
                              .item(root.appendingPathComponent("Finder"), directory: true), Self.app("Finder Settings"), app]
            try require(Ranking.ranked(candidates, for: "finder").first == app)
        }
        test("prefix, acronym, and fuzzy ordering") {
            let apps = [Self.app("Xcode"), Self.app("Activity Monitor"), Self.app("Clip Studio Paint"), Self.app("Notes")]
            try require(Ranking.ranked(apps, for: "xco").first?.name == "Xcode")
            try require(Ranking.ranked(apps, for: "am").first?.name == "Activity Monitor")
            try require(Ranking.ranked(apps, for: "csp").first?.name == "Clip Studio Paint")
            try require(Ranking.ranked(apps, for: "xcd").first?.name == "Xcode")
        }
        test("case, diacritics, and canonical Unicode normalization") {
            let cafe = Self.app("Café")
            try require(Ranking.ranked([cafe], for: "CAFE\u{301}").first == cafe)
            try require(Ranking.ranked([cafe], for: "ＣＡＦＥ").first == cafe)
        }
        test("deduplication and ordering are independent of provider order") {
            let apps = [Self.app("Camera", root: "/Applications"), Self.app("Camera", root: "/System/Applications")]
            let first = Ranking.ranked(apps + apps, for: "camera")
            try require(first.count == 2)
            try require(first == Ranking.ranked(apps.reversed(), for: "camera"))
        }
        test("stable limits on large ranking inputs") {
            let apps = (0..<1_500).map { Self.app("Studio \($0)") }
            try require(Ranking.ranked(apps, for: "studio").count == 60)
            try require(Ranking.ranked(apps, for: "").isEmpty)
        }
        test("real macOS catalog discovers canonical Finder and exact application corpus") {
            let apps = ApplicationCatalog.discover(token: Cancellation())
            try require(Ranking.ranked(apps, for: "finder").first?.url?.path == ApplicationCatalog.systemFinder.path)
            let unique = Dictionary(grouping: apps, by: { Ranking.fold($0.name) }).values.filter { $0.count == 1 }.compactMap(\.first)
            let misses = unique.compactMap { expected -> String? in
                let first = Ranking.ranked(apps, for: expected.name, limit: 1).first
                return first?.id == expected.id ? nil : "\(expected.name.debugDescription) → \(first?.name.debugDescription ?? "none")"
            }
            let exact = unique.count - misses.count
            if !misses.isEmpty { print("DETAIL exact mismatches: \(misses.joined(separator: ", "))") }
            print("METRIC installed_applications=\(apps.count) exact_unique_names=\(exact)/\(unique.count)")
            try require(exact == unique.count && unique.count >= 10)
        }
        test("nested localized bundles, duplicate IDs, and symlink aliases") {
            let address = "apps/Tools/Test Bundle.app/Contents/Info.plist"
            let plist = try PropertyListSerialization.data(fromPropertyList: [
                "CFBundleIdentifier": "test.invoke.catalog", "CFBundleName": "Test Bundle", "CFBundleDisplayName": "Official Display"
            ], format: .xml, options: 0)
            try plist.write(to: fixture.file(address))
            try plist.write(to: fixture.file("apps/ZDuplicate.app/Contents/Info.plist"))
            try manager.createSymbolicLink(atPath: root.path + "/apps/Alias", withDestinationPath: root.path + "/apps/Tools/Test Bundle.app")
            let catalog = ApplicationCatalog.discover(roots: [root.appendingPathComponent("apps")], finder: nil, token: Cancellation())
            try require(catalog.count == 1)
            try require(catalog.first?.name == "Official Display")
            try require(Ranking.ranked(catalog, for: "Alias").count == 1)
        }
        await asyncTest("event-driven catalog invalidation on a fixture") {
            let directory = root.appendingPathComponent("watch", isDirectory: true)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            var delivered = false
            let watcher = CatalogWatcher(roots: [directory]) { delivered = true }
            defer { watcher.stop() }
            try require(watcher.active, "FSEvents refused to start")
            _ = try fixture.file("watch/new.app/Contents/Info.plist")
            for _ in 0..<60 where !delivered { try await Task.sleep(for: .milliseconds(50)) }
            try require(delivered, "FSEvents did not deliver a fixture change")
        }
        test("path completion preserves spaces, newlines, case, and Unicode") {
            let entries = FileSearch.direct("~/src/CAFE", token: Cancellation(), home: root.path)
            try require(entries.results.map { $0.url?.path } == [odd.path])
            try require(entries.results.first?.detail == "~/src/café line\nname.swift")
            let tail = FileSearch.direct("~/src/ends with space ", token: Cancellation(), home: root.path)
            try require(tail.results.first?.url?.path == trailing.path)
        }
        test("direct directory lookup follows a selected directory symlink") {
            let entries = FileSearch.direct(root.path + "/alias/", token: Cancellation())
            try require(entries.results.contains { $0.url?.path == alias.path + "/Finder.h" })
            try require(entries.results.contains { $0.name == "broken-link" && $0.kind == .file })
        }
        test("parent path is resolved by the filesystem") {
            let entries = FileSearch.direct(root.path + "/alias/../src/", token: Cancellation())
            try require(entries.results.contains { $0.name == "Finder.h" })
        }
        test("hidden entries require an explicit dot prefix") {
            let plain = FileSearch.direct(root.path + "/src/", token: Cancellation())
            let dots = FileSearch.direct(root.path + "/src/.", token: Cancellation())
            try require(!plain.results.contains { $0.url?.path == hidden.path })
            let suffix = FileSearch.direct(root.path + "/src/.h", token: Cancellation())
            try require(suffix.results.first?.url?.path == hidden.path)
            try require(dots.results.contains { $0.name == "Finder.h" })
        }
        test("native filename fallback, globs, exclusions, and exhaustive mode") {
            let filtered = ToolSearch.filenames("*.swift", all: false, roots: roots, excludes: exclusions, executable: nil,
                                              token: Cancellation()) { _ in }
            try require(filtered.results.map { $0.url?.path } == [odd.path])
            let all = ToolSearch.filenames("*.swift", all: true, roots: roots, excludes: exclusions, executable: nil,
                                           token: Cancellation()) { _ in }
            try require(Set(all.results.compactMap { $0.url?.path }) == Set([odd.path, hidden.path, ignored.path]))
        }
        test("missing path and unreadable directory surface a filesystem error") {
            let missing = FileSearch.direct(root.path + "/missing/", token: Cancellation())
            try require(missing.results.isEmpty && missing.message != nil)
            let secret = try fixture.file("restricted/test")
            let directory = secret.deletingLastPathComponent()
            try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: directory.path)
            defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
            let unreadable = FileSearch.direct(directory.path + "/", token: Cancellation())
            try require(unreadable.results.isEmpty && unreadable.message != nil)
        }
        test("rename and move preserve name, bytes, and inode") {
            let input = try fixture.file("actions/rén\n ame.txt", text: "fixture")
            let target = try FileActions.target(input)
            let name = "nêw name .txt"
            try FileActions.rename(target, to: name)
            let renamed = input.deletingLastPathComponent().appendingPathComponent(name)
            let folder = root.appendingPathComponent("dest", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileActions.move(FileActions.target(renamed), into: folder)
            let outcome = folder.appendingPathComponent(name)
            try require(FileActions.target(outcome).item == target.item)
            try require(String(contentsOf: outcome, encoding: .utf8) == "fixture")
        }
        test("destination collision, traversal, and source replacement cannot overwrite fixtures") {
            let from = try fixture.file("actions/source", text: "source")
            let existing = try fixture.file("actions/existing", text: "keep")
            let target = try FileActions.target(from)
            do { try FileActions.rename(target, to: "existing"); throw Failure("overwrote destination") }
            catch let error as FileActions.Problem { try require(error == .exists("existing")) }
            do { try FileActions.rename(target, to: "../escape"); throw Failure("accepted traversal") }
            catch let error as FileActions.Problem { try require(error == .invalidName) }
            try FileActions.rename(target, to: "saved")
            _ = try fixture.file("actions/source", text: "replacement")
            do { try FileActions.rename(target, to: "unexpected"); throw Failure("acted on replacement") }
            catch let error as FileActions.Problem { try require(error == .changed) }
            try require(String(contentsOf: existing, encoding: .utf8) == "keep")
            try require(String(contentsOf: from, encoding: .utf8) == "replacement")
        }
        test("rename moves symlink itself") {
            let link = root.appendingPathComponent("actions/symlink")
            try manager.createSymbolicLink(atPath: link.path, withDestinationPath: odd.path)
            try FileActions.rename(FileActions.target(link), to: "renamed-link")
            let renamed = link.deletingLastPathComponent().appendingPathComponent("renamed-link")
            try require(manager.destinationOfSymbolicLink(atPath: renamed.path) == odd.path)
            try require(manager.fileExists(atPath: odd.path))
        }
        test("restricted arithmetic precedence, limits, and division by zero") {
            try require(Arithmetic.evaluate("128 * (256 - 4) / -2") == -16_128)
            try require(Arithmetic.evaluate("1 + 2 * 3") == 7)
            try require(Arithmetic.evaluate("1 2 + 3") == nil)
            try require(Arithmetic.evaluate("1/0") == nil)
            try require(Arithmetic.evaluate("()") == nil)
            try require(Arithmetic.evaluate(String(repeating: "(", count: 45) + "1") == nil)
        }
        test("utility discovery supports custom paths and GUI PATH fallback") {
            let executable = try fixture.file("bin/special", text: "#!/bin/sh\nexit 0\n", mode: 0o700)
            try require(Utilities.find(.fd, override: executable.path)?.path == executable.path)
            try require(Utilities.find(.fd, override: root.path + "/missing") == nil)
            if FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/fd") {
                try require(Utilities.find(.fd, path: "")?.path == "/opt/homebrew/bin/fd")
            }
        }
        test("stream framing handles split NUL paths and drops oversized records") {
            var stream = RecordStream(delimiter: 0, maxRecord: 12)
            var records: [String] = []
            let collect: (Data) -> Bool = { data in records.append(String(decoding: data, as: UTF8.self)); return true }
            _ = stream.append(Data("café\n".utf8), emit: collect)
            _ = stream.append(Data("name\0abcdefghijklmn\0tail".utf8), emit: collect)
            stream.finish { _ = collect($0) }
            try require(records == ["café\nname", "tail"])
            try require(stream.dropped)
        }
        test("spawn failure and nonzero exit are distinguishable") {
            do {
                _ = try Self.spawn(root.path + "/missing", []) { _ in true }
                throw Failure("missing executable launched")
            } catch let error as POSIXError { try require(error.code == .ENOENT) }
            let result = try Self.spawn("/bin/sh", ["-c", "printf 'invalid input' >&2; exit 23"]) { _ in true }
            try require(result.status == 23 && result.stderr == "invalid input")
        }
        test("simultaneous large stdout and stderr drain without deadlock") {
            var bytes = 0
            let result = try Self.spawn("/bin/sh", ["-c", "/bin/dd if=/dev/zero bs=16384 count=64 2>/dev/null & /bin/dd if=/dev/zero bs=16384 count=64 >&2 2>/dev/null & wait"]) {
                bytes += $0.count
                return true
            }
            try require(result.status == 0 && result.reason == nil && bytes == 1_048_576)
            try require(result.stderr.utf8.count == 4_096)
        }
        test("cancellation escalates SIGTERM, kills process group, and reaps child") {
            let token = Cancellation()
            let descendant = Locked<pid_t>(0)
            let body = "trap '' TERM; /bin/sleep 30 & printf '%s\\n' \"$!\"; wait"
            let result = try Self.spawn("/bin/sh", ["-c", body], token: token) { data in
                if let child = pid_t(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) {
                    descendant.mutate { $0 = child }
                    token.cancel()
                }
                return true
            }
            try require(result.reason == .cancelled && descendant.value > 0)
            var code: Int32 = 0
            try require(waitpid(result.pid, &code, WNOHANG) == -1 && errno == ECHILD)
            for _ in 0..<50 where kill(descendant.value, 0) == 0 { usleep(10_000) }
            try require(kill(descendant.value, 0) == -1 && errno == ESRCH)
        }
        test("child timeout and consumer output limit are enforced") {
            let deadline = try Self.spawn("/bin/sleep", ["30"], timeout: 0.025) { _ in true }
            try require(deadline.reason == .timeout)
            let cap = try Self.spawn("/usr/bin/yes", []) { _ in false }
            try require(cap.reason == .limit)
        }
        test("fd finds newline filenames and honors hidden and excluded entries") {
            guard let fd = Utilities.find(.fd) else { throw Skip(reason: "fd absent") }
            let regular = ToolSearch.filenames("*.swift", all: false, roots: roots, excludes: exclusions, executable: fd,
                                             token: Cancellation()) { _ in }
            try require(regular.results.map { $0.url?.path } == [odd.path], "fd returned \(regular)")
            let all = ToolSearch.filenames("*.swift", all: true, roots: roots, excludes: exclusions, executable: fd,
                                         token: Cancellation()) { _ in }
            try require(Set(all.results.compactMap { $0.url?.path }) == Set([odd.path, hidden.path, ignored.path]))
        }
        test("rg literal and regex searches preserve filenames, previews, and line numbers") {
            guard let rg = Utilities.find(.rg) else { throw Skip(reason: "rg absent") }
            for (pattern, regex) in [("CaptureEngine", false), ("Capture[A-Z][a-z]+", true)] {
                let result = ToolSearch.contents(pattern, regex: regex, roots: roots, excludes: exclusions, executable: rg,
                                                token: Cancellation()) { _ in }
                try require(result.results.count == 2)
                try require(result.results.contains { $0.url?.path == odd.path && $0.line == 2 && $0.preview == "CaptureEngine matches" })
            }
            let literal = ToolSearch.contents("Capture[A-Z][a-z]+", regex: false, roots: roots, excludes: exclusions, executable: rg,
                                             token: Cancellation()) { _ in }
            try require(literal.results.isEmpty && literal.message == nil)
            let invalid = ToolSearch.contents("(", regex: true, roots: roots, excludes: exclusions, executable: rg,
                                             token: Cancellation()) { _ in }
            try require(invalid.results.isEmpty && invalid.message != nil)
        }
        test("dust presents scoped storage information") {
            guard let dust = Utilities.find(.dust) else { throw Skip(reason: "dust absent") }
            let result = ToolSearch.usage(roots[0].path, executable: dust, token: Cancellation())
            try require(result.message == nil && result.results.contains { $0.url?.path == roots[0].path }, "dust returned \(result)")
        }
        test("generation rejects obsolete results") {
            var generation = SearchGeneration()
            let obsolete = generation.advance()
            let fresh = generation.advance()
            try require(!generation.accepts(obsolete))
            try require(generation.accepts(fresh))
        }
        test("latest worker skips superseded pending jobs") {
            let worker = LatestWork("qualification-latest")
            let began = DispatchSemaphore(value: 0)
            let unblock = DispatchSemaphore(value: 0)
            let done = DispatchSemaphore(value: 0)
            let runs = Locked<[Int]>([])
            let cancelled = Locked(false)
            worker.submit { token in
                began.signal()
                _ = unblock.wait(timeout: .now() + 3)
                cancelled.mutate { $0 = token.isCancelled }
            }
            try require(began.wait(timeout: .now() + 2) == .success)
            for index in 1...2_000 {
                worker.submit { _ in runs.mutate { $0.append(index) }; done.signal() }
            }
            unblock.signal()
            try require(done.wait(timeout: .now() + 2) == .success)
            try require(runs.value == [2_000] && cancelled.value)
        }
        await asyncTest("live controller publishes zero stale results across 2,000 superseding queries") {
            let controller = SearchController()
            defer { controller.dismiss() }
            var stale = 0
            var expected = ""
            var received = 0
            controller.changed = { publication in
                let rows = publication.results ?? []
                for row in rows {
                    if row.name != expected { stale += 1 }
                    received += 1
                }
            }
            for index in 1...2_000 {
                expected = "Finder.h"
                controller.update(root.path + "/src/Finder")
                expected = "2"
                controller.update("= 1 + 1")
                if index.isMultiple(of: 20) { await Task.yield() }
            }
            try await Task.sleep(for: .milliseconds(150))
            try require(received >= 2_000 && stale == 0, "received=\(received), stale=\(stale)")
            print("METRIC supersessions=4000 received=\(received) stale=\(stale)")
        }
        test("indexed provider returns bounded output or an explicit failure") {
            let started = DispatchTime.now().uptimeNanoseconds
            let output = MetadataSearch.filenames("Finder.app", roots: [URL(fileURLWithPath: "/System/Library/CoreServices")],
                                                  token: Cancellation())
            print("METRIC metadata_probe_results=\(output.results.count) time=\(String(format: "%.3f", milliseconds(since: started)))ms message=\(output.message ?? "none")")
            try require(output.results.count <= 60)
            if output.results.isEmpty { throw Skip(reason: output.message ?? "index returned no entries in managed session") }
        }
    }

    private mutating func load() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        _ = try fixture.file("src/Finder.h")
        await asyncTest("warm controller ranks apps and delivers first directory rows") {
            try await Self.controllerLatency(root: fixture.root)
        }
        stress(fixture: fixture)
    }

    private static func controllerLatency(root: URL) async throws {
        let controller = SearchController()
        controller.start()
        defer { controller.stop() }
        var found: SearchResult?
        var deliveredAt: UInt64 = 0
        controller.changed = { publication in
                let rows = publication.results ?? []
            if deliveredAt == 0, let first = rows.first {
                found = first
                deliveredAt = DispatchTime.now().uptimeNanoseconds
            }
        }

        func probe(_ query: String) async throws -> Double {
            found = nil
            deliveredAt = 0
            let start = DispatchTime.now().uptimeNanoseconds
            controller.update(query)
            for _ in 0..<500 where deliveredAt == 0 { try await Task.sleep(for: .milliseconds(2)) }
            try require(deliveredAt > 0, "controller produced no rows for \(query)")
            return Double(deliveredAt - start) / 1_000_000
        }

        // Wait for the first real catalog refresh before collecting warm data.
        _ = try await probe("finder")
        var applicationTimes: [Double] = []
        var directoryTimes: [Double] = []
        for _ in 0..<120 {
            applicationTimes.append(try await probe("finder"))
            try require(found?.url?.path == ApplicationCatalog.systemFinder.path)
            directoryTimes.append(try await probe(root.path + "/src/Finder"))
            try require(found?.name == "Finder.h" && found?.kind == .file)
        }
        statistics("warm_query_to_app_controller_delivery", applicationTimes)
        statistics("warm_path_to_directory_controller_delivery", directoryTimes)
    }

    // The first discovery of a process, then repeated refreshes. Run it several times for the first.
    private static func catalogCost() throws {
        func discover() -> (count: Int, time: Double) {
            autoreleasepool {
                let start = DispatchTime.now().uptimeNanoseconds
                let count = ApplicationCatalog.discover(token: Cancellation()).count
                return (count, milliseconds(since: start))
            }
        }
        let before = try ResourceSample.capture()
        let first = discover()
        let loaded = try ResourceSample.capture()
        let refreshes = (0..<60).map { _ in discover().time }
        let after = try ResourceSample.capture()
        print(String(format: "METRIC catalog_first=%.3fms applications=%d physical=%.2f→%.2f→%.2fMiB after 60 refreshes",
                     first.time, first.count, before.footprint, loaded.footprint, after.footprint))
        statistics("catalog_refresh", refreshes)
    }

    private static func soak() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        for index in 0..<120 { _ = try fixture.file("sample-\(index).txt", text: "CaptureEngine fixture") }
        let controller = SearchController()
        defer { controller.stop() }
        var deliveries = 0
        controller.changed = { publication in
            if publication.results?.isEmpty == false { deliveries += 1 }
        }
        let beforeCatalog = try ResourceSample.capture()
        controller.start()
        try await Task.sleep(for: .seconds(2))
        let initial = try ResourceSample.capture()
        initial.describe(from: beforeCatalog, label: "headless_catalog_start")
        let queries = ["finder", fixture.root.path + "/sample", "xco", "= 128 * 256"]
        var settled = initial
        for cycle in 1...3 {
            for index in 0..<200 {
                controller.update(queries[index % queries.count])
                if index.isMultiple(of: 12) { controller.dismiss() }
                try await Task.sleep(for: .milliseconds(34))
            }
            controller.dismiss()
            let active = try ResourceSample.capture()
            active.describe(from: settled, label: "headless_active_\(cycle)")
            try await Task.sleep(for: .seconds(2))
            settled = try ResourceSample.capture()
            settled.describe(from: active, label: "headless_settled_\(cycle)")
        }
        try require(deliveries >= 200, "too few results delivered: \(deliveries)")
        print("METRIC headless_queries=600 nonempty_deliveries=\(deliveries)")
        try await Task.sleep(for: .seconds(45))
        try ResourceSample.capture().describe(from: settled, label: "headless_idle")
    }

    private mutating func stress(fixture: Fixture) {
        test("optimized ranking stress on real and synthetic applications") {
            let real = ApplicationCatalog.discover(token: Cancellation())
            let synthetic = (0..<400).map { Self.app("Studio \($0)") }
            var realTimes: [Double] = []
            var combinedTimes: [Double] = []
            let queries = ["finder", "xco", "vox", "camera", "settings", "not", "studio", "term", "mon", "Util"]
            let combined = real + synthetic
            for index in 0..<2_000 {
                let query = queries[index % queries.count]
                let start = DispatchTime.now().uptimeNanoseconds
                let ranked = Ranking.ranked(real, for: query)
                realTimes.append(milliseconds(since: start))
                if query == "finder" { try require(ranked.first?.url?.path == ApplicationCatalog.systemFinder.path) }
                let combinedStart = DispatchTime.now().uptimeNanoseconds
                _ = Ranking.ranked(combined, for: query)
                combinedTimes.append(milliseconds(since: combinedStart))
            }
            statistics("ranking_installed_apps", realTimes)
            statistics("ranking_installed_plus_400_synthetic_apps", combinedTimes)
        }
        test("100,000-entry filesystem and warm first batch") {
            let large = fixture.root.appendingPathComponent("large", isDirectory: true)
            let created = DispatchTime.now().uptimeNanoseconds
            for section in 0..<100 {
                let directory = large.appendingPathComponent("bucket-\(section)", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for index in 0..<1_000 {
                    let path = directory.path + "/entry-\(index)"
                    let descriptor = open(path, O_CREAT | O_WRONLY | O_EXCL, 0o600)
                    if descriptor < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    close(descriptor)
                }
            }
            print("METRIC fixture_entries=100000 fixture_create_ms=\(String(format: "%.3f", milliseconds(since: created)))")
            let bucket = large.appendingPathComponent("bucket-42", isDirectory: true).path + "/entry"
            var completeTimes: [Double] = []
            for _ in 0..<90 {
                let start = DispatchTime.now().uptimeNanoseconds
                let result = FileSearch.direct(bucket, token: Cancellation())
                completeTimes.append(milliseconds(since: start))
                try require(result.results.count == 60)
            }
            // The listing is published once, so the first batch is the complete one.
            statistics("warm_directory_first_batch_1000_entries", completeTimes)
            let start = DispatchTime.now().uptimeNanoseconds
            let result = FileSearch.recursive("entry-999", roots: [large], all: false, token: Cancellation())
            print("METRIC filesystem_100k_native_ms=\(String(format: "%.3f", milliseconds(since: start))) results=\(result.results.count) message=\(result.message ?? "none")")
            try require(result.results.count == 60 && result.message == nil)
            if let fd = Utilities.find(.fd) {
                var scanTimes: [Double] = []
                for _ in 0..<8 {
                    let started = DispatchTime.now().uptimeNanoseconds
                    let found = ToolSearch.filenames("entry-999", all: false, roots: [large], excludes: [], executable: fd,
                                                    token: Cancellation()) { _ in }
                    scanTimes.append(milliseconds(since: started))
                    try require(found.results.count == 60 && found.message == nil)
                }
                statistics("fd_complete_100k_entries", scanTimes)
            }
        }
        test("100 sustained subprocess cancellations leave no unreaped leader") {
            func openDescriptors() -> Int { (0..<256).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }
            let descriptorsBefore = openDescriptors()
            var times: [Double] = [], beforeCancel: [Double] = [], afterCancel: [Double] = []
            for _ in 0..<100 {
                let start = DispatchTime.now().uptimeNanoseconds
                let token = Cancellation()
                var cancelledAt: UInt64 = 0
                let result = try Self.spawn("/usr/bin/yes", ["invoke"], token: token) { _ in
                    cancelledAt = DispatchTime.now().uptimeNanoseconds
                    token.cancel()
                    return true
                }
                try require(cancelledAt != 0)
                let returned = DispatchTime.now().uptimeNanoseconds
                try require(result.reason == .cancelled)
                var status: Int32 = 0
                try require(waitpid(result.pid, &status, WNOHANG) == -1 && errno == ECHILD)
                times.append(Double(returned - start) / 1_000_000)
                beforeCancel.append(Double(cancelledAt - start) / 1_000_000)
                afterCancel.append(Double(returned - cancelledAt) / 1_000_000)
            }
            statistics("spawn_stream_cancel_reap", times)
            statistics("spawn_to_cancel_request", beforeCancel)
            statistics("cancel_request_to_reaped", afterCancel)
            let descriptorsAfter = openDescriptors()
            print("METRIC process_fd_count=\(descriptorsBefore)→\(descriptorsAfter)")
            try require(descriptorsBefore == descriptorsAfter)
        }
    }
}
