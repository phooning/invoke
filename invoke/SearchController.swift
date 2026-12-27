import Foundation
import os

struct SearchSettings: Sendable {
    var roots: [URL]
    var excludes: [String]
    var utilities: [Utility: String]

    static let pathKeys = Dictionary(uniqueKeysWithValues: Utility.allCases.map { ($0, "tool." + $0.rawValue) })
    static let defaultExcludes = [".git", "node_modules", ".build"]

    @MainActor static func load(_ defaults: UserDefaults = .standard) -> Self {
        let configured = defaults.stringArray(forKey: "searchRoots") ?? ["~"]
        let roots = configured.filter { !$0.isEmpty }.prefix(12).map {
            URL(fileURLWithPath: FileSearch.expand($0), isDirectory: true)
        }
        var overrides: [Utility: String] = [:]
        for (tool, key) in pathKeys { overrides[tool] = defaults.string(forKey: key) }
        return SearchSettings(roots: roots.isEmpty ? [URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)] : roots,
                              excludes: defaults.stringArray(forKey: "exclusions") ?? defaultExcludes, utilities: overrides)
    }

    func executable(_ tool: Utility) -> URL? { Utilities.find(tool, override: utilities[tool]) }
}

@MainActor final class SearchController {
    private let appLane = LatestWork("app-rank")
    private let discoveryLane = LatestWork("app-discovery")
    private let fileLane = LatestWork("filesystem")
    private let metadataLane = LatestWork("metadata")
    private let signpost = OSSignposter(subsystem: "com.asynthetic.invoke", category: "Search")
    private var watcher: CatalogWatcher?
    private var generation = SearchGeneration()
    private var applications: [SearchResult] = []
    private var catalogLoaded = false
    private var rows: [Source: [SearchResult]] = [:]
    private var pending: Set<Source> = []
    private var issues: [Source: ProviderIssue] = [:]
    private var intent = SearchIntent.empty
    private var active = false
    private var text = ""
    private var delayed: Task<Void, Never>?
    private var config = SearchSettings.load()

    private enum Source: String, Sendable { case applications, indexed, files }
    var changed: ((Publication) -> Void)?
    var currentGeneration: UInt64 { generation.value }
    var isSettled: Bool { pending.isEmpty }
    var diagnostic: String {
        "\(applications.count) applications cached • Catalog watching \(watcher?.mode ?? "unavailable")"
    }

    // Row counts and progress by provider, for the diagnostic tool.
    var providerStatus: String {
        [Source.applications, .indexed, .files].compactMap { source in
            guard pending.contains(source) || rows[source] != nil else { return nil }
            return "\(source.rawValue)=\(rows[source].map { String($0.count) } ?? "none")\(pending.contains(source) ? " (running)" : "")"
        }.joined(separator: " ")
    }

    func start() {
        watcher = CatalogWatcher(roots: ApplicationCatalog.roots) { [weak self] in self?.refreshApplications() }
        refreshApplications()
    }

    func refreshApplications() {
        discoveryLane.submit { [weak self] token in
            let discovered = ApplicationCatalog.discover(token: token)
            guard !token.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !token.isCancelled else { return }
                self.applications = discovered
                self.catalogLoaded = true
                if self.active, case .launcher = self.intent { self.update(self.text) }
            }
        }
    }

    func reloadSettings() {
        config = SearchSettings.load()
        if active { update(text) }
    }

    func dismiss() {
        active = false
        _ = generation.advance()
        cancelLanes()
    }

    func stop() {
        dismiss()
        watcher?.stop()
        discoveryLane.cancel()
    }

    func update(_ query: String) {
        active = true
        text = query
        let current = generation.advance()
        signpost.emitEvent("Search generation")
        cancelLanes()
        var carried: [SearchResult] = []
        if case .launcher = intent { carried = rows[.indexed] ?? [] }
        intent = SearchIntent.parse(query)
        rows.removeAll(keepingCapacity: true)
        issues.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)

        switch intent {
        case .empty:
            answer([], .idle)
        case .invalid(let reason):
            answer([], .hint(reason))
        case .url(let url):
            answer([SearchResult(name: "Open \(url.host ?? url.absoluteString)", detail: url.absoluteString, kind: .url, url: url)], .matches)
        case .arithmetic(let expression):
            if let value = Arithmetic.evaluate(expression) {
                let formatted = value.formatted(.number.grouping(.never).precision(.significantDigits(1...15)))
                answer([SearchResult(name: formatted, detail: formatted, kind: .calculation, url: nil)], .matches)
            } else {
                answer([], .hint("Incomplete or invalid arithmetic."))
            }
        case .launcher(let word):
            pending = word.count >= 2 ? [.applications, .indexed] : [.applications]
            if word.count >= 2 {
                // Files already found that satisfy the new query are answers to it too.
                // Keeping them avoids dropping and re-adding the same rows per keystroke.
                let needle = Ranking.fold(word)
                rows[.indexed] = carried.filter { Ranking.fold($0.name).contains(needle) }
            }
            publish()
            let snapshot = applications
            let trace = signpost
            let emit = emitter(.applications, generation: current)
            appLane.submit { token in
                let span = trace.beginInterval("Rank applications")
                let matched = Ranking.ranked(snapshot, for: word)
                trace.endInterval("Rank applications", span)
                if !token.isCancelled { emit(ProviderOutput(results: matched), true) }
            }
            guard word.count >= 2 else { return }
            let roots = config.roots
            let excludes = config.excludes
            let metadata = emitter(.indexed, generation: current)
            trace.emitEvent("Metadata typing pause started")
            debounce(milliseconds: 40) { [metadataLane] in
                trace.emitEvent("Metadata queued")
                metadataLane.submit { token in
                    let span = trace.beginInterval("Serve metadata")
                    defer { trace.endInterval("Serve metadata", span) }
                    var output = MetadataSearch.filenames(word, roots: roots, excludes: excludes, token: token) {
                        trace.emitEvent("Metadata prefix batch")
                        metadata(ProviderOutput(results: $0), false)
                    }
                    if output.results.isEmpty && !token.isCancelled {
                        // Bounded, nonrecursive fallback when the index has no answer.
                        var direct: [SearchResult] = []
                        for root in roots.prefix(3) where !token.isCancelled {
                            direct += FileSearch.direct(root.path + "/" + word, token: token).results
                        }
                        output.results = Ranking.ranked(direct, for: word)
                    }
                    if !token.isCancelled { metadata(output, true) }
                }
            }
        case .path(let input):
            startFiles(current, delay: 0) { _, token, _ in FileSearch.direct(input, token: token) }
        case .filenames(let pattern, let all):
            startFiles(current, delay: 125) { config, token, first in
                ToolSearch.filenames(pattern, all: all, roots: config.roots, excludes: config.excludes,
                                     executable: config.executable(.fd), token: token, first: first)
            }
        case .contents(let pattern, let regex):
            startFiles(current, delay: 200) { config, token, first in
                ToolSearch.contents(pattern, regex: regex, roots: config.roots, excludes: config.excludes,
                                    executable: config.executable(.rg), token: token, first: first)
            }
        case .usage:
            answer([], .hint("Press Return to analyze disk usage."))
        }
    }

    @discardableResult func runUsage() -> Bool {
        guard case .usage(let path) = intent, rows[.files] == nil, !pending.contains(.files) else { return false }
        startFiles(generation.value, delay: 0) { config, token, _ in
            ToolSearch.usage(path, executable: config.executable(.dust), token: token)
        }
        return true
    }

    private func startFiles(_ current: UInt64, delay: Int,
                            operation: @escaping @Sendable (SearchSettings, Cancellation, ([SearchResult]) -> Void) -> ProviderOutput) {
        pending.insert(.files)
        publish()
        let config = self.config
        let emit = emitter(.files, generation: current)
        let launch: @MainActor () -> Void = { [fileLane] in
            fileLane.submit { token in
                let output = operation(config, token) { emit(ProviderOutput(results: $0), false) }
                if !token.isCancelled { emit(output, true) }
            }
        }
        if delay == 0 { launch() } else { debounce(milliseconds: delay, launch) }
    }

    private func debounce(milliseconds: Int, _ work: @escaping @MainActor () -> Void) {
        delayed = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(milliseconds)) } catch { return }
            if !Task.isCancelled { work() }
        }
    }

    private func emitter(_ source: Source, generation expected: UInt64) -> @Sendable (ProviderOutput, Bool) -> Void {
        { [weak self] output, finished in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active, self.generation.accepts(expected) else { return }
                // A partial batch adds to what is known. Only a finished provider removes rows.
                self.rows[source] = finished ? output.results : output.results + (self.rows[source] ?? [])
                self.issues[source] = output.issue
                if finished { self.pending.remove(source) }
                self.publish()
            }
        }
    }

    private func publish() {
        var results: [SearchResult]?
        if case .launcher(let word) = intent {
            // Applications answer first so an indexed file never takes their place.
            if !pending.contains(.applications) {
                let apps = rows[.applications] ?? []
                let indexed = rows[.indexed] ?? []
                results = indexed.isEmpty ? apps : Ranking.ranked(apps + indexed, for: word)
            }
        } else {
            results = rows[.files]
        }
        if results?.isEmpty == true && !pending.isEmpty { results = nil }
        let state: SearchState
        if let issue = pending.isEmpty ? issues[.files] ?? issues[.indexed] : nil { state = .issue(issue) }
        else if let results { state = results.isEmpty ? .noMatches : .matches }
        else { state = .searching }
        answer(results, state)
    }

    private func answer(_ results: [SearchResult]?, _ state: SearchState) {
        let activation: Publication.Activation
        if case .launcher(let word) = intent {
            if !catalogLoaded { activation = .pending }
            else if pending.isEmpty { activation = .complete }
            else if let first = results?.first, Ranking.precedesIndexedFiles(first, for: word) { activation = .firstResult }
            else { activation = .pending }
        } else {
            activation = pending.isEmpty ? .complete : .pending
        }
        changed?(Publication(generation: generation.value, results: results, state: state, activation: activation))
    }

    private func cancelLanes() {
        delayed?.cancel()
        delayed = nil
        appLane.cancel()
        fileLane.cancel()
        metadataLane.cancel()
    }
}
