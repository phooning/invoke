import Foundation

// Layer B: the production controller and providers on controlled fixtures.
extension Qualification {
    // Waits for a condition on the main actor with a deadline, not a fixed sleep.
    private static func until(_ seconds: Double = 5, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
        while !condition() {
            if DispatchTime.now().uptimeNanoseconds > deadline { return false }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return true
    }

    mutating func publication() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        for name in ["alpha.txt", "alphabet.txt", "beta.txt"] { _ = try fixture.file("src/" + name, text: "needle \(name)") }
        let source = fixture.root.path + "/src/"
        let roots = [fixture.root]

        await asyncTest("a query change never publishes an empty list before its answer") {
            let controller = SearchController()
            defer { controller.stop() }
            controller.start()
            var log: [Publication] = []
            controller.changed = { log.append($0) }
            controller.update("finder") // Answered when the catalog is ready.
            try verify(await Self.until(10) { log.contains { $0.results?.isEmpty == false } }, "no catalog")
            log.removeAll()
            for query in ["f", "fi", "fin", "find", "finde", "finder", "finde", "find", source + "al", source + "alpha"] {
                controller.update(query)
                let generation = controller.currentGeneration
                try require(log.last.map { $0.generation == generation && $0.results == nil && $0.state == .searching } == true,
                            "an unanswered query must publish nil")
                try verify(await Self.until { log.last?.generation == generation && log.last?.results?.isEmpty == false }, "no answer for \(query.count) characters")
            }
            try require(!log.contains { $0.results?.isEmpty == true }, "an empty list was published while results existed")
            try require(zip(log, log.dropFirst()).allSatisfy { $0.generation <= $1.generation })
        }
        await asyncTest("indexed rows that still match survive refinement and the rest leave") {
            let controller = SearchController()
            defer { controller.stop() }
            controller.start()
            var last: Publication?
            controller.changed = { last = $0 }
            controller.update("xc")
            try verify(await Self.until(10) { last?.results?.isEmpty == false })
            controller.update("zz-no-such-application")
            try verify(await Self.until(5) { last?.state == .noMatches || { if case .issue = last?.state { true } else { false } }() })
            try require(last?.results == [])
        }
        await asyncTest("each kind of outcome has its own state") {
            let controller = SearchController()
            defer { controller.stop() }
            var last: Publication?
            controller.changed = { last = $0 }
            @MainActor func state(_ query: String) async -> SearchState? {
                controller.update(query)
                _ = await Self.until(8) { last?.state != .searching }
                return last?.state
            }
            try verify(await state("") == .idle)
            try verify(await state("rg ") == .hint("Enter a search term or path."))
            try verify(await state(source) == .matches)
            try verify(await state(source + "nothing") == .noMatches)
            guard case .issue(.notFound) = await state(source + "missing/") else { throw Failure("missing folder: \(String(describing: last?.state))") }
            guard case .issue(.notFound) = await state(source + "alpha.txt/") else { throw Failure("file used as a folder") }
            try verify(await state("2 * 21") == .matches && last?.results?.first?.name == "42")
        }
        test("tool failures are classified and keep partial results") {
            let missing = ToolSearch.contents("x", regex: false, roots: roots, excludes: [], executable: nil, token: Cancellation()) { _ in }
            try require(missing.issue == .missingTool("ripgrep"))
            let partial = try fixture.file("bin/rg-partial", text: """
            #!/bin/sh
            printf '%s\\n' '{"type":"match","data":{"path":{"text":"\(source)alpha.txt"},"lines":{"text":"needle\\\\n"},"line_number":1}}'
            printf 'not json\\n{"type":"match"}\\n'
            echo 'rg: /secret: Permission denied (os error 13)' >&2
            exit 2
            """, mode: 0o700)
            let output = ToolSearch.contents("needle", regex: false, roots: roots, excludes: [], executable: partial, token: Cancellation()) { _ in }
            try require(output.results.count == 1 && output.issue == .permission("Some folders could not be read."), "\(output)")
            let crash = try fixture.file("bin/crash", text: "#!/bin/sh\nexit 70\n", mode: 0o700)
            let failed = ToolSearch.filenames("a", all: false, roots: roots, excludes: [], executable: crash, token: Cancellation()) { _ in }
            try require(failed.issue == .failed("Utility exited with status 70."))
            let garbage = try fixture.file("bin/garbage", text: "#!/bin/sh\necho '{broken'\n", mode: 0o700)
            try require(ToolSearch.usage(source, executable: garbage, token: Cancellation()).issue == .failed("dust returned an unreadable report."))
            let gone = URL(fileURLWithPath: fixture.root.path + "/bin/gone")
            let fallback = ToolSearch.filenames("alpha", all: false, roots: roots, excludes: [], executable: gone, token: Cancellation()) { _ in }
            try require(fallback.results.count == 2 && fallback.issue != nil, "native search must replace an fd that cannot start")
        }
        test("invalid patterns are named as such") {
            guard let rg = Utilities.find(.rg) else { throw Skip(reason: "rg absent") }
            let output = ToolSearch.contents("(", regex: true, roots: roots, excludes: [], executable: rg, token: Cancellation()) { _ in }
            guard case .invalidPattern = output.issue else { throw Failure("\(output)") }
        }
        test("queries are arguments, never shell text") {
            let canary = fixture.root.path + "/canary"
            for query in ["$(touch \(canary))", "`touch \(canary)`", "; touch \(canary)", "--exec=touch \(canary)", "-x"] {
                _ = ToolSearch.filenames(query, all: false, roots: roots, excludes: [], executable: Utilities.find(.fd), token: Cancellation()) { _ in }
                _ = ToolSearch.contents(query, regex: false, roots: roots, excludes: [], executable: Utilities.find(.rg), token: Cancellation()) { _ in }
            }
            try require(!FileManager.default.fileExists(atPath: canary))
        }
        test("parent navigation keeps the typed form and names the child") {
            let home = fixture.root.path
            func parent(_ path: String) -> String? { FileSearch.parent(of: path, home: home).map { $0.path + "|" + $0.child } }
            try require(parent("~/src/") == "~/|src", "\(parent("~/src/") ?? "nil")")
            try require(parent("/Applications/Utilities/") == "/Applications/|Utilities")
            try require(parent("/Applications/Util") == "/|Applications")
            try require(parent("/") == nil && parent("/Applications/") == "/|Applications")
            try FileManager.default.createSymbolicLink(atPath: home + "/link", withDestinationPath: home + "/src")
            try require(parent("~/link/") == "~/|link")
        }
        test("large and flag-hidden folders") {
            let folder = fixture.root.appendingPathComponent("many")
            for index in 0..<75 { _ = try fixture.file("many/item-\(index)") }
            let listing = FileSearch.direct(folder.path + "/", token: Cancellation())
            guard case .bounded = listing.issue else { throw Failure("a truncated listing must say so") }
            try require(listing.results.count == 60)
            let flagged = try fixture.file("flags/Library")
            try require(chflags(flagged.path, UInt32(UF_HIDDEN)) == 0)
            try require(FileSearch.direct(fixture.root.path + "/flags/", token: Cancellation()).results.isEmpty)
            try require(FileSearch.direct(fixture.root.path + "/flags/Lib", token: Cancellation()).results.count == 1)
        }
        test("files that vanish during a scan are not errors") {
            let folder = fixture.root.appendingPathComponent("churn")
            for index in 0..<400 { _ = try fixture.file("churn/d\(index % 20)/f\(index)") }
            let done = Locked(false)
            let thread = Thread {
                for index in 0..<20 { try? FileManager.default.removeItem(atPath: folder.path + "/d\(index)") }
                done.mutate { $0 = true }
            }
            thread.start()
            repeat {
                let output = FileSearch.recursive("f", roots: [folder], all: false, token: Cancellation())
                try require(output.issue == nil, String(describing: output.issue))
                _ = FileSearch.direct(folder.path + "/d3/", token: Cancellation())
            } while !done.value
        }
    }

    // Uses the real Spotlight index, read only.
    mutating func indexed() async throws {
        await asyncTest("indexed filename search reaches its first file through the controller") {
            let controller = SearchController()
            defer { controller.stop() }
            controller.start()
            var started: UInt64 = 0
            var first: Double?
            var complete: Double?
            controller.changed = { publication in
                guard started > 0, publication.generation == controller.currentGeneration else { return }
                if first == nil, publication.results?.contains(where: { $0.kind != .application }) == true { first = milliseconds(since: started) }
                if complete == nil, publication.results != nil, controller.isSettled { complete = milliseconds(since: started) }
            }
            controller.update("warm")
            _ = await Self.until(5) { controller.isSettled }
            var cold: [Double] = []
            var byWord: [String: [Double]] = [:]
            var firsts: [Double] = [], completes: [Double] = []
            let words = ["report", "invoke", "readme", "config", "index", "package", "main", "test", "license", "notes", "zshrc", "finder", "invoice", "architecture"]
            for round in 0..<84 {
                controller.dismiss()
                controller.update("") // No carried rows: every sample is a fresh index answer.
                try await Task.sleep(for: .milliseconds(100))
                (first, complete) = (nil, nil)
                started = DispatchTime.now().uptimeNanoseconds
                controller.update(words[round % words.count])
                _ = await Self.until(3) { complete != nil }
                if let first { if round < words.count { cold.append(first) } else { firsts.append(first) }; byWord[words[round % words.count], default: []].append(first) }
                if let complete { completes.append(complete) }
            }
            if firsts.isEmpty { throw Failure("the index returned no files") }
            print("DETAIL median by query: " + words.map { "\($0)=\(Int((byWord[$0] ?? []).sorted().dropFirst((byWord[$0]?.count ?? 0) / 2).first ?? -1))" }.joined(separator: " "))
            // First observation and repeated lookup are separate samples. System cache state is unknown.
            statistics("indexed_first_file_initial", cold)
            statistics("indexed_first_file_repeat", firsts)
            statistics("indexed_complete", completes)
        }
    }
}
