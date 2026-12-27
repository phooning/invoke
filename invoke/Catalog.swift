import Foundation
import CoreServices
import Darwin
import os

enum ApplicationCatalog {
    static let systemFinder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true)

    static var roots: [URL] {
        ["/System/Applications", "/System/Library/CoreServices", "/Applications",
         NSHomeDirectory() + "/Applications"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    // What became of one bundle. Only the diagnostic tool asks for these.
    struct Candidate {
        enum Outcome: Equatable { case published, merged(into: String), unreadable }
        let entry: String
        let resolved: String
        var identifier: String?
        let outcome: Outcome
    }

    static func discover(roots: [URL] = roots, finder: URL? = systemFinder, token: Cancellation,
                         observe: ((Candidate) -> Void)? = nil) -> [SearchResult] {
        let keys: Set<URLResourceKey> = [.isAliasFileKey, .isSymbolicLinkKey, .isDirectoryKey]
        var records: [String: SearchResult] = [:]

        func add(_ url: URL, from entry: URL, alternate: String?, priority: Int) {
            func note(_ outcome: Candidate.Outcome, _ identifier: String? = nil) {
                observe?(Candidate(entry: entry.path, resolved: url.path, identifier: identifier, outcome: outcome))
            }
            guard let bundle = Bundle(url: url), let dictionary = bundle.infoDictionary else { return note(.unreadable) }
            let fileName = url.deletingPathExtension().lastPathComponent
            let localized = bundle.localizedInfoDictionary
            let names = [localized?["CFBundleDisplayName"] as? String, localized?["CFBundleName"] as? String,
                         dictionary["CFBundleDisplayName"] as? String, dictionary["CFBundleName"] as? String,
                         fileName, alternate, bundle.bundleIdentifier].compactMap { $0 }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let name = names.first ?? fileName
            let key = bundle.bundleIdentifier?.lowercased() ?? url.path
            var result = SearchResult(name: name, detail: url.path, kind: .application, url: url,
                                      names: Array(Set(names)).sorted(), locationPriority: priority)
            if var prior = records[key] {
                let combined = Array(Set(prior.names + result.names)).sorted()
                if (prior.locationPriority, prior.detail) <= (priority, url.path) {
                    prior.names = combined
                    records[key] = prior
                    return note(.merged(into: prior.detail), bundle.bundleIdentifier)
                }
                result.names = combined
            }
            records[key] = result
            note(.published, bundle.bundleIdentifier)
        }

        if let finder { add(finder, from: finder, alternate: "Finder", priority: 0) }
        for (index, root) in roots.enumerated() {
            guard let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                             options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let item as URL in items {
                if token.isCancelled { return [] }
                if item.pathExtension.lowercased() == "app" {
                    items.skipDescendants()
                    let target = item.resolvingSymlinksInPath()
                    if (try? item.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true,
                       let resolved = try? URL(resolvingAliasFileAt: item, options: [.withoutUI, .withoutMounting]),
                       resolved.pathExtension.lowercased() == "app" {
                        add(resolved, from: item, alternate: item.deletingPathExtension().lastPathComponent, priority: index + 1)
                    } else {
                        add(target, from: item, alternate: item.deletingPathExtension().lastPathComponent, priority: index + 1)
                    }
                } else if (try? item.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true,
                          let target = try? URL(resolvingAliasFileAt: item, options: [.withoutUI, .withoutMounting]),
                          target.pathExtension.lowercased() == "app" {
                    add(target, from: item, alternate: item.lastPathComponent, priority: index + 1)
                } else if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    let target = item.resolvingSymlinksInPath()
                    if target.pathExtension.lowercased() == "app" { add(target, from: item, alternate: item.lastPathComponent, priority: index + 1) }
                }
            }
        }
        return records.values.sorted { $0.detail < $1.detail }
    }
}

@MainActor final class CatalogWatcher {
    private var stream: FSEventStreamRef?
    private var shortcuts: [any DispatchSourceFileSystemObject] = []
    private let changed: @MainActor () -> Void

    init(roots: [URL], changed: @escaping @MainActor () -> Void) {
        self.changed = changed
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, context, _, _, _, _ in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<CatalogWatcher>.fromOpaque(context).takeUnretainedValue().changed()
            }
        }, &context, roots.map(\.path) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.75,
        FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            if !FSEventStreamStart(stream) {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                self.stream = nil
            }
        }
        if stream == nil {
            // Some restricted sessions cannot initialize FSEvents. A vnode
            // source still invalidates when entries at the watched roots change.
            for root in roots {
                let descriptor = open(root.path, O_EVTONLY | O_CLOEXEC)
                if descriptor < 0 { continue }
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .revoke], queue: .main
                )
                source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.changed() } }
                source.setCancelHandler { close(descriptor) }
                source.resume()
                shortcuts.append(source)
            }
        }
    }

    var active: Bool { stream != nil || !shortcuts.isEmpty }
    var mode: String { stream != nil ? "FSEvents" : (active ? "root directory events" : "unavailable") }

    func stop() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        shortcuts.forEach { $0.cancel() }
        shortcuts.removeAll()
    }
}

enum MetadataSearch {
    private static let unavailable = ProviderIssue.unavailable("Spotlight index unavailable. Showing apps and top-level items. Use f to search files.")
    private static let trace = OSSignposter(subsystem: "com.asynthetic.invoke", category: "Search")

    // Names that begin with the term come from an ordered lookup that takes about
    // 10 ms. Names that contain it need a scan of about 120 ms. Asking in that order
    // shows the better matches first and keeps them from being crowded out by the cap.
    // The scan keeps several cores of the Spotlight service busy, so it waits for a
    // pause in typing instead of running for every keystroke.
    static func filenames(_ term: String, roots: [URL], excludes: [String] = [], token: Cancellation,
                          first: ([SearchResult]) -> Void = { _ in }) -> ProviderOutput {
        guard !roots.isEmpty, !token.isCancelled else { return ProviderOutput() }
        guard !term.contains(where: { "*?\n\r".contains($0) }) else { return ProviderOutput() }
        let escaped = term.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var found: [SearchResult] = []
        for (pattern, stage): (String, StaticString) in [("\(escaped)*", "Metadata prefix"),
                                                        ("*\(escaped)*", "Metadata substring")] {
            if token.isCancelled { return ProviderOutput() }
            let span = trace.beginInterval(stage)
            let batch = gather("kMDItemFSName == \"\(pattern)\"cd", term: term, roots: roots, excludes: excludes, token: token)
            trace.endInterval(stage, span)
            guard let batch else {
                return ProviderOutput(results: found, issue: unavailable)
            }
            if token.isCancelled { return ProviderOutput() }
            found = Ranking.ranked(found + batch.results, for: term)
            if !batch.complete {
                return ProviderOutput(results: found, issue: .bounded("The Spotlight index is slow to answer. Results may be incomplete."))
            }
            if pattern.first != "*" {
                if !found.isEmpty { first(found) }
                for _ in 0..<12 where !token.isCancelled { usleep(10_000) }
            }
        }
        return ProviderOutput(results: found)
    }

    private static func gather(_ expression: String, term: String, roots: [URL], excludes: [String],
                               token: Cancellation) -> (results: [SearchResult], complete: Bool)? {
        guard let query = MDQueryCreate(nil, expression as CFString, nil, nil) else { return nil }
        MDQuerySetSearchScope(query, roots as CFArray, 0)
        MDQuerySetMaxCount(query, 220)
        guard MDQueryExecute(query, 0) else { return nil }
        defer { MDQueryStop(query) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 400_000_000
        while !MDQueryIsGatheringComplete(query) && DispatchTime.now().uptimeNanoseconds < deadline {
            if token.isCancelled { return ([], false) }
            if CFRunLoopRunInMode(.defaultMode, 0.018, true) == .finished { break }
        }
        let matches = (0..<min(MDQueryGetResultCount(query), 220)).compactMap { index -> SearchResult? in
            if token.isCancelled { return nil }
            guard let pointer = MDQueryGetResultAtIndex(query, index) else { return nil }
            let item = Unmanaged<MDItem>.fromOpaque(pointer).takeUnretainedValue()
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { return nil }
            let components = path.split(separator: "/").map(String.init)
            if components.contains(where: { part in excludes.contains { fnmatch($0, part, 0) == 0 } }) { return nil }
            return .item(URL(fileURLWithPath: path, isDirectory: false), directory: false)
        }
        // Each attribute is a round trip to the index. Read the type of the ranked rows from disk instead.
        let ranked = Ranking.ranked(matches, for: term).map { match in
            guard let url = match.url else { return match }
            var information = stat()
            let folder = stat(url.path, &information) == 0 && information.st_mode & S_IFMT == S_IFDIR
            return folder && url.pathExtension.lowercased() != "app" ? .item(url, directory: true) : match
        }
        return (ranked, MDQueryIsGatheringComplete(query))
    }
}
