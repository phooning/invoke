import AppKit
import ApplicationServices
import Carbon

// Layer D: drives a Release build from outside its process. The build under test has
// its own bundle identifier, so the user's copy, shortcut, and settings are not used.
//
// The driver shows its own window and stays in front. Typed keys are posted to the
// process under test, never to whichever application has the keyboard. Only the
// shortcut, and one check of where the keyboard returns, use the system event stream.
@main @MainActor private enum Desktop {
    static let identifier = "com.asynthetic.invoke.qualification"
    static var failed = 0
    static var app: NSRunningApplication!
    static let field = NSTextField(string: "")
    static let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 620, height: 120), styleMask: [.titled, .resizable, .closable],
                                 backing: .buffered, defer: false)

    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let application = NSApplication.shared
        let arguments = CommandLine.arguments
        guard arguments.count > 1 else { print("Usage: desktop <app> [--idle seconds | --soak seconds]"); exit(2) }
        guard AXIsProcessTrusted() else { print("SKIP desktop tests need an existing Accessibility grant. None was requested."); exit(3) }
        application.setActivationPolicy(.regular)
        application.finishLaunching()
        Task { @MainActor in
            do {
                try await launch(URL(fileURLWithPath: arguments[1]))
                if let index = arguments.firstIndex(of: "--idle") { try await idle(Double(arguments[index + 1]) ?? 300) }
                else if let index = arguments.firstIndex(of: "--soak") { try await soak(Double(arguments[index + 1]) ?? 60) }
                else { try await run(URL(fileURLWithPath: arguments[1])) }
            } catch { print("FATAL \(error)"); failed += 1 }
            app?.terminate()
            print("TOTAL desktop failures=\(failed)")
            exit(failed == 0 ? 0 : 1)
        }
        application.run()
    }

    static func test(_ name: String, _ body: () async throws -> Void) async {
        do { try await body(); print("PASS \(name)") } catch { failed += 1; print("FAIL \(name): \(error)") }
    }

    static func until(_ seconds: Double = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
        while !condition() {
            if DispatchTime.now().uptimeNanoseconds > deadline { return false }
            try? await Task.sleep(for: .milliseconds(3))
        }
        return true
    }

    static func launch(_ url: URL) async throws {
        try require(Bundle(url: url)?.bundleIdentifier == identifier, "refusing to launch a non-qualification bundle")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.arguments = ["-shortcut.key", String(kVK_Space), "-shortcut.modifiers", String(controlKey | shiftKey),
                                   "-shortcut.label", "⌃⇧Space"]
        if let fixture = ProcessInfo.processInfo.environment["INVOKE_DESKTOP_FIXTURE"] {
            // The shell creates this path under /private/tmp with no characters that need escaping.
            configuration.arguments += ["-searchRoots", "(\"\(fixture)\")"]
        }
        app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        try require(app.bundleIdentifier == identifier, "refusing to drive \(app.bundleIdentifier ?? "nil")")
        try verify(await until(10) { app.isFinishedLaunching })
        try await Task.sleep(for: .seconds(2)) // Application catalog.
    }

    // MARK: Observation

    nonisolated static func panel(_ pid: pid_t) -> CGRect? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for entry in list where (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid {
            guard let bounds = entry[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.width >= 300, frame.height >= 60 else { continue } // Not the menu bar item.
            return frame
        }
        return nil
    }
    static var visible: Bool { panel(app.processIdentifier) != nil }
    static var front: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
    static func element(_ identifier: String, in root: AXUIElement? = nil, depth: Int = 0) -> AXUIElement? {
        let root = root ?? AXUIElementCreateApplication(app.processIdentifier)
        if attribute(root, kAXIdentifierAttribute) as? String == identifier { return root }
        guard depth < 6 else { return nil }
        let children = attribute(root, depth == 0 ? kAXWindowsAttribute : kAXChildrenAttribute) as? [AXUIElement] ?? []
        for child in children { if let match = element(identifier, in: child, depth: depth + 1) { return match } }
        return nil
    }
    static var query: String? { element("invoke.search").flatMap { attribute($0, kAXValueAttribute) as? String } }
    static var selectedName: String? {
        guard let table = element("invoke.results"), let row = (attribute(table, kAXSelectedRowsAttribute) as? [AXUIElement])?.first else { return nil }
        func text(_ element: AXUIElement) -> String? {
            if attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole { return attribute(element, kAXValueAttribute) as? String }
            for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let value = text(child) { return value } }
            return nil
        }
        return text(row)
    }

    // MARK: Input

    static func shortcut() {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: down)
            event?.flags = [.maskControl, .maskShift]
            event?.post(tap: .cghidEventTap)
        }
    }
    static func key(_ code: CGKeyCode, _ text: String? = nil, flags: CGEventFlags = []) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            if let text { let units = Array(text.utf16); event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units) }
            event?.postToPid(app.processIdentifier)
        }
    }
    static func type(_ text: String) async {
        for character in text { key(0, String(character)); try? await Task.sleep(for: .milliseconds(25)) }
    }
    static func takeFront() async throws {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
        try verify(await until { front == getpid() && window.isKeyWindow }, "the driver could not come to the front")
    }
    static func summon() async throws {
        if !visible { shortcut() }
        try verify(await until { visible }, "the shortcut did not show the panel")
    }
    static func escape() async throws {
        key(53)
        try verify(await until { !visible }, "Escape did not dismiss")
    }

    // MARK: Suites

    static func run(_ url: URL) async throws {
        window.title = "Invoke desktop qualification"
        field.frame = NSRect(x: 20, y: 40, width: 580, height: 30)
        window.contentView?.addSubview(field)
        window.collectionBehavior = [.fullScreenPrimary]
        try await takeFront()
        let me = getpid()

        await test("Invoke runs as an accessory without a Dock icon") { try require(app.activationPolicy == .accessory) }
        await test("typing after the shortcut goes to Invoke while the previous application stays in front") {
            try await summon()
            await type("finder")
            try verify(await until { query == "finder" }, "query is \(query ?? "nil")")
            try verify(await until { selectedName == "Finder" }, "selected \(selectedName ?? "nil")")
            try require(front == me && field.stringValue.isEmpty)
        }
        await test("Escape returns the keyboard to the previous application") {
            try await escape()
            try verify(await until { window.isKeyWindow && front == me })
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 7, keyDown: down)
                event?.flags = [] // Otherwise the shortcut's modifiers are inherited.
                event?.post(tap: .cghidEventTap)
            }
            try verify(await until { !field.stringValue.isEmpty }, "the key did not reach the previous application")
            field.stringValue = ""
        }
        await test("Return pressed immediately after typing opens the matching application") {
            try await summon()
            for character in "finder" { key(0, String(character)) }
            key(36, "\r")
            try verify(await until(5) { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" }, "Finder did not activate")
            try? await Task.sleep(for: .milliseconds(400))
            try require(!visible && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder", "the previous application came back")
        }
        try await takeFront()
        await test("Safari and System Settings open from their everyday names") {
            for (query, identifier) in [("safari", "com.apple.Safari"), ("settings", "com.apple.systempreferences")] {
                let running = !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
                try await takeFront()
                try await summon()
                for character in query { key(0, String(character)) }
                key(36, "\r")
                let opened = await until(10) { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == identifier }
                // Quit only what this test started.
                if !running { NSRunningApplication.runningApplications(withBundleIdentifier: identifier).forEach { $0.terminate() } }
                try require(opened, "\(query) opened \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nothing")")
            }
        }
        try await takeFront()
        await test("shortcut to on-screen panel, as seen by the window server") {
            var samples: [Double] = []
            for _ in 0..<100 {
                try verify(await until { !visible })
                let pid = app.processIdentifier
                let start = DispatchTime.now().uptimeNanoseconds
                shortcut()
                let shown = await Task.detached { () -> Double? in
                    while milliseconds(since: start) < 1_000 { if panel(pid) != nil { return milliseconds(since: start) } }
                    return nil
                }.value
                guard let shown else { throw Failure("not shown within 1 s") }
                samples.append(shown)
                key(53)
                try? await Task.sleep(for: .milliseconds(90))
            }
            statistics("shortcut_to_window_server_on_screen", samples)
        }
        await test("40 rapid shortcut presses end in a consistent state with one window") {
            try verify(await until { !visible })
            for _ in 0..<40 { shortcut(); try? await Task.sleep(for: .milliseconds(30)) }
            try? await Task.sleep(for: .milliseconds(300))
            try require(!visible, "an even number of presses must leave it hidden")
            try await summon()
            try await escape()
        }
        await test("clicking away dismisses without taking the keyboard back") {
            try await summon()
            // A real click on the driver's own title bar, which the panel does not cover.
            let original = CGEvent(source: nil)?.location ?? .zero
            defer { CGWarpMouseCursorPosition(original) }
            let target = CGPoint(x: window.frame.midX + 150, y: NSScreen.screens[0].frame.maxY - window.frame.maxY + 12)
            try require(panel(app.processIdentifier)?.contains(target) == false)
            for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
                let click = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: target, mouseButton: .left)
                click?.flags = []
                click?.post(tap: .cghidEventTap)
            }
            try verify(await until { !visible }, "the panel stayed open")
            try require(front == me)
        }
        await test("the panel opens on the display under the pointer") {
            try require(NSScreen.screens.count > 0)
            let original = CGEvent(source: nil)?.location ?? .zero
            defer { CGWarpMouseCursorPosition(original) }
            let primary = NSScreen.screens[0].frame.maxY
            for screen in NSScreen.screens {
                let frame = screen.frame
                let area = CGRect(x: frame.minX, y: primary - frame.maxY, width: frame.width, height: frame.height)
                CGWarpMouseCursorPosition(CGPoint(x: area.midX, y: area.midY))
                try? await Task.sleep(for: .milliseconds(80))
                try await summon()
                try require(area.contains(panel(app.processIdentifier) ?? .null), "wrong display")
                try await escape()
            }
            print("DETAIL displays=\(NSScreen.screens.count)")
        }
        await test("the panel opens over a full-screen application and leaves it in place") {
            window.toggleFullScreen(nil)
            try verify(await until(6) { window.styleMask.contains(.fullScreen) })
            try? await Task.sleep(for: .milliseconds(1_200))
            try await summon()
            await type("2 * 21")
            try verify(await until { selectedName == "42" }, "selected \(selectedName ?? "nil")")
            try require(front == me && window.isOnActiveSpace)
            try await escape()
            try require(window.isOnActiveSpace)
            window.toggleFullScreen(nil)
            try verify(await until(6) { !window.styleMask.contains(.fullScreen) })
            try? await Task.sleep(for: .milliseconds(1_000))
        }
        await test("opening a second copy replaces the first") {
            let old = app!
            try await launch(url)
            try verify(await until(5) { old.isTerminated })
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { !$0.isTerminated }
            try require(running.count == 1 && running[0].processIdentifier == app.processIdentifier && old.processIdentifier != app.processIdentifier)
            try await takeFront()
            try await summon()
            try await escape()
        }
    }

    struct Usage {
        let time = DispatchTime.now().uptimeNanoseconds
        let cpu: Double, footprint: Double, resident: Double, wakeups: UInt64

        init(_ pid: pid_t) throws {
            var usage = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            try require(status == 0, "proc_pid_rusage failed")
            var base = mach_timebase_info_data_t()
            mach_timebase_info(&base)
            cpu = Double(usage.ri_user_time + usage.ri_system_time) * Double(base.numer) / Double(base.denom) / 1_000_000_000
            footprint = Double(usage.ri_phys_footprint) / 1_048_576
            resident = Double(usage.ri_resident_size) / 1_048_576
            wakeups = usage.ri_pkg_idle_wkups + usage.ri_interrupt_wkups
        }

        func describe(from start: Self, _ label: String) {
            let elapsed = Double(time - start.time) / 1_000_000_000
            print(String(format: "METRIC %@ elapsed=%.1fs average_cpu=%.4f%% wakeups_per_second=%.3f footprint=%.1f→%.1fMiB resident=%.1f→%.1fMiB",
                         label, elapsed, (cpu - start.cpu) / elapsed * 100, Double(wakeups - start.wakeups) / elapsed,
                         start.footprint, footprint, start.resident, resident))
        }
    }

    static func idle(_ seconds: Double) async throws {
        let start = try Usage(app.processIdentifier)
        try await Task.sleep(for: .seconds(seconds))
        try Usage(app.processIdentifier).describe(from: start, "full_app_idle")
    }

    static func soak(_ seconds: Double) async throws {
        try await takeFront()
        let pid = app.processIdentifier
        let start = try Usage(pid)
        let end = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
        let queries = ["finder", "xcode", "f item", "rg item", "/Applications/", "/usr/lib/", "128 * 256", "safari", "system"]
        var sessions = 0, edits = 0
        while DispatchTime.now().uptimeNanoseconds < end {
            try await summon()
            let word = queries[sessions % queries.count]
            for character in word { key(0, String(character)); try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(150))
            for _ in 0..<3 { key(125); try await Task.sleep(for: .milliseconds(15)) }
            for _ in 0..<2 { key(51); try await Task.sleep(for: .milliseconds(30)) }
            try verify(await until { query == String(word.dropLast(2)) }, "query diverged in session \(sessions)")
            try await escape()
            sessions += 1
            edits += word.count + 2
        }
        let active = try Usage(pid)
        active.describe(from: start, "full_app_active")
        print("METRIC soak sessions=\(sessions) edits=\(edits)")
        NSApp.hide(nil)
        try await Task.sleep(for: .seconds(5))
        let settled = try Usage(pid)
        try await Task.sleep(for: .seconds(15))
        try Usage(pid).describe(from: settled, "full_app_settled")
        if let path = ProcessInfo.processInfo.environment["INVOKE_FOOTPRINT"] {
            let report = Process()
            report.executableURL = URL(fileURLWithPath: "/usr/bin/footprint")
            report.arguments = [String(pid)]
            FileManager.default.createFile(atPath: path, contents: nil)
            report.standardOutput = FileHandle(forWritingAtPath: path)
            try report.run()
            report.waitUntilExit()
        }
        func children() -> Int {
            var pids = [pid_t](repeating: 0, count: 64)
            return Int(proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        }
        print("METRIC child_processes_after_soak=\(children())")
        if children() != 0 { throw Failure("child processes remain") }
    }
}
