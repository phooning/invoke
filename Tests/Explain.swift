import AppKit

// Explains ordinary search results with the production catalog, ranking, and controller.
// It runs only when asked, prints to standard output, and stores nothing.
@main @MainActor private enum Explain {
    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--application", arguments.count == 2 { application(arguments[1]) }
        else if arguments == ["--corpus"] { await corpus() }
        else if let query = arguments.first, arguments.count == 1, !query.hasPrefix("--") { await explain(query) }
        else { print("Usage: explain <query> | --application <identifier or path> | --corpus"); exit(2) }
    }

    static func short(_ path: String) -> String {
        path.hasPrefix(NSHomeDirectory()) ? "~" + path.dropFirst(NSHomeDirectory().count) : path
    }

    static func describe(_ outcome: ApplicationCatalog.Candidate.Outcome) -> String {
        switch outcome {
        case .published: "published"
        case .merged(let path): "merged into \(short(path)), which has the same identifier"
        case .unreadable: "excluded: unreadable bundle"
        }
    }

    // MARK: One application

    static func application(_ target: String) {
        var candidates: [ApplicationCatalog.Candidate] = []
        let catalog = ApplicationCatalog.discover(token: Cancellation()) { candidates.append($0) }
        let byPath = target.contains("/")
        let resolved = byPath ? [URL(fileURLWithPath: target)] : NSWorkspace.shared.urlsForApplications(withBundleIdentifier: target)
        print("Launch Services: " + (resolved.isEmpty ? "no application" : resolved.map { short($0.path) }.joined(separator: ", ")))
        guard let identifier = byPath ? Bundle(url: resolved[0])?.bundleIdentifier : target else { print("No bundle identifier"); return }
        print("Identifier: \(identifier)")
        for url in resolved {
            let executable = Bundle(url: url)?.executableURL
            print("Executable: \(executable.map { FileManager.default.isExecutableFile(atPath: $0.path) } == true ? "present" : "missing")")
            print("Application folder: \(ApplicationCatalog.roots.first { url.path.hasPrefix($0.path + "/") }.map { short($0.path) } ?? "none, so only a link in one can publish it")")
        }
        let found = candidates.filter { $0.identifier?.lowercased() == identifier.lowercased() }
        if found.isEmpty { print("Discovery: no candidate. No application folder yields this bundle.") }
        for candidate in found {
            print("Discovery: \(short(candidate.entry))" + (candidate.entry == candidate.resolved ? "" : " → \(short(candidate.resolved))"))
            print("Outcome: \(describe(candidate.outcome))")
        }
        for entry in catalog where entry.names.contains(where: { $0.lowercased() == identifier.lowercased() }) {
            print("Catalog: \(entry.name) at \(short(entry.detail)), location \(entry.locationPriority)")
            print("Names: \(entry.names.joined(separator: ", "))")
        }
    }

    // MARK: One query

    struct Step { let time: Double; let publication: Publication; let providers: String }

    static func until(_ seconds: Double, _ condition: () -> Bool) async {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
        while !condition(), DispatchTime.now().uptimeNanoseconds < deadline { try? await Task.sleep(for: .milliseconds(1)) }
    }

    // `cold` asks before the catalog has loaded, as a user can just after login.
    static func record(_ query: String, on controller: SearchController, cold: Bool) async -> [Step] {
        var steps: [Step] = []
        controller.dismiss()
        controller.changed = nil
        controller.update("") // Drops rows that would otherwise carry over.
        let start = DispatchTime.now().uptimeNanoseconds
        controller.changed = { steps.append(Step(time: milliseconds(since: start), publication: $0, providers: controller.providerStatus)) }
        if cold { controller.start() }
        controller.update(query)
        // A cold catalog may still replace a settled answer.
        await until(6) { controller.isSettled && steps.last?.publication.activation != .pending }
        controller.changed = nil
        return steps
    }

    static func explain(_ query: String) async {
        print("Route: \(SearchIntent.parse(query))")
        let controller = SearchController()
        defer { controller.stop() }
        // First, because reading a bundle once makes the next catalog load faster.
        report("Before the catalog has loaded", await record(query, on: controller, cold: true))
        let steps = await record(query, on: controller, cold: false)
        report("Catalog loaded", steps)

        var candidates: [ApplicationCatalog.Candidate] = []
        let catalog = ApplicationCatalog.discover(token: Cancellation()) { candidates.append($0) }
        let matching = Ranking.ranked(catalog, for: query, limit: .max).count
        print("\nCatalog: \(catalog.count) applications from \(candidates.count) bundles, \(matching) matching\(matching > 60 ? ", cut to 60" : "")")
        print("\nSettled order")
        for (index, row) in (steps.last?.publication.results ?? []).prefix(10).enumerated() {
            let match = Ranking.explain(row, for: query)
            print("\(index + 1). \(row.name) [\(row.kind)] \(short(row.detail))\n   "
                  + (match.map { "tier \($0.tier), cost \($0.cost), location \(row.locationPriority), matched \($0.name)" } ?? "not ranked by name"))
        }
    }

    static func report(_ label: String, _ steps: [Step]) {
        print("\n\(label)")
        for step in steps {
            let rows = step.publication.results
            print(String(format: "%7.1f ms  ", step.time) + "\(step.publication.state)".prefix(40)
                  + "  Return: \(rows?.isEmpty == false ? short(rows![0].detail) : "waits")  queued Return: \(step.publication.activation)  \(step.providers)")
        }
    }

    // MARK: Corpus

    // One JSON object per query. Names and paths of the user's own files are left out.
    static func corpus() async {
        func summary(_ row: SearchResult?) -> Any {
            guard let row else { return NSNull() }
            guard row.kind == .application else { return ["kind": "\(row.kind)"] }
            return ["kind": "application", "name": row.name, "path": short(row.detail)]
        }
        let controller = SearchController()
        defer { controller.stop() }
        _ = await record("finder", on: controller, cold: true)
        for (query, identifier) in HostCorpus.queries + HostCorpus.deferred.map({ ($0, "") }) {
            func correct(_ row: SearchResult?) -> Bool {
                row?.kind == .application && row?.names.contains { $0.lowercased() == identifier.lowercased() } == true
            }
            let steps = await record(query, on: controller, cold: false)
            let first = steps.first { $0.publication.results?.isEmpty == false }
            let settled = steps.last?.publication.results ?? []
            var line: [String: Any] = [
                "query": query, "first": summary(first?.publication.results?.first),
                "first_us": first.map { Int($0.time * 1_000) } ?? NSNull(),
                "settled": settled.prefix(3).map { summary($0) }, "results": settled.count,
            ]
            if identifier.isEmpty { line["deferred"] = "Campaign II" }
            else {
                line["expected"] = identifier
                line["first_correct"] = correct(first?.publication.results?.first)
                line["settled_position"] = settled.firstIndex { correct($0) }.map { $0 + 1 } ?? NSNull()
            }
            if let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]) {
                print(String(decoding: data, as: UTF8.self))
            }
        }
    }
}
