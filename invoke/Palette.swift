import AppKit
import QuickLookUI
import UniformTypeIdentifiers

// Connects the interaction state, the result list, and the search controller to
// one panel that lives as long as the process. Typing changes row contents in
// place. Only `Interaction` decides when the panel appears or leaves.
@MainActor final class Palette: NSObject {
    private let panel = LauncherPanel()
    private let input = NSTextField()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let status = NSTextField(labelWithString: "")
    private let controller: SearchController
    private let iconWork = LatestWork("icons")
    private let actionWork = DispatchQueue(label: "com.asynthetic.invoke.actions", qos: .userInitiated)

    private var interaction = Interaction()
    private var list = ResultList()
    private var layout = PanelLayout(visible: CGRect(x: 0, y: 0, width: 1_200, height: 800))
    private var state = SearchState.idle
    private var transient: String? // Outcome of an action. Replaced by the next edit or selection.
    private var deferredReturn = DeferredActivation()
    private var staleNotice: Task<Void, Never>?
    private var waitIsVisible = false
    private var icons: [String: NSImage] = [:]
    private var requestedIcons: [String] = []
    private var applyingSelection = false
    private var priorApplication: NSRunningApplication?
    private var handover: NSRunningApplication? // Asked to come to the front. It takes a moment.
    private var presentedAt = ContinuousClock.now
    private var menu: NSMenu?
    private var previewed: URL?
    private var pendingChange: (action: Action, target: FileActions.Target)?
    private var changing = false
    private var idleCompletion: (() -> Void)?

    private(set) var counters = PresentationCounters()
    var showSettings: () -> Void = {}

    fileprivate enum Action: String {
        case open = "Open", reveal = "Reveal in Finder", copyFile = "Copy File", copyPath = "Copy Path"
        case terminal = "Open in Terminal", quickLook = "Quick Look", rename = "Rename…", move = "Move…", trash = "Move to Trash…"
        case editor = "Open in Editor"
    }

    init(controller: SearchController) {
        self.controller = controller
        super.init()
        buildPanel()
        controller.changed = { [weak self] in self?.receive($0) }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyWindowChanged(_:)), name: NSWindow.didResignKeyNotification, object: panel)
        center.addObserver(self, selector: #selector(applicationResigned), name: NSApplication.didResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(displaysChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        scroll.contentView.postsBoundsChangedNotifications = true
    }

    // MARK: Presentation

    var isVisible: Bool { interaction.phase != .hidden }

    func toggle() { send(.toggle) }
    func show() { send(.summon) }
    func dismiss() { send(.cancel) }
    func openSettings() { send(.openSettings) }
    func settingsClosed() { send(.settingsClosed) }

    // Returns false while a file confirmation needs an answer.
    func close() -> Bool {
        if interaction.phase == .confirming { send(.summon); return false }
        send(.launch)
        return true
    }

    // True when no file operation is running. Otherwise calls back when it ends.
    func whenIdle(_ completion: @escaping () -> Void) -> Bool {
        guard changing else { return true }
        idleCompletion = completion
        return false
    }

    private func send(_ event: Interaction.Event) {
        let phase = interaction.phase
        let focus = interaction.focus
        let effects = interaction.send(event)
        if interaction.phase != phase || interaction.focus != focus { deferredReturn.cancel() }
        for effect in effects { apply(effect) }
    }

    private func apply(_ effect: Interaction.Effect) {
        switch effect {
        case .present: present()
        case .raise:
            panel.makeKeyAndOrderFront(nil)
        case .dismiss(let restore): leave(restore: restore)
        case .focus(let focus):
            if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
            setFocus(focus)
        case .showActions: popUpActions()
        case .cancelActions: menu?.cancelTracking()
        case .showPreview: openPreview()
        case .closePreview:
            previewed = nil
            if QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared()?.orderOut(nil) }
        case .showConfirmation: confirmChange()
        case .raiseConfirmation:
            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
        case .showSettings: showSettings()
        }
    }

    private func present() {
        let began = DispatchTime.now().uptimeNanoseconds
        let trace = Trace.pipeline.beginInterval("Present panel")
        defer { Trace.pipeline.endInterval("Present panel", trace) }
        let preparation = Trace.pipeline.beginInterval("Prepare panel")
        let front = NSWorkspace.shared.frontmostApplication
        priorApplication = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        if priorApplication != nil { handover = nil } // It has arrived.
        presentedAt = .now
        input.stringValue = ""
        input.currentEditor()?.undoManager?.removeAllActions()
        transient = nil
        list.choose(.automatic)
        let pointer = NSEvent.mouseLocation
        if let display = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) }) ?? NSScreen.main {
            layout = PanelLayout(visible: display.visibleFrame)
        }
        controller.update("")
        resize()
        Trace.pipeline.endInterval("Prepare panel", preparation)
        // A nonactivating panel takes the keyboard while the previous application
        // stays active, so there is no activation to request or to undo.
        let ordering = Trace.pipeline.beginInterval("Order panel and claim keyboard")
        panel.makeKeyAndOrderFront(nil)
        Trace.pipeline.endInterval("Order panel and claim keyboard", ordering)
        let focus = Trace.pipeline.beginInterval("Focus query editor")
        setFocus(.query)
        Trace.pipeline.endInterval("Focus query editor", focus)
        counters.presented += 1
        counters.invoked(milliseconds: Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000)
        Trace.pipeline.emitEvent("Query focus established")
    }

    private func leave(restore: Bool) {
        controller.dismiss()
        iconWork.cancel()
        requestedIcons.removeAll(keepingCapacity: true)
        staleNotice?.cancel()
        staleNotice = nil
        pendingChange = nil
        (input.currentEditor() as? NSTextView)?.inputContext?.discardMarkedText()
        panel.orderOut(nil)
        counters.dismissed += 1
        // Invoke is in front only after a preview, a file dialog, or Settings. `NSApp.isActive`
        // is also true while a nonactivating panel has the keyboard, so ask the workspace.
        let inFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        if restore, inFront, !interaction.settingsOpen, let previous = priorApplication, !previous.isTerminated {
            NSApp.yieldActivation(to: previous)
            previous.activate()
            handover = previous
        }
        priorApplication = nil
    }

    private func resize() {
        layout.fit(list.rows.count, queryIsEmpty: input.stringValue.isEmpty)
        guard panel.frame != layout.frame else { return }
        counters.resizes += 1
        panel.setFrame(layout.frame, display: panel.isVisible, animate: false)
    }

    @objc private func displaysChanged() {
        guard isVisible, let display = panel.screen ?? NSScreen.main else { return }
        layout = PanelLayout(visible: display.visibleFrame)
        resize()
    }

    // The panel losing the keyboard while browsing means the user went elsewhere.
    // A preview or a dialog takes the keyboard on purpose.
    @objc private func keyWindowChanged(_ notification: Notification) {
        guard notification.object as? NSWindow === panel else { return }
        deferredReturn.cancel()
        let session = interaction.session
        DispatchQueue.main.async { [weak self] in
            guard let self, self.interaction.session == session,
                  self.interaction.phase == .browsing || self.interaction.phase == .actions,
                  !self.panel.isKeyWindow else { return }
            // Reopened at once after a dialog, the panel loses the keyboard to the application
            // Invoke itself was returning to. Nobody went elsewhere, so take the keyboard back.
            if let returned = self.handover, self.presentedAt.duration(to: .now) < .milliseconds(500),
               NSWorkspace.shared.frontmostApplication == returned {
                self.priorApplication = returned
                self.panel.makeKeyAndOrderFront(nil)
                return
            }
            self.send(.focusLost)
        }
    }

    @objc private func applicationResigned() {
        if interaction.phase == .previewing { send(.focusLost) }
    }

    private func setFocus(_ focus: Interaction.Focus) {
        switch focus {
        case .query:
            guard input.currentEditor() == nil else { return }
            _ = panel.makeFirstResponder(input)
            input.currentEditor()?.selectedRange = NSRange(location: input.stringValue.utf16.count, length: 0)
        case .results:
            if panel.firstResponder !== table { _ = panel.makeFirstResponder(table) }
        }
    }

    fileprivate func focusMoved(to responder: NSResponder?) {
        send(.focused(responder === table ? .results : .query))
        showStatus()
    }

    // MARK: Results

    private func receive(_ publication: Publication) {
        guard isVisible, publication.generation == controller.currentGeneration else { return }
        counters.publications += 1
        state = publication.state
        guard let results = publication.results else {
            waitForResults()
            return
        }
        staleNotice?.cancel()
        staleNotice = nil
        showWait(false)
        let trace = Trace.pipeline.beginInterval("Reconcile results")
        let change = list.replace(with: results)
        resize()
        updateTable(change)
        Trace.pipeline.endInterval("Reconcile results", trace)
        showStatus()
        if interaction.phase == .previewing { followPreview() }
        if let row = deferredReturn.take(publication, in: deferredContext, selected: list.actionable, at: .now) {
            perform(.open, on: row)
        }
    }

    // Keep the previous rows, which can no longer be acted on, and say so only if
    // the wait is long enough to notice.
    private func waitForResults() {
        list.retain()
        guard staleNotice == nil else { return }
        staleNotice = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, self.isVisible, !self.list.current else { return }
            self.showWait(true)
        }
    }

    private func showWait(_ waiting: Bool) {
        guard waitIsVisible != waiting else { return }
        waitIsVisible = waiting
        table.alphaValue = waiting ? 0.45 : 1
        showStatus()
    }

    private func updateTable(_ change: ResultList.Change) {
        guard !change.isEmpty else { return }
        applyingSelection = true
        defer { applyingSelection = false }
        if change.countChanged {
            counters.rowCountChanges += 1
            table.noteNumberOfRowsChanged()
        }
        for row in change.replaced {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ResultCell else { continue }
            counters.rowUpdates += 1
            configure(cell, list.rows[row])
        }
        let selection = list.selection.map { IndexSet(integer: $0) } ?? IndexSet()
        if table.selectedRowIndexes != selection { table.selectRowIndexes(selection, byExtendingSelection: false) }
        if list.choice == .automatic || change.selectionChanged { table.scrollRowToVisible(list.selection ?? 0) }
        requestIcons()
    }

    private func configure(_ cell: ResultCell, _ result: SearchResult) {
        cell.apply(name: display(result.name), context: display(result.preview ?? abbreviated(result.detail)),
                   badge: result.badge.map(display), full: result.detail, isPath: result.preview == nil,
                   image: icons[result.id] ?? genericIcon(result.kind))
    }

    private func display(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: "↵").replacingOccurrences(of: "\r", with: "↵")
    }

    private func abbreviated(_ path: String) -> String {
        path.hasPrefix(NSHomeDirectory() + "/") ? "~" + path.dropFirst(NSHomeDirectory().count) : path
    }

    private func showStatus() {
        let text: String
        if let transient { text = transient }
        else if waitIsVisible { text = "Searching…" }
        else if !list.current { return } // Keep the previous line through a short wait.
        else {
            switch state {
            case .idle: text = ""
            case .hint(let hint): text = hint
            case .searching: text = "Searching…"
            case .noMatches: text = "No matches"
            case .issue(let issue): text = issue.message
            case .matches:
                if list.rows.first?.kind == .calculation { text = "↵ Copy" }
                else if interaction.focus == .results { text = "↵ Open    Space Preview    ⇥ Actions    F6 Search field" }
                else { text = "↵ Open    ⌘↵ Reveal    ⇥ Actions    F6 Results" }
            }
        }
        let value = display(text)
        if status.stringValue != value { status.stringValue = value }
    }

    private func announce(_ notice: String) {
        transient = notice
        showStatus()
        NSAccessibility.post(element: panel, notification: .announcementRequested,
                             userInfo: [.announcement: notice, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    // MARK: Icons

    private func genericIcon(_ kind: ResultKind) -> NSImage? {
        switch kind {
        case .application: return NSWorkspace.shared.icon(for: .application)
        case .directory: return NSWorkspace.shared.icon(for: .folder)
        case .file, .match, .storage: return NSWorkspace.shared.icon(for: .data)
        case .url: return NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        case .calculation: return NSImage(systemSymbolName: "equal.circle", accessibilityDescription: nil)
        }
    }

    @objc private func scrolled() { requestIcons() }

    private func requestIcons() {
        guard isVisible, !list.rows.isEmpty else { return }
        let visible = table.rows(in: table.visibleRect)
        let start = max(0, visible.location - 2)
        let wanted = list.rows.dropFirst(start).prefix(max(visible.length, PanelLayout.maximumRows) + 6)
        let missing = wanted.filter { icons[$0.id] == nil && $0.url?.isFileURL == true }
        let ids = missing.map(\.id)
        guard !ids.isEmpty, ids != requestedIcons else { return }
        requestedIcons = ids
        iconWork.submit { [weak self] token in
            var images: [String: NSImage] = [:]
            for row in missing {
                if token.isCancelled { return }
                // The icon of a linked application would carry an alias badge.
                if let url = row.url { images[row.id] = Self.thumbnail(row.kind == .application ? url.resolvingSymlinksInPath().path : url.path) }
            }
            DispatchQueue.main.async { [weak self, images] in
                guard let self, self.isVisible, !token.isCancelled else { return }
                self.store(images)
            }
        }
    }

    // A workspace icon keeps every size up to 1024 pixels reachable. Rows need one.
    nonisolated private static func thumbnail(_ path: String) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: path)
        let size = NSSize(width: 30, height: 30)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 60, pixelsHigh: 60, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return icon }
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        icon.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    // Replaces images in existing cells. Row content, selection, and layout stay as they are.
    private func store(_ images: [String: NSImage]) {
        if icons.count + images.count > 160 {
            let shown = Set(list.rows.map(\.id))
            icons = icons.filter { shown.contains($0.key) }
        }
        icons.merge(images) { _, newest in newest }
        requestedIcons = []
        for (index, result) in list.rows.enumerated() {
            guard let image = images[result.id],
                  let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? ResultCell else { continue }
            cell.imageView?.image = image
        }
    }

    // MARK: Navigation

    private func step(_ distance: Int) { select((list.selection ?? (distance > 0 ? -1 : 0)) + distance) }

    private func page(_ direction: Int) { step(direction * max(1, layout.rows - 1)) }

    private func select(_ index: Int) {
        deferredReturn.cancel()
        guard !list.rows.isEmpty, list.select(min(list.rows.count - 1, max(0, index))), let row = list.selection else { return }
        transient = nil
        applyingSelection = true
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        applyingSelection = false
        table.scrollRowToVisible(row)
        showStatus()
        requestIcons()
        if interaction.phase == .previewing { followPreview() }
    }

    // Moves to another folder without moving the keyboard focus.
    private func browse(_ path: String, selecting child: URL? = nil) {
        input.stringValue = path
        input.currentEditor()?.selectedRange = NSRange(location: path.utf16.count, length: 0)
        transient = nil
        deferredReturn.cancel()
        list.choose(child.map { .preferred(SearchResult.item($0, directory: true).id) } ?? .automatic)
        controller.update(path)
    }

    private func enterSelected() {
        guard let row = list.actionable, row.kind == .directory else { return }
        browse(row.detail.hasSuffix("/") ? row.detail : row.detail + "/")
    }

    private func browseParent() {
        guard case .path(let path) = SearchIntent.parse(input.stringValue), let above = FileSearch.parent(of: path) else { return }
        let folder = URL(fileURLWithPath: FileSearch.expand(above.path), isDirectory: true)
        browse(above.path, selecting: folder.appendingPathComponent(above.child, isDirectory: false))
    }

    fileprivate func handle(_ event: NSEvent) -> Bool {
        guard interaction.phase == .browsing || interaction.phase == .previewing else { return false }
        var modifiers: KeyCommand.Modifiers = []
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        let command = KeyCommand.route(code: event.keyCode, characters: event.characters,
                                       unmodified: event.charactersIgnoringModifiers, modifiers: modifiers,
                                       focus: interaction.focus, composing: isComposing)
        if command != .open { deferredReturn.cancel() }
        guard let command else { return false }
        switch command {
        case .open: if !event.isARepeat { openFromReturn() }
        case .cancel: send(.cancel)
        case .actions: send(.openActions)
        case .switchFocus: setFocus(interaction.focus == .query ? .results : .query)
        case .enter: enterSelected()
        case .parent: browseParent()
        case .step(let distance): step(distance)
        case .page(let direction): page(direction)
        case .first: select(0)
        case .last: select(list.rows.count - 1)
        case .type:
            setFocus(.query)
            panel.firstResponder?.keyDown(with: event)
        case .preview: act(.quickLook)
        case .reveal: act(.reveal)
        case .copyFile: act(.copyFile)
        case .copyPath: act(.copyPath)
        case .terminal: act(.terminal)
        case .rename: act(.rename)
        case .move: act(.move)
        case .trash: act(.trash)
        }
        return true
    }

    private func act(_ action: Action) {
        if let row = list.actionable { perform(action, on: row) }
    }

    @objc private func openClicked() {
        deferredReturn.cancel()
        let row = table.clickedRow
        if list.current, list.rows.indices.contains(row) { perform(.open, on: list.rows[row]) }
    }

    private var isComposing: Bool { (input.currentEditor() as? NSTextView)?.hasMarkedText() == true }

    private var deferredContext: DeferredActivation.Context? {
        guard interaction.phase == .browsing, panel.isKeyWindow, !isComposing else { return nil }
        return .init(generation: controller.currentGeneration, session: interaction.session,
                     focus: interaction.focus, choice: list.choice)
    }

    fileprivate func cancelDeferredReturn() { deferredReturn.cancel() }

    private func openFromReturn() {
        if !list.current {
            if let context = deferredContext { deferredReturn.arm(in: context, at: .now) }
            return
        }
        deferredReturn.cancel()
        if let row = list.actionable { perform(.open, on: row) }
        else { controller.runUsage() }
    }

    // MARK: Actions

    private func actions(for row: SearchResult) -> [Action] {
        guard row.url?.isFileURL == true else { return row.kind == .calculation ? [.copyPath] : [.open, .copyPath] }
        if row.kind == .application { return [.open, .reveal, .copyFile, .copyPath] }
        var actions: [Action] = [.open, .reveal, .copyFile, .copyPath, .terminal, .quickLook]
        if row.kind == .match { actions.append(.editor) }
        if row.url?.path == "/" { return actions }
        return actions + [.rename, .move, .trash]
    }

    private func popUpActions() {
        guard let row = list.actionable else { send(.actionsClosed); return }
        let menu = NSMenu()
        for action in actions(for: row) {
            let item = NSMenuItem(title: action.rawValue, action: #selector(contextAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [action.rawValue, row.id]
            menu.addItem(item)
        }
        self.menu = menu
        let cell = list.selection.map { table.rect(ofRow: $0) } ?? .zero
        menu.popUp(positioning: menu.items.first, at: NSPoint(x: cell.minX + 48, y: cell.maxY), in: table)
        self.menu = nil
        send(.actionsClosed)
    }

    @objc private func contextAction(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? [String], value.count == 2, let action = Action(rawValue: value[0]),
              let row = list.actionable, row.id == value[1] else { return }
        perform(action, on: row)
    }

    private func perform(_ action: Action, on row: SearchResult) {
        if action == .open && row.kind == .calculation { perform(.copyPath, on: row); return }
        guard actions(for: row).contains(action) else {
            announce("\(action.rawValue.replacingOccurrences(of: "…", with: "")) is not available for this result.")
            return
        }
        Trace.pipeline.emitEvent("Action dispatched")
        switch action {
        case .copyPath:
            copy([(row.url.map { $0.isFileURL ? $0.path : $0.absoluteString } ?? row.detail) as NSString], "Copied")
        case .copyFile:
            if let url = row.url { copy([url as NSURL], "Copied file") }
        case .open:
            if row.line != nil { openEditor(row); return }
            guard let url = row.url else { return }
            send(.launch)
            open(url, named: row.name, with: nil, isApplication: row.kind == .application)
        case .reveal:
            guard let url = row.url else { return }
            send(.launch)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .terminal:
            guard let url = row.url else { return }
            let folder = row.kind == .directory ? url : url.deletingLastPathComponent()
            let preference = UserDefaults.standard.string(forKey: "terminalPath") ?? ""
            let application = preference.isEmpty
                ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
                : URL(fileURLWithPath: FileSearch.expand(preference))
            guard let application else { announce("Terminal is unavailable."); return }
            send(.launch)
            open(folder, named: folder.lastPathComponent, with: application)
        case .quickLook:
            previewed = row.url
            send(.openPreview)
        case .editor:
            openEditor(row)
        case .rename, .move, .trash:
            prepare(action, row: row)
        }
    }

    private func copy(_ items: [any NSPasteboardWriting], _ notice: String) {
        NSPasteboard.general.clearContents()
        announce(NSPasteboard.general.writeObjects(items) ? notice : "Could not write to the clipboard.")
    }

    private func open(_ url: URL, named name: String, with application: URL?, isApplication: Bool = false) {
        let completion: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { [weak self] _, error in
            guard let error else { return }
            let reason = error.localizedDescription
            DispatchQueue.main.async { self?.reportFailure("Cannot open \(name). \(reason)") }
        }
        let configuration = NSWorkspace.OpenConfiguration()
        if isApplication { NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: completion) }
        else if let application {
            NSWorkspace.shared.open([url], withApplicationAt: application, configuration: configuration, completionHandler: completion)
        } else { NSWorkspace.shared.open(url, configuration: configuration, completionHandler: completion) }
    }

    private func openEditor(_ row: SearchResult) {
        guard let url = row.url else { return }
        let preference = UserDefaults.standard.string(forKey: "editorPath") ?? ""
        send(.launch)
        guard preference.isEmpty else {
            open(url, named: row.name, with: URL(fileURLWithPath: FileSearch.expand(preference)))
            return
        }
        guard let line = row.line, let code = SearchSettings.load().executable(.code) else {
            open(url, named: row.name, with: nil)
            return
        }
        actionWork.async { [weak self] in
            let outcome = try? ChildProcess.run(code, ["--goto", "\(url.path):\(line)"], token: Cancellation()) { _ in true }
            if outcome?.status == 0 && outcome?.reason == nil { return }
            DispatchQueue.main.async { self?.open(url, named: row.name, with: nil) }
        }
    }

    // A failure after dismissal has nowhere else to be seen.
    private func reportFailure(_ notice: String) {
        if !isVisible { send(.summon) }
        announce(notice)
    }

    // MARK: File changes

    private func prepare(_ action: Action, row: SearchResult) {
        guard !changing, let url = row.url else { return }
        let session = interaction.session
        let generation = controller.currentGeneration
        actionWork.async { [weak self] in
            let checked = Result { try FileActions.target(url) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isVisible, self.interaction.session == session,
                      self.controller.currentGeneration == generation, self.list.actionable?.id == row.id else { return }
                switch checked {
                case .success(let target):
                    self.pendingChange = (action, target)
                    self.send(.confirm)
                    if self.interaction.phase != .confirming { self.pendingChange = nil }
                case .failure(let error): self.announce(error.localizedDescription)
                }
            }
        }
    }

    private func confirmChange() {
        guard let (action, target) = pendingChange else { send(.confirmed); return }
        pendingChange = nil
        // Dialogs need an active application. Dismissal hands activation back.
        NSApp.activate()
        let name = target.url.lastPathComponent
        if action == .move {
            let chooser = NSOpenPanel()
            chooser.canChooseDirectories = true
            chooser.canChooseFiles = false
            chooser.canCreateDirectories = true
            chooser.directoryURL = target.url.deletingLastPathComponent()
            chooser.message = "Move \(display(name)) to"
            chooser.prompt = "Move"
            chooser.beginSheetModal(for: panel) { [weak self] response in
                self?.send(.confirmed)
                guard response == .OK, let destination = chooser.url else { return }
                self?.change("Moved") { try FileActions.move(target, into: destination) }
            }
            return
        }
        let alert = NSAlert()
        let field = NSTextField(string: name)
        if action == .rename {
            alert.messageText = "Rename \(display(name))"
            field.frame = NSRect(x: 0, y: 0, width: 340, height: 24)
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: "Rename")
            alert.addButton(withTitle: "Cancel")
        } else {
            alert.messageText = "Move \(display(name)) to Trash?"
            alert.informativeText = display(target.url.path)
            let cancel = alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
            // AppKit gives a Cancel button Escape and leaves Return without an owner.
            alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        }
        alert.beginSheetModal(for: panel) { [weak self] response in
            self?.send(.confirmed)
            if action == .rename, response == .alertFirstButtonReturn {
                let newName = field.stringValue
                self?.change("Renamed") { try FileActions.rename(target, to: newName) }
            } else if action == .trash, response == .alertSecondButtonReturn {
                self?.change("Moved to Trash") { try FileActions.trash(target) }
            }
        }
        if action == .rename, let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: (name as NSString).deletingPathExtension.utf16.count)
        }
    }

    private func change(_ success: String, operation: @escaping @Sendable () throws -> Void) {
        changing = true
        let query = input.stringValue
        let session = interaction.session
        actionWork.async { [weak self] in
            let result = Result { try operation() }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.changing = false
                let waiting = self.idleCompletion
                self.idleCompletion = nil
                switch result {
                case .failure(let error): self.reportFailure(error.localizedDescription)
                case .success:
                    guard self.isVisible, self.interaction.session == session else { break }
                    if self.input.stringValue == query { self.controller.update(query) }
                    self.announce(success)
                }
                waiting?()
            }
        }
    }

    private func buildPanel() {
        panel.palette = self
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.title = "Invoke"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovable = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { panel.standardWindowButton(button)?.isHidden = true }

        input.placeholderString = "Search apps and files"
        input.font = .systemFont(ofSize: 26, weight: .regular)
        input.isBordered = false
        input.drawsBackground = false
        input.usesSingleLineMode = true
        input.cell?.isScrollable = true
        input.focusRingType = .none
        input.delegate = self
        input.setAccessibilityLabel("Search apps and files")
        input.setAccessibilityIdentifier("invoke.search")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.rowHeight = PanelLayout.rowPitch - 1
        table.intercellSpacing = NSSize(width: 0, height: 1)
        table.backgroundColor = .clear
        table.style = .fullWidth
        table.allowsMultipleSelection = false
        table.allowsTypeSelect = false
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.setAccessibilityLabel("Search results")
        table.setAccessibilityIdentifier("invoke.results")

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setAccessibilityIdentifier("invoke.status")

        // The window frame is the only authority on height. The result area takes
        // what the fixed rows leave, so content can never resize the panel.
        let content = NSView()
        for view in [input, scroll, status] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bottom = scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -31)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            input.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            input.heightAnchor.constraint(equalToConstant: 36),
            input.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            input.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 59),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            bottom,
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -9),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            status.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20)
        ])
        panel.contentView = content
        panel.initialFirstResponder = input
        panel.setFrame(layout.frame, display: false)
    }
}

extension Palette: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        Trace.pipeline.emitEvent("Query mutation")
        transient = nil
        deferredReturn.cancel()
        list.choose(.automatic)
        controller.update(input.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        switch selector {
        case #selector(NSResponder.moveDown(_:)): step(1)
        case #selector(NSResponder.moveUp(_:)): step(-1)
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)): page(1)
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)): page(-1)
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.isARepeat != true { openFromReturn() }
        case #selector(NSResponder.insertTab(_:)): send(.openActions)
        case #selector(NSResponder.cancelOperation(_:)): send(.cancel)
        default: return false
        }
        return true
    }
}

extension Palette: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { list.rows.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("invoke.row")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? ResultCell) ?? ResultCell(identifier)
        if list.rows.indices.contains(row) { configure(cell, list.rows[row]) }
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { list.current }

    // Programmatic selection is guarded, so this is a mouse or accessibility action.
    func tableViewSelectionDidChange(_ notification: Notification) {
        if !applyingSelection, table.selectedRow >= 0, table.selectedRow != list.selection { select(table.selectedRow) }
    }
}

extension Palette: @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private func openPreview() {
        guard previewed != nil, let preview = QLPreviewPanel.shared() else { send(.previewClosed); return }
        NSApp.activate()
        preview.makeKeyAndOrderFront(nil)
    }

    private func followPreview() {
        guard let url = list.actionable?.url, url.isFileURL else { send(.cancel); return }
        guard url != previewed else { return }
        previewed = url
        QLPreviewPanel.shared()?.reloadData()
    }

    fileprivate var previewing: Bool { interaction.phase == .previewing }
    fileprivate func previewEnded() { send(.previewClosed) }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewed == nil ? 0 : 1 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! { previewed as NSURL? }

    // Arrow keys keep moving through the results while the preview has the keyboard.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        switch event.keyCode {
        case 125: step(1)
        case 126: step(-1)
        case 53: send(.cancel)
        default: return false
        }
        return true
    }
}

private final class LauncherPanel: NSPanel {
    weak var palette: Palette?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 655, height: 90),
                   styleMask: [.titled, .fullSizeContentView, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let accepted = super.makeFirstResponder(responder)
        if accepted { palette?.focusMoved(to: firstResponder) }
        return accepted
    }

    // AppKit offers Command keys as key equivalents and the rest as plain events.
    // Both arrive here, ahead of the field editor and the table.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: palette?.cancelDeferredReturn()
        default: break
        }
        if event.type == .keyDown, palette?.handle(event) == true { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        palette?.handle(event) == true || super.performKeyEquivalent(with: event)
    }

    // Closing means leaving the interaction, not destroying the panel.
    override func performClose(_ sender: Any?) { palette?.dismiss() }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { palette?.previewing == true }
    }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = palette
            panel.delegate = palette
        }
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
            palette?.previewEnded()
        }
    }
}

private final class ResultCell: NSTableCellView {
    private let heading = NSTextField(labelWithString: "")
    private let context = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")

    init(_ identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let image = NSImageView()
        image.imageScaling = .scaleProportionallyUpOrDown
        imageView = image
        textField = heading
        heading.font = .systemFont(ofSize: 15, weight: .medium)
        heading.lineBreakMode = .byTruncatingMiddle
        context.font = .systemFont(ofSize: 11)
        context.textColor = .secondaryLabelColor
        badge.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        badge.textColor = .secondaryLabelColor
        badge.lineBreakMode = .byTruncatingMiddle
        for view in [image, heading, context, badge] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for label in [heading, context] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        badge.setContentHuggingPriority(.required, for: .horizontal)
        // The icon has a fixed box, so loading one cannot move the text.
        NSLayoutConstraint.activate([
            image.widthAnchor.constraint(equalToConstant: 30), image.heightAnchor.constraint(equalToConstant: 30),
            image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), image.centerYAnchor.constraint(equalTo: centerYAnchor),
            heading.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 10),
            heading.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -10),
            context.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            context.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            context.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            badge.firstBaselineAnchor.constraint(equalTo: heading.firstBaselineAnchor),
            badge.widthAnchor.constraint(lessThanOrEqualToConstant: 180)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func apply(name: String, context text: String, badge value: String?, full: String, isPath: Bool, image: NSImage?) {
        heading.stringValue = name
        context.lineBreakMode = isPath ? .byTruncatingMiddle : .byTruncatingTail
        context.stringValue = text
        badge.stringValue = value ?? ""
        toolTip = full
        imageView?.image = image
    }
}
