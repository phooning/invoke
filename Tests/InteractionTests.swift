import Foundation

// Layer A: state, selection, geometry, and key routing without AppKit.
extension Qualification {
    private static func row(_ name: String) -> SearchResult { .item(URL(fileURLWithPath: "/fixture/" + name), directory: false) }

    mutating func deferredActivation() {
        let start = ContinuousClock.now
        let row = Self.row("current")
        let other = Self.row("other")
        func context(_ generation: UInt64 = 10, _ session: UInt64 = 1, _ focus: Interaction.Focus = .query,
                     _ choice: ResultList.Choice = .automatic) -> DeferredActivation.Context {
            .init(generation: generation, session: session, focus: focus, choice: choice)
        }
        func publication(_ generation: UInt64 = 10, _ activation: Publication.Activation = .complete,
                         _ rows: [SearchResult]? = nil) -> Publication {
            .init(generation: generation, results: rows ?? [row], state: .matches, activation: activation)
        }

        test("a superseded Return cannot act on either generation") {
            var pending = DeferredActivation()
            pending.arm(in: context(), at: start)
            try require(pending.take(publication(), in: context(11), selected: row, at: start) == nil)
            try require(pending.take(publication(11), in: context(11), selected: row, at: start) == nil)
            pending.arm(in: context(11), at: start)
            try require(pending.take(publication(), in: context(11), selected: row, at: start) == nil)
            try require(pending.take(publication(11), in: context(11), selected: row, at: start) == row)
        }
        test("dismissal and rapid invocation cannot replay a Return") {
            var pending = DeferredActivation()
            pending.arm(in: context(), at: start)
            try require(pending.take(publication(), in: nil, selected: row, at: start) == nil)
            for session in 2...1_000 {
                pending.arm(in: context(10, UInt64(session - 1)), at: start)
                try require(pending.take(publication(), in: context(10, UInt64(session)), selected: row, at: start) == nil)
            }
        }
        test("changing focus or selection cancels a queued Return") {
            for changed in [context(10, 1, .results), context(10, 1, .query, .deliberate(other.id))] {
                var pending = DeferredActivation()
                pending.arm(in: context(), at: start)
                try require(pending.take(publication(), in: changed, selected: row, at: start) == nil)
            }
            var pending = DeferredActivation()
            pending.arm(in: context(10, 1, .query, .deliberate(other.id)), at: start)
            try require(pending.take(publication(), in: context(10, 1, .query, .deliberate(other.id)),
                                     selected: nil, at: start) == nil)
            pending.arm(in: context(), at: start)
            pending.cancel() // A navigation attempt also cancels when old rows reject selection.
            try require(pending.take(publication(), in: context(), selected: row, at: start) == nil)
        }
        test("provider completion order cannot pick a provisional result") {
            for first in [row, other] {
                var pending = DeferredActivation()
                pending.arm(in: context(), at: start)
                try require(pending.take(publication(10, .pending, [first]), in: context(), selected: first, at: start) == nil)
                try require(pending.take(publication(10, .complete, [row, other]), in: context(), selected: row, at: start) == row)
                try require(pending.take(publication(), in: context(), selected: row, at: start) == nil)
            }
            var pending = DeferredActivation()
            let choice = context(10, 1, .query, .deliberate(other.id))
            pending.arm(in: choice, at: start)
            try require(pending.take(publication(10, .firstResult, [row, other]), in: choice, selected: other, at: start) == nil)
            try require(pending.take(publication(10, .complete, [row, other]), in: choice, selected: other, at: start) == other)
            pending.arm(in: context(), at: start)
            try require(pending.take(publication(10, .firstResult), in: context(), selected: row, at: start) == row)
        }
        test("only exact and prefix application names outrank every indexed result") {
            let indexed = Self.row("Finder")
            let files = Self.app("Files", aliases: ["Finder Utility"])
            let fuzzy = Self.app("Fast Finder")
            try require(Ranking.precedesIndexedFiles(files, for: "finder"))
            try require(Ranking.ranked([indexed, fuzzy, files], for: "finder").first == files)
            try require(!Ranking.precedesIndexedFiles(fuzzy, for: "finder"))
            try require(Ranking.ranked([fuzzy, indexed], for: "finder").first == indexed)
            try require(!Ranking.precedesIndexedFiles(indexed, for: "finder"))
        }
        test("Return deadlines are measured from the press and never extended by repetition") {
            var pending = DeferredActivation()
            pending.arm(in: context(), at: start)
            pending.arm(in: context(), at: start + .milliseconds(149))
            try require(pending.take(publication(), in: context(), selected: row, at: start + .milliseconds(150)) == nil)
            pending.arm(in: context(), at: start)
            try require(pending.take(publication(), in: context(), selected: row, at: start + .milliseconds(149)) == row)
            pending.arm(in: context(), at: start)
            pending.arm(in: context(), at: start + .milliseconds(200)) // A new press after expiry.
            try require(pending.take(publication(), in: context(), selected: row, at: start + .milliseconds(201)) == row)
            pending.arm(in: context(), at: start)
            try require(pending.take(publication(10, .complete, []), in: context(), selected: nil, at: start) == nil)
            try require(pending.take(publication(), in: context(), selected: row, at: start) == nil)
        }
    }

    mutating func interaction() {
        test("invocation toggles one presentation and never stacks") {
            var state = Interaction()
            for cycle in 1...1_000 {
                try require(state.send(.toggle) == [.present])
                try require(state.session == UInt64(cycle))
                try require(state.send(.summon) == [.raise], "a visible launcher must not be presented again")
                try require(state.send(.toggle) == [.dismiss(restore: true)])
                try require(state.send(.focusLost).isEmpty && state.send(.cancel).isEmpty, "hidden launcher reacted")
            }
        }
        test("escape leaves one interaction level at a time") {
            var state = Interaction()
            _ = state.send(.toggle)
            _ = state.send(.focused(.results))
            try require(state.send(.openPreview) == [.showPreview])
            try require(state.send(.cancel) == [.closePreview, .focus(.results)] && state.phase == .browsing)
            try require(state.send(.cancel) == [.dismiss(restore: true)] && state.phase == .hidden)
        }
        test("preview closes with the shortcut, by itself, and with lost focus") {
            for (event, effects): (Interaction.Event, [Interaction.Effect]) in [
                (.toggle, [.closePreview, .dismiss(restore: true)]),
                (.previewClosed, [.focus(.results)]),
                (.focusLost, [.closePreview, .dismiss(restore: false)]),
                (.launch, [.closePreview, .dismiss(restore: false)])
            ] {
                var state = Interaction()
                _ = state.send(.toggle)
                _ = state.send(.focused(.results))
                _ = state.send(.openPreview)
                try require(state.send(event) == effects, "\(event)")
                try require(state.send(.previewClosed).isEmpty, "a late close callback must do nothing")
            }
        }
        test("a file confirmation holds the keyboard until it is answered") {
            var state = Interaction()
            _ = state.send(.toggle)
            try require(state.send(.confirm) == [.showConfirmation])
            for event in [Interaction.Event.cancel, .focusLost, .launch, .openPreview, .openActions, .confirm] {
                try require(state.send(event).isEmpty && state.phase == .confirming, "\(event)")
            }
            try require(state.send(.toggle) == [.raiseConfirmation] && state.send(.openSettings) == [.raiseConfirmation])
            try require(state.send(.confirmed) == [.focus(.query)] && state.phase == .browsing)
            try require(state.send(.confirmed).isEmpty)
        }
        test("the action menu returns, launches, or is cancelled exactly once") {
            var state = Interaction()
            _ = state.send(.toggle)
            try require(state.send(.openActions) == [.showActions] && state.send(.openActions).isEmpty)
            try require(state.send(.actionsClosed).isEmpty && state.phase == .browsing)
            _ = state.send(.openActions)
            try require(state.send(.launch) == [.cancelActions, .dismiss(restore: false)] && state.send(.actionsClosed).isEmpty)
            _ = state.send(.toggle)
            _ = state.send(.openActions)
            try require(state.send(.toggle) == [.cancelActions, .dismiss(restore: true)])
        }
        test("settings replaces the launcher and the launcher can open above it") {
            var state = Interaction()
            _ = state.send(.toggle)
            try require(state.send(.openSettings) == [.dismiss(restore: false), .showSettings] && state.settingsOpen)
            try require(state.send(.toggle) == [.present])
            _ = state.send(.cancel)
            _ = state.send(.settingsClosed)
            try require(!state.settingsOpen && state.phase == .hidden)
        }
        test("50,000 random events keep every invariant") {
            var generator = SystemRandomNumberGenerator()
            let events: [Interaction.Event] = [.toggle, .summon, .cancel, .focused(.query), .focused(.results), .focusLost, .openActions,
                                               .actionsClosed, .openPreview, .previewClosed, .confirm, .confirmed, .launch, .openSettings, .settingsClosed]
            var state = Interaction()
            var shown = false
            for _ in 0..<50_000 {
                for effect in state.send(events.randomElement(using: &generator)!) {
                    if effect == .present { try require(!shown, "presented twice"); shown = true }
                    if case .dismiss = effect { try require(shown, "dismissed twice"); shown = false }
                }
                try require(shown == (state.phase != .hidden))
            }
        }

        test("a deliberate selection follows its identity and is never substituted") {
            var list = ResultList()
            _ = list.replace(with: ["a", "b", "c"].map(Self.row))
            try require(list.selection == 0 && list.choice == .automatic)
            _ = list.replace(with: ["z", "a", "b"].map(Self.row))
            try require(list.actionable?.name == "z", "automatic selection stays on the best result")
            try require(list.select(2))
            _ = list.replace(with: ["b", "x", "a"].map(Self.row))
            try require(list.actionable?.name == "b" && list.selection == 0)
            _ = list.replace(with: ["x", "a"].map(Self.row))
            try require(list.actionable == nil, "Return must not act on a row the user did not choose")
            _ = list.replace(with: ["x", "b"].map(Self.row))
            try require(list.actionable?.name == "b")
        }
        test("retained rows from an earlier query cannot be acted on") {
            var list = ResultList()
            _ = list.replace(with: ["a", "b"].map(Self.row))
            list.retain()
            try require(list.rows.count == 2 && list.actionable == nil && !list.select(1))
            _ = list.replace(with: [])
            try require(list.rows.isEmpty && list.actionable == nil)
        }
        test("a preferred row is selected when present and optional otherwise") {
            var list = ResultList()
            list.choose(.preferred(Self.row("b").id))
            _ = list.replace(with: ["a", "b"].map(Self.row))
            try require(list.selection == 1)
            _ = list.replace(with: ["a", "c"].map(Self.row))
            try require(list.selection == 0)
        }
        test("reconciliation touches only positions whose content changed") {
            var list = ResultList()
            _ = list.replace(with: ["a", "b", "c"].map(Self.row))
            try require(list.replace(with: ["a", "b", "c"].map(Self.row)).isEmpty)
            let change = list.replace(with: ["a", "x", "c", "d"].map(Self.row))
            try require(change.replaced == IndexSet(integer: 1) && change.countChanged && !change.selectionChanged)
        }

        test("the panel keeps its top edge and never shrinks while editing") {
            var layout = PanelLayout(visible: CGRect(x: 0, y: 0, width: 1_800, height: 1_130))
            let top = layout.frame.maxY
            var height: CGFloat = 0
            for count in [1, 60, 3, 0, 5] {
                layout.fit(count, queryIsEmpty: false)
                try require(layout.frame.height >= height && layout.frame.maxY == top)
                height = layout.frame.height
            }
            try require(layout.rows == 8)
            layout.fit(0, queryIsEmpty: true)
            try require(layout.frame.height == PanelLayout.chrome && layout.frame.maxY == top)
        }
        test("the panel fits small, offset, and narrow displays") {
            for area in [CGRect(x: 0, y: 0, width: 1_024, height: 640), CGRect(x: -1_280, y: 400, width: 1_280, height: 500),
                         CGRect(x: 200, y: -900, width: 320, height: 420)] {
                var layout = PanelLayout(visible: area)
                layout.fit(60, queryIsEmpty: false)
                try require(area.contains(layout.frame) && layout.rows >= 1, "\(area) \(layout.frame)")
            }
        }

        func route(_ code: UInt16, _ text: String?, _ modifiers: KeyCommand.Modifiers = [], focus: Interaction.Focus = .query,
                   plain: String? = nil, composing: Bool = false) -> KeyCommand? {
            KeyCommand.route(code: code, characters: text, unmodified: plain ?? text, modifiers: modifiers, focus: focus, composing: composing)
        }
        test("the query editor keeps every native editing key") {
            let editing: [(UInt16, String?, KeyCommand.Modifiers)] = [
                (49, " ", []), (123, nil, []), (124, nil, []), (123, nil, .option), (124, nil, .command), (123, nil, [.command, .shift]),
                (51, "\u{7f}", []), (51, "\u{7f}", .command), (51, "\u{7f}", .option), (117, nil, []), (115, nil, []), (119, nil, []),
                (8, "c", .command), (7, "x", .command), (9, "v", .command), (0, "a", .command), (6, "z", .command), (14, "´", .option)
            ]
            for (code, text, modifiers) in editing { try require(route(code, text, modifiers) == nil, "key \(code) \(modifiers)") }
        }
        test("launcher commands respect their focus") {
            try require(route(49, " ", focus: .results) == .preview)
            try require(route(8, "c", .command, focus: .results) == .copyFile)
            try require(route(51, "\u{7f}", .command, focus: .results) == .trash)
            try require(route(8, "C", [.command, .shift]) == .copyPath && route(36, "\r", .command) == .reveal)
            try require(route(17, "t", .command) == .terminal && route(15, "r", .command) == .rename && route(46, "m", .command) == .move)
            try require(route(97, nil) == .switchFocus && route(97, nil, focus: .results) == .switchFocus)
            try require(route(124, nil, focus: .results) == .enter && route(123, nil, focus: .results) == .parent)
            try require(route(121, nil, focus: .results) == .page(1) && route(119, nil, focus: .results) == .last)
            try require(route(0, "a", focus: .results) == .type && route(126, "\u{F700}", .shift, focus: .results) == nil)
        }
        test("command letters work on non-Latin and remapped layouts") {
            try require(route(8, "c", .command, focus: .results, plain: "с") == .copyFile, "Russian reports Latin with Command")
            try require(route(8, "с", .command, focus: .results, plain: "с") == nil)
            try require(route(34, "c", .command, focus: .results, plain: "j") == .copyFile, "Dvorak-QWERTY prefers the Command layout")
        }
        test("an input method composition owns every key") {
            for code: UInt16 in [36, 48, 49, 53, 97, 125] {
                try require(route(code, nil, focus: .query, composing: true) == nil && route(code, nil, focus: .results, composing: true) == nil)
            }
        }
        test("Phase I preferences load unchanged") {
            let name = "com.asynthetic.invoke.tests.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: name) else { throw Failure("no defaults") }
            defer { defaults.removePersistentDomain(forName: name) }
            defaults.setPersistentDomain(["shortcut.key": 49, "shortcut.label": "⌘Space", "shortcut.modifiers": 256, "searchRoots": ["~"],
                                          "exclusions": [".git"], "tool.fd": "", "editorPath": ""], forName: name)
            let settings = SearchSettings.load(defaults)
            try require(settings.roots.map(\.path) == [NSHomeDirectory()] && settings.excludes == [".git"])
            try require(settings.utilities[.fd] == "" && Utilities.find(.fd, override: settings.utilities[.fd]) == Utilities.find(.fd))
            let shortcut = Shortcut.load(defaults)
            try require(shortcut == Shortcut(keyCode: 49, modifiers: 256, label: "⌘Space"))
            shortcut.save(defaults)
            try require(Shortcut.load(defaults) == shortcut)
        }
    }
}
