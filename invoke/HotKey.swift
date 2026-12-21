import AppKit
import Carbon

struct Shortcut: Equatable {
    let keyCode: UInt32
    let modifiers: UInt32
    let label: String

    static let standard = Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | shiftKey), label: "⌃⇧Space")

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        guard let label = defaults.string(forKey: "shortcut.label"),
              let key = UInt32(exactly: defaults.integer(forKey: "shortcut.key")),
              let modifiers = UInt32(exactly: defaults.integer(forKey: "shortcut.modifiers")),
              modifiers != 0 else { return .standard }
        return Shortcut(keyCode: key, modifiers: modifiers, label: label)
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(Int(keyCode), forKey: "shortcut.key")
        defaults.set(Int(modifiers), forKey: "shortcut.modifiers")
        defaults.set(label, forKey: "shortcut.label")
    }

    init(keyCode: UInt32, modifiers: UInt32, label: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.label = label
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !flags.intersection([.control, .option, .command]).isEmpty else { return nil }
        var carbon: UInt32 = 0
        var symbols = ""
        for (flag, code, symbol): (NSEvent.ModifierFlags, Int, String) in [
            (.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
        ] where flags.contains(flag) {
            carbon |= UInt32(code)
            symbols += symbol
        }
        let caption: String
        switch Int(event.keyCode) {
        case kVK_Space: caption = "Space"
        case kVK_Return: caption = "Return"
        case kVK_Tab: caption = "Tab"
        case kVK_Delete: caption = "Delete"
        case kVK_UpArrow: caption = "↑"
        case kVK_DownArrow: caption = "↓"
        case kVK_LeftArrow: caption = "←"
        case kVK_RightArrow: caption = "→"
        default:
            guard let character = event.charactersIgnoringModifiers?.uppercased(),
                  !character.isEmpty, character.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { return nil }
            caption = character
        }
        self.init(keyCode: UInt32(event.keyCode), modifiers: carbon, label: symbols + caption)
    }
}

@MainActor final class GlobalHotKey {
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private var held = false
    private let signature: OSType = 0x496E766B // Invk
    private var serial: UInt32 = 0
    private var activeID: UInt32 = 0
    private let action: @MainActor () -> Void
    private(set) var shortcut: Shortcut?

    init(action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    // While Settings records a shortcut the current one must reach its window.
    func pause() {
        if let registration { UnregisterEventHotKey(registration) }
        registration = nil
        held = false
    }

    @discardableResult func resume() -> OSStatus {
        registration == nil ? register(shortcut ?? .load()) : noErr
    }

    // The release of a shortcut held across sleep is never delivered.
    func reset() { held = false }

    // True when macOS has its own enabled action on the same keys. Read only.
    static func conflictsWithSystem(_ shortcut: Shortcut) -> Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let entries = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        return entries.contains { entry in
            (entry[kHISymbolicHotKeyEnabled] as? Bool) == true
                && (entry[kHISymbolicHotKeyCode] as? NSNumber)?.uint32Value == shortcut.keyCode
                && (entry[kHISymbolicHotKeyModifiers] as? NSNumber)?.uint32Value == shortcut.modifiers
        }
    }

    func register(_ candidate: Shortcut) -> OSStatus {
        if candidate == shortcut && registration != nil { return noErr }
        if handler == nil {
            let types = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
            ]
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
                guard let event, let data else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr
                else { return OSStatus(eventNotHandledErr) }
                let kind = GetEventKind(event)
                return MainActor.assumeIsolated {
                    Unmanaged<GlobalHotKey>.fromOpaque(data).takeUnretainedValue().dispatch(identifier, kind: kind)
                }
            }, types.count, types, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard status == noErr else { return status }
        }
        serial &+= 1
        let id = EventHotKeyID(signature: signature, id: serial)
        var replacement: EventHotKeyRef?
        let result = RegisterEventHotKey(candidate.keyCode, candidate.modifiers, id, GetApplicationEventTarget(), 0, &replacement)
        guard result == noErr, let replacement else { return result }
        if let registration { UnregisterEventHotKey(registration) }
        registration = replacement
        activeID = serial
        shortcut = candidate
        held = false
        return noErr
    }

    private func dispatch(_ id: EventHotKeyID, kind: UInt32) -> OSStatus {
        guard id.signature == signature, id.id == activeID else { return OSStatus(eventNotHandledErr) }
        if kind == UInt32(kEventHotKeyReleased) { held = false }
        if kind == UInt32(kEventHotKeyPressed), !held {
            held = true
            action()
        }
        return noErr
    }

    func stop() {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
        registration = nil
        handler = nil
        shortcut = nil
        held = false
    }
}
