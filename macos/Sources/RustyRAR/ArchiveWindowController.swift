import AppKit
import Combine
import FinderShared
import RustyRARKit
import SwiftUI

/// All archive windows. Each archive has one.
@MainActor final class ArchiveWindows {
    private let queue: JobQueue
    private let drop: ([URL], NSWindow) -> Void
    private let add: (NSWindow) -> Void
    /// For Open Recent.
    private let remember: (URL) -> Void
    private let engine = RustEngine()
    private let temporary = TemporaryFolders()
    private var controllers: [String: ArchiveWindowController] = [:]

    init(queue: JobQueue, drop: @escaping ([URL], NSWindow) -> Void, add: @escaping (NSWindow) -> Void, remember: @escaping (URL) -> Void) {
        self.queue = queue
        self.drop = drop
        self.add = add
        self.remember = remember
        for name in [NSWorkspace.didUnmountNotification, NSWorkspace.didMountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(disksChanged), name: name, object: nil)
        }
    }

    /// Also one that is minimized or hidden.
    var isOpen: Bool { !controllers.isEmpty }

    func open(_ archives: [URL]) async {
        for archive in archives {
            let identity = await fileIdentity(archive)
            if let known = controllers[identity] {
                if known.hasOpened { rememberIfKept(archive) }
                if let window = known.window { Front.open(window) }
                known.browser.look()
                continue
            }
            let controller = ArchiveWindowController(archive: archive, engine: engine, temporary: temporary, queue: queue, drop: drop, add: add)
            controllers[identity] = controller
            controller.onClose = { [weak self] in self?.controllers[identity] = nil }
            controller.onOpened = { [weak self] in self?.rememberIfKept(archive) }
            controller.show(after: NSApp.mainWindow?.windowController as? ArchiveWindowController)
        }
    }

    private func rememberIfKept(_ archive: URL) {
        Task { if await RecentArchives.isKept(archive) { remember(archive) } }
    }

    @objc private func disksChanged() { controllers.values.forEach { $0.browser.look() } }

    func removeOldCopies() {
        let temporary = temporary
        DispatchQueue.global(qos: .utility).async { temporary.removeOld() }
    }

    /// When the app ends. What was opened in other apps stays, as the user may still work with it.
    func removeCopies() {
        controllers.values.forEach { $0.browser.close() }
        temporary.removePreviews()
    }
}

/// The window of one archive.
@MainActor final class ArchiveWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSSearchFieldDelegate,
                                                NSMenuItemValidation, NSMenuDelegate {
    private(set) var browser: ArchiveBrowser!
    let list: EntryList
    var onClose: () -> Void = {}
    /// Once, when the archive has been read or its password is asked. Not for a file that is damaged or no archive.
    var onOpened: () -> Void = {}
    private(set) var hasOpened = false
    // Only tests set these four.
    var askUser: @MainActor (Question, NSWindow) async -> Answer? = { await ask($0, over: $1) }
    var currentEvent: () -> NSEvent? = { NSApp.currentEvent }
    var openFile: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var showFile: @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    var shownPreview = ArchiveBrowser.Preview.none

    private let queue: JobQueue
    /// For what must not be replaced while the window is open.
    private let id = UUID()
    private let engine: ArchiveEngine
    private let defaults: UserDefaults
    private let add: (NSWindow) -> Void
    private let selected = SelectedCount()
    private var watching: AnyCancellable?
    private var hasNews = false
    /// Between the notifications about a sheet, or an open panel.
    private var isShowingSheet = false
    /// The second of two sheets can begin before the end of the first is told.
    private var hasSheet: Bool { isShowingSheet || window?.attachedSheet != nil }
    private lazy var contextMenu = makeContextMenu()
    private lazy var navigation = makeNavigation()
    private lazy var extract = makeExtract()
    private lazy var search = makeSearch()
    private var buttons: [NSToolbarItem] = []
    private lazy var stateView = NSHostingView(rootView: ArchiveStateView(browser: browser))
    private var announced = ""
    private var noticeHeight: NSLayoutConstraint?

    init(archive: URL, engine: ArchiveEngine, temporary: TemporaryFolders, queue: JobQueue, defaults: UserDefaults = .standard,
         drop: @escaping ([URL], NSWindow) -> Void, add: @escaping (NSWindow) -> Void) {
        self.queue = queue
        self.engine = engine
        self.defaults = defaults
        self.add = add
        let settings = ArchiveWindowSettings(from: defaults)
        let asker = Asker()
        let browser = ArchiveBrowser(
            archive: archive, engine: engine, temporary: temporary, order: .init(key: settings.sortKey, ascending: settings.ascending),
            askPassword: { await asker.controller?.askPassword($0) }, confirmLarge: { await asker.controller?.confirmLarge($0) ?? false },
            confirmOpen: { await asker.controller?.confirmOpen($0) ?? .cancel },
            openFile: { asker.controller?.openFile($0) ?? false }, showFile: { asker.controller?.showFile($0) })
        self.browser = browser
        list = EntryList(browser: browser, queue: queue, defaults: defaults)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: settings.windowSize ?? NSSize(width: 760, height: 480)),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init(window: window)
        asker.controller = self

        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 480, height: 280)
        window.title = displayName(archive.lastPathComponent)
        // For the icon in the title.
        window.representedURL = archive
        window.toolbarStyle = .unified
        let toolbar = NSToolbar(identifier: "archive")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.contentView = FileDropView(makeContent(), showsTarget: true) { [unowned window] in drop($0, window) }
        window.initialFirstResponder = list.view
        // So that Tab also reaches the buttons of messages that come later.
        window.autorecalculatesKeyViewLoop = true

        list.view.target = self
        list.view.doubleAction = #selector(doubleClicked)
        list.view.onOpen = { [weak self] in self?.openSelected(nil) }
        list.view.onPreview = { [weak self] in self?.togglePreview(nil) }
        list.view.menu = contextMenu
        list.onSelect = { [weak self] in
            guard let self else { return }
            selected.value = list.selectedCount
            updatePreview()
        }
        // Several changes at once are shown together.
        watching = browser.objectWillChange.sink { [weak self] in
            guard let self, !hasNews else { return }
            hasNews = true
            DispatchQueue.main.async { self.update() }
        }
        browser.load(after: queue.needed.hold(id, [archive]))
        update()
    }

    required init?(coder: NSCoder) { nil }

    /// Set after the window is there, as the browser needs its questions from the start.
    private final class Asker { weak var controller: ArchiveWindowController? }

    func show(after other: ArchiveWindowController?) {
        guard let window else { return }
        if let other = other?.window {
            let corner = NSPoint(x: other.frame.minX, y: other.frame.maxY)
            window.setFrameTopLeftPoint(corner)
            window.cascadeTopLeft(from: window.cascadeTopLeft(from: corner))
        } else {
            window.center()
        }
        Front.open(window)
    }

    private func makeContent() -> NSView {
        let notices = NSHostingView(rootView: ArchiveNotices(
            browser: browser, loadAgain: { [weak self] in self?.loadAgain(nil) }, showUnsafe: { [weak self] in self?.showUnsafe() },
            onHeight: { [weak self] in self?.noticeHeight?.constant = $0 }))
        // Its own size would be that of texts on one line.
        notices.sizingOptions = []
        noticeHeight = notices.heightAnchor.constraint(equalToConstant: 0)
        noticeHeight?.isActive = true
        let status = NSHostingView(rootView: ArchiveStatus(browser: browser, selected: selected))
        let state = stateView
        let content = NSView()
        for view in [notices, list.scroll, state, status] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor).isActive = true
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor).isActive = true
        }
        status.setContentHuggingPriority(.required, for: .vertical)
        status.setContentCompressionResistancePriority(.required, for: .vertical)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            notices.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            list.scroll.topAnchor.constraint(equalTo: notices.bottomAnchor),
            list.scroll.bottomAnchor.constraint(equalTo: status.topAnchor),
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            state.topAnchor.constraint(equalTo: list.scroll.topAnchor), state.bottomAnchor.constraint(equalTo: list.scroll.bottomAnchor),
        ])
        return content
    }

    private func update() {
        hasNews = false
        if browser.state == .open { noteOpened() }
        list.reloadIfNeeded()
        list.scroll.isHidden = browser.state != .open
        // It would take the clicks of the list.
        stateView.isHidden = browser.state == .open && !browser.visible.isEmpty
        announceNews()
        selected.value = list.selectedCount
        window?.subtitle = browser.folder.map { displayName(browser.rows.tree.path(of: $0)) } ?? ""
        let field = search.searchField
        if browser.query.isEmpty, !field.stringValue.isEmpty { field.stringValue = "" }
        updateButtons()
        showPreview()
    }

    private func noteOpened() {
        guard !hasOpened else { return }
        hasOpened = true
        onOpened()
    }

    /// Reads new messages aloud, as they do not get the keyboard.
    private func announceNews() {
        var text = browser.trouble.map(troubleText) ?? browser.message
            ?? (browser.unsafeCount > 0 ? unsafeText(browser.unsafeCount) : browser.unreadParts.map(\.text).joined(separator: "\n"))
        if case .failed(let reason) = browser.state { text = reason }
        guard text != announced else { return }
        announced = text
        if !text.isEmpty, let window { announce(text, in: window) }
    }

    // ---- The window ----

    func windowDidBecomeKey(_ notification: Notification) { browser.look() }

    func windowWillBeginSheet(_ notification: Notification) {
        isShowingSheet = true
        updateButtons()
    }

    func windowDidEndSheet(_ notification: Notification) {
        isShowingSheet = false
        updateButtons()
        // The window may let go of the sheet only after this.
        DispatchQueue.main.async { [weak self] in self?.updateButtons() }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let size = window?.contentView?.frame.size else { return }
        list.save { $0.windowSize = size }
    }

    func windowWillClose(_ notification: Notification) {
        closePreview()
        watching = nil
        browser.close()
        queue.needed.release(id)
        // This is still in use now, but the app looks right afterwards whether a window is left.
        DispatchQueue.main.async { withExtendedLifetime(self) {} }
        onClose()
    }

    private func askPassword(_ question: ArchiveBrowser.PasswordQuestion) async -> String? {
        guard let window else { return nil }
        noteOpened()
        if window.isMiniaturized { window.deminiaturize(nil) }
        // The panel is above the window, and would hide its sheet.
        closePreviewForQuestion()
        return await askUser(Question(
            title: fill(L("Enter the password for \"%@\"."), displayName(question.entry ?? browser.archive.lastPathComponent)),
            text: question.wrong ? L("That password did not work, or the archive is damaged.")
                : question.entry == nil ? "" : L("It can have another password than the other items."),
            asksForPassword: true, buttons: [L("OK")], cancel: L("Cancel")), window)?.password
    }

    private func confirmLarge(_ warning: ExtractWarning) async -> Bool {
        guard let window else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        closePreviewForQuestion()
        return await ask(largeQuestion(warning), over: window) != nil
    }

    private func confirmOpen(_ node: EntryNode) async -> OpenAnswer {
        guard let window else { return .cancel }
        if window.isMiniaturized { window.deminiaturize(nil) }
        closePreviewForQuestion()
        switch await askUser(openQuestion(node.name), window)?.button {
        case 0: return .open
        case 1: return .showInFinder
        default: return .cancel
        }
    }

    private func closePreviewForQuestion() { if isPreviewOpen { window?.makeKeyAndOrderFront(nil) } }

    // ---- Commands ----

    /// The one place that knows what can be done now, for the menu bar, the toolbar and the context menu.
    func canDo(_ action: Selector?) -> Bool {
        // A sheet is about what the window shows now, so it comes first.
        if hasSheet { return false }
        switch action {
        case #selector(goBack(_:)): return browser.canGoBack
        case #selector(goForward(_:)): return browser.canGoForward
        case #selector(goUp(_:)): return browser.canGoUp
        case #selector(openSelected(_:)): return list.selectedCount == 1 && browser.state == .open && (list.focused?.isFolder == true || browser.isUsable)
        case #selector(togglePreview(_:)): return isPreviewOpen || browser.isUsable && list.focused.map { !$0.isFolder } ?? false
        case #selector(extractHere(_:)), #selector(extractToFolder(_:)), #selector(extractToOther(_:)), #selector(testArchive(_:)):
            return browser.isUsable
        case #selector(find(_:)): return browser.state == .open
        case #selector(loadAgain(_:)): return browser.state != .reading
        case #selector(toggleColumn(_:)), #selector(addToArchive(_:)): return true
        default: return true
        }
    }

    /// The text that is being edited, if one of these commands was called with its key. Command-Up and Command-Down
    /// move the cursor there. A dimmed command would keep the key from the text, so the commands pass it on.
    private var textWithTheKey: NSTextView? {
        guard let event = currentEvent(), event.type == .keyDown, event.modifierFlags.contains(.command),
              [.upArrow, .downArrow].contains(event.specialKey),
              let text = (NSApp.keyWindow ?? window)?.firstResponder as? NSTextView, text.isEditable
        else { return nil }
        return text
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if [#selector(goUp(_:)), #selector(openSelected(_:))].contains(item.action), textWithTheKey != nil { return true }
        if item.action == #selector(extractToFolder(_:)) {
            item.title = fill(L("Extract to \"%@/\""), displayName(browser.folderName))
        } else if item.action == #selector(togglePreview(_:)) {
            item.title = isPreviewOpen ? L("Close Quick Look") : L("Quick Look")
        } else if item.action == #selector(toggleColumn(_:)), let key = (item.representedObject as? String).flatMap(SortKey.init) {
            item.state = list.isHidden(key) ? .off : .on
            // A list without names is of no use.
            return key != .name
        }
        return canDo(item.action)
    }

    @objc func goBack(_ sender: Any?) { browser.goBack() }
    @objc func goForward(_ sender: Any?) { browser.goForward() }

    @objc func goUp(_ sender: Any?) {
        if let text = textWithTheKey { return text.moveToBeginningOfDocument(sender) }
        guard let left = browser.goUp() else { return }
        list.reloadIfNeeded()
        list.select([left])
        if list.view.selectedRow >= 0 { list.view.scrollRowToVisible(list.view.selectedRow) }
    }

    @objc private func doubleClicked() {
        // Not in the header, or below the rows.
        if list.view.clickedRow >= 0 { openSelected(nil) }
    }

    @objc func openSelected(_ sender: Any?) {
        if let text = textWithTheKey { return text.moveToEndOfDocument(sender) }
        guard list.selectedCount == 1, let node = list.focused else { return }
        if node.isFolder { browser.enter(node) } else { browser.open(node) }
    }

    @objc func find(_ sender: Any?) { search.beginSearchInteraction() }
    @objc func loadAgain(_ sender: Any?) { if canDo(#selector(loadAgain(_:))) { browser.load() } }
    @objc func addToArchive(_ sender: Any?) { if let window, window.attachedSheet == nil { add(window) } }
    @objc func testArchive(_ sender: Any?) {
        if browser.isUsable { queue.add(browser.test, known: browser.passwords) }
    }

    @objc func toggleColumn(_ sender: NSMenuItem) {
        if let key = (sender.representedObject as? String).flatMap(SortKey.init) { list.toggle(key) }
    }

    @objc func extractHere(_ sender: Any?) { extractSelected { .here } }
    @objc func extractToFolder(_ sender: Any?) { extractSelected { .toFolder } }

    @objc func extractToOther(_ sender: Any?) {
        guard browser.isUsable, !browser.isClosed, let window, window.attachedSheet == nil else { return }
        let nodes = list.selection
        Task {
            // What is selected now, whatever happens while the sheet is open.
            guard let work = await browser.extraction(of: nodes, to: .here) else { return }
            let form = await ExtractForm.make(for: [browser.archive], engine: engine, defaults: defaults)
            // Without its window, the sheet would be a window of its own.
            guard !browser.isClosed else { return }
            let isAgreed = await runExtractSheet(form, title: extractTitle(nodes), over: window) { [browser] in
                guard let browser, !browser.isUsable else { return nil }
                return browser.trouble.map(troubleText) ?? L("Nothing can be extracted from this archive now.")
            }
            guard isAgreed else { return }
            form.save()
            queue.add(work.with(target: .custom(form.target), password: form.password), known: browser.passwords, existing: form.existing.choice)
        }
    }

    private func extractTitle(_ nodes: [EntryNode]) -> String {
        switch nodes.count {
        case 0: return fill(L("Extract \"%@\""), displayName(browser.archive.lastPathComponent))
        case 1: return fill(L("Extract \"%@\""), nodes[0].displayName)
        default: return fill(L("Extract %@ Selected Items"), nodes.count.formatted())
        }
    }

    /// Everything if nothing is selected.
    private func extractSelected(_ target: @escaping @MainActor () async -> ExtractTarget?) {
        guard browser.isUsable, window?.attachedSheet == nil else { return }
        let nodes = list.selection
        Task {
            guard let target = await target(), let work = await browser.extraction(of: nodes, to: target) else { return }
            queue.add(work, known: browser.passwords)
        }
    }

    private func showUnsafe() {
        guard let window, window.attachedSheet == nil else { return }
        var names = browser.unsafePaths.map(displayName)
        if browser.unsafeCount > names.count { names.append(fill(L("and %@ more"), (browser.unsafeCount - names.count).formatted())) }
        Task {
            _ = await ask(Question(title: unsafeText(browser.unsafeCount),
                                   text: L("Such an item would be written outside of the folder that you extract to."),
                                   details: names, buttons: [L("OK")]), over: window)
        }
    }

    // ---- Search ----

    func controlTextDidChange(_ notification: Notification) { browser.search(search.searchField.stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard [#selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertNewline(_:))].contains(command) else { return false }
        window?.makeFirstResponder(list.view)
        if list.view.selectedRow < 0, list.view.numberOfRows > 0 { list.view.selectRowIndexes([0], byExtendingSelection: false) }
        return true
    }

    // ---- Toolbar and menus ----

    private static let ids = ["navigation", "extract", "add", "test", "search"].map { NSToolbarItem.Identifier($0) }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.ids[0], .flexibleSpace] + Self.ids[1...]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id.rawValue {
        case "navigation": return navigation
        case "extract": return extract
        case "search": return search
        case "add": return button(id, L("New Archive"), "plus", L("Choose files and put them into a new archive"), #selector(addToArchive(_:)))
        case "test": return button(id, L("Test"), "checkmark.seal", L("Check the archive for damage"), #selector(testArchive(_:)))
        default: return nil
        }
    }

    private func image(_ symbol: String, _ text: String) -> NSImage {
        NSImage(systemSymbolName: symbol, accessibilityDescription: text) ?? NSImage()
    }

    private func button(_ id: NSToolbarItem.Identifier, _ label: String, _ symbol: String, _ help: String, _ action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.toolTip = help
        item.image = image(symbol, label)
        item.isBordered = true
        item.target = self
        item.action = action
        item.autovalidates = false
        buttons.append(item)
        return item
    }

    private func makeNavigation() -> NSToolbarItemGroup {
        let group = NSToolbarItemGroup(itemIdentifier: Self.ids[0], images: [image("chevron.left", L("Back")), image("chevron.right", L("Forward"))],
                                       selectionMode: .momentary, labels: [L("Back"), L("Forward")], target: self, action: #selector(navigate(_:)))
        group.label = L("Back and Forward")
        group.isNavigational = true
        group.controlRepresentation = .expanded
        group.autovalidates = false
        group.subitems.forEach { $0.autovalidates = false }
        group.subitems[0].toolTip = L("Show the folder before")
        group.subitems[1].toolTip = L("Show the next folder")
        return group
    }

    @objc private func navigate(_ sender: NSToolbarItemGroup) {
        if sender.selectedIndex == 0 { browser.goBack() } else { browser.goForward() }
    }

    private func makeExtract() -> NSMenuToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: Self.ids[1])
        item.label = L("Extract")
        item.title = L("Extract")
        item.toolTip = L("Extract the selected items, or everything")
        item.image = image("tray.and.arrow.down", L("Extract"))
        item.autovalidates = false
        item.menu = makeExtractMenu()
        return item
    }

    private func makeExtractMenu() -> NSMenu {
        let menu = NSMenu(title: L("Extract"))
        // Says what the commands are about.
        let about = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        about.tag = 1
        menu.items = [about] + extractItems()
        menu.items.forEach { if $0.action != nil { $0.target = self } }
        menu.delegate = self
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === contextMenu {
            // It only has what can be done with the row, and the separator only between two groups.
            for item in menu.items where !item.isSeparatorItem { item.isHidden = !canDo(item.action) }
            let groups = menu.items.split(whereSeparator: \.isSeparatorItem).filter { $0.contains { !$0.isHidden } }
            menu.items.filter(\.isSeparatorItem).forEach { $0.isHidden = groups.count < 2 }
            return
        }
        let count = list.selectedCount
        menu.item(withTag: 1)?.title = count == 0 ? L("Everything") : count == 1 ? L("1 Selected Item") : fill(L("%@ Selected Items"), count.formatted())
    }

    private func makeSearch() -> NSSearchToolbarItem {
        let item = NSSearchToolbarItem(itemIdentifier: Self.ids[4])
        item.label = L("Search")
        item.searchField.placeholderString = L("Search")
        item.searchField.delegate = self
        item.searchField.setAccessibilityLabel(L("Search the whole archive"))
        item.autovalidates = false
        return item
    }

    private func updateButtons() {
        navigation.subitems[0].isEnabled = canDo(#selector(goBack(_:)))
        navigation.subitems[1].isEnabled = canDo(#selector(goForward(_:)))
        extract.isEnabled = canDo(#selector(extractHere(_:)))
        // Not with a sheet, as it would lose the keyboard. The sheet takes all clicks and keys anyway.
        search.searchField.isEnabled = browser.state == .open
        buttons.forEach { $0.isEnabled = canDo($0.action) }
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.items = [NSMenuItem(title: L("Open"), action: #selector(openSelected(_:)), keyEquivalent: ""),
                      NSMenuItem(title: L("Quick Look"), action: #selector(togglePreview(_:)), keyEquivalent: ""), .separator()] + extractItems()
        menu.items.forEach { if $0.action != nil { $0.target = self } }
        menu.delegate = self
        return menu
    }
}

@MainActor func unsafeText(_ count: Int) -> String {
    count == 1 ? L("1 item has an unsafe path. For safety, nothing can be extracted from this archive.")
        : fill(L("%@ items have unsafe paths. For safety, nothing can be extracted from this archive."), count.formatted())
}

@MainActor var copyNoteText: String {
    L("The opened file is a temporary copy. Changes are not saved into the archive. To keep the file, save it in another place.") + " "
        + fill(L("The copy stays in the temporary folder of your user, without encryption, for about %@ days. RustyRAR removes it the next time that it starts after that."),
               "\(TemporaryFolders.stayDays)")
}

private func troubleText(_ trouble: ArchiveBrowser.Trouble) -> String {
    switch trouble {
    case .changed: return L("This archive has changed since it was opened.")
    case .missing: return L("This archive was moved or deleted, or its disk is not connected.")
    }
}

@MainActor final class SelectedCount: ObservableObject {
    @Published var value = 0
}

// ---- Around the list ----

/// Messages above the list, which stay until they are dealt with.
struct ArchiveNotices: View {
    @ObservedObject var browser: ArchiveBrowser
    let loadAgain: () -> Void
    let showUnsafe: () -> Void
    /// What the notices need at the width that they have.
    let onHeight: (CGFloat) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if browser.state == .open {
                if let trouble = browser.trouble {
                    notice("exclamationmark.triangle", troubleText(trouble)) {
                        Button(trouble == .changed ? L("Load Again") : L("Try Again"), action: loadAgain)
                    }
                }
                if browser.unsafeCount > 0 { notice("shield", unsafeText(browser.unsafeCount)) { Button(L("Show Names…"), action: showUnsafe) } }
                ForEach(browser.unreadParts.indices, id: \.self) { index in
                    notice("info.circle", browser.unreadParts[index].text, lines: nil) { EmptyView() }
                }
                if browser.showsCopyNote {
                    notice("info.circle", copyNoteText, lines: nil) {
                        Button(L("OK")) { browser.showsCopyNote = false }
                    }
                }
                if let message = browser.message {
                    notice("exclamationmark.triangle", message) { Button(L("OK")) { browser.message = nil } }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { place in
            Color.clear.onAppear { onHeight(place.size.height) }.onChange(of: place.size.height) { onHeight($0) }
        })
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// - Parameter lines: names can be very long. Nil for a text without any.
    private func notice(_ symbol: String, _ text: String, lines: Int? = 4, @ViewBuilder button: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: symbol).foregroundColor(.secondary).frame(width: 16).accessibilityHidden(true)
                Text(verbatim: text).font(.callout).lineLimit(lines).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                // There can be several with the same title.
                button().controlSize(.small).accessibilityHint(text)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            Divider()
        }
    }
}

/// Instead of the list while there is none, and on top of an empty one.
struct ArchiveStateView: View {
    @ObservedObject var browser: ArchiveBrowser

    var body: some View {
        Group {
            switch browser.state {
            case .reading:
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(browser.isPostponed ? L("An extraction is just replacing this archive. It opens after that.") : L("Reading the archive…"))
                        .foregroundColor(.secondary).multilineTextAlignment(.center)
                }
                .accessibilityElement(children: .combine)
            case .locked:
                message("lock", L("This archive needs a password.")) { Button(L("Enter Password…")) { browser.load() } }
            case .failed(let text):
                message("exclamationmark.triangle", text) { Button(L("Try Again")) { browser.load() } }
            case .open:
                if browser.visible.isEmpty {
                    Text(browser.rows.found != nil ? L("Nothing was found.") : browser.folder == nil ? L("There is nothing to show in this archive.") : L("This folder is empty."))
                        .foregroundColor(.secondary)
                        // Clicks and drags are for the list below.
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func message(_ symbol: String, _ text: String, @ViewBuilder button: () -> some View) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 32)).foregroundColor(.secondary).accessibilityHidden(true)
            Text(verbatim: text).multilineTextAlignment(.center).lineLimit(8).truncationMode(.middle).textSelection(.enabled)
            button().keyboardShortcut(.defaultAction)
        }
        .padding(20).frame(maxWidth: 420)
    }
}

struct ArchiveStatus: View {
    @ObservedObject var browser: ArchiveBrowser
    @ObservedObject var selected: SelectedCount

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if browser.state == .open {
                    Text(verbatim: browser.status(selected: selected.value)).monospacedDigit()
                    if browser.hidesMacFiles { Text(L("Hidden Mac files are not shown")).lineLimit(1).truncationMode(.tail).layoutPriority(-1) }
                    if browser.isUpdating { ProgressView().controlSize(.mini).accessibilityLabel(L("Searching")) }
                }
                Spacer()
                if let activity = browser.activities.last {
                    Text(verbatim: fill(L("Extracting \"%@\""), activity.name)).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220, alignment: .trailing)
                    bar(activity).frame(width: 90).accessibilityLabel(fill(L("Extracting \"%@\""), activity.name))
                    CancelButton(label: L("Cancel")) { browser.stopCopies() }
                }
            }
            .font(.callout).foregroundColor(.secondary)
            .padding(.horizontal, 12)
            .frame(height: 26)
        }
    }

    @ViewBuilder private func bar(_ activity: ArchiveBrowser.Activity) -> some View {
        if let percent = activity.percent {
            ProgressView(value: percent, total: 100).controlSize(.small)
        } else {
            ProgressView().progressViewStyle(.linear).controlSize(.small)
        }
    }
}
