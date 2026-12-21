import AppKit
import ServiceManagement

@main @MainActor final class Invoke: NSObject, NSApplicationDelegate {
    private let search = SearchController()
    private lazy var palette = Palette(controller: search)
    private lazy var hotKey = GlobalHotKey { [weak self] in
        Trace.pipeline.emitEvent("Hotkey received")
        self?.palette.toggle()
    }
    private var statusItem: NSStatusItem?
    private var preferences: Preferences?
    private var shortcutNotice: String?
    private var loginItem: NSMenuItem?
    private var noticeItem: NSMenuItem?

    static func main() {
        let application = NSApplication.shared
        let delegate = Invoke()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { application.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        replaceOlderInstances()
        NSApp.mainMenu = editingMenu()
        installMenu()
        let status = hotKey.register(Shortcut.load())
        showShortcut(status: status)
        search.start()
        palette.showSettings = { [weak self] in self?.presentSettings() }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(resumed), name: name, object: nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        palette.show()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        palette.whenIdle { sender.reply(toApplicationShouldTerminate: true) } ? .terminateNow : .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKey.stop()
        search.stop()
    }

    // Two copies would both answer the shortcut. The copy opened last stays. The
    // launch date gives two copies started together the same answer.
    private func replaceOlderInstances() {
        guard let identifier = Bundle.main.bundleIdentifier else { return }
        let mine = NSRunningApplication.current
        func age(_ application: NSRunningApplication) -> (Date, pid_t) {
            (application.launchDate ?? .distantPast, application.processIdentifier)
        }
        for other in NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        where other.processIdentifier != mine.processIdentifier && age(other) < (mine.launchDate ?? Date(), mine.processIdentifier) {
            other.terminate()
        }
    }

    @objc private func resumed() {
        hotKey.reset()
        showShortcut(status: hotKey.resume())
    }

    private func showShortcut(status: OSStatus) {
        shortcutNotice = status == 0 ? nil : "Global shortcut unavailable (\(status)). Choose another in Settings."
        noticeItem?.title = shortcutNotice ?? ""
        noticeItem?.isHidden = shortcutNotice == nil
        statusItem?.button?.image = NSImage(systemSymbolName: shortcutNotice == nil ? "command" : "exclamationmark.triangle",
                                            accessibilityDescription: "Invoke")
        statusItem?.button?.toolTip = shortcutNotice ?? "Invoke"
    }

    private func installMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
            menuItem.target = self
            menu.addItem(menuItem)
            return menuItem
        }
        noticeItem = add("", #selector(showSettings))
        noticeItem?.isHidden = true
        _ = add("Show Invoke", #selector(showPalette))
        _ = add("Settings…", #selector(showSettings), ",")
        _ = add("Diagnostics…", #selector(diagnostics))
        loginItem = add("Launch at Login", #selector(toggleLogin))
        menu.addItem(.separator())
        _ = add("Quit Invoke", #selector(quit), "q")
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    @objc private func showPalette() { palette.show() }
    @objc private func showSettings() { palette.openSettings() }

    private func presentSettings() {
        if preferences == nil {
            preferences = Preferences(register: { [weak self] shortcut in
                guard let self else { return -1 }
                let status = self.hotKey.register(shortcut)
                if status == 0 { self.showShortcut(status: 0) }
                return status
            }, recording: { [weak self] active in
                guard let self else { return }
                if active { self.hotKey.pause() } else { self.showShortcut(status: self.hotKey.resume()) }
            }, saved: { [weak self] in self?.search.reloadSettings() },
               closed: { [weak self] in self?.palette.settingsClosed() })
        }
        NSApp.activate()
        preferences?.showWindow(nil)
        preferences?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func diagnostics() {
        guard palette.close() else { return }
        let alert = NSAlert()
        alert.messageText = "Invoke Diagnostics"
        let settings = SearchSettings.load()
        let tools = Utility.allCases.map { "\($0.rawValue)  \(settings.executable($0)?.path ?? "Unavailable")" }
        var shortcut = shortcutNotice ?? "Global shortcut  \(hotKey.shortcut?.label ?? "Inactive")"
        if let active = hotKey.shortcut, GlobalHotKey.conflictsWithSystem(active) { shortcut += " (also used by macOS)" }
        alert.informativeText = ([shortcut, search.diagnostic] + tools + ["", palette.counters.summary]).joined(separator: "\n")
        NSApp.activate()
        alert.runModal()
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled, .requiresApproval: try service.unregister()
            default: try service.register()
            }
        } catch { NSApp.presentError(error) }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

extension Invoke: NSMenuDelegate {
    // Login status can change in System Settings. Read it when the menu opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        switch SMAppService.mainApp.status {
        case .enabled: loginItem?.state = .on
        case .requiresApproval: loginItem?.state = .mixed
        default: loginItem?.state = .off
        }
    }
}
