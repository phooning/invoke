import AppKit

// Discovery, relevance, and publication against expectations that do not come from
// the catalog. Discovery recall and ranking accuracy are separate results.
extension Qualification {
    private static func bundle(_ fixture: Fixture, _ path: String, _ info: [String: Any], executable: Bool = true) throws {
        var info = info
        if executable {
            info["CFBundleExecutable"] = "run"
            _ = try fixture.file(path + "/Contents/MacOS/run", text: "#!/bin/sh\n", mode: 0o755)
        }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: fixture.file(path + "/Contents/Info.plist"))
    }

    private static func catalog(_ fixture: Fixture, _ folders: [String] = ["apps"],
                                observe: ((ApplicationCatalog.Candidate) -> Void)? = nil) -> [SearchResult] {
        ApplicationCatalog.discover(roots: folders.map { fixture.root.appendingPathComponent($0) }, finder: nil,
                                    token: Cancellation(), observe: observe)
    }

    private nonisolated static func identified(_ name: String, _ identifier: String, aliases: [String] = []) -> SearchResult {
        let url = URL(fileURLWithPath: "/Applications/\(name).app")
        return SearchResult(name: name, detail: url.path, kind: .application, url: url, names: aliases, identifier: identifier)
    }

    private nonisolated static func folder(_ path: String) -> SearchResult { .item(URL(fileURLWithPath: path), directory: true) }

    // MARK: Discovery

    mutating func discovery() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let manager = FileManager.default

        test("host: every independently listed application is in the catalog") {
            let published = Set(ApplicationCatalog.discover(token: Cancellation()).compactMap { $0.identifier?.lowercased() })
            let installed = HostCorpus.applications.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
            let missing = installed.filter { !published.contains($0.lowercased()) }
            print("METRIC discovery_recall=\(installed.count - missing.count)/\(installed.count) listed=\(HostCorpus.applications.count)")
            try require(missing.isEmpty, "not discovered: \(missing.joined(separator: ", "))")
            try require(installed.count == HostCorpus.applications.count,
                        "macOS does not know: \(HostCorpus.applications.filter { !installed.contains($0) }.joined(separator: ", "))")
        }
        test("host: a plain listing of the application folders finds nothing discovery overlooked") {
            var outcomes: [String: ApplicationCatalog.Candidate.Outcome] = [:]
            _ = ApplicationCatalog.discover(token: Cancellation()) { outcomes[$0.entry] = $0.outcome }
            var count = 0, excluded: [String] = []
            for root in ApplicationCatalog.roots.flatMap({ [$0.path, $0.path + "/Utilities"] }) {
                guard let folder = opendir(root) else { continue }
                defer { closedir(folder) }
                while let entry = readdir(folder) {
                    let name = withUnsafePointer(to: &entry.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
                    }
                    guard name.hasSuffix(".app"), !name.hasPrefix(".") else { continue }
                    count += 1
                    guard let outcome = outcomes[root + "/" + name] else { throw Failure("overlooked \(root)/\(name)") }
                    if case .excluded(let reason) = outcome { excluded.append("\(name): \(reason.rawValue)") }
                }
            }
            print("METRIC application_folder_entries=\(count) excluded=\(excluded.count)")
            try require(count >= 40)
        }
        test("host: Safari is found through its hidden link and keeps a usable path") {
            let safari = ApplicationCatalog.discover(token: Cancellation()).filter { $0.identifier == "com.apple.Safari" }
            try require(safari.count == 1 && safari[0].name == "Safari", "\(safari)")
            let expected = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari")
            try require(safari[0].url?.resolvingSymlinksInPath().path == expected?.resolvingSymlinksInPath().path)
            try require(safari[0].detail == "/Applications/Safari.app", safari[0].detail)
        }
        test("host: internal bundles stay out of results and remain reachable by path") {
            let apps = ApplicationCatalog.discover(token: Cancellation())
            let internals = Set(HostCorpus.internals.map { $0.lowercased() })
            try require(!apps.contains { internals.contains($0.identifier?.lowercased() ?? "") })
            let listing = FileSearch.direct("/System/Library/CoreServices/SettingsPl", token: Cancellation())
            try require(listing.results.map(\.name) == ["SettingsPlaceholder.app"], "\(listing)")
        }
        test("bundles without an interface are left out and menu bar utilities are kept") {
            let cases: [(name: String, keys: [String: Any], published: Bool)] = [
                ("Regular", [:], true), ("Menu", ["LSUIElement": true], true), ("Menu Text", ["LSUIElement": "YES"], true),
                ("Sync", ["LSUIElement": true, "LSBackgroundOnly": true], true),
                ("Handler", ["LSBackgroundOnly": true], false), ("Handler Text", ["LSBackgroundOnly": "1"], false),
                ("Foreground", ["LSBackgroundOnly": false], true),
            ]
            for item in cases {
                try Self.bundle(fixture, "kinds/Nested/\(item.name).app", item.keys.merging(["CFBundleIdentifier": "test.\(item.name)"]) { $1 })
            }
            let names = Set(Self.catalog(fixture, ["kinds"]).map(\.name))
            try require(names == Set(cases.filter(\.published).map(\.name)), "\(names)")
        }
        test("broken bundles, stale links, and hidden items are left out") {
            try Self.bundle(fixture, "broken/Good.app", ["CFBundleIdentifier": "test.good"])
            try Self.bundle(fixture, "broken/Hollow.app", ["CFBundleIdentifier": "test.hollow", "CFBundleExecutable": "gone"], executable: false)
            try Self.bundle(fixture, "broken/.Update.app", ["CFBundleIdentifier": "test.update"])
            try Self.bundle(fixture, "broken/Concealed.app", ["CFBundleIdentifier": "test.concealed"])
            try Self.bundle(fixture, "broken/Private/Inside.app", ["CFBundleIdentifier": "test.inside"])
            for path in ["Concealed.app", "Private"] { try require(chflags(fixture.root.path + "/broken/" + path, UInt32(UF_HIDDEN)) == 0) }
            try manager.createDirectory(atPath: fixture.root.path + "/broken/Empty.app", withIntermediateDirectories: true)
            try manager.createSymbolicLink(atPath: fixture.root.path + "/broken/Stale.app", withDestinationPath: "/nonexistent/Stale.app")
            var reasons: [String: ApplicationCatalog.Candidate.Outcome] = [:]
            let apps = Self.catalog(fixture, ["broken"]) { reasons[URL(fileURLWithPath: $0.entry).lastPathComponent] = $0.outcome }
            try require(apps.map(\.name) == ["Good"], "\(apps.map(\.name))")
            try require(reasons == ["Good.app": .published, "Hollow.app": .excluded(.noExecutable), ".Update.app": .excluded(.hidden), "Concealed.app": .excluded(.hidden),
                                    "Empty.app": .excluded(.unreadable), "Stale.app": .excluded(.unreadable)], "\(reasons)")
        }
        test("plain links and Finder aliases lead to one application each") {
            try Self.bundle(fixture, "elsewhere/Browser.app", ["CFBundleIdentifier": "test.browser"])
            try Self.bundle(fixture, "elsewhere/Tool.app", ["CFBundleIdentifier": "test.tool"])
            try Self.bundle(fixture, "links/Zebra.app", ["CFBundleIdentifier": "test.zebra"])
            let root = fixture.root.path
            try manager.createSymbolicLink(atPath: root + "/links/Browser.app", withDestinationPath: "../elsewhere/Browser.app")
            let bookmark = try URL(fileURLWithPath: root + "/elsewhere/Tool.app").bookmarkData(options: .suitableForBookmarkFile)
            try URL.writeBookmarkData(bookmark, to: URL(fileURLWithPath: root + "/links/My Tool"))
            let apps = Self.catalog(fixture, ["links"])
            try require(Set(apps.compactMap(\.identifier)) == ["test.browser", "test.tool", "test.zebra"], "\(apps)")
            try require(Ranking.ranked(apps, for: "my tool").first?.identifier == "test.tool")
        }
        test("a hidden link counts only when it leads to an application of macOS") {
            let root = fixture.root.path
            var outcomes: [String: ApplicationCatalog.Candidate.Outcome] = [:]
            func hide(_ link: String, to target: String) throws {
                try manager.createDirectory(atPath: root + "/concealed", withIntermediateDirectories: true)
                try manager.createSymbolicLink(atPath: root + "/concealed/" + link, withDestinationPath: target)
                try require(lchflags(root + "/concealed/" + link, UInt32(UF_HIDDEN)) == 0)
            }
            try Self.bundle(fixture, "elsewhere/Mine.app", ["CFBundleIdentifier": "test.mine"])
            // As macOS does for Safari.
            try hide("Calculator.app", to: "/System/Applications/Calculator.app")
            // Hidden by a person, directly and through the data volume, which is also under /System.
            try hide("Mine.app", to: "../elsewhere/Mine.app")
            try hide("Around.app", to: "/System/Volumes/Data" + URL(fileURLWithPath: root).resolvingSymlinksInPath().path + "/elsewhere/Mine.app")
            try hide("Private.app", to: "/private" + root.replacingOccurrences(of: "/private", with: "") + "/elsewhere/Mine.app")
            try hide(".Dotted.app", to: "/System/Applications/Chess.app")
            // Malformed.
            try hide("Gone.app", to: "/System/Applications/Gone.app")
            try hide("Lost.app", to: "../elsewhere/Lost.app")
            try hide("Loop.app", to: "Loop.app")
            try hide("Folder.app", to: "/System/Library")
            try hide("File.app", to: "/System/Library/CoreServices/SystemVersion.plist")
            let apps = Self.catalog(fixture, ["concealed"]) { outcomes[URL(fileURLWithPath: $0.entry).lastPathComponent] = $0.outcome }
            try require(apps.compactMap(\.identifier) == ["com.apple.calculator"], "\(apps.map(\.detail))")
            for name in ["Mine.app", "Around.app", "Private.app", ".Dotted.app", "Lost.app", "Loop.app"] {
                try require(outcomes[name] == .excluded(.hidden), "\(name): \(String(describing: outcomes[name]))")
            }
            try require(outcomes["Gone.app"] == .excluded(.unreadable), "\(String(describing: outcomes["Gone.app"]))")
        }
        test("a hidden link to a listed application adds neither a copy nor a name") {
            let root = fixture.root.path
            try manager.createDirectory(atPath: root + "/person", withIntermediateDirectories: true)
            try manager.createSymbolicLink(atPath: root + "/person/Secret.app", withDestinationPath: "/System/Applications/Calculator.app")
            try require(lchflags(root + "/person/Secret.app", UInt32(UF_HIDDEN)) == 0)
            let apps = ApplicationCatalog.discover(roots: [URL(fileURLWithPath: "/System/Applications"), URL(fileURLWithPath: root + "/person")],
                                                   finder: nil, token: Cancellation())
            try require(apps.filter { $0.identifier == "com.apple.calculator" }.count == 1)
            try require(Ranking.ranked(apps, for: "secret").isEmpty, "found by the name of the hidden link")
        }
        test("declared alternate names are searchable, localized, and never raw keys") {
            try Self.bundle(fixture, "alternate/Control.app", [
                "CFBundleIdentifier": "test.control", "CFBundleName": "Control Room", "CFBundleDevelopmentRegion": "en",
                "CFBundleAlternateNames": ["Old Panel", "ALTERNATE_NAME_1"],
            ])
            _ = try fixture.file("alternate/Control.app/Contents/Resources/en.lproj/InfoPlist.strings", text: "\"ALTERNATE_NAME_1\" = \"Dashboard\";")
            let app = Self.catalog(fixture, ["alternate"])
            try require(app.first?.name == "Control Room" && app.first?.names.contains("Old Panel") == true)
            try require(app.first?.names.contains { $0.contains("_") } == false, "\(app.first?.names ?? [])")
            try require(Ranking.precedesIndexedFiles(app[0], for: "old panel"))
            try require(app[0].names.contains("Dashboard"), "\(app[0].names)")
        }
        test("duplicates resolve to the preferred folder in either order") {
            for folder in ["first", "second"] {
                try Self.bundle(fixture, "\(folder)/\(folder).app", ["CFBundleIdentifier": folder == "first" ? "Test.Twin" : "test.twin", "CFBundleName": folder])
            }
            for order in [["first", "second"], ["second", "first"]] {
                let apps = Self.catalog(fixture, order)
                try require(apps.count == 1 && apps[0].name == order[0], "\(apps)")
                try require(Set(apps[0].names).isSuperset(of: order), "\(apps[0].names)")
            }
        }
        test("an application installed in stages and then updated is read again each time") {
            let path = "staged/Late.app"
            try manager.createDirectory(at: fixture.root.appendingPathComponent(path + "/Contents"), withIntermediateDirectories: true)
            try require(Self.catalog(fixture, ["staged"]).isEmpty)
            try Self.bundle(fixture, path, ["CFBundleIdentifier": "test.late", "CFBundleName": "Late", "CFBundleExecutable": "run"], executable: false)
            try require(Self.catalog(fixture, ["staged"]).isEmpty, "published without its executable")
            try Self.bundle(fixture, path, ["CFBundleIdentifier": "test.late", "CFBundleName": "Late"])
            try require(Self.catalog(fixture, ["staged"]).map(\.name) == ["Late"], "missed the finished install")
            try Self.bundle(fixture, path, ["CFBundleIdentifier": "test.late", "CFBundleName": "Later"])
            try require(Self.catalog(fixture, ["staged"]).map(\.name) == ["Later"], "kept the old name")
        }
        test("a cancelled discovery returns nothing") {
            let token = Cancellation()
            token.cancel()
            try require(ApplicationCatalog.discover(token: token).isEmpty)
        }
    }

    // MARK: Relevance

    mutating func relevance() throws {
        let noise = (0..<80).flatMap { index in
            ["Settings", "settings.json", "Safari", "safaridriver", "System Settings", "Terminal", "saf"].map {
                Self.folder("/Users/test/Library/Application Support/Vendor \(index)/\($0)")
            }
        }
        test("host: every expected query puts its application first among noisy files") {
            let apps = ApplicationCatalog.discover(token: Cancellation())
            var misses: [String] = []
            for (query, identifier) in HostCorpus.queries {
                for candidates in [apps + noise, noise + apps, (apps + noise).shuffled()] {
                    let first = Ranking.ranked(candidates, for: query).first
                    if first?.identifier?.lowercased() != identifier.lowercased() { misses.append("\(query) → \(first?.name ?? "nothing")") }
                    else if !Ranking.precedesIndexedFiles(first!, for: query) { misses.append("\(query) cannot lead early") }
                }
            }
            print("METRIC expected_queries_first=\(HostCorpus.queries.count - Set(misses).count)/\(HostCorpus.queries.count)")
            try require(misses.isEmpty, "\(Set(misses).sorted())")
        }
        test("an exact file outranks a weaker application match") {
            let folder = Self.folder("/Users/test/dev")
            let zed = Self.identified("Zed", "dev.zed.Zed"), advice = Self.identified("Dev Advice", "test.advice")
            try require(Ranking.ranked([zed, folder], for: "dev").map(\.id) == [folder.id, zed.id])
            try require(!Ranking.precedesIndexedFiles(zed, for: "dev"))
            try require(Ranking.ranked([zed, folder, advice], for: "dev").first == advice)
        }
        test("a bundle identifier is found by its parts and in full") {
            let zed = Self.identified("Zed", "dev.zed.Zed")
            try require(Ranking.ranked([zed], for: "dev.zed.zed") == [zed])
            try require(Ranking.ranked([zed], for: "dev.ze") == [zed])
        }
        test("one swapped pair finds an application only below real matches") {
            let safari = Self.identified("Safari", "com.apple.Safari"), terminal = Self.identified("Terminal", "com.apple.Terminal")
            let apps = [safari, terminal]
            for (typo, expected) in [("safrai", safari), ("asfari", safari), ("sfaa", safari), ("termnial", terminal)] {
                try require(Ranking.ranked(apps, for: typo).first == expected, typo)
                try require(!Ranking.precedesIndexedFiles(expected, for: typo))
            }
            try require(Ranking.ranked([safari, Self.folder("/x/my safrai notes")], for: "safrai").first?.kind == .directory)
            for other in ["asf", "asfrai", "safarx", "sarafi", "safariii"] { try require(Ranking.ranked(apps, for: other).isEmpty, other) }
        }
        test("a swapped pair ranks below even the weakest filename match") {
            let safari = Self.identified("Safari", "com.apple.Safari")
            // The letters of "safrai" are scattered through these names in order.
            let files = ["safari-trail", "x safari trail", "sa_fr__a_i"].map { Self.folder("/x/\($0)") }
            for file in files {
                for rows in [[safari, file], [file, safari]] {
                    try require(Ranking.ranked(rows, for: "safrai").map(\.id) == [file.id, safari.id], file.name)
                }
            }
            // An application whose letters fit as typed is not demoted for also fitting as a swap.
            let echo = Self.identified("Ababab", "test.echo")
            try require(Ranking.ranked([Self.folder("/x/b-a-a-b"), echo], for: "baab").first == echo)
        }
        test("explained matches agree with the published order") {
            let apps = ApplicationCatalog.discover(token: Cancellation())
            for query in ["s", "set", "mon", "system", "code", "safrai"] {
                let keys = Ranking.ranked(apps + noise, for: query).compactMap { Ranking.explain($0, for: query) }.map { [$0.tier, $0.cost] }
                try require(!keys.isEmpty && zip(keys, keys.dropFirst()).allSatisfy { !$1.lexicographicallyPrecedes($0) }, query)
            }
        }
        test("explicit routes do not become application queries") {
            try require(SearchIntent.parse("~/Library/Safari/") == .path("~/Library/Safari/"))
            try require(SearchIntent.parse("f settings") == .filenames("settings", all: false))
            try require(SearchIntent.parse("rg settings") == .contents("settings", regex: false))
        }
    }

    // MARK: Publication

    private nonisolated static let safari = identified("Safari", "com.apple.Safari")
    private nonisolated static let decoy = folder("/Users/test/safaridriver")

    mutating func catalogPublication() async throws {
        await asyncTest("a folder is never offered while applications are unknown") {
            let release = DispatchSemaphore(value: 0)
            let controller = SearchController(discover: { _ in _ = release.wait(timeout: .now() + 5); return [Self.safari] },
                                              lookUp: { _, _, _, first in first([Self.decoy]); return ProviderOutput(results: [Self.decoy]) })
            defer { controller.stop() }
            var log: [Publication] = []
            controller.changed = { log.append($0) }
            controller.refreshApplications()
            controller.update("safari")
            let generation = controller.currentGeneration
            // A Return pressed now is still waiting when the catalog arrives.
            let context = DeferredActivation.Context(generation: generation, session: 1, focus: .query, choice: .automatic)
            var pending = DeferredActivation()
            pending.arm(in: context, at: .now)
            try verify(await Self.until { controller.providerStatus.contains("indexed=1") && !controller.providerStatus.contains("indexed=1 (running)") })
            try require(log.allSatisfy { $0.results == nil && $0.state == .searching && $0.activation == .pending }, "\(log)")
            release.signal()
            try verify(await Self.until { controller.isSettled })
            try require(controller.currentGeneration == generation, "loading the catalog must not discard a queued Return")
            guard let answer = log.first(where: { $0.results != nil }) else { throw Failure("no answer") }
            try require(answer.results == [Self.safari, Self.decoy] && answer.activation == .complete)
            let opened = pending.take(answer, in: context, selected: answer.results?.first, at: .now)
            try require(opened == nil || opened == Self.safari)
        }
        await asyncTest("a blocked first discovery is explained once and never offers a file") {
            let release = DispatchSemaphore(value: 0)
            let controller = SearchController(discover: { _ in _ = release.wait(timeout: .now() + 5); return [Self.safari] },
                                              lookUp: { _, _, _, _ in ProviderOutput(results: [Self.decoy]) }, patience: .milliseconds(150))
            defer { release.signal(); controller.stop() }
            var log: [Publication] = []
            controller.changed = { log.append($0) }
            controller.refreshApplications()
            controller.update("safari")
            try verify(await Self.until { controller.providerStatus.contains("indexed=1") && !controller.providerStatus.contains("indexed=1 (running)") })
            try require(log.allSatisfy { $0.results == nil && $0.state == .searching }, "\(log)")
            let generation = controller.currentGeneration
            log.removeAll()
            try verify(await Self.until { !log.isEmpty })
            try await Task.sleep(for: .milliseconds(200))
            try require(log.count == 1, "one notice, not repeated ones: \(log.count)")
            func explained(_ publication: Publication?) -> Bool {
                guard case .issue(.unavailable) = publication?.state else { return false }
                return publication?.results == [] && publication?.activation == .pending
            }
            try require(explained(log.first), "\(log)")
            // Later queries say so at once, and other searches work.
            controller.update("safar")
            try verify(await Self.until { controller.providerStatus.contains("indexed=1") && !controller.providerStatus.contains("indexed=1 (running)") })
            try require(log.dropFirst().allSatisfy(explained), "\(log)")
            controller.update("= 1 + 1")
            try require(log.last?.activation == .complete && log.last?.results?.count == 1)
            controller.update("safari")
            release.signal()
            try verify(await Self.until { controller.isSettled })
            try require(log.last?.results == [Self.safari, Self.decoy] && log.last?.state == .matches && log.last?.activation == .complete)
            try require(controller.currentGeneration > generation)
        }
        await asyncTest("a late index neither displaces the application nor delays it") {
            let release = DispatchSemaphore(value: 0)
            let controller = SearchController(discover: { _ in [Self.safari] }, lookUp: { _, _, _, first in
                first([Self.decoy])
                _ = release.wait(timeout: .now() + 5)
                return ProviderOutput(results: [Self.decoy])
            })
            defer { controller.stop() }
            var log: [Publication] = []
            controller.changed = { log.append($0) }
            controller.refreshApplications()
            controller.update("safari")
            try verify(await Self.until { log.last?.results?.count == 2 })
            try require(log.last?.activation == .firstResult)
            release.signal()
            try verify(await Self.until { log.last?.activation == .complete })
            try require(log.compactMap(\.results).allSatisfy { $0.first == Self.safari }, "\(log)")
        }
        await asyncTest("a refresh during a query updates rows in place and respects a chosen row") {
            let installed = Locked([Self.identified("Safari Notes", "test.notes")])
            let controller = SearchController(discover: { _ in installed.value }, lookUp: { _, _, _, _ in ProviderOutput(results: [Self.decoy]) })
            defer { controller.stop() }
            var log: [Publication] = []
            var list = ResultList()
            controller.changed = { log.append($0); if let rows = $0.results { _ = list.replace(with: rows) } }
            controller.refreshApplications()
            controller.update("safari")
            try verify(await Self.until { controller.isSettled })
            let generation = controller.currentGeneration
            try require(list.select(1) && list.actionable == Self.decoy)
            log.removeAll()
            installed.mutate { $0.append(Self.safari) }
            controller.refreshApplications()
            try verify(await Self.until { list.rows.first == Self.safari }, "\(list.rows)")
            try require(controller.currentGeneration == generation && log.allSatisfy { $0.results != nil })
            try require(list.actionable == Self.decoy, "a new application must not replace the chosen row")
            // The chosen application moves or disappears.
            try require(list.select(0) && list.actionable == Self.safari)
            installed.mutate { $0.removeLast() }
            controller.refreshApplications()
            try verify(await Self.until { !list.rows.contains(Self.safari) })
            try require(list.actionable == nil, "a removed application must not hand its selection to another row")
        }
        // The main thread is held so that messages from the lanes queue up in a known order, as
        // they can whenever it is busy. The pauses only give a lane time to post its message.
        await asyncTest("a ranking of a replaced catalog is never published") {
            let notes = Self.identified("Safari Notes", "test.notes")
            for _ in 0..<5 {
                let installed = Locked([notes])
                let controller = SearchController(discover: { _ in installed.value }, lookUp: { _, _, _, _ in ProviderOutput() })
                defer { controller.stop() }
                var log: [Publication] = []
                controller.refreshApplications()
                controller.update("s")
                try verify(await Self.until { controller.isSettled })
                controller.changed = { log.append($0) }
                installed.mutate { $0.append(Self.safari) }
                controller.refreshApplications()
                usleep(20_000)             // The new catalog is waiting for the main thread.
                controller.update("s")     // Ranks the old one, whose answer arrives second.
                let context = DeferredActivation.Context(generation: controller.currentGeneration, session: 1, focus: .query, choice: .automatic)
                var queued = DeferredActivation()
                queued.arm(in: context, at: .now)
                usleep(20_000)
                try verify(await Self.until { controller.isSettled && log.last?.results?.first == Self.safari })
                let answers = log.filter { $0.results != nil }
                try require(answers.allSatisfy { $0.results?.first == Self.safari }, "\(answers.map { $0.results?.first?.name ?? "" })")
                try require(queued.take(answers[0], in: context, selected: answers[0].results?.first, at: .now) == Self.safari)
            }
        }
        await asyncTest("files arriving after a refresh cannot complete an answer from the replaced catalog") {
            let weak = Self.identified("My Safari Notes", "test.notes")
            for _ in 0..<5 {
                let installed = Locked([weak]), release = DispatchSemaphore(value: 0)
                let controller = SearchController(discover: { _ in installed.value }, lookUp: { _, _, _, _ in
                    _ = release.wait(timeout: .now() + 5)
                    return ProviderOutput(results: [Self.decoy])
                })
                defer { controller.stop() }
                var log: [Publication] = []
                controller.changed = { log.append($0) }
                controller.refreshApplications()
                controller.update("safari")
                try verify(await Self.until { log.last?.results == [weak] })
                try await Task.sleep(for: .milliseconds(60)) // Past the typing pause, so the lookup is waiting.
                log.removeAll()
                installed.mutate { $0.append(Self.safari) }
                controller.refreshApplications()
                usleep(20_000)
                release.signal()
                usleep(20_000)
                try verify(await Self.until { controller.isSettled && log.last?.results?.first == Self.safari })
                try require(log.allSatisfy { $0.activation == .pending || $0.results?.first == Self.safari },
                            "\(log.map { ($0.activation, $0.results?.first?.name ?? "") })")
                try require(log.last?.activation == .complete && log.allSatisfy { $0.results != nil })
            }
        }
        await asyncTest("constant folder changes cannot keep the catalog from loading") {
            let runs = Locked(0), cancelled = Locked(0)
            let controller = SearchController(discover: { token in
                runs.mutate { $0 += 1 }
                usleep(30_000)
                if token.isCancelled { cancelled.mutate { $0 += 1 } }
                return [Self.safari]
            }, lookUp: { _, _, _, _ in ProviderOutput() })
            defer { controller.stop() }
            var answered = false
            controller.changed = { if $0.results?.first == Self.safari { answered = true } }
            controller.update("safari")
            for _ in 0..<60 { controller.refreshApplications(); try await Task.sleep(for: .milliseconds(5)) }
            try require(answered && cancelled.value == 0, "answered \(answered), cancelled \(cancelled.value)")
            let during = runs.value
            try await Task.sleep(for: .milliseconds(120))
            let after = runs.value
            try await Task.sleep(for: .milliseconds(100))
            try require(during <= 20 && after <= during + 2 && runs.value == after, "\(during) \(after) \(runs.value)")
        }
        await asyncTest("superseded queries with a slow index never publish their rows") {
            let controller = SearchController(discover: { _ in [Self.safari] }, lookUp: { word, _, _, first in
                first([Self.folder("/x/\(word)")])
                usleep(3_000)
                return ProviderOutput(results: [Self.folder("/x/\(word)")]) // Ignores cancellation on purpose.
            })
            defer { controller.stop() }
            var expected = "", stale = 0
            controller.changed = { stale += ($0.results ?? []).filter { $0.kind == .directory && $0.name != expected }.count }
            controller.refreshApplications()
            for index in 0..<60 {
                expected = "query\(index % 7)x\(index)"
                controller.update(expected)
                try await Task.sleep(for: .milliseconds(index % 3 == 0 ? 45 : 2))
            }
            try verify(await Self.until { controller.isSettled })
            try require(stale == 0, "stale=\(stale)")
        }
        await asyncTest("an empty or partial catalog still answers with files") {
            let controller = SearchController(discover: { _ in [] }, lookUp: { _, _, _, _ in ProviderOutput(results: [Self.decoy]) })
            defer { controller.stop() }
            var last: Publication?
            controller.changed = { last = $0 }
            controller.refreshApplications()
            controller.update("safari")
            try verify(await Self.until { last?.activation == .complete })
            try require(last?.results == [Self.decoy])
        }
        await asyncTest("host: the first row anyone can open is the expected application") {
            let controller = SearchController()
            defer { controller.stop() }
            var log: [Publication] = []
            controller.changed = { log.append($0) }
            controller.start()
            for (query, identifier) in HostCorpus.queries {
                log.removeAll()
                controller.update(query)
                try verify(await Self.until { log.contains { $0.results != nil } }, "no answer for \(query)")
                let settle = ["settings", "safari", "system preferences"].contains(query)
                if settle { try verify(await Self.until { controller.isSettled }, "\(query) did not settle") }
                let answers = log.compactMap { publication in publication.results.map { (publication.activation, $0.first) } }
                try require(answers.allSatisfy { $0.1?.identifier?.lowercased() == identifier.lowercased() && $0.0 != .pending },
                            "\(query): \(answers.map { $0.1?.name ?? "nothing" })")
            }
        }
        await asyncTest("explicit file routes never include applications from the catalog") {
            let fixture = try Fixture()
            defer { fixture.clean() }
            _ = try fixture.file("safari/settings.txt", text: "settings")
            UserDefaults.standard.register(defaults: ["searchRoots": [fixture.root.path]])
            defer { UserDefaults.standard.register(defaults: ["searchRoots": ["~"]]) }
            let controller = SearchController(discover: { _ in [Self.safari, Self.identified("Settings", "test.settings")] })
            defer { controller.stop() }
            controller.refreshApplications()
            var last: Publication?
            controller.changed = { last = $0 }
            for (query, kind) in [("f settings", ResultKind.file), ("rg settings", .match), (fixture.root.path + "/safari/", .file)] {
                controller.update(query)
                try verify(await Self.until { last?.activation == .complete })
                try require(last?.results?.map(\.kind) == [kind], "\(query): \(last?.results ?? [])")
            }
        }
    }
}
