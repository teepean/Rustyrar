import AppKit
import FinderShared
import Quartz
import SwiftUI
import XCTest
@testable import RustyRAR
@testable import RustyRARKit

/// Then everything takes many times longer.
private let hasThreadSanitizer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__tsan_init") != nil
/// The computers of GitHub are slower, and other work runs on them.
private let patience = ProcessInfo.processInfo.environment["CI"] == nil ? 1 : 5

/// Lists what it is given, and knows nothing else.
private final class ListEngine: ArchiveEngine, @unchecked Sendable {
    var onList: @Sendable () throws -> ArchiveListing
    /// Writes the entry into the folder.
    var onEntry: (@Sendable (String, URL) throws -> ExtractedEntry)?
    init(_ onList: @escaping @Sendable () throws -> ArchiveListing) { self.onList = onList }

    func list(_ path: URL, password: String?) async throws -> ArchiveListing { try onList() }
    func destination(of path: URL, target: ExtractTarget) throws -> URL { try RustEngine().destination(of: path, target: target) }

    private var no: EngineError { EngineError(code: "cancelled", message: "") }
    func extract(_ request: ExtractRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void,
                 conflict: @escaping @Sendable (URL) -> ConflictChoice, replace: (@Sendable (URL) -> Bool)?) async throws -> OperationSummary { throw no }
    func create(_ request: CreateRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> OperationSummary { throw no }
    func test(_ path: URL, password: String?, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> TestSummary { throw no }
    func extractEntry(_ path: URL, entry: String, password: String?, to dir: URL, job: EngineJob,
                      progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> ExtractedEntry {
        guard let onEntry else { throw no }
        return try onEntry(entry, dir)
    }
    func checksum(_ paths: [URL], kinds: [ChecksumKind], job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> [FileChecksums] { throw no }
    func sevenZDefaults(level: CompressionLevel, totalBytes: UInt64) throws -> SevenZAdvanced { throw no }
}

/// Replaces everything, one file at a time.
@MainActor private final class ReplacingUser: JobPrompter {
    var asked: [String] = []
    var onConflict: (String) -> Void = { _ in }

    func conflict(_ file: URL, refusal: NeededArchives.Refusal?) async -> (ConflictChoice, applyToAll: Bool) {
        asked.append(file.lastPathComponent)
        onConflict(file.lastPathComponent)
        return (.replace, false)
    }
    func password(for archive: URL, _ refused: RefusedPasswords) async -> String? { nil }
    func destination(insteadOf: URL, reason: String) async -> URL? { nil }
    func confirmLarge(_ warning: ExtractWarning) async -> Bool { false }
}

/// A mistake fails the test then, and does not stop all of them.
@MainActor private func waitHere(while isTrue: @autoclosure () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    let end = ContinuousClock.now + .seconds(30)
    while isTrue() {
        guard .now < end else {
            XCTFail("It did not end.", file: file, line: line)
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// The window itself, which never gets on the screen here.
@MainActor final class ArchiveWindowTests: XCTestCase {
    private var folder: URL!
    private var archive: URL!
    private var defaults: UserDefaults!
    private var controller: ArchiveWindowController!
    private var queue: JobQueue!
    private var dropped: [[URL]] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        folder = URL(exactPath: NSTemporaryDirectory()).appending(exactName: "RustyRARTests-\(UUID().uuidString)")
        XCTAssertEqual(mkdir(folder.exactPath, 0o700), 0)
        archive = folder.appending(exactName: "holiday.zip")
        XCTAssertTrue(FileManager.default.createFile(atPath: archive.exactPath, contents: Data("x".utf8)))
        defaults = MemoryDefaults()
        dropped = []
    }

    override func tearDown() async throws {
        XCTAssertFalse(NSApp.windows.contains(where: \.isVisible), "a test has shown a window")
        controller?.window?.close()
        controller = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func item(_ path: String, _ size: UInt64 = 0, dir: Bool = false, modified: String? = "2026-12-10 09:30:00") -> ArchiveEntry {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return ArchiveEntry(path: path, name: name, parent: "", isDir: dir, size: size, compressedSize: size / 2, ratio: 50, modified: modified,
                            method: "Deflated", crc32: 907060870)
    }

    private func listing(_ entries: [ArchiveEntry]) -> ArchiveListing {
        ArchiveListing(archivePath: archive, format: .zip, formatLabel: "ZIP", archiveSize: 1, volumeCount: 1, totalUncompressed: 0, totalCompressed: 0,
                       entryCount: entries.count, folderCount: 0, hasEncryptedEntries: false, entries: entries)
    }

    private func open(_ listing: @escaping @Sendable () throws -> ArchiveListing) async throws {
        let engine = ListEngine(listing)
        queue = JobQueue(engine: engine)
        controller = ArchiveWindowController(archive: archive, engine: engine, temporary: TemporaryFolders(in: folder), queue: queue, defaults: defaults,
                                             drop: { [unowned self] files, _ in dropped.append(files) }, add: { _ in })
        try await settle()
    }

    private func settle() async throws {
        try await waitHere(while: controller.browser.state == .reading || controller.browser.isUpdating)
        for _ in 1...3 { try await Task.sleep(for: .milliseconds(5)) }
    }

    private var list: NSOutlineView { controller.list.view }
    private var rows: [String] { (0..<list.numberOfRows).compactMap { (list.item(atRow: $0) as? EntryNode)?.name } }

    private func press(_ key: String, _ modifiers: NSEvent.ModifierFlags = []) throws {
        list.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)))
    }

    private var holiday: [ArchiveEntry] {
        var link = item("latest")
        link.linkKind = .symbolic
        link.linkTarget = "Photos/beach.jpg"
        var unknown = item("log.gz")
        unknown.sizeUnknown = true
        return [item("Photos", dir: true, modified: "2026-12-12 18:00:00"), item("Photos/beach.jpg", 2_400_000), item("Photos/2025/snow.png", 1_200_000),
                item("notes.txt", 4096), link, unknown, item("budget 2026.xlsx", 88_000, modified: nil), item("bad\nname\u{202E}gpj.exe", 12)]
    }

    // ---- Tests ----

    func testBrowsing() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        XCTAssertEqual(rows.first, "Photos")
        XCTAssertEqual(rows.count, 6)
        // In place, and still open after sorting.
        let photos = try XCTUnwrap(list.item(atRow: 0))
        list.expandItem(photos)
        XCTAssertEqual(Array(rows.prefix(3)), ["Photos", "2025", "beach.jpg"])
        list.selectRowIndexes([2], byExtendingSelection: false)
        controller.browser.sort(by: .size, ascending: true)
        try await settle()
        XCTAssertTrue(list.isItemExpanded(photos))
        XCTAssertEqual(controller.list.selection.map(\.name), ["beach.jpg"])

        list.selectRowIndexes([0], byExtendingSelection: false)
        try press("\r")
        try await settle()
        XCTAssertEqual(rows, ["2025", "beach.jpg"])
        XCTAssertEqual(controller.window?.subtitle, "Photos")
        XCTAssertTrue(controller.canDo(#selector(ArchiveWindowController.goBack(_:))))
        controller.goUp(nil)
        try await settle()
        // The folder that was left is selected.
        XCTAssertEqual(controller.list.selection.map(\.name), ["Photos"])
        controller.browser.search("o")
        try await settle()
        XCTAssertEqual(Set(rows), ["Photos", "notes.txt", "log.gz", "snow.png"])
        XCTAssertFalse(list.isExpandable(try XCTUnwrap(list.item(atRow: 0))))
        XCTAssertEqual(controller.window?.title, "holiday.zip")
        XCTAssertEqual(controller.window?.representedURL, archive)
    }

    func testCommandsAndMenus() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        let menu = makeMainMenu(recent: RecentMenu { [] })
        func all(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(all) ?? []) } }
        func item(_ action: Selector) throws -> NSMenuItem { try XCTUnwrap(all(menu).first { $0.action == action }, "\(action)") }
        // Everything in the toolbar is in the menu bar too.
        let toolbar = try XCTUnwrap(controller.window?.toolbar)
        for button in toolbar.items { if let action = button.action, button.itemIdentifier.rawValue != "navigation" { _ = try item(action) } }
        for action in [#selector(ArchiveWindowController.extractHere(_:)), #selector(ArchiveWindowController.extractToFolder(_:)),
                       #selector(ArchiveWindowController.extractToOther(_:)), #selector(ArchiveWindowController.testArchive(_:)),
                       #selector(ArchiveWindowController.find(_:))] {
            XCTAssertTrue(controller.validateMenuItem(try item(action)))
        }
        XCTAssertEqual(try item(#selector(ArchiveWindowController.extractToFolder(_:))).title, "Extract to \"holiday/\"")
        XCTAssertFalse(controller.validateMenuItem(try item(#selector(ArchiveWindowController.goBack(_:)))))
        XCTAssertFalse(controller.validateMenuItem(try item(#selector(ArchiveWindowController.openSelected(_:)))))
        let keys = all(menu).filter { !$0.keyEquivalent.isEmpty }
            .map { "\($0.keyEquivalentModifierMask.rawValue) " + $0.keyEquivalent }
        XCTAssertEqual(Set(keys).count, keys.count, "a key is used twice")

        unlink(archive.exactPath)
        try await waitHere(while: controller.browser.trouble == nil)
        try await settle()
        XCTAssertFalse(controller.validateMenuItem(try item(#selector(ArchiveWindowController.extractHere(_:)))))
        XCTAssertEqual(toolbar.items.first { $0.itemIdentifier.rawValue == "test" }?.isEnabled, false)
    }

    /// The menu bar asks the archive window also while its sheet is in front.
    func testNothingCanBeDoneBehindASheet() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        list.selectRowIndexes([try XCTUnwrap(rows.firstIndex(of: "notes.txt"))], byExtendingSelection: false)
        try await settle()
        let actions = [#selector(ArchiveWindowController.extractHere(_:)), #selector(ArchiveWindowController.extractToOther(_:)),
                       #selector(ArchiveWindowController.testArchive(_:)), #selector(ArchiveWindowController.addToArchive(_:)),
                       #selector(ArchiveWindowController.find(_:)), #selector(ArchiveWindowController.loadAgain(_:)),
                       #selector(ArchiveWindowController.openSelected(_:)), #selector(ArchiveWindowController.toggleColumn(_:))]
        func buttons() -> [Bool] { (controller.window?.toolbar?.items ?? []).filter { ["extract", "add", "test"].contains($0.itemIdentifier.rawValue) }.map(\.isEnabled) }
        for action in actions { XCTAssertTrue(controller.canDo(action), "\(action)") }
        XCTAssertEqual(buttons(), [true, true, true])
        controller.windowWillBeginSheet(Notification(name: NSWindow.willBeginSheetNotification))
        for action in actions { XCTAssertFalse(controller.canDo(action), "\(action)") }
        XCTAssertEqual(buttons(), [false, false, false])
        controller.windowDidEndSheet(Notification(name: NSWindow.didEndSheetNotification))
        for action in actions { XCTAssertTrue(controller.canDo(action), "\(action)") }
        XCTAssertEqual(buttons(), [true, true, true])
    }

    private func searchField() throws -> NSSearchField {
        try XCTUnwrap(controller.window?.toolbar?.items.compactMap { $0 as? NSSearchToolbarItem }.first?.searchField)
    }

    func testASheetLeavesTheKeyboardInTheSearchField() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        let window = try XCTUnwrap(controller.window), field = try searchField()
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertNotNil(field.currentEditor())
        controller.windowWillBeginSheet(Notification(name: NSWindow.willBeginSheetNotification))
        XCTAssertNotNil(field.currentEditor())
        XCTAssertTrue(window.firstResponder === field.currentEditor())
        XCTAssertFalse(controller.canDo(#selector(ArchiveWindowController.find(_:))))
        controller.windowDidEndSheet(Notification(name: NSWindow.didEndSheetNotification))
        XCTAssertNotNil(field.currentEditor())
        XCTAssertTrue(window.firstResponder === field.currentEditor())
    }

    /// A window with a sheet, without showing one.
    private final class WindowWithSheet: NSWindow {
        static let sheet = NSWindow()
        override var attachedSheet: NSWindow? { Self.sheet }
    }

    /// The second one can begin before the end of the first is told.
    func testASecondSheet() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        let window = try XCTUnwrap(controller.window)
        controller.windowWillBeginSheet(Notification(name: NSWindow.willBeginSheetNotification))
        controller.windowWillBeginSheet(Notification(name: NSWindow.willBeginSheetNotification))
        let usual: AnyClass = try XCTUnwrap(object_getClass(window))
        object_setClass(window, WindowWithSheet.self)
        controller.windowDidEndSheet(Notification(name: NSWindow.didEndSheetNotification))
        XCTAssertFalse(controller.canDo(#selector(ArchiveWindowController.testArchive(_:))))
        object_setClass(window, usual)
        controller.windowDidEndSheet(Notification(name: NSWindow.didEndSheetNotification))
        XCTAssertTrue(controller.canDo(#selector(ArchiveWindowController.testArchive(_:))))
    }

    /// Command-Up and Command-Down are in the menu bar, but also move the cursor in a text.
    func testKeysOfTheTextWhileSearching() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        let window = try XCTUnwrap(controller.window), field = try searchField(), go = #selector(ArchiveWindowController.goUp(_:))
        let photos = try XCTUnwrap(list.item(atRow: 0) as? EntryNode)
        controller.browser.enter(photos)
        try await settle()
        list.selectRowIndexes([0], byExtendingSelection: false)
        let folder = controller.browser.folder
        XCTAssertTrue(folder === photos)
        let bar = makeMainMenu(recent: RecentMenu { [] })
        func item(_ action: Selector) throws -> NSMenuItem { try XCTUnwrap(bar.items.compactMap { $0.submenu }.flatMap(\.items).first { $0.action == action }) }
        func key(_ item: NSMenuItem) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .function, .numericPad], timestamp: 0, windowNumber: 0, context: nil,
                             characters: item.keyEquivalent, charactersIgnoringModifiers: item.keyEquivalent, isARepeat: false, keyCode: 0)
        }
        let up = try item(go), down = try item(#selector(ArchiveWindowController.openSelected(_:)))
        field.stringValue = "photo"
        XCTAssertTrue(window.makeFirstResponder(field))
        let text = try XCTUnwrap(field.currentEditor())
        text.selectedRange = NSRange(location: 2, length: 0)
        controller.currentEvent = { key(up) }
        XCTAssertTrue(controller.validateMenuItem(up))
        controller.goUp(up)
        XCTAssertEqual(text.selectedRange.location, 0)
        controller.currentEvent = { key(down) }
        XCTAssertTrue(controller.validateMenuItem(down))
        controller.openSelected(down)
        XCTAssertEqual(text.selectedRange.location, 5)
        // Also if the command could not be used, as a dimmed one would keep the key.
        list.deselectAll(nil)
        XCTAssertTrue(controller.validateMenuItem(down))
        XCTAssertTrue(controller.browser.folder === folder)
        // With the mouse it is the command, and so is the key in the list.
        controller.currentEvent = { nil }
        XCTAssertFalse(controller.validateMenuItem(down))
        XCTAssertTrue(window.makeFirstResponder(list))
        controller.currentEvent = { key(up) }
        controller.goUp(up)
        XCTAssertNil(controller.browser.folder)
    }

    /// For Open Recent.
    func testWhenAnArchiveHasOpened() async throws {
        final class Counter { var count = 0 }
        let opened = Counter()
        final class Archive: @unchecked Sendable { var error: EngineError? }
        let holiday = holiday, listing = listing(holiday), archive = Archive()
        archive.error = EngineError(code: "damaged", message: "")
        try await open { if let error = archive.error { throw error } else { return listing } }
        controller.onOpened = { opened.count += 1 }
        XCTAssertFalse(controller.hasOpened)
        controller.browser.load()
        try await settle()
        XCTAssertEqual(opened.count, 0)
        archive.error = nil
        controller.browser.load()
        try await settle()
        XCTAssertEqual(opened.count, 1)
        XCTAssertTrue(controller.hasOpened)
        controller.browser.load()
        try await settle()
        XCTAssertEqual(opened.count, 1)
        controller.window?.close()

        // The question for its password is enough, whatever the answer is.
        archive.error = EngineError(code: "invalid_password", message: "")
        var asked = 0
        controller = ArchiveWindowController(archive: self.archive, engine: ListEngine { throw archive.error! }, temporary: TemporaryFolders(in: folder), queue: queue,
                                             defaults: defaults, drop: { _, _ in }, add: { _ in })
        controller.askUser = { _, _ in asked += 1; return nil }
        controller.onOpened = { opened.count += 1 }
        try await settle()
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(controller.browser.state, .locked)
        XCTAssertEqual(opened.count, 2)
    }

    func testTheContextMenuOnlyHasWhatCanBeDone() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        let menu = try XCTUnwrap(list.menu)
        func titles() -> [String] {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.items.forEach { if !$0.isSeparatorItem { _ = controller.validateMenuItem($0) } }
            return menu.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "-" : $0.title }
        }
        let extract = ["Extract Here", "Extract to \"holiday/\"", "Extract Files…"]
        list.selectRowIndexes([try XCTUnwrap(rows.firstIndex(of: "notes.txt"))], byExtendingSelection: false)
        XCTAssertEqual(titles(), ["Open", "Quick Look", "-"] + extract)
        list.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(titles(), ["Open", "-"] + extract)
        list.selectRowIndexes([0, 1], byExtendingSelection: false)
        XCTAssertEqual(titles(), extract)
        // Folders can still be looked into when the archive is gone.
        unlink(archive.exactPath)
        try await waitHere(while: controller.browser.trouble == nil)
        list.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(titles(), ["Open"])
    }

    /// All of them, with a file that could run something. Nothing is opened here: the window has other closures for that.
    func testEachWayToOpenAsksFirst() async throws {
        let listing = listing([item("install.command", 5), item("notes.txt", 5)]), engine = ListEngine { listing }
        engine.onEntry = { name, folder in
            let file = folder.appending(exactName: name)
            FileManager.default.createFile(atPath: file.exactPath, contents: Data("x".utf8))
            chmod(file.exactPath, 0o755)
            return ExtractedEntry(path: file)
        }
        queue = JobQueue(engine: engine)
        controller = ArchiveWindowController(archive: archive, engine: engine, temporary: TemporaryFolders(in: folder), queue: queue, defaults: defaults, drop: { _, _ in }, add: { _ in })
        var questions: [Question] = [], opened: [String] = [], shown: [String] = [], button: Int?
        controller.askUser = { question, _ in
            questions.append(question)
            return button.map { Answer(button: $0, password: "", isChecked: false) }
        }
        controller.openFile = { opened.append($0.lastPathComponent); return true }
        controller.showFile = { shown.append($0.lastPathComponent) }
        try await settle()
        func select(_ name: String) throws { list.selectRowIndexes([try XCTUnwrap(rows.firstIndex(of: name))], byExtendingSelection: false) }
        try select("install.command")
        let bar = makeMainMenu(recent: RecentMenu { [] })
        let inBar = try XCTUnwrap(bar.items[1].submenu?.items.first { $0.title == "Open Selected Item" }), inContext = try XCTUnwrap(list.menu?.items.first { $0.title == "Open" })
        XCTAssertEqual(inBar.action, inContext.action)
        XCTAssertEqual(list.doubleAction.map(NSStringFromSelector), "doubleClicked")
        let ways: [() throws -> Void] = [{ try self.press("\r") }, { _ = self.controller.perform(inBar.action!, with: nil) }, { _ = self.controller.perform(inContext.action!, with: inContext) }]
        for (count, way) in ways.enumerated() {
            try way()
            try await waitHere(while: questions.count <= count)
            try await settle()
        }
        XCTAssertEqual(opened + shown, [])
        let question = try XCTUnwrap(questions.first)
        XCTAssertEqual(question.title, "Do you want to open \"install.command\"?")
        XCTAssertEqual(question.buttons, ["Open Anyway", "Show in Finder"])
        XCTAssertEqual(question.cancel, "Cancel")
        XCTAssertFalse(question.hasDefault)
        for (number, count) in [(1, 4), (0, 5)] {
            button = number
            try press("\r")
            try await waitHere(while: questions.count < count || opened.count + shown.count < count - 3)
        }
        XCTAssertEqual(shown, ["install.command"])
        XCTAssertEqual(opened, ["install.command"])
        try select("notes.txt")
        try press("\r")
        try await waitHere(while: opened.count < 2)
        XCTAssertEqual(questions.count, 5)
        try await settle()
    }

    /// Nothing is left out silently.
    func testWhatTheWindowSaysAboutTheArchive() async throws {
        var listing = listing(holiday + [item("__MACOSX/._notes.txt", 4)])
        listing.formatLabel = "ISO • without its UDF part • without its Rock Ridge part"
        let ready = listing
        try await open { ready }
        let window = try XCTUnwrap(controller.window)
        func height() async throws -> CGFloat {
            window.layoutIfNeeded()
            try await settle()
            window.layoutIfNeeded()
            return window.contentLayoutRect.height - controller.list.scroll.frame.height
        }
        let two = try await height()
        controller.window?.close()
        listing.formatLabel = "ISO"
        let whole = listing
        try await open { whole }
        let none = try await height()
        XCTAssertGreaterThan(two, none + 40)
        for part in [UnreadPart.udf, .rockRidge, .other] { XCTAssertTrue(part.text.contains("disk image"), part.text) }
        XCTAssertTrue(copyNoteText.contains("3 days"))
    }

    /// With the keyboard alone, and also for a message that came later.
    /// Follows the key loop from the list. The Mac's setting for Tab to buttons can't be turned on here, so that they also get the
    /// keyboard has to be tried by hand.
    func testTheKeyLoopHasTheButtonsOfAMessage() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.initialFirstResponder === list)
        // Then macOS makes the loop again after changes, but only for a window on the screen. So it is asked to below.
        XCTAssertTrue(window.autorecalculatesKeyViewLoop)
        /// How many views inside of the messages are in the loop.
        func stops() async throws -> Int {
            for _ in 1...5 {
                try await Task.sleep(for: .milliseconds(20))
                window.layoutIfNeeded()
            }
            window.recalculateKeyViewLoop()
            var view = list.nextKeyView, seen = 0, count = 0
            while let next = view, next !== list {
                seen += 1
                guard seen < 1000 else { XCTFail("it does not come back to the list"); break }
                var above = next.superview
                while let here = above, !(here is NSHostingView<ArchiveNotices>) { above = here.superview }
                if above != nil { count += 1 }
                view = next.nextKeyView
            }
            XCTAssertTrue(view === list)
            return count
        }
        let none = try await stops()
        XCTAssertEqual(none, 0)
        controller.browser.message = "short"
        let one = try await stops()
        XCTAssertGreaterThan(one, none)
        controller.browser.showsCopyNote = true
        let two = try await stops()
        XCTAssertGreaterThan(two, one)
    }

    func testEachControlHasALabel() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        controller.browser.message = "short"
        controller.browser.showsCopyNote = true
        try await settle()
        let window = try XCTUnwrap(controller.window)
        _ = try checkedControls(in: window, atLeast: 2)
        // The buttons of the toolbar are not in the content.
        for item in window.toolbar?.items ?? [] where item.itemIdentifier != .flexibleSpace { XCTAssertFalse(item.label.isEmpty) }
        XCTAssertEqual(list.accessibilityLabel(), "Contents of the archive")
        let welcome = WelcomeWindow(open: {}, drop: { _ in }).makeWindow()
        welcome.setContentSize(welcome.contentView!.fittingSize)
        welcome.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(try checkedControls(in: welcome, atLeast: 1).first?.label, "Open…")
    }

    func testColumnsAreRemembered() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        XCTAssertTrue(controller.list.isHidden(.crc))
        controller.list.toggle(.crc)
        list.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        try await settle()
        controller.window?.close()
        try await open { listing }
        XCTAssertFalse(controller.list.isHidden(.crc))
        XCTAssertEqual(list.sortDescriptors.first?.key, "size")
        XCTAssertEqual(controller.browser.order, .init(key: .size, ascending: false))
        XCTAssertEqual(Array(rows.prefix(2)), ["Photos", "budget 2026.xlsx"])
    }

    func testRowsAreReadAloud() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        let row = try XCTUnwrap(rows.firstIndex(of: "notes.txt"))
        let cell = try XCTUnwrap(list.view(atColumn: 0, row: row, makeIfNecessary: true))
        let spoken = try XCTUnwrap(cell.accessibilityLabel())
        XCTAssertTrue(spoken.hasPrefix("notes.txt, ") && spoken.hasSuffix(sizeText(4096)), spoken)
        for item in controller.window?.toolbar?.items ?? [] where item.itemIdentifier != .flexibleSpace { XCTAssertFalse(item.label.isEmpty) }
    }

    func testUnsafePaths() async throws {
        var listing = listing(holiday)
        listing.unsafeEntries = ["../../x"]
        listing.unsafeEntryCount = 3
        let unsafe = listing
        try await open { unsafe }
        let row = try XCTUnwrap(rows.firstIndex(of: "notes.txt"))
        list.selectRowIndexes([row], byExtendingSelection: false)
        for action in [#selector(ArchiveWindowController.extractHere(_:)), #selector(ArchiveWindowController.extractToFolder(_:)),
                       #selector(ArchiveWindowController.extractToOther(_:)), #selector(ArchiveWindowController.testArchive(_:)),
                       #selector(ArchiveWindowController.openSelected(_:)), #selector(ArchiveWindowController.togglePreview(_:))] {
            XCTAssertFalse(controller.canDo(action), "\(action)")
        }
        for id in ["extract", "test"] {
            XCTAssertEqual(controller.window?.toolbar?.items.first { $0.itemIdentifier.rawValue == id }?.isEnabled, false, id)
        }
        XCTAssertNil(controller.list.outlineView(list, pasteboardWriterForItem: list.item(atRow: row)!))
        // Return and a double-click do nothing either.
        try press("\r")
        controller.extractHere(nil)
        controller.testArchive(nil)
        try await settle()
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertTrue(controller.browser.activities.isEmpty)
        // Folders open as always.
        list.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertTrue(controller.canDo(#selector(ArchiveWindowController.openSelected(_:))))
        XCTAssertEqual(unsafeText(1), "1 item has an unsafe path. For safety, nothing can be extracted from this archive.")
        XCTAssertEqual(unsafeText(3), "3 items have unsafe paths. For safety, nothing can be extracted from this archive.")
    }

    /// The panel outlives the window, and does not keep it.
    func testThePanelForgetsAClosedWindow() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        let panel = try XCTUnwrap(QLPreviewPanel.shared())
        panel.dataSource = controller
        panel.delegate = controller
        controller.window?.close()
        XCTAssertNil(panel.dataSource)
        XCTAssertNil(panel.delegate)
        XCTAssertFalse(panel.isVisible)
    }

    func testDragging() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        list.expandItem(list.item(atRow: 0))
        list.selectRowIndexes([0, 2, 4], byExtendingSelection: false)
        func writer(_ row: Int) -> NSPasteboardWriting? { controller.list.outlineView(list, pasteboardWriterForItem: list.item(atRow: row)!) }
        let promise = try XCTUnwrap(writer(0) as? NSFilePromiseProvider)
        XCTAssertEqual(promise.fileType, "public.folder")
        XCTAssertEqual(promise.delegate?.filePromiseProvider(promise, fileNameForType: promise.fileType), "Photos")
        // It is in the folder that is dragged too.
        XCTAssertNil(writer(2))
        XCTAssertNotNil(writer(4))
        // The engine here ends everything with "cancelled", and Finder must be told.
        let told = expectation(description: "told")
        let place = folder.appending(exactName: "Photos")
        promise.delegate?.filePromiseProvider(promise, writePromiseTo: place) { error in
            XCTAssertNotNil(error)
            told.fulfill()
        }
        await fulfillment(of: [told], timeout: 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: place.exactPath))
    }

    /// AppKit asks for every selected row.
    func testDraggingFarTooMuch() async throws {
        let entries = (0..<200_000).map { item("file \($0).txt", 1) }, listing = listing(entries)
        try await open { listing }
        list.selectAll(nil)
        try await settle()
        let start = ContinuousClock.now
        for row in 0..<20_000 { XCTAssertNil(controller.list.outlineView(list, pasteboardWriterForItem: list.item(atRow: row)!)) }
        let time = ContinuousClock.now - start
        print("LAP 20,000 of 200,000 rows refused: \(time)")
        if !hasThreadSanitizer { XCTAssertLessThan(time, .milliseconds(100) * patience) }
        XCTAssertTrue(controller.browser.message?.contains("500") ?? false)
        // Mostly it does not come so far, as the view asks once for all.
        try await settle()
        XCTAssertFalse(controller.list.view.onDrag(200_000))
        try await settle()
        XCTAssertTrue(controller.list.view.onDrag(500))

        // All but one: then each row has to be looked at.
        try await settle()
        list.deselectRow(5)
        let second = ContinuousClock.now
        let nodes = controller.list.selection
        print("LAP selection of 199,999 rows: \(ContinuousClock.now - second)")
        XCTAssertEqual(nodes.count, 199_999)
        if !hasThreadSanitizer { XCTAssertLessThan(ContinuousClock.now - second, .milliseconds(500) * patience) }
    }

    /// No work for each entry on the main thread that a user would notice.
    func testTwoHundredThousandEntries() async throws {
        let count = 200_000
        let entries = (0..<count).map { item("\($0 % 2 == 0 ? "big/" : $0 % 10 == 1 ? "a/" : "")file \($0).txt", UInt64($0)) }
        let listing = listing(entries)
        controller = nil
        var longest = Duration.zero
        // Whatever the main thread does, it shows here as a gap.
        let clock = Task { @MainActor in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2))
                longest = max(longest, .now - last)
                last = .now
            }
        }
        func lap(_ what: String, limit: Duration = .milliseconds(500), _ work: () async throws -> Void) async throws {
            longest = .zero
            try await work()
            try await Task.sleep(for: .milliseconds(20))
            print("LAP 200,000 entries, \(what): the main thread was busy for at most \(longest)")
            if !hasThreadSanitizer { XCTAssertLessThan(longest, limit * patience, what) }
        }
        try await lap("open") { try await open { listing } }
        XCTAssertEqual(list.numberOfRows, 80_002)
        try await lap("expand") { list.expandItem(list.item(atRow: 0)) }
        XCTAssertEqual(list.numberOfRows, 100_002)
        try await lap("sort") { controller.browser.sort(by: .size, ascending: false); try await settle() }
        try await lap("search") { controller.browser.search("file"); try await settle() }
        XCTAssertEqual(list.numberOfRows, count)
        try await lap("select all") { list.selectAll(nil); try await settle() }
        XCTAssertEqual(controller.list.selection.count, count)
        try await lap("end of the search") { controller.browser.search(""); try await settle() }
        // Too many for the place, so it is entered.
        try await lap("a large folder") {
            list.expandItem(controller.browser.visible.first { $0.name == "big" })
            try await settle()
        }
        XCTAssertEqual(controller.browser.folder?.name, "big")
        XCTAssertEqual(list.numberOfRows, count / 2)
        try await lap("close") { controller.window?.close(); try await Task.sleep(for: .milliseconds(50)) }
        clock.cancel()
        await clock.value
    }

    func testLongNoticesHaveRoom() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        let window = try XCTUnwrap(controller.window)
        func height() async throws -> CGFloat {
            window.layoutIfNeeded()
            try await settle()
            window.layoutIfNeeded()
            return window.contentLayoutRect.height - controller.list.scroll.frame.height
        }
        window.setContentSize(NSSize(width: 480, height: 480))
        let none = try await height()
        controller.browser.message = "short"
        let one = try await height() - none
        controller.browser.message = String(repeating: "a long text that needs more than a line ", count: 5)
        let many = try await height() - none
        XCTAssertGreaterThan(one, 20)
        XCTAssertGreaterThan(many, one + 25)
        window.setContentSize(NSSize(width: 1500, height: 480))
        let wide = try await height() - none
        XCTAssertEqual(wide, one, accuracy: 1)
        controller.browser.message = nil
        let after = try await height()
        XCTAssertEqual(after, none, accuracy: 1)
    }

    /// So no extraction replaces it.
    func testTheWindowNeedsItsArchive() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        XCTAssertTrue(queue.needed.contains(archive))
        controller.window?.close()
        XCTAssertFalse(queue.needed.contains(archive))
    }

    /// It shows why, and opens on its own.
    func testAWindowWaitsForAReplacement() async throws {
        let holiday = holiday, listing = listing(holiday), engine = ListEngine { listing }, call = UUID()
        queue = JobQueue(engine: engine)
        XCTAssertTrue(queue.needed.mayReplace(archive, call: call))
        controller = ArchiveWindowController(archive: archive, engine: engine, temporary: TemporaryFolders(in: folder), queue: queue, defaults: defaults,
                                             drop: { _, _ in }, add: { _ in })
        try await waitHere(while: !controller.browser.isPostponed)
        XCTAssertEqual(controller.browser.state, .reading)
        XCTAssertFalse(controller.canDo(#selector(ArchiveWindowController.loadAgain(_:))))
        if (try? pictureFolder()) != nil { try await savePictures(of: try XCTUnwrap(controller.window), "window-postponed") { try await Task.sleep(for: .milliseconds(50)) } }
        queue.needed.endReplacement(call: call)
        try await settle()
        XCTAssertEqual(controller.browser.state, .open)
        XCTAssertEqual(rows.first, "Photos")
    }

    /// The model has its own copies of finished jobs. Without a window, as that would open.
    func testTheQueueForgetsWhatTheModelHas() async throws {
        let queue = JobQueue(engine: RustEngine()), model = ProgressModel(queue: queue), call = UUID()
        let bad = folder.appending(exactName: "bad.zip")
        XCTAssertTrue(FileManager.default.createFile(atPath: bad.exactPath, contents: Data("bad".utf8)))
        XCTAssertTrue(queue.needed.mayReplace(archive, call: call))
        let changed = queue.add(.test(archive)), failed = queue.add(.test(bad))
        XCTAssertEqual(rename(archive.exactPath, archive.exactPath + ".old"), 0)
        XCTAssertTrue(FileManager.default.createFile(atPath: archive.exactPath, contents: Data()))
        queue.needed.endReplacement(call: call)
        try await waitHere(while: !queue.jobs.allSatisfy(\.state.isFinished))
        model.update(queue.jobs)
        for _ in 1...150 { queue.add(.test(bad)) }
        await queue.cancelAll()
        // The one that can be tried again stays until the window closes.
        XCTAssertTrue(queue.jobs.contains { $0.id == changed })
        XCTAssertFalse(queue.jobs.contains { $0.id == failed })
        model.update(queue.jobs)
        XCTAssertTrue(Set(model.session.problems.map(\.id)).isSuperset(of: [changed, failed]))
        XCTAssertTrue(model.canTryAgain)
    }

    /// Nothing is shown here: the window is made only when there is news.
    func testClosingTheProgressWindowForgetsThePassword() async throws {
        let queue = JobQueue(engine: RustEngine()), call = UUID()
        XCTAssertTrue(queue.needed.mayReplace(archive, call: call))
        let id = queue.add(.extract(ExtractRequest(archivePath: archive, target: .here, password: "secret")))
        XCTAssertEqual(rename(archive.exactPath, archive.exactPath + ".old"), 0)
        XCTAssertTrue(FileManager.default.createFile(atPath: archive.exactPath, contents: Data()))
        queue.needed.endReplacement(call: call)
        try await waitHere(while: !queue.jobs.allSatisfy(\.state.isFinished))
        var progress: ProgressWindow? = ProgressWindow(queue: queue)
        progress?.model.update(queue.jobs)
        XCTAssertEqual(progress?.model.canTryAgain, true)
        progress?.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        progress = nil
        queue.tryAgain([id])
        XCTAssertEqual(queue.jobs.map(\.id), [id])
    }

    /// The user agrees to replace the archive, and opens it before that is done. With the real engine.
    func testAnArchiveThatIsOpenedAfterReplace() async throws {
        let source = folder.appending(exactName: "source"), first = folder.appending(exactName: "a.tar"), large = folder.appending(exactName: "large")
        XCTAssertEqual(mkdir(source.exactPath, 0o700), 0)
        XCTAssertEqual(symlink("large", source.exactPath + "/holiday.zip"), 0)
        for file in [source.appending(exactName: "large"), large] {
            XCTAssertTrue(FileManager.default.createFile(atPath: file.exactPath, contents: Data(count: 1 << 20)))
        }
        // The link comes first, and is made last.
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", first.exactPath, "-C", source.exactPath, "holiday.zip", "large"]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)

        let holiday = holiday, listing = listing(holiday), user = ReplacingUser()
        queue = JobQueue(engine: RustEngine())
        queue.prompter = user
        user.onConflict = { [unowned self] in
            guard $0 == "large" else { return }
            controller = ArchiveWindowController(archive: archive, engine: ListEngine { listing }, temporary: TemporaryFolders(in: folder), queue: queue,
                                                 defaults: defaults, drop: { _, _ in }, add: { _ in })
        }
        let id = queue.add(.extract(ExtractRequest(archivePath: first, target: .here)))
        let end = await queue.end(of: id)
        guard case .done = end else { return XCTFail("\(end)") }
        XCTAssertEqual(user.asked, ["holiday.zip", "large"])
        XCTAssertEqual(FileManager.default.contents(atPath: archive.exactPath), Data("x".utf8))
        XCTAssertEqual(queue.jobs[0].skipped.map(\.path), ["holiday.zip"])
        try await settle()
        XCTAssertEqual(controller.browser.state, .open)
    }

    func testExtractFilesNeedsAnArchive() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        XCTAssertEqual(extractItems().map(\.title), ["Extract Here", "Extract to New Folder", "Extract Files…"])
        controller.window?.close()
        controller.extractToOther(nil)
        try await settle()
        // The form would be a window of its own.
        XCTAssertFalse(NSApp.windows.contains(where: \.isVisible))
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    // ---- Pictures to look at ----

    /// Only with RUSTYRAR_PICTURES, the folder for them. Nothing gets on the screen.
    func testPictures() async throws {
        _ = try pictureFolder()
        func save(_ window: NSWindow, _ name: String) async throws { try await savePictures(of: window, name) { for _ in 1...10 { try await Task.sleep(for: .milliseconds(20)); window.displayIfNeeded() } } }
        var listing = listing(holiday)
        listing.unsafeEntries = ["../../x"]
        let long = "Photos/A folder with a long name/Another folder with a long name/"
        listing.entries += [item(long + "invoice.pdf" + String(repeating: " ", count: 200) + ".command", 900),
                            item(long + "A very long report about nothing in particular, final version.pdf.command", 900),
                            item("notes.txt", 5000)]
        let safe = listing
        try await open { safe }
        let window = try XCTUnwrap(controller.window)
        list.expandItem(list.item(atRow: 0))
        list.selectRowIndexes([3], byExtendingSelection: false)
        try await settle()
        try await save(window, "list")
        controller.browser.search("o")
        try await settle()
        list.tableColumn(withIdentifier: .init("name"))?.width = 200
        try await save(window, "narrow")
        list.tableColumn(withIdentifier: .init("name"))?.width = 340
        controller.browser.message = "\"notes.txt\" could not be extracted.\nThe archive is damaged."
        controller.browser.showsCopyNote = true
        unlink(archive.exactPath)
        try await waitHere(while: controller.browser.trouble == nil)
        try await settle()
        try await save(window, "search-and-notices")
        window.close()
        try await open { throw EngineError(code: "damaged", message: "zip archive error: invalid Zip archive") }
        try await save(try XCTUnwrap(controller.window), "failed")
        controller.window?.close()
        try Data().write(to: archive)
        let empty = self.listing([]), full = self.listing(holiday)
        try await open { empty }
        try await save(try XCTUnwrap(controller.window), "empty")
        controller.window?.close()
        try await open { full }
        let other = try XCTUnwrap(controller.window)
        controller.browser.search("nowhere")
        try await settle()
        try await save(other, "nothing-found")
        controller.browser.search("")
        try await settle()
        try XCTUnwrap(other.contentView?.subviews.last).isHidden = false
        try await save(other, "drop")

        // Without a window of the app, as it would ask for the password on the screen.
        for (name, code) in [("reading", ""), ("locked", "password_required")] {
            let browser = ArchiveBrowser(archive: archive, engine: ListEngine { throw EngineError(code: code, message: "") }, temporary: TemporaryFolders(in: folder),
                                         order: .init(), askPassword: { _ in nil }, confirmLarge: { _ in false }, confirmOpen: { _ in .cancel }, openFile: { _ in false }, showFile: { _ in })
            if name == "locked" {
                browser.load()
                try await waitHere(while: browser.state == .reading)
                XCTAssertEqual(browser.state, .locked)
            }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ArchiveStateView(browser: browser).frame(width: 500, height: 200))
            try await save(window, name)
            window.close()
        }

        var disk = self.listing(holiday + [item("__MACOSX/._notes.txt", 4)])
        disk.formatLabel = "ISO • without its UDF part • without its Rock Ridge part"
        let inPart = disk
        for (name, width) in [("disk-image", 760.0), ("disk-image-narrow", 480)] {
            try await open { inPart }
            controller.browser.showsCopyNote = true
            let window = try XCTUnwrap(controller.window)
            window.setContentSize(NSSize(width: width, height: 480))
            try await settle()
            try await save(window, name)
            window.close()
        }

        let welcome = WelcomeWindow(open: {}, drop: { _ in }).makeWindow()
        welcome.setContentSize(welcome.contentView!.fittingSize)
        try await save(welcome, "welcome")
    }
}
