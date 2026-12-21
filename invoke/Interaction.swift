import Foundation

// The single owner of what the launcher is doing. Events go in, effects come
// out, and AppKit is never consulted to decide a transition.
struct Interaction: Equatable, Sendable {
    enum Focus: Equatable, Sendable { case query, results }
    enum Phase: Equatable, Sendable { case hidden, browsing, actions, previewing, confirming }

    enum Event: Equatable, Sendable {
        case toggle, summon, cancel
        case focused(Focus), focusLost
        case openActions, actionsClosed
        case openPreview, previewClosed
        case confirm, confirmed
        case launch, openSettings, settingsClosed
    }

    enum Effect: Equatable, Sendable {
        case present, raise
        case dismiss(restore: Bool)
        case focus(Focus)
        case showActions, cancelActions
        case showPreview, closePreview
        case showConfirmation, raiseConfirmation
        case showSettings
    }

    private(set) var phase = Phase.hidden
    private(set) var focus = Focus.query
    private(set) var settingsOpen = false
    // Identifies one presentation. Late work from an earlier one is ignored.
    private(set) var session: UInt64 = 0

    mutating func send(_ event: Event) -> [Effect] {
        switch event {
        case .focused(let target):
            if phase == .browsing { focus = target }
            return []
        case .settingsClosed:
            settingsOpen = false
            return []
        case .openSettings:
            // A pending file decision keeps the keyboard until it is answered.
            if phase == .confirming { return [.raiseConfirmation] }
            settingsOpen = true
            return leave(restore: false) + [.showSettings]
        default:
            break
        }

        switch (phase, event) {
        case (.hidden, .toggle), (.hidden, .summon):
            phase = .browsing
            focus = .query
            session &+= 1
            return [.present]
        case (.hidden, _):
            return []

        case (.confirming, .toggle), (.confirming, .summon):
            return [.raiseConfirmation]
        case (.confirming, .confirmed):
            phase = .browsing
            return [.focus(focus)]
        case (.confirming, _):
            return []

        case (_, .summon):
            return [.raise]
        case (_, .toggle):
            return leave(restore: true)
        case (_, .launch), (_, .focusLost):
            return leave(restore: false)

        case (.previewing, .cancel), (.previewing, .openPreview):
            phase = .browsing
            return [.closePreview, .focus(focus)]
        case (.previewing, .previewClosed):
            phase = .browsing
            return [.focus(focus)]
        case (.previewing, .confirm):
            phase = .confirming
            return [.closePreview, .showConfirmation]

        case (.browsing, .cancel):
            return leave(restore: true)
        case (.browsing, .openActions):
            phase = .actions
            return [.showActions]
        case (.actions, .actionsClosed), (.actions, .cancel):
            phase = .browsing
            return []
        case (.browsing, .openPreview), (.actions, .openPreview):
            phase = .previewing
            return [.showPreview]
        case (.browsing, .confirm), (.actions, .confirm):
            phase = .confirming
            return [.showConfirmation]
        default:
            return []
        }
    }

    private mutating func leave(restore: Bool) -> [Effect] {
        let interrupted = phase
        phase = .hidden
        switch interrupted {
        case .hidden: return []
        case .actions: return [.cancelActions, .dismiss(restore: restore)]
        case .previewing: return [.closePreview, .dismiss(restore: restore)]
        case .browsing, .confirming: return [.dismiss(restore: restore)]
        }
    }
}

// A single Return press may wait for a result in the same interaction.
struct DeferredActivation {
    struct Context: Equatable {
        let generation: UInt64
        let session: UInt64
        let focus: Interaction.Focus
        let choice: ResultList.Choice
    }

    private var request: (context: Context, deadline: ContinuousClock.Instant)?

    mutating func arm(in context: Context, at now: ContinuousClock.Instant) {
        if let request, request.context == context, now < request.deadline { return }
        request = (context, now + .milliseconds(150))
    }

    mutating func cancel() { request = nil }

    mutating func take(_ publication: Publication, in context: Context?, selected: SearchResult?,
                       at now: ContinuousClock.Instant) -> SearchResult? {
        guard let request else { return nil }
        guard request.context == context, now < request.deadline else {
            cancel()
            return nil
        }
        guard publication.generation == request.context.generation else { return nil }
        switch publication.activation {
        case .pending: return nil
        case .firstResult: guard let selected, publication.results?.first == selected else { return nil }
        case .complete: break
        }
        cancel()
        guard let selected, publication.results?.contains(selected) == true else { return nil }
        return selected
    }
}

// What is on screen, which row is selected, and whether it may be acted on.
struct ResultList: Equatable, Sendable {
    enum Choice: Equatable, Sendable {
        case automatic
        case preferred(String)  // Select if present, otherwise the first row.
        case deliberate(String) // The user chose this row. Never substitute another.
    }

    struct Change: Equatable, Sendable {
        var replaced = IndexSet() // Positions present before and after with new content.
        var countChanged = false
        var selectionChanged = false
        var isEmpty: Bool { replaced.isEmpty && !countChanged && !selectionChanged }
    }

    private(set) var rows: [SearchResult] = []
    private(set) var selection: Int?
    private(set) var choice = Choice.automatic
    private(set) var current = true

    // Rows from an earlier query stay visible until replacements arrive, but
    // nothing can be opened, copied, or changed through them.
    var actionable: SearchResult? {
        guard current, let selection, rows.indices.contains(selection) else { return nil }
        return rows[selection]
    }

    mutating func retain() { current = false }

    mutating func choose(_ choice: Choice) { self.choice = choice }

    mutating func select(_ index: Int) -> Bool {
        guard current, rows.indices.contains(index) else { return false }
        selection = index
        choice = .deliberate(rows[index].id)
        return true
    }

    mutating func replace(with next: [SearchResult]) -> Change {
        var change = Change()
        for index in 0..<min(rows.count, next.count) where rows[index] != next[index] { change.replaced.insert(index) }
        change.countChanged = rows.count != next.count
        let before = selection
        rows = next
        current = true
        switch choice {
        case .automatic: selection = next.isEmpty ? nil : 0
        case .preferred(let id): selection = next.firstIndex { $0.id == id } ?? (next.isEmpty ? nil : 0)
        case .deliberate(let id): selection = next.firstIndex { $0.id == id }
        }
        change.selectionChanged = before != selection
        return change
    }
}

// Top edge and width are fixed for a presentation. The result area grows to fit
// and keeps its height while the query is being edited.
struct PanelLayout: Equatable, Sendable {
    static let chrome: CGFloat = 90
    static let rowPitch: CGFloat = 49
    static let maximumRows = 8

    let top: CGFloat
    let left: CGFloat
    let width: CGFloat
    let capacity: Int
    private(set) var rows = 0

    init(visible: CGRect) {
        width = min(655, max(300, visible.width - 30))
        left = (visible.midX - width / 2).rounded()
        top = (visible.maxY - visible.height * 0.24).rounded()
        capacity = max(1, min(Self.maximumRows, Int((top - visible.minY - Self.chrome - 8) / Self.rowPitch)))
    }

    mutating func fit(_ count: Int, queryIsEmpty: Bool) {
        rows = queryIsEmpty ? 0 : max(rows, min(count, capacity))
    }

    var frame: CGRect {
        let height = Self.chrome + CGFloat(rows) * Self.rowPitch
        return CGRect(x: left, y: top - height, width: width, height: height)
    }
}

// Maps a key press to a launcher command. A nil result belongs to the text
// editor, the menu, or the table.
enum KeyCommand: Equatable, Sendable {
    case open, reveal, copyFile, copyPath, terminal, rename, move, trash
    case actions, preview, cancel, switchFocus
    case enter, parent
    case step(Int), page(Int), first, last
    case type

    struct Modifiers: OptionSet, Sendable {
        let rawValue: Int
        static let command = Modifiers(rawValue: 1), shift = Modifiers(rawValue: 2)
        static let option = Modifiers(rawValue: 4), control = Modifiers(rawValue: 8)
    }

    static func route(code: UInt16, characters: String?, unmodified: String?, modifiers: Modifiers,
                      focus: Interaction.Focus, composing: Bool) -> Self? {
        // An input method owns every key until its composition is committed.
        if composing { return nil }
        if code == 97 && modifiers.isEmpty { return .switchFocus }
        if modifiers.contains(.command) {
            switch (code, modifiers) {
            case (36, .command), (76, .command): return .reveal
            // In the query Command-Delete is the editor's delete-to-start.
            case (51, .command): return focus == .results ? .trash : nil
            default: break
            }
            switch (letter(characters, unmodified), modifiers) {
            case ("c", [.command, .shift]): return .copyPath
            case ("c", .command): return focus == .results ? .copyFile : nil
            case ("t", .command): return .terminal
            case ("r", .command): return .rename
            case ("m", .command): return .move
            default: return nil
            }
        }
        guard focus == .results else { return nil }
        guard modifiers.isSubset(of: .shift) else { return nil }
        if modifiers.isEmpty {
            switch code {
            case 36, 76: return .open
            case 53: return .cancel
            case 48: return .actions
            case 49: return .preview
            case 124: return .enter
            case 123: return .parent
            case 125: return .step(1)
            case 126: return .step(-1)
            case 121: return .page(1)
            case 116: return .page(-1)
            case 115: return .first
            case 119: return .last
            default: break
            }
        }
        guard let scalar = characters?.unicodeScalars.first, !CharacterSet.controlCharacters.contains(scalar),
              !(0xF700...0xF8FF).contains(scalar.value), scalar != " " else { return nil }
        return .type
    }

    // Non-Latin layouts report a Latin letter in `characters` while Command is
    // down. Prefer it, then fall back to the letter printed on the key.
    private static func letter(_ characters: String?, _ unmodified: String?) -> String? {
        for candidate in [characters, unmodified] {
            if let text = candidate?.lowercased(), text.utf8.count == 1, let byte = text.utf8.first, (97...122).contains(byte) {
                return text
            }
        }
        return nil
    }
}
