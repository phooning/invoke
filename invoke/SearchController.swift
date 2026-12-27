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
    private var applications: [SearchResult]? // Nil until the first discovery finishes.
    private var catalog = SearchGeneration()  // Advances with every discovery that finishes.
    private var overdue: Task<Void, Never>?
    private var isOverdue = false             // The first discovery is taking unreasonably long.
    private var discovering = false
    private var catalogChanged = false        // Something changed while discovery was running.
    private var rows: [Source: [SearchResult]] = [:]
    private var pending: Set<Source> = []
    private var issues: [Source: ProviderIssue] = [:]
    private var intent = SearchIntent.empty
    private var active = false
    private var text = ""
    private var delayed: Task<Void, Never>?
    private var config = SearchSettings.load()

    private enum Source: String, Sendable { case applications, indexed, files }
    typealias Discovery = @Sendable (Cancellation) -> [SearchResult]
    typealias IndexLookup = @Sendable (String, SearchSettings, Cancellation, ([SearchResult]) -> Void) -> ProviderOutput
    private let discover: Discovery
    private let lookUp: IndexLookup
    private let patience: Duration

    // Tests replace a provider to control what it returns and when.
    init(discover: @escaping Discovery = { ApplicationCatalog.discover(token: $0) },
         lookUp: @escaping IndexLookup = { MetadataSearch.filenames($0, roots: $1.roots, excludes: $1.excludes, token: $2, first: $3) },
         patience: Duration = .seconds(3)) {
        self.discover = discover
        self.lookUp = lookUp
        self.patience = patience
    }

    var changed: ((Publication) -> Void)?
    var currentGeneration: UInt64 { generation.value }
    var isSettled: Bool { pending.isEmpty }
    var diagnostic: String {
        "\(applications?.count ?? 0) applications cached • Catalog watching \(watcher?.mode ?? "unavailable")"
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

    // Installing or updating an application reports changes for as long as it takes. The
    // running discovery finishes and one more follows, so the catalog always loads.
    func refreshApplications() {
        guard !discovering else { catalogChanged = true; return }
        discovering = true
        if applications == nil { explainDelay() }
        discoveryLane.submit { [weak self, discover] token in
            let discovered = discover(token)
            DispatchQueue.main.async { [weak self] in
                guard let self, !token.isCancelled else { return }
                self.discovering = false
                self.applications = discovered
                _ = self.catalog.advance()
                self.overdue?.cancel()
                self.isOverdue = false
                // The query is the same, so its generation and a queued Return stay valid.
                if self.active, case .launcher(let word) = self.intent { self.rankApplications(word) }
                if self.catalogChanged {
                    self.catalogChanged = false
                    self.refreshApplications()
                }
            }
        }
    }

    // A folder on a server that stopped answering blocks discovery, and nothing can interrupt it.
    // Say so once. Files stay out, because one could stand where an application belongs.
    private func explainDelay() {
        overdue = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            guard let self, self.applications == nil else { return }
            self.isOverdue = true
            if self.active, case .launcher = self.intent { self.publish() }
        }
    }

    private func rankApplications(_ word: String) {
        guard let applications else { return }
        // After a refresh the rows already published stay, but they no longer settle a queued Return.
        pending.insert(.applications)
        let trace = signpost
        let emit = emitter(.applications, generation: generation.value, catalog: catalog.value)
        appLane.submit { token in
            let span = trace.beginInterval("Rank applications")
            let matched = Ranking.ranked(applications, for: word)
            trace.endInterval("Rank applications", span)
            if !token.isCancelled { emit(ProviderOutput(results: matched), true) }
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
        overdue?.cancel()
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
            rankApplications(word) // Before the first catalog, discovery does this when it finishes.
            guard word.count >= 2 else { return }
            let trace = signpost
            let config = self.config
            let metadata = emitter(.indexed, generation: current)
            trace.emitEvent("Metadata typing pause started")
            debounce(milliseconds: 40) { [metadataLane, lookUp] in
                trace.emitEvent("Metadata queued")
                metadataLane.submit { token in
                    let span = trace.beginInterval("Serve metadata")
                    defer { trace.endInterval("Serve metadata", span) }
                    var output = lookUp(word, config, token) {
                        trace.emitEvent("Metadata prefix batch")
                        metadata(ProviderOutput(results: $0), false)
                    }
                    if output.results.isEmpty && !token.isCancelled {
                        // Bounded, nonrecursive fallback when the index has no answer.
                        var direct: [SearchResult] = []
                        for root in config.roots.prefix(3) where !token.isCancelled {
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

    // A ranking also names its catalog. If a newer one was installed while the answer waited for
    // the main thread, the ranking of that one follows and this one is dropped.
    private func emitter(_ source: Source, generation expected: UInt64,
                         catalog ranked: UInt64? = nil) -> @Sendable (ProviderOutput, Bool) -> Void {
        { [weak self] output, finished in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active, self.generation.accepts(expected),
                      ranked.map(self.catalog.accepts) ?? true else { return }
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
            // Applications answer first so an indexed file never takes their place. Without a
            // catalog there is no answer, because a folder could stand where an application belongs.
            if let apps = rows[.applications] {
                let indexed = rows[.indexed] ?? []
                results = indexed.isEmpty ? apps : Ranking.ranked(apps + indexed, for: word)
            }
        } else {
            results = rows[.files]
        }
        if results?.isEmpty == true && !pending.isEmpty { results = nil }
        let state: SearchState
        if isOverdue, case .launcher = intent {
            results = []
            state = .issue(.unavailable("Applications are still loading. Use f to search files."))
        } else if let issue = pending.isEmpty ? issues[.files] ?? issues[.indexed] : nil { state = .issue(issue) }
        else if let results { state = results.isEmpty ? .noMatches : .matches }
        else { state = .searching }
        answer(results, state)
    }

    private func answer(_ results: [SearchResult]?, _ state: SearchState) {
        let activation: Publication.Activation
        if case .launcher(let word) = intent {
            if pending.isEmpty { activation = .complete }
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
