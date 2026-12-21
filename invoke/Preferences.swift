import AppKit

@MainActor final class Preferences: NSWindowController, NSWindowDelegate {
    private let roots = NSTextField()
    private let exclusions = NSTextField()
    private let terminal = NSTextField()
    private let editor = NSTextField()
    private let shortcut = NSButton(title: "", target: nil, action: nil)
    private let feedback = NSTextField(labelWithString: "")
    private var tools: [Utility: NSTextField] = [:]
    private var register: ((Shortcut) -> OSStatus)?
    private var recording: ((Bool) -> Void)?
    private var closed: (() -> Void)?
    private var saved: (() -> Void)?

    init(register: @escaping (Shortcut) -> OSStatus, recording: @escaping (Bool) -> Void,
         saved: @escaping () -> Void, closed: @escaping () -> Void) {
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 445),
                                    styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        self.register = register
        self.recording = recording
        self.closed = closed
        self.saved = saved
        window.delegate = self
        window.title = "Invoke Settings"
        window.isReleasedWhenClosed = false
        window.capture = { [weak self] event in self?.record(event) }
        shortcut.target = self
        shortcut.action = #selector(startRecording)
        shortcut.setAccessibilityLabel("Global shortcut")

        let defaults = UserDefaults.standard
        roots.stringValue = (defaults.stringArray(forKey: "searchRoots") ?? ["~"]).joined(separator: "; ")
        roots.placeholderString = "~/Documents; ~/Projects; /Volumes/Work"
        exclusions.stringValue = (defaults.stringArray(forKey: "exclusions") ?? SearchSettings.defaultExcludes).joined(separator: "; ")
        terminal.stringValue = defaults.string(forKey: "terminalPath") ?? ""
        terminal.placeholderString = "Terminal.app"
        editor.stringValue = defaults.string(forKey: "editorPath") ?? ""
        editor.placeholderString = "Default editor or VS Code if available"
        shortcut.title = Shortcut.load().label
        let rows = NSGridView(views: [
            [label("Global shortcut"), shortcut],
            [label("Search roots"), roots],
            [label("Exclude name patterns"), exclusions],
            [label("Terminal app path"), terminal],
            [label("Editor app path"), editor]
        ] + Utility.allCases.map { utility in
            let field = NSTextField()
            field.placeholderString = "Auto-detect"
            field.stringValue = defaults.string(forKey: SearchSettings.pathKeys[utility] ?? "") ?? ""
            tools[utility] = field
            return [label("\(utility.rawValue) executable"), field]
        })
        rows.rowSpacing = 10
        rows.columnSpacing = 12
        rows.column(at: 0).xPlacement = .trailing
        rows.column(at: 1).xPlacement = .fill
        roots.widthAnchor.constraint(greaterThanOrEqualToConstant: 330).isActive = true
        let help = NSTextField(wrappingLabelWithString: "Separate roots and exclusions with semicolons. Leave executable paths blank to detect installed tools.")
        help.textColor = .secondaryLabelColor
        feedback.textColor = .secondaryLabelColor
        let save = NSButton(title: "Save", target: self, action: #selector(save))
        save.keyEquivalent = "\r"
        let stack = NSStackView(views: [rows, help, feedback, save])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        NSLayoutConstraint.activate([help.widthAnchor.constraint(lessThanOrEqualToConstant: 500)])
        window.contentView = stack
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    private func label(_ string: String) -> NSTextField { NSTextField(labelWithString: string) }

    @objc private func startRecording() {
        guard let window = window as? SettingsWindow else { return }
        window.recording = true
        recording?(true)
        shortcut.title = "Press shortcut…"
        feedback.stringValue = "Use Control, Option, or Command. Press Escape to cancel."
    }

    private func record(_ event: NSEvent) {
        guard let window = window as? SettingsWindow else { return }
        if event.keyCode == 53 {
            stopRecording()
            return
        }
        guard let candidate = Shortcut(event: event) else { return }
        window.recording = false
        let result = register?(candidate) ?? -1
        if result == 0 {
            candidate.save()
            shortcut.title = candidate.label
            feedback.stringValue = GlobalHotKey.conflictsWithSystem(candidate)
                ? "Saved, but macOS also uses \(candidate.label). Release it in System Settings → Keyboard Shortcuts."
                : "Global shortcut updated."
        } else {
            shortcut.title = Shortcut.load().label
            feedback.stringValue = "Shortcut unavailable (\(result)). Choose a different combination."
        }
        recording?(false)
    }

    // Leaving the window while recording must not leave the launcher without its shortcut.
    private func stopRecording() {
        guard let window = window as? SettingsWindow, window.recording else { return }
        window.recording = false
        shortcut.title = Shortcut.load().label
        feedback.stringValue = ""
        recording?(false)
    }

    func windowDidResignKey(_ notification: Notification) { stopRecording() }
    func windowWillClose(_ notification: Notification) {
        stopRecording()
        closed?()
    }

    @objc private func save() {
        let defaults = UserDefaults.standard
        func list(_ string: String) -> [String] {
            string.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let searchRoots = list(roots.stringValue)
        guard searchRoots.count <= 12, searchRoots.allSatisfy({ $0 == "~" || $0.hasPrefix("~/") || $0.hasPrefix("/") }) else {
            feedback.stringValue = "Enter up to 12 absolute or home-relative roots."
            return
        }
        defaults.set(searchRoots, forKey: "searchRoots")
        defaults.set(list(exclusions.stringValue), forKey: "exclusions")
        defaults.set(terminal.stringValue, forKey: "terminalPath")
        defaults.set(editor.stringValue, forKey: "editorPath")
        for (utility, field) in tools {
            if let key = SearchSettings.pathKeys[utility] { defaults.set(field.stringValue, forKey: key) }
        }
        saved?()
        close()
    }
}

private final class SettingsWindow: NSWindow {
    var recording = false
    var capture: ((NSEvent) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if recording && event.type == .keyDown {
            capture?(event)
        } else {
            super.sendEvent(event)
        }
    }
}
