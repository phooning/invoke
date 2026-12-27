import AppKit
import QuickLookUI

// Layer C: the production Palette in a live window server session. Keys are sent
// to the panel inside this process, so nothing is typed into other applications.
@main @MainActor private enum InterfaceTests {
    static var failed = 0

    static func find<T: NSView>(_ type: T.Type, _ identifier: String, in view: NSView?) -> T? {
        guard let view else { return nil }
        if view.accessibilityIdentifier() == identifier, let match = view as? T { return match }
        for child in view.subviews { if let match = find(type, identifier, in: child) { return match } }
        return nil
    }

    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.finishLaunching()
        Task { @MainActor in
            do { try await run() } catch { print("FATAL \(error)"); failed += 1 }
            print("TOTAL interface failures=\(failed)")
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
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    static func run() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        for index in 0..<40 { _ = try fixture.file(String(format: "src/item-%02d.txt", index), text: "item \(index)") }
        _ = try fixture.file("src/folder/inner.txt")
        let source = fixture.root.path + "/src/"
        // This process has its own defaults domain, so the user's settings are not involved.
        UserDefaults.standard.register(defaults: ["searchRoots": [fixture.root.path]])

        NSApp.mainMenu = editingMenu()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let controller = SearchController()
        let palette = Palette(controller: controller)
        controller.start()
        defer { controller.stop() }
        palette.show()
        guard let panel = NSApp.windows.first(where: { find(NSTextField.self, "invoke.search", in: $0.contentView) != nil }),
              let input = find(NSTextField.self, "invoke.search", in: panel.contentView),
              let status = find(NSTextField.self, "invoke.status", in: panel.contentView),
              let table = find(NSTableView.self, "invoke.results", in: panel.contentView) else { throw Failure("views not found") }
        var editor: NSTextView? { input.currentEditor() as? NSTextView }

        func key(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) {
            for kind in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: panel.windowNumber, context: nil, characters: characters,
                                                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) { NSApp.sendEvent(event) }
            }
        }
        func type(_ text: String) { for character in text { key(0, String(character)) } }
        func replace(_ text: String) {
            if panel.firstResponder === table { key(97, "\u{F709}") }
            key(0, "a", .command)
            type(text)
        }
        // Asking an empty table for a row raises an exception that unwinds through this task.
        func labels(_ row: Int) -> String? { row >= table.numberOfRows ? nil : (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue }
        func rows(_ count: Int) async -> Bool { await until { table.numberOfRows == count && status.stringValue != "Searching…" } }

        await test("the panel takes the keyboard without activating Invoke") {
            try verify(await until { panel.isKeyWindow }, "panel is not key")
            let now = NSWorkspace.shared.frontmostApplication?.processIdentifier
            try require(now == front, "front=\(front ?? 0)→\(now ?? 0) self=\(getpid())")
            try require(editor != nil && panel.firstResponder === editor)
        }
        await test("rows show exactly the published content after in-place updates and scrolling") {
            replace(source + "item")
            try verify(await rows(40), "rows=\(table.numberOfRows)")
            for index in 0..<40 { table.scrollRowToVisible(index); try require(labels(index) == String(format: "item-%02d.txt", index), "row \(index)") }
            type("-3")
            try verify(await rows(10))
            for index in 0..<10 { try require(labels(index) == "item-3\(index).txt", "row \(index) is \(labels(index) ?? "nil")") }
            key(51, "\u{7f}"); key(51, "\u{7f}")
            try verify(await rows(40))
            for index in stride(from: 39, through: 0, by: -1) { table.scrollRowToVisible(index); try require(labels(index) == String(format: "item-%02d.txt", index)) }
        }
        await test("Safari and System Settings lead their queries in the panel") {
            for (query, name) in [("safari", "Safari"), ("settings", "System Settings"), ("system preferences", "System Settings")] {
                replace(query)
                try verify(await until { labels(0) == name && table.selectedRow == 0 }, "\(query): \(labels(0) ?? "nil")")
            }
        }
        await test("the caret, text selection, and editor survive result updates") {
            let original = editor
            replace(source + "item-1")
            editor?.setSelectedRange(NSRange(location: 3, length: 4))
            controller.reloadSettings() // Republishes the same query.
            try verify(await rows(10))
            try require(editor === original && editor?.selectedRange() == NSRange(location: 3, length: 4))
        }
        await test("simulated marked text survives a result update") {
            replace(source + "item-2")
            try verify(await rows(10))
            editor?.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            controller.reloadSettings()
            try? await Task.sleep(for: .milliseconds(60))
            try require(editor?.hasMarkedText() == true && palette.isVisible)
            editor?.unmarkText()
        }
        await test("Edit menu shortcuts reach the query: select all, cut, undo, paste") {
            let saved = NSPasteboard.general.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
                let copy = NSPasteboardItem()
                for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
                return copy
            }
            defer { NSPasteboard.general.clearContents(); if let saved { NSPasteboard.general.writeObjects(saved) } }
            replace("hello world")
            key(0, "a", .command); key(7, "x", .command)
            try require(input.stringValue.isEmpty, "cut left \(input.stringValue.count) characters")
            key(9, "v", .command)
            try require(input.stringValue == "hello world", "paste failed")
            key(49, " ")
            try require(input.stringValue == "hello world ", "Space must type a space in the query")
        }
        await test("arrow selection is deliberate, stable, and reset by the next edit") {
            replace(source + "item")
            try verify(await rows(40))
            key(125, "\u{F701}"); key(125, "\u{F701}")
            try require(table.selectedRow == 2)
            controller.reloadSettings()
            try? await Task.sleep(for: .milliseconds(60))
            try require(table.selectedRow == 2)
            type("-")
            try verify(await until { table.selectedRow == 0 })
        }
        await test("F6, Page, Home, End, and typing move between query and results") {
            key(97, "\u{F709}")
            try require(panel.firstResponder === table)
            key(119, "\u{F72B}")
            try require(table.selectedRow == 39)
            key(115, "\u{F729}"); key(121, "\u{F72D}")
            try require(table.selectedRow == 7, "page moved to \(table.selectedRow)")
            type("1")
            try require(panel.firstResponder === editor && input.stringValue.hasSuffix("item-1"))
        }
        await test("folders open and close from the results without losing focus or place") {
            replace(source + "fol")
            try verify(await rows(1))
            key(97, "\u{F709}"); key(124, "\u{F703}")
            try require(input.stringValue == source + "folder/" && panel.firstResponder === table)
            try verify(await until { labels(0) == "inner.txt" })
            key(123, "\u{F702}")
            try verify(await until { table.numberOfRows == 41 })
            try require(input.stringValue == source && labels(table.selectedRow) == "folder")
        }
        await test("Quick Look opens from results, follows selection, and Escape returns") {
            replace(source + "item")
            try verify(await rows(40))
            key(97, "\u{F709}"); key(49, " ")
            try verify(await until { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }, "preview did not open")
            let preview = QLPreviewPanel.shared()!
            _ = await until { preview.isKeyWindow }
            try require(palette.isVisible)
            palette.dismiss() // Escape: one level.
            try verify(await until { !preview.isVisible && panel.isKeyWindow }, "preview did not return")
            try require(palette.isVisible && panel.firstResponder === table)
            key(49, " ")
            try verify(await until { preview.isVisible })
            preview.orderOut(nil) // Closed by its own button.
            try verify(await until { panel.isKeyWindow && palette.isVisible })
            key(49, " ")
            try verify(await until { preview.isVisible })
            palette.toggle()
            try verify(await until { !preview.isVisible && !panel.isVisible }, "the shortcut must close both")
            palette.show()
        }
        await test("a rename confirmation is one sheet, survives the shortcut, and restores focus") {
            replace(source + "item-05")
            try verify(await rows(1))
            key(15, "r", .command)
            try verify(await until { panel.attachedSheet != nil }, "no sheet")
            let sheet = panel.attachedSheet!
            palette.toggle(); palette.toggle()
            try require(panel.attachedSheet === sheet && panel.isVisible)
            panel.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            try verify(await until { panel.attachedSheet == nil && panel.isKeyWindow })
            try require(palette.isVisible && FileManager.default.fileExists(atPath: source + "item-05.txt"))
        }
        await test("Move uses a single sheet and Cancel leaves the file untouched") {
            let file = try fixture.file("dialogs/move.txt", text: "move fixture")
            replace(file.path)
            try verify(await until { table.numberOfRows == 1 && labels(0) == "move.txt" })
            key(46, "m", .command)
            try verify(await until { panel.attachedSheet != nil }, "no Move sheet")
            let sheet = panel.attachedSheet!
            palette.toggle()
            try require(panel.attachedSheet === sheet && panel.isVisible)
            panel.endSheet(sheet, returnCode: .cancel)
            try verify(await until { panel.attachedSheet == nil && panel.isKeyWindow })
            try require(FileManager.default.fileExists(atPath: file.path))
        }
        await test("Trash defaults to cancel and restores the results focus") {
            let file = try fixture.file("dialogs/trash.txt", text: "trash fixture")
            replace(file.path)
            try verify(await until { table.numberOfRows == 1 && labels(0) == "trash.txt" })
            key(97, "\u{F709}"); key(51, "\u{7f}", .command)
            try verify(await until { panel.attachedSheet != nil }, "no Trash sheet")
            let sheet = panel.attachedSheet!
            palette.toggle()
            try require(panel.attachedSheet === sheet && panel.isVisible)
            try require(sheet.defaultButtonCell?.title == "Cancel", "Trash must default to Cancel")
            panel.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            try verify(await until { panel.attachedSheet == nil && panel.isKeyWindow && panel.firstResponder === table })
            try require(FileManager.default.fileExists(atPath: file.path))
        }
        await test("reopening at once after a dialog keeps the panel, and a real focus loss still closes it") {
            let file = try fixture.file("dialogs/again.txt", text: "trash fixture")
            for pause in [0, 5, 20, 50, 0] {
                palette.dismiss()
                try? await Task.sleep(for: .milliseconds(500)) // The previous application is in front again.
                palette.show()
                replace(file.path)
                try verify(await until { table.numberOfRows == 1 && labels(0) == "again.txt" })
                key(97, "\u{F709}"); key(51, "\u{7f}", .command)
                try verify(await until { panel.attachedSheet != nil }, "no Trash sheet")
                panel.endSheet(panel.attachedSheet!, returnCode: .alertFirstButtonReturn)
                try verify(await until { panel.attachedSheet == nil && panel.isKeyWindow })
                palette.toggle()
                if pause > 0 { try? await Task.sleep(for: .milliseconds(pause)) }
                palette.toggle()
                let closed = await until(0.6) { !palette.isVisible }
                try require(!closed, "closed itself, reopened after \(pause) ms")
                try require(panel.isKeyWindow && NSWorkspace.shared.frontmostApplication?.processIdentifier == front, "after \(pause) ms")
                type("= 6 * 7")
                try verify(await until { labels(0) == "42" })
            }
            let other = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            other.isReleasedWhenClosed = false
            other.makeKeyAndOrderFront(nil)
            try verify(await until { !palette.isVisible }, "stayed open without the keyboard")
            other.close()
            palette.show()
            try verify(await until { panel.isKeyWindow })
        }
        await test("a slow provider marks old rows and refuses to act on them") {
            replace(source + "item")
            try verify(await rows(40))
            replace("f item-1")
            try verify(await until { table.numberOfRows == 10 && labels(0) == "item-10.txt" })
            key(51, "\u{7f}"); type("0")
            try require(table.numberOfRows > 0, "old rows must stay until the answer")
            key(36, "\r", .command) // Reveal must not act on a retained row.
            try require(palette.isVisible)
            try verify(await until { table.numberOfRows == 10 && labels(0) == "item-00.txt" }, "\(labels(0) ?? "nil")")
            try require(table.alphaValue == 1)
        }
        await test("1,000 rapid toggles leave one window and a working query") {
            let windows = NSApp.windows.count
            for _ in 0..<1_000 { palette.toggle() }
            try require(NSApp.windows.count == windows && palette.isVisible)
            type("= 6 * 7")
            try verify(await until { labels(0) == "42" })
        }
        await test("3,000 rapid edits across modes end on the last query") {
            let modes = [source + "item", "finder", "= 1 + 1", "f item", "rg item", source, "du /tmp", "https://example.com", ""]
            for index in 0..<3_000 {
                input.currentEditor()?.string = modes[index % modes.count]
                controller.update(modes[index % modes.count])
                if index.isMultiple(of: 10) { await Task.yield() }
            }
            replace(source + "item-07")
            try verify(await until { table.numberOfRows == 1 && labels(0) == "item-07.txt" }, "\(table.numberOfRows) \(labels(0) ?? "nil")")
        }
        await test("icon loading changes images only") {
            replace(source + "item-1")
            try verify(await rows(10))
            let before = (palette.counters.resizes, palette.counters.rowUpdates, palette.counters.rowCountChanges, table.selectedRow)
            try? await Task.sleep(for: .milliseconds(300))
            let after = (palette.counters.resizes, palette.counters.rowUpdates, palette.counters.rowCountChanges, table.selectedRow)
            try require(before == after)
        }
        if let path = CommandLine.arguments.dropFirst().first { try await snapshots(path, panel, replace, source) }
        palette.dismiss()
        await test("dismissal leaves the previous application active") {
            try verify(await until { NSWorkspace.shared.frontmostApplication?.processIdentifier == front && !panel.isVisible })
        }
        print("DETAIL \(palette.counters.summary)")
    }

    // AppKit's own rendering of the panel, for design review. Not a screen capture.
    static func snapshots(_ folder: String, _ panel: NSWindow, _ replace: (String) -> Void, _ source: String) async throws {
        for (name, query) in [("apps", "sys"), ("safari", "safari"), ("settings", "settings"), ("files", source + "item"), ("content", "rg item"), ("none", source + "nothing")] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                panel.appearance = NSAppearance(named: appearance)
                replace(query)
                try? await Task.sleep(for: .milliseconds(700))
                guard let view = panel.contentView?.superview, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: image)
                try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/\(name)-\(appearance == .aqua ? "light" : "dark").png"))
            }
        }
        panel.appearance = nil
    }
}
