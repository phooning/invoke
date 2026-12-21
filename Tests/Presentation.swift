import AppKit

// Black-box presentation probe. It uses only the launcher's public surface
// (`SearchController`, `Palette(controller:)`, `show`, `dismiss`) and finds views by
// accessibility identifier, so the same file measures any revision of Palette.swift.
//
// AppKit counters describe what the process asked for. The sampler asks the window
// server for the panel's bounds and on-screen flag, which is what it composites.
// Neither one proves which pixels reached the display.

@main @MainActor private enum PresentationProbe {
    struct Counters {
        var resizes = 0, moves = 0, collapses = 0, expansions = 0
        var keyLosses = 0, orderOuts = 0
        var emptied = 0, editorSwaps = 0, caretErrors = 0
    }

    static func find<T: NSView>(_ type: T.Type, _ identifier: String, in view: NSView?) -> T? {
        guard let view else { return nil }
        if view.accessibilityIdentifier() == identifier, let match = view as? T { return match }
        for child in view.subviews { if let match = find(type, identifier, in: child) { return match } }
        return nil
    }

    static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.finishLaunching()
        Task { @MainActor in
            let passed = await run()
            exit(passed ? 0 : 1)
        }
        application.run()
    }

    static func run() async -> Bool {
        let controller = SearchController()
        let palette = Palette(controller: controller)
        controller.start()
        try? await Task.sleep(for: .seconds(2))
        palette.show()
        try? await Task.sleep(for: .milliseconds(200))
        guard let panel = NSApp.windows.first(where: { find(NSTextField.self, "invoke.search", in: $0.contentView) != nil }),
              let input = find(NSTextField.self, "invoke.search", in: panel.contentView),
              let table = find(NSTableView.self, "invoke.results", in: panel.contentView) else {
            print("FAIL launcher views not found")
            return false
        }

        var counters = Counters()
        var height = panel.frame.height
        let center = NotificationCenter.default
        let observers = [
            center.addObserver(forName: NSWindow.didResizeNotification, object: panel, queue: nil) { _ in
                MainActor.assumeIsolated {
                    counters.resizes += 1
                    if panel.frame.height < height { counters.collapses += 1 }
                    if panel.frame.height > height { counters.expansions += 1 }
                    height = panel.frame.height
                }
            },
            center.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: nil) { _ in
                MainActor.assumeIsolated { counters.moves += 1 }
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: nil) { _ in
                MainActor.assumeIsolated { counters.keyLosses += 1 }
            }
        ]
        let visibility = panel.observe(\.isVisible, options: [.new]) { _, change in
            if change.newValue == false { MainActor.assumeIsolated { counters.orderOuts += 1 } }
        }
        defer { observers.forEach(center.removeObserver); visibility.invalidate() }

        let sampler = WindowServerSampler(window: CGWindowID(panel.windowNumber))
        let editor = input.currentEditor()
        let top = panel.frame.maxY
        var previousRows = 0

        func type(_ characters: String, code: UInt16 = 0) {
            for kind in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: panel.windowNumber, context: nil, characters: characters,
                                                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                    panel.sendEvent(event)
                }
            }
        }
        func settle(_ milliseconds: Int) async {
            for _ in 0..<(milliseconds / 5) {
                try? await Task.sleep(for: .milliseconds(5))
                let rows = table.numberOfRows
                if rows == 0 && previousRows > 0 { counters.emptied += 1 }
                previousRows = rows
            }
        }

        // Prime with a query that has results, then count only changes caused by refinement.
        type("s")
        await settle(500)
        counters = Counters()
        height = panel.frame.height
        previousRows = table.numberOfRows
        sampler.start()
        var keystrokes = 0
        for word in ["ystem settings", "afari", "afari"] {
            for character in word {
                type(String(character))
                keystrokes += 1
                if table.numberOfRows == 0 && previousRows > 0 { counters.emptied += 1 }
                previousRows = table.numberOfRows
                if input.currentEditor() !== editor { counters.editorSwaps += 1 }
                if input.currentEditor()?.selectedRange.location != input.stringValue.utf16.count { counters.caretErrors += 1 }
                await settle(70)
            }
            for _ in word {
                type("\u{7f}", code: 51)
                keystrokes += 1
                if table.numberOfRows == 0 && previousRows > 0 { counters.emptied += 1 }
                previousRows = table.numberOfRows
                await settle(45)
            }
        }
        let observed = sampler.stop()
        let drift = abs(panel.frame.maxY - top)
        let query = input.stringValue
        let final = counters
        palette.dismiss()

        print("METRIC presentation keystrokes=\(keystrokes) appkit_resizes=\(final.resizes) collapses=\(final.collapses) expansions=\(final.expansions) moves=\(final.moves) order_outs=\(final.orderOuts) key_losses=\(final.keyLosses) table_emptied=\(final.emptied) editor_swaps=\(final.editorSwaps) caret_errors=\(final.caretErrors)")
        print("METRIC window_server samples=\(observed.samples) height_changes=\(observed.changes) height_reductions=\(observed.reductions) offscreen_samples=\(observed.offscreen) heights=\(observed.heights.sorted())")
        let passed = final.collapses == 0 && final.orderOuts == 0 && final.keyLosses == 0 && final.emptied == 0
            && final.editorSwaps == 0 && final.caretErrors == 0 && observed.reductions == 0 && observed.offscreen == 0
            && drift < 0.5 && query == "s"
        print("\(passed ? "PASS" : "FAIL") typing keeps one continuously presented panel")
        return passed
    }
}

// Polls only while the probe runs.
private final class WindowServerSampler: @unchecked Sendable {
    struct Observation { var samples = 0, changes = 0, reductions = 0, offscreen = 0; var heights: Set<Int> = [] }
    private let window: CGWindowID
    private let lock = NSLock()
    private var running = false
    private var observation = Observation()
    private let finished = DispatchSemaphore(value: 0)

    init(window: CGWindowID) { self.window = window }

    func start() {
        lock.withLock { running = true }
        Thread.detachNewThread { [self] in
            var last: Int?
            while lock.withLock({ running }) {
                autoreleasepool {
                    let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], window) as? [[String: Any]]
                    let information = list?.first
                    let bounds = information?[kCGWindowBounds as String] as? [String: Any]
                    let height = (bounds?["Height"] as? NSNumber)?.intValue ?? 0
                    let visible = (information?[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
                    lock.withLock {
                        observation.samples += 1
                        if !visible { observation.offscreen += 1 }
                        observation.heights.insert(height)
                        if let last, last != height {
                            observation.changes += 1
                            if height < last { observation.reductions += 1 }
                        }
                    }
                    last = height
                }
                usleep(500)
            }
            finished.signal()
        }
    }

    func stop() -> Observation {
        lock.withLock { running = false }
        finished.wait()
        return lock.withLock { observation }
    }
}
