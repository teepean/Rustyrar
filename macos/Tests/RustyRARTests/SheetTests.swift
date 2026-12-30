import AppKit
import FinderShared
import SwiftUI
import XCTest
@testable import RustyRAR
@testable import RustyRARKit

/// Settings that are never written to the disk.
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
}

/// The sheets and the list of checksums, which never get on the screen here.
@MainActor final class SheetTests: XCTestCase {
    private var folder: URL!
    private var ends: [Bool] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        folder = URL(exactPath: NSTemporaryDirectory()).appending(exactName: "RustyRARTests-\(UUID().uuidString)")
        XCTAssertEqual(mkdir(folder.exactPath, 0o700), 0)
        ends = []
    }

    override func tearDown() async throws {
        XCTAssertFalse(NSApp.windows.contains(where: \.isVisible), "a test has shown a window")
        windows.forEach { $0.close() }
        windows = []
        try FileManager.default.removeItem(at: folder)
    }

    private func file(_ name: String, _ size: Int = 5) -> URL {
        let file = folder.appending(exactName: name)
        XCTAssertTrue(FileManager.default.createFile(atPath: file.exactPath, contents: nil))
        XCTAssertEqual(truncate(file.exactPath, off_t(size)), 0)
        return file
    }

    private func compressForm(_ files: [URL], memory: UInt64 = 32 << 30, email: Bool = false) async -> CompressForm {
        let form = await CompressForm.make(for: files, emailFolder: email ? folder.appending(exactName: "mail") : nil, engine: RustEngine(),
                                           defaults: MemoryDefaults(), memory: memory, cores: 10)
        await form.settle()
        return form
    }

    private func window(_ form: CompressForm, showsAdvanced: Bool = false) -> NSWindow {
        keep(FormWindow.make("New Archive") { _, _ in
            CompressSheet(form: form, chooseFolder: { nil }, finish: { [unowned self] in ends.append($0) }, showsAdvanced: showsAdvanced)
        })
    }

    private func window(_ form: ExtractForm, _ title: String = "Extract \"a.zip\"") -> NSWindow {
        keep(FormWindow.make("Extract Files") { _, _ in
            ExtractSheet(form: form, title: title, chooseFolder: { nil }, finish: { [unowned self] in ends.append($0) })
        })
    }

    private func keep(_ window: NSWindow) -> NSWindow {
        windows.append(window)
        return window
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 1...6 {
            try await Task.sleep(for: .milliseconds(15))
            if let view = window.contentView {
                window.setContentSize(view.fittingSize)
                view.layoutSubtreeIfNeeded()
            }
        }
    }

    private func press(_ key: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
        _ = window.performKeyEquivalent(with: event)
        try await Task.sleep(for: .milliseconds(20))
    }

    // ---- Tests ----

    func testKeysOfTheCompressSheet() async throws {
        let form = await compressForm([file("a.txt")]), window = window(form)
        try await settle(window)
        try await press("\r", 36, in: window)
        XCTAssertEqual(ends, [true])
        try await press("\u{1B}", 53, in: window)
        XCTAssertEqual(ends, [true, false])
        form.password = "x"
        try await settle(window)
        try await press("\r", 36, in: window)
        XCTAssertEqual(ends, [true, false], "it has a problem")
    }

    /// Return never replaces files.
    func testKeysOfTheExtractSheet() async throws {
        let form = await ExtractForm.make(for: [file("a.zip")], engine: RustEngine(), defaults: MemoryDefaults()), window = window(form)
        try await settle(window)
        try await press("\r", 36, in: window)
        XCTAssertEqual(ends, [true])
        form.existing = .replace
        try await settle(window)
        try await press("\r", 36, in: window)
        XCTAssertEqual(ends, [true])
        try await press("\r", 36, .command, in: window)
        XCTAssertEqual(ends, [true, true])
        try await press("\u{1B}", 53, in: window)
        XCTAssertEqual(ends, [true, true, false])
    }

    /// Return never opens what could run something. Escape is taken by the window of the question.
    func testKeysOfTheQuestionAboutOpening() async throws {
        var answers: [Answer?] = []
        let window = keep(NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true))
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: QuestionView(live: LiveQuestion(openQuestion("a.command"))) { answers.append($0) })
        try await settle(window)
        try await press("\r", 36, in: window)
        XCTAssertEqual(answers.count, 1)
        XCTAssertNil(answers.first ?? nil)
        XCTAssertEqual(try checkedControls(in: window, atLeast: 3).suffix(3).map(\.label), ["Cancel", "Show in Finder", "Open Anyway"])
    }

    func testTheFolderOfASingleArchive() async throws {
        let form = await ExtractForm.make(for: [file("a.zip")], engine: RustEngine(), defaults: MemoryDefaults()), window = window(form)
        try await settle(window)
        XCTAssertTrue(try checkedControls(in: window, atLeast: 6).contains { $0.label == "Put the files in a folder named \"a\"" })
    }

    func testTheQuestionAboutANeededArchive() {
        let file = folder.appending(exactName: "a.zip")
        let (usual, choices) = conflictQuestion(file, refusal: nil)
        XCTAssertEqual(usual.buttons, ["Keep Both", "Replace", "Skip"])
        XCTAssertEqual(choices, [.keepBoth, .replace, .skip])
        let (needed, fewer) = conflictQuestion(file, refusal: .needed)
        let (unclear, same) = conflictQuestion(file, refusal: .unclear)
        XCTAssertEqual(same, fewer)
        XCTAssertEqual(unclear.text, "It can't be replaced now, because RustyRAR could not check whether it is still needed.")
        XCTAssertEqual(needed.buttons, ["Keep Both", "Skip"])
        XCTAssertEqual(fewer, [.keepBoth, .skip])
        XCTAssertTrue(needed.text.contains("can't be replaced"))
    }

    func testLongNamesDoNotWidenTheSheets() async throws {
        let long = String(repeating: "long name ", count: 20), form = await compressForm([file(long + ".txt")])
        form.format = .sevenZ
        let compress = window(form, showsAdvanced: true)
        try await settle(compress)
        XCTAssertEqual(compress.contentView?.fittingSize.width ?? 0, 520, accuracy: 1)
        let extract = await window(ExtractForm.make(for: [file(long + ".zip")], engine: RustEngine(), defaults: MemoryDefaults()), "Extract \"\(long)\"")
        try await settle(extract)
        XCTAssertEqual(extract.contentView?.fittingSize.width ?? 0, 500, accuracy: 1)
    }

    private func report(_ names: [String], _ kinds: [ChecksumKind], broken: Set<Int> = []) -> ChecksumReport {
        var report = ChecksumReport(kinds: kinds)
        report.files = names.enumerated().map { index, name in
            let values = kinds.map { FileChecksums.Value(kind: $0, value: String(repeating: "\(index % 10)", count: $0.digits)) }
            return .init(file: folder.appending(exactName: name), outcome: broken.contains(index) ? .failed("Permission denied") : .values(values))
        }
        return report
    }

    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

    func testCopyingChecksums() async throws {
        let board = NSPasteboard(name: .init("RustyRARTests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let list = ChecksumWindow(report(["a", "b", "c"], [.crc32, .md5], broken: [1]), pasteboard: board), table = list.table
        _ = keep(list.window)
        table.layoutSubtreeIfNeeded()
        // One row for a file that can't be read.
        XCTAssertEqual(table.numberOfRows, 5)
        func cell(_ column: String, _ row: Int) -> NSView? { table.view(atColumn: table.column(withIdentifier: .init(column)), row: row, makeIfNecessary: true) }
        let value = try XCTUnwrap((cell("value", 0) as? NSTableCellView)?.textField)
        XCTAssertTrue(value.isSelectable)
        XCTAssertEqual(value.stringValue, "00000000")
        XCTAssertEqual(value.accessibilityLabel(), "CRC-32 of \"a\"")
        XCTAssertEqual((cell("value", 2) as? NSTableCellView)?.textField?.stringValue, "Permission denied")
        XCTAssertNil(cell("copy", 2))
        let button = try XCTUnwrap(cell("copy", 4) as? NSButton)
        XCTAssertEqual(button.accessibilityLabel(), "Copy the MD5 of \"c\"")
        button.performClick(nil)
        XCTAssertEqual(board.string(forType: .string), String(repeating: "2", count: 32))
        table.selectRowIndexes([0, 2, 3], byExtendingSelection: false)
        table.copy(nil)
        XCTAssertEqual(board.string(forType: .string), "00000000\n22222222")
        list.copyAll(nil)
        XCTAssertEqual(board.string(forType: .string)?.components(separatedBy: "\n").count, 6)
    }

    func testManyChecksums() async throws {
        let many = report((0..<100_000).map { "\($0)" }, [.sha256]), start = ContinuousClock.now
        let list = ChecksumWindow(many)
        _ = keep(list.window)
        list.window.layoutIfNeeded()
        XCTAssertEqual(list.table.numberOfRows, 100_000)
        // Only what can be seen has views.
        XCTAssertLessThan(views(in: list.table).count, 1000)
        print("LAP window with 100,000 checksums: \(ContinuousClock.now - start)")
    }

    func testEachControlHasALabel() async throws {
        let form = await compressForm([file("a.txt")]), compress = window(form, showsAdvanced: true)
        let extract = await window(ExtractForm.make(for: [file("a.zip")], engine: RustEngine(), defaults: MemoryDefaults()))
        for window in [compress, extract] {
            try await settle(window)
            let controls = try checkedControls(in: window, atLeast: 6)
            // Cancel and the button that does it come last.
            XCTAssertEqual(controls.suffix(2).map(\.label), ["Cancel", window === compress ? "Compress" : "Extract"])
        }
    }

    func testEachControlOfTheChecksumsHasALabel() throws {
        let list = ChecksumWindow(report(["a", "b"], [.crc32, .md5]))
        _ = keep(list.window)
        list.window.layoutIfNeeded()
        // Those of the rows are in `testCopyingChecksums`.
        XCTAssertEqual(try checkedControls(in: list.window, atLeast: 1).last?.label, "Copy All")
        XCTAssertEqual(list.table.tableColumn(withIdentifier: .init("copy"))?.headerCell.accessibilityLabel(), "Copy")
        XCTAssertTrue(list.window.autorecalculatesKeyViewLoop)
    }

    // ---- Pictures to look at ----

    /// Only with RUSTYRAR_PICTURES, the folder for them. Nothing gets on the screen.
    func testPictures() async throws {
        _ = try pictureFolder()
        func save(_ window: NSWindow, _ name: String, fits: Bool = true) async throws {
            try await savePictures(of: window, name) { if fits { try await settle(window) } }
        }
        let big = file("holiday film.mov", 300 << 20)
        var form = await compressForm([big])
        try await save(window(form), "compress")
        form.level = .ultra
        form.password = "secret"
        form.passwordAgain = "secret"
        form.split = "100 MB"
        await form.settle()
        try await save(window(form, showsAdvanced: true), "ultra-advanced")
        form.passwordAgain = "x"
        form.split = "lots"
        _ = file("taken.7z")
        form.name = "taken"
        await form.settle()
        try await save(window(form), "problems")
        form = await compressForm([big, file("second.mov", 300 << 20)], memory: 6 << 30)
        form.level = .ultra
        form.threads = 4
        form.format = .sevenZ
        form.advanced.solidBlockSize = 0
        try await save(window(form, showsAdvanced: true), "fewer-threads")
        form.format = .zip
        form.password = "x"
        form.passwordAgain = "x"
        try await save(window(form), "zip-names")
        form.password = "x"
        form.format = .tar
        try await save(window(form), "tar")
        form.format = .zip
        form.level = .maximum
        try await save(window(form), "zip-advice")
        let long = String(repeating: "a very long name ", count: 12)
        try await save(window(await compressForm([file(long)])), "long-name")
        try await save(window(await compressForm([big], email: true)), "email")

        var extract = await ExtractForm.make(for: [file("a.zip")], engine: RustEngine(), defaults: MemoryDefaults())
        try await save(window(extract), "extract")
        _ = await extract.canStart { "This archive has changed since it was opened." }
        try await save(window(extract), "extract-problem")
        extract = await ExtractForm.make(for: [file("b.zip"), file("c.zip")], engine: RustEngine(), defaults: MemoryDefaults())
        extract.existing = .replace
        try await save(window(extract, "Extract 2 Archives"), "extract-replace")

        let sums = ChecksumWindow(report(["holiday.zip", "notes/secret.txt", "a long name that does not fit into the column at all.txt"], ChecksumKind.allCases, broken: [1]))
        _ = keep(sums.window)
        try await save(sums.window, "checksums", fits: false)
    }
}
