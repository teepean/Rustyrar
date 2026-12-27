import AppKit
import FinderShared
import Quartz
import SwiftUI
import XCTest
@testable import RustyRAR
@testable import RustyRARKit

/// Then everything takes many times longer.
private let hasThreadSanitizer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__tsan_init") != nil

/// Lists what it is given, and knows nothing else.
private final class ListEngine: ArchiveEngine, @unchecked Sendable {
    var onList: @Sendable () throws -> ArchiveListing
    init(_ onList: @escaping @Sendable () throws -> ArchiveListing) { self.onList = onList }

    func list(_ path: URL, password: String?) async throws -> ArchiveListing { try onList() }
    func destination(of path: URL, target: ExtractTarget) throws -> URL { try RustEngine().destination(of: path, target: target) }

    private var no: EngineError { EngineError(code: "cancelled", message: "") }
    func extract(_ request: ExtractRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void,
                 conflict: @escaping @Sendable (URL) -> ConflictChoice) async throws -> OperationSummary { throw no }
    func create(_ request: CreateRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> OperationSummary { throw no }
    func test(_ path: URL, password: String?, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> TestSummary { throw no }
    func extractEntry(_ path: URL, entry: String, password: String?, to dir: URL, job: EngineJob,
                      progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> ExtractedEntry { throw no }
    func checksum(_ paths: [URL], kinds: [ChecksumKind], job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> [FileChecksums] { throw no }
    func sevenZDefaults(level: CompressionLevel, totalBytes: UInt64) throws -> SevenZAdvanced { throw no }
}

/// Settings that are never written to the disk.
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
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
        while controller.browser.state == .reading || controller.browser.isUpdating { try await Task.sleep(for: .milliseconds(5)) }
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
        let menu = makeMainMenu()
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
        XCTAssertEqual(try item(#selector(ArchiveWindowController.extractToFolder(_:))).title, "To \"holiday/\"")
        XCTAssertFalse(controller.validateMenuItem(try item(#selector(ArchiveWindowController.goBack(_:)))))
        XCTAssertFalse(controller.validateMenuItem(try item(#selector(ArchiveWindowController.openSelected(_:)))))
        let keys = all(menu).filter { !$0.keyEquivalent.isEmpty }
            .map { "\($0.keyEquivalentModifierMask.rawValue) " + $0.keyEquivalent }
        XCTAssertEqual(Set(keys).count, keys.count, "a key is used twice")

        unlink(archive.exactPath)
        while controller.browser.trouble == nil { try await Task.sleep(for: .milliseconds(5)) }
        try await settle()
        XCTAssertFalse(controller.validateMenuItem(try item(#selector(ArchiveWindowController.extractHere(_:)))))
        XCTAssertEqual(toolbar.items.first { $0.itemIdentifier.rawValue == "test" }?.isEnabled, false)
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
        if !hasThreadSanitizer { XCTAssertLessThan(time, .milliseconds(100)) }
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
        if !hasThreadSanitizer { XCTAssertLessThan(ContinuousClock.now - second, .milliseconds(500)) }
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
            if !hasThreadSanitizer { XCTAssertLessThan(longest, limit, what) }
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

    func testExtractFilesNeedsAnArchive() async throws {
        let holiday = holiday, listing = listing(holiday)
        try await open { listing }
        XCTAssertEqual(extractItems().map(\.title), ["Here", "To New Folder", "Extract Files…"])
        controller.window?.close()
        controller.extractToOther(nil)
        try await settle()
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    // ---- Pictures to look at ----

    /// Only with RUSTYRAR_PICTURES, the folder for them. Nothing gets on the screen.
    func testPictures() async throws {
        guard let target = ProcessInfo.processInfo.environment["RUSTYRAR_PICTURES"] else { throw XCTSkip("no folder for pictures") }
        func save(_ window: NSWindow, _ name: String, dark: Bool = false) throws {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.layoutIfNeeded()
            let view = try XCTUnwrap(window.contentView?.superview ?? window.contentView)
            view.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
                NSColor.windowBackgroundColor.setFill()
                view.bounds.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            view.cacheDisplay(in: view.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(exactPath: target).appending(exactName: name + ".png"))
        }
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
        try save(window, "list-light")
        try save(window, "list-dark", dark: true)
        controller.browser.search("o")
        try await settle()
        list.tableColumn(withIdentifier: .init("name"))?.width = 200
        try save(window, "narrow")
        list.tableColumn(withIdentifier: .init("name"))?.width = 340
        controller.browser.message = "\"notes.txt\" could not be extracted.\nThe archive is damaged."
        controller.browser.showsCopyNote = true
        unlink(archive.exactPath)
        while controller.browser.trouble == nil { try await Task.sleep(for: .milliseconds(5)) }
        try await settle()
        try save(window, "search-and-notices")
        window.close()
        try await open { throw EngineError(code: "damaged", message: "zip archive error: invalid Zip archive") }
        try save(try XCTUnwrap(controller.window), "failed")
        controller.window?.close()
        try await open { throw EngineError(code: "damaged", message: "") }
        let welcome = WelcomeWindow(open: {}, drop: { _ in }).makeWindow()
        welcome.setContentSize(welcome.contentView!.fittingSize)
        try save(welcome, "welcome")
        try save(welcome, "welcome-dark", dark: true)
    }
}
