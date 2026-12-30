import Combine
import FinderShared
import XCTest
@testable import RustyRARKit

@MainActor final class ArchiveBrowserTests: XCTestCase {
    private var folder: TestFolder!
    private var engine: FakeEngine!
    private var archive: URL!
    private var temporary: TemporaryFolders!
    private var browser: ArchiveBrowser!
    private var asked: [ArchiveBrowser.PasswordQuestion] = []
    private var answers: [String?] = []
    private var opened: [URL] = []
    private var warnings: [ExtractWarning] = []
    private var allowsLarge = false
    private var riskyNames: [String] = []
    private var shown: [URL] = []
    private var openAnswer = OpenAnswer.cancel
    private let entries = Shared([entry("d/a.txt", 5), entry("d/e/b.txt", 6), entry("c.txt", 7)])

    override func setUp() async throws {
        folder = try TestFolder()
        engine = FakeEngine()
        archive = try folder.file("x.zip")
        temporary = TemporaryFolders(in: folder.folder("temporary"))
        asked = []
        answers = []
        opened = []
        warnings = []
        allowsLarge = false
        riskyNames = []
        shown = []
        openAnswer = .cancel
        engine.onList = { [entries] path, _ in listing(path, entries: entries.value) }
        engine.onEntry = { name, _, dir, _ in
            let file = dir.appending(exactName: URL(exactPath: "/" + name).lastPathComponent)
            FileManager.default.createFile(atPath: file.exactPath, contents: Data(name.utf8))
            return ExtractedEntry(path: file)
        }
        browser = make(engine)
    }

    override func tearDown() async throws {
        browser.close()
        browser = nil
        folder = nil
    }

    private func make(_ engine: ArchiveEngine, free: UInt64? = .max) -> ArchiveBrowser {
        ArchiveBrowser(archive: archive, engine: engine, temporary: temporary,
                       askPassword: { [unowned self] in
                           asked.append($0)
                           return answers.isEmpty ? nil : answers.removeFirst()
                       },
                       confirmLarge: { [unowned self] in warnings.append($0); return allowsLarge },
                       confirmOpen: { [unowned self] in riskyNames.append($0.name); return openAnswer },
                       openFile: { [unowned self] in opened.append($0); return true }, showFile: { [unowned self] in shown.append($0) },
                       freeSpace: { _ in free }, searchDelay: .milliseconds(20))
    }

    private func wait<Value>(_ value: Published<Value>.Publisher, until condition: @escaping (Value) -> Bool) async {
        let reached = Signal()
        let watching = value.first(where: condition).sink { _ in reached.set() }
        await reached.wait()
        watching.cancel()
        await Task.yield()
    }

    private func load() async {
        browser.load()
        await wait(browser.$state) { $0 != .reading }
        await settle()
    }

    private func settle() async { await wait(browser.$isUpdating) { !$0 } }

    private func node(_ path: String) throws -> EntryNode {
        try XCTUnwrap(browser.rows.tree.allNodes.first { browser.rows.tree.path(of: $0) == path })
    }

    private var names: [String] { browser.visible.map(\.name) }

    // ---- Reading ----

    func testShowsTheArchive() async throws {
        XCTAssertFalse(browser.isUsable)
        await load()
        XCTAssertEqual(browser.state, .open)
        XCTAssertTrue(browser.isUsable)
        XCTAssertEqual(names, ["d", "c.txt"])
        XCTAssertEqual(browser.folderName, "x")
        XCTAssertEqual(browser.status(selected: 0), "5 items, " + sizeText(18))
        XCTAssertEqual(browser.status(selected: 2), "2 of 5 selected")
    }

    func testAWrongPasswordAsksAgain() async throws {
        engine.onList = { [entries] path, password in
            if password == nil { throw passwordRequired }
            if password != "right" { throw invalidPassword }
            return listing(path, entries: entries.value)
        }
        answers = ["wrong", "right"]
        await load()
        XCTAssertEqual(asked, [.init(entry: nil, wrong: false), .init(entry: nil, wrong: true)])
        XCTAssertEqual(browser.state, .open)
        XCTAssertEqual(browser.passwords.all, ["right"])
        // Reading it again needs no new answer.
        await load()
        XCTAssertEqual(asked.count, 2)
        browser.close()
        XCTAssertEqual(browser.test, .test(archive))
    }

    func testNoPassword() async throws {
        engine.onList = { _, _ in throw passwordRequired }
        await load()
        XCTAssertEqual(browser.state, .locked)
        XCTAssertFalse(browser.isUsable)
    }

    func testAnArchiveThatCannotBeRead() async throws {
        engine.onList = { _, _ in throw EngineError(code: "damaged", message: "bad") }
        await load()
        XCTAssertEqual(browser.state, .failed("The archive is damaged.\nbad"))
        engine.onList = { _, _ in throw EngineError(code: "io", message: "no such file") }
        unlink(archive.exactPath)
        await load()
        XCTAssertEqual(browser.state, .failed("\"x.zip\" no longer exists."))
    }

    /// The present engine reads to the end, whatever happens.
    func testClosingCancelsAndIgnoresALateAnswer() async throws {
        let started = Signal(), cancelled = Signal(), answer = Stop()
        engine.onList = { path, _ in
            started.set()
            answer.wait()
            return listing(path, entries: [entry("late")])
        }
        engine.onListCancelled = { cancelled.set() }
        weak var gone: ArchiveBrowser?
        do {
            var closing: ArchiveBrowser? = make(engine)
            gone = closing
            closing?.load()
            await started.wait()
            closing?.close()
            await cancelled.wait()
            closing = nil
        }
        // Nothing waits for the engine.
        XCTAssertNil(gone)
        answer.signal()
    }

    func testANewerReadingWins() async throws {
        let started = Signal(), answer = Stop(), calls = Shared(0)
        engine.onList = { path, _ in
            if calls.change({ $0 += 1; return $0 }) == 1 {
                started.set()
                answer.wait()
                return listing(path, entries: [entry("old")])
            }
            return listing(path, entries: [entry("new")])
        }
        browser.load()
        await started.wait()
        await load()
        answer.signal()
        for _ in 1...50 { await Task.yield() }
        XCTAssertEqual(names, ["new"])
    }

    func testPartsOfADiscImage() async throws {
        await load()
        XCTAssertEqual(browser.unreadParts, [])
        engine.onList = { path, _ in
            var listing = listing(path, entries: [entry("a")])
            listing.formatLabel = "ISO • without its UDF part"
            return listing
        }
        await load()
        XCTAssertEqual(browser.unreadParts, [.udf])
    }

    func testHiddenMacFilesAreMentioned() async throws {
        await load()
        XCTAssertFalse(browser.hidesMacFiles)
        entries.change { $0.append(entry("__MACOSX/._a", 5)) }
        await load()
        XCTAssertTrue(browser.hidesMacFiles)
        XCTAssertEqual(browser.status(selected: 0), "5 items, " + sizeText(18))
    }

    func testUnsafeEntries() async throws {
        engine.onList = { path, _ in
            var listing = listing(path, entries: [entry("d/a"), entry("b")])
            listing.unsafeEntries = ["../x"]
            listing.unsafeEntryCount = 3
            return listing
        }
        await load()
        XCTAssertEqual(browser.unsafeCount, 3)
        XCTAssertEqual(browser.unsafePaths, ["../x"])
        // The engine refuses everything from it, so nothing is started. Looking around still works.
        XCTAssertFalse(browser.isUsable)
        engine.onEntry = { _, _, _, _ in
            XCTFail("the engine was asked")
            throw cancelled
        }
        let file = try node("b")
        browser.open(file)
        browser.preview(file)
        XCTAssertTrue(browser.activities.isEmpty)
        XCTAssertEqual(browser.preview, .none)
        browser.enter(try node("d"))
        XCTAssertEqual(browser.visible.map(\.name), ["a"])
    }

    /// Dragged before the archive was replaced by one with unsafe paths.
    func testAPromiseFromBeforeUnsafeEntries() async throws {
        await load()
        let promise = browser.promise(of: try node("c.txt"))
        engine.onList = { path, _ in
            var listing = listing(path, entries: [entry("c.txt")])
            listing.unsafeEntries = ["../x"]
            return listing
        }
        await load()
        let queue = JobQueue(engine: engine)
        let error = await promise.keep(at: folder.url.appending(exactName: "copy"), in: queue)
        XCTAssertNotNil(error)
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    // ---- Changes on the disk ----

    func testAChangedArchive() async throws {
        await load()
        browser.enter(try node("d"))
        entries.change { $0.append(entry("d/new")) }
        try Data("longer than before".utf8).write(to: archive)
        await wait(browser.$trouble) { $0 == .changed }
        XCTAssertFalse(browser.isUsable)
        await load()
        XCTAssertNil(browser.trouble)
        // Still in the same folder.
        XCTAssertEqual(names, ["e", "a.txt", "new"])
    }

    func testADeletedArchive() async throws {
        await load()
        unlink(archive.exactPath)
        // Also without the browser being told.
        await wait(browser.$trouble) { $0 == .missing }
        browser.preview(try node("c.txt"))
        XCTAssertEqual(browser.preview, .none)
        await load()
        XCTAssertEqual(browser.state, .open, "the fake engine still reads it")
    }

    func testAMovedArchiveThatComesBack() async throws {
        await load()
        let away = folder.url.appending(exactName: "away")
        rename(archive.exactPath, away.exactPath)
        await wait(browser.$trouble) { $0 == .missing }
        rename(away.exactPath, archive.exactPath)
        browser.look()
        await wait(browser.$trouble) { $0 == nil }
        XCTAssertTrue(browser.isUsable)
    }

    // ---- Moving around ----

    func testBackAndForward() async throws {
        await load()
        XCTAssertFalse(browser.canGoBack || browser.canGoForward || browser.canGoUp)
        browser.enter(try node("c.txt"))
        XCTAssertNil(browser.folder)
        browser.enter(try node("d"))
        browser.enter(try node("d/e"))
        XCTAssertEqual(names, ["b.txt"])
        browser.goBack()
        XCTAssertEqual(names, ["e", "a.txt"])
        browser.goForward()
        XCTAssertEqual(browser.goUp(), try node("d/e"))
        XCTAssertEqual(browser.folder, try node("d"))
        XCTAssertFalse(browser.canGoForward)
        browser.goBack()
        browser.goBack()
        browser.goBack()
        XCTAssertNil(browser.folder)
        XCTAssertFalse(browser.canGoBack)
        XCTAssertNil(browser.goUp())
    }

    func testSearchAndSort() async throws {
        await load()
        browser.search("tx")
        browser.search("txt")
        await wait(browser.$rows) { $0.found != nil }
        XCTAssertEqual(names, ["a.txt", "b.txt", "c.txt"])
        browser.sort(by: .size, ascending: false)
        await wait(browser.$rows) { $0.found?.first?.name == "c.txt" }
        XCTAssertEqual(names, ["c.txt", "b.txt", "a.txt"])
        XCTAssertEqual(browser.status(selected: 0), "3 of 5 found")
        // Going into a folder ends the search.
        browser.search("e")
        await wait(browser.$rows) { $0.found?.count == 1 }
        browser.enter(browser.visible[0])
        XCTAssertEqual(browser.query, "")
        XCTAssertEqual(names, ["b.txt"])
        await settle()
        XCTAssertEqual(names, ["b.txt"])
    }

    // ---- Copies ----

    func testPreview() async throws {
        await load()
        let (c, a) = (try node("c.txt"), try node("d/a.txt"))
        browser.preview(c)
        XCTAssertEqual(browser.preview, .extracting(c))
        XCTAssertEqual(browser.activities.map(\.name), ["c.txt"])
        await wait(browser.$preview) { if case .ready = $0 { true } else { false } }
        guard case .ready(_, let first) = browser.preview else { return XCTFail() }
        XCTAssertEqual(read(first), "c.txt")
        XCTAssertEqual(browser.activities, [])
        browser.preview(a)
        await wait(browser.$preview) { if case .ready(a, _) = $0 { true } else { false } }
        browser.preview(try node("d"))
        XCTAssertEqual(browser.preview, .none)
        // Their folders go away.
        while !folder.names(in: temporary.own(.preview)).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(browser.showsCopyNote)
    }

    func testMovingOnCancelsThePreviewBefore() async throws {
        await load()
        let started = Signal(), ended = Signal()
        let fast = engine.onEntry
        engine.onEntry = { name, password, dir, call in
            guard name == "c.txt" else { return try fast(name, password, dir, call) }
            started.set()
            call.cancelled.wait()
            ended.set()
            throw cancelled
        }
        browser.preview(try node("c.txt"))
        await started.wait()
        let a = try node("d/a.txt")
        browser.preview(a)
        await ended.wait()
        await wait(browser.$preview) { if case .ready(a, _) = $0 { true } else { false } }
        XCTAssertNil(browser.message)
        XCTAssertEqual(browser.activities, [])
    }

    func testOpeningSaysOnceThatItIsACopy() async throws {
        await load()
        browser.open(try node("c.txt"))
        browser.open(try node("c.txt"))
        await wait(browser.$showsCopyNote) { $0 }
        XCTAssertEqual(opened.count, 1)
        browser.showsCopyNote = false
        browser.open(try node("c.txt"))
        await wait(browser.$activities) { $0.isEmpty }
        while opened.count < 2 { await Task.yield() }
        XCTAssertFalse(browser.showsCopyNote)
        // Each in a folder of its own.
        XCTAssertNotEqual(opened[0], opened[1])
        XCTAssertEqual(read(opened[0]), "c.txt")
    }

    func testStoppingACopyIsImmediate() async throws {
        await load()
        let started = Signal()
        engine.onEntry = { _, _, _, call in
            call.progress(event(percent: 40))
            started.set()
            call.cancelled.wait()
            throw cancelled
        }
        browser.open(try node("c.txt"))
        await started.wait()
        await wait(browser.$activities) { $0.first?.percent == 40 }
        browser.stopCopies()
        XCTAssertEqual(browser.activities, [])
        while !folder.names(in: temporary.own(.opened)).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(browser.message)
        XCTAssertEqual(opened, [])
    }

    func testAnEntryWithAnotherPassword() async throws {
        await load()
        let tried = Shared<[String]>([])
        let extract = engine.onEntry
        engine.onEntry = { name, password, dir, call in
            tried.change { $0.append(password ?? "-") }
            guard let password else { throw passwordRequired }
            guard password == (name == "c.txt" ? "other" : "main") else { throw invalidPassword }
            return try extract(name, password, dir, call)
        }
        answers = ["main", "bad", "other"]
        func open(_ path: String, _ count: Int) async throws {
            browser.open(try node(path))
            while opened.count < count { await Task.yield() }
        }
        try await open("d/a.txt", 1)
        XCTAssertEqual(tried.value, ["-", "main"])
        tried.change { $0 = [] }
        try await open("c.txt", 2)
        XCTAssertEqual(tried.value, ["main", "bad", "other"])
        XCTAssertEqual(asked, [.init(entry: "a.txt", wrong: false), .init(entry: "c.txt", wrong: false), .init(entry: "c.txt", wrong: true)])
        // Neither is forgotten, and the first is still the one of the archive.
        try await open("d/e/b.txt", 3)
        try await open("c.txt", 4)
        XCTAssertEqual(asked.count, 3)
        XCTAssertEqual(browser.passwords.all, ["main", "other"])
    }

    func testNoPasswordForAnEntryIsNoError() async throws {
        await load()
        engine.onEntry = { _, _, _, _ in throw passwordRequired }
        browser.open(try node("c.txt"))
        await wait(browser.$activities) { $0.isEmpty }
        XCTAssertNil(browser.message)
        XCTAssertEqual(asked.count, 1)
    }

    func testProblemsAreTold() async throws {
        await load()
        engine.onEntry = { _, _, _, _ in throw EngineError(code: "damaged", message: "bad") }
        browser.preview(try node("c.txt"))
        await wait(browser.$message) { $0 != nil }
        XCTAssertEqual(browser.message, "\"c.txt\" could not be extracted.\nThe archive is damaged.\nbad")
        XCTAssertEqual(browser.preview, .failed(try node("c.txt")))

    }

    // ---- The same questions as for jobs ----

    private func idle() async throws {
        repeat { try await Task.sleep(for: .milliseconds(5)) } while !browser.activities.isEmpty
        try await Task.sleep(for: .milliseconds(5))
    }

    func testOpeningAsksFirst() async throws {
        let calls = Shared(0), real = engine.onEntry
        engine.onEntry = { name, password, dir, call in
            calls.change { $0 += 1 }
            return try real(name, password, dir, call)
        }
        browser.close()
        browser = make(engine, free: 1)
        await load()
        let c = try node("c.txt")
        browser.open(c)
        try await idle()
        XCTAssertEqual(warnings, [.lowSpace(needed: 7, free: 1)])
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(opened, [])
        // The user said no, and need not be told.
        XCTAssertNil(browser.message)
        allowsLarge = true
        browser.open(c)
        try await idle()
        XCTAssertEqual(opened.count, 1)

        for (size, bomb, warning) in [(20_000_000_000, nil, ExtractWarning.large(bytes: 20_000_000_000)), (200 << 20, 500, .zipBomb(ratio: 500)),
                                      // Harmless on its own.
                                      (1000, 500, nil)] as [(UInt64, UInt64?, ExtractWarning?)] {
            warnings = []
            engine.onList = { path, _ in listing(path, bomb: bomb, entries: [entry("c.txt", size)]) }
            browser.close()
            browser = make(engine)
            await load()
            browser.open(try node("c.txt"))
            try await idle()
            XCTAssertEqual(warnings, [warning].compactMap { $0 })
        }
        XCTAssertEqual(opened.count, 4)
    }

    /// The fake engine writes `mode` and `text`.
    private func open(_ name: String, _ mode: mode_t = 0o644, _ text: String = "#!/bin/sh\n", twice: Bool = false) async throws {
        engine.onEntry = { name, _, dir, _ in
            let file = dir.appending(exactName: name)
            FileManager.default.createFile(atPath: file.exactPath, contents: Data(text.utf8))
            chmod(file.exactPath, mode)
            return ExtractedEntry(path: file)
        }
        browser.open(try node(name))
        if twice { browser.open(try node(name)) }
        try await idle()
        // The question comes after the copy.
        try await Task.sleep(for: .milliseconds(50))
    }

    private var copies: [String] { folder.names(in: temporary.own(.opened)) }

    private func waitForNoCopies(line: UInt = #line) async throws {
        for _ in 1...1000 where !copies.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(copies, [], line: line)
    }

    /// Only the mark of a download would make macOS ask, and many archives have none.
    func testAFileThatCouldRunAsksFirst() async throws {
        entries.change { $0 = [entry("a.command", 5), entry("a.jpg", 5), entry("a.txt", 5), entry("program", 5)] }
        await load()
        try await open("a.command", twice: true)
        XCTAssertEqual(riskyNames, ["a.command"])
        XCTAssertEqual(opened, [])
        try await waitForNoCopies()
        XCTAssertNil(browser.message)
        XCTAssertFalse(browser.showsCopyNote)

        openAnswer = .showInFinder
        try await open("a.command")
        XCTAssertEqual(opened, [])
        XCTAssertEqual(shown.map(\.lastPathComponent), ["a.command"])
        XCTAssertTrue(browser.showsCopyNote)
        XCTAssertEqual(copies.count, 1)

        openAnswer = .open
        try await open("program", 0o755)
        XCTAssertEqual(opened.map(\.lastPathComponent), ["program"])
        XCTAssertEqual(riskyNames, ["a.command", "a.command", "program"])
        // All files can be marked as executable.
        openAnswer = .cancel
        try await open("a.jpg", 0o755)
        try await open("a.txt", 0o755)
        XCTAssertEqual(riskyNames.count, 3)
        XCTAssertEqual(opened.count, 3)
    }

    func testClosingWhileAFileIsAskedAbout() async throws {
        entries.change { $0 = [entry("a.command", 5)] }
        let asked = Signal(), answer = Signal()
        browser.close()
        browser = ArchiveBrowser(archive: archive, engine: engine, temporary: temporary, askPassword: { _ in nil }, confirmLarge: { _ in false },
                                 confirmOpen: { _ in asked.set(); await answer.wait(); return .open },
                                 openFile: { [unowned self] in opened.append($0); return true }, showFile: { _ in }, freeSpace: { _ in .max }, searchDelay: .zero)
        await load()
        browser.open(try node("a.command"))
        await asked.wait()
        browser.close()
        answer.set()
        try await waitForNoCopies()
        XCTAssertEqual(opened, [])
    }

    /// The panel of Quick Look has a button that opens the file, and nothing asks then.
    func testQuickLookGetsNothingThatCouldRun() async throws {
        entries.change { $0 = [entry("a.command", 5), entry("a.pkg", 5), entry("a.txt", 5)] }
        await load()
        for (name, text) in [("a.command", "#!/bin/sh\n"), ("a.pkg", "xar!\0"), ("a.txt", "x")] {
            engine.onEntry = { name, _, dir, _ in
                let file = dir.appending(exactName: name)
                FileManager.default.createFile(atPath: file.exactPath, contents: Data(text.utf8))
                chmod(file.exactPath, 0o755)
                return ExtractedEntry(path: file)
            }
            browser.preview(try node(name))
            try await idle()
            switch (name, browser.preview) {
            case ("a.command", .ready(_, let file)):
                XCTAssertEqual(read(file), text)
                XCTAssertFalse(try couldRun(file))
            case ("a.pkg", .explained(_, let note)):
                XCTAssertTrue(read(note)?.contains("could run something") ?? false)
            case ("a.txt", .ready(_, let file)): XCTAssertEqual(file.lastPathComponent, "a.txt")
            default: XCTFail("\(name): \(browser.preview)")
            }
        }
        XCTAssertEqual(riskyNames, [])
        XCTAssertEqual(opened, [])
        XCTAssertNil(browser.message)
    }

    /// Moving through the rows must not cause questions.
    func testQuickLookNeverAsks() async throws {
        let calls = Shared(0)
        engine.onEntry = { _, _, _, _ in calls.change { $0 += 1 }; throw cancelled }
        engine.onList = { path, _ in listing(path, bomb: 500, entries: [entry("a", 200 << 20), entry("b", 200 << 20)]) }
        await load()
        for name in ["a", "b", "a"] {
            let node = try node(name)
            browser.preview(node)
            try await idle()
            guard case .explained(node, let note) = browser.preview else { return XCTFail("\(browser.preview)") }
            XCTAssertTrue(read(note)?.contains("harmful") ?? false)
        }
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(warnings, [])
        XCTAssertNil(browser.message)
        // Also when nobody waits for the note any more.
        browser.preview(try node("b"))
        browser.endPreview()
        while !folder.names(in: temporary.own(.preview)).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    }

    func testClosingWhileTheQuestionIsOpen() async throws {
        let asked = Signal()
        engine.onList = { path, _ in listing(path, entries: [entry("a", 20_000_000_000)]) }
        browser.close()
        browser = ArchiveBrowser(archive: archive, engine: engine, temporary: temporary, askPassword: { _ in nil }, confirmLarge: { _ in
            asked.set()
            // Like a sheet that goes away with its task, but too late with a yes.
            try? await Task.sleep(for: .seconds(60))
            return true
        }, confirmOpen: { _ in .cancel }, openFile: { [unowned self] in opened.append($0); return true }, showFile: { _ in }, freeSpace: { _ in .max }, searchDelay: .zero)
        await load()
        browser.open(try node("a"))
        await asked.wait()
        browser.close()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(opened, [])
        XCTAssertEqual(folder.names(in: temporary.own(.opened)), [])
    }

    func testSpaceGuard() async throws {
        let free = Shared<UInt64?>(1000)
        let watch = SpaceGuard(folder.url) { _ in free.value }
        free.change { $0 = 600 }
        XCTAssertFalse(watch.isLow())
        free.change { $0 = 400 }
        XCTAssertTrue(watch.isLow())
        XCTAssertTrue(watch.hasStopped)
        let unknown = SpaceGuard(folder.url) { _ in nil }
        XCTAssertFalse(unknown.isLow())
    }

    func testTheArchiveIsGoneWhenACopyIsWanted() async throws {
        await load()
        engine.onEntry = { [archive] _, _, _, _ in
            unlink(archive!.exactPath)
            throw EngineError(code: "io", message: "gone")
        }
        browser.open(try node("c.txt"))
        await wait(browser.$trouble) { $0 == .missing }
        await wait(browser.$activities) { $0.isEmpty }
        XCTAssertNil(browser.message)
    }

    /// A check that is under way may have looked before the archive went away, so its answer does not count.
    func testACheckFromBeforeDoesNotCount() async throws {
        for round in 0..<200 {
            if round > 0 { FileManager.default.createFile(atPath: archive.exactPath, contents: Data("x".utf8)) }
            await load()
            engine.onEntry = { [archive, browser] _, _, _, _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { browser!.look() } }
                usleep(UInt32(round % 20) * 10)
                unlink(archive!.exactPath)
                throw EngineError(code: "io", message: "gone")
            }
            browser.open(try node("c.txt"))
            await wait(browser.$activities) { $0.isEmpty }
            XCTAssertNil(browser.message, "round \(round)")
            XCTAssertEqual(browser.trouble, .missing, "round \(round)")
            if browser.message != nil { return }
        }
    }

    /// Windows reserves the name. The engine lists it and refuses it, and its reason is shown.
    func testAReservedNameShowsTheReason() async throws {
        await load()
        engine.onEntry = { _, _, _, _ in
            throw EngineError(code: "unsafe_path", message: "reserved Windows device name 'CON'")
        }
        browser.open(try node("c.txt"))
        await wait(browser.$activities) { $0.isEmpty }
        let message = try XCTUnwrap(browser.message)
        XCTAssertTrue(message.contains("reserved Windows device name 'CON'"), message)
        XCTAssertFalse(message.contains("outside"), message)
    }

    // ---- Jobs ----

    func testJobs() async throws {
        entries.change { $0 = [entry("d/e/b.txt", 6), entry("c.txt", 7)] }
        await load()
        let (d, e) = (try node("d"), try node("d/e"))
        guard case .extract(let request)? = await browser.extraction(of: [e, d], to: .toFolder) else { return XCTFail() }
        // `d` has `e` in it.
        XCTAssertEqual(request.selectedEntries, ["d"])
    }

    func testAPromise() async throws {
        engine.onList = { path, _ in listing(path, entries: [entry("d/e/b.txt", 6)]) }
        await load()
        let queue = JobQueue(engine: engine, email: { _ in }, freeSpace: { _ in 5 })
        let prompter = FakePrompter()
        queue.prompter = prompter
        engine.onExtract = { request, _ in
            guard case .custom(let target) = request.target else { throw cancelled }
            XCTAssertEqual(request.selectedEntries, ["d/e"])
            try FileManager.default.createDirectory(atPath: target.exactPath + "/d/e", withIntermediateDirectories: true)
            return summary(target)
        }
        let place = folder.folder("t").appending(exactName: "e")
        var promise = browser.promise(of: try node("d/e"))
        // More than there is room for, and the user says no.
        var error = await promise.keep(at: place, in: queue)
        XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(prompter.warnings, [.lowSpace(needed: 6, free: 5)])
        prompter.onLarge = { true }
        // The answer is for that drag. The next one asks again.
        promise = browser.promise(of: try node("d/e"))
        error = await promise.keep(at: place, in: queue)
        XCTAssertNil(error)
        XCTAssertEqual(folder.names(in: folder.url.appending(exactName: "t")), ["e"])

        unlink(archive.exactPath)
        await wait(browser.$trouble) { $0 == .missing }
        error = await promise.keep(at: place, in: queue)
        XCTAssertNotNil(error)
        // And after its window has closed.
        browser.close()
        error = await promise.keep(at: place, in: queue)
        XCTAssertNotNil(error)
        XCTAssertEqual(folder.names(in: folder.url.appending(exactName: "t")), ["e"])
    }

    /// The window can still show old rows for a moment.
    func testRowsFromBefore() async throws {
        await load()
        let old = browser.rows.tree.allNodes
        engine.onList = { path, _ in listing(path, entries: []) }
        await load()
        for node in old {
            _ = browser.promise(of: node)
            _ = await browser.extraction(of: [node], to: .here)
            browser.enter(node)
            XCTAssertNil(browser.folder)
            XCTAssertEqual(browser.rows.tree.children(of: node), [])
        }
    }
}

private func event(percent: Double) -> ProgressEvent {
    ProgressEvent(operation: "extract", currentFile: "", filesDone: 0, filesTotal: 1, bytesDone: 0, bytesTotal: 5, elapsedMs: 1,
                  etaMs: nil, speedMbS: 0, percent: percent, paused: false, phase: nil)
}

/// The same with the real engine.
@MainActor final class RealBrowserTests: XCTestCase {
    /// macOS marks what was downloaded, and asks before such a file is opened for the first time.
    func testCopiesKeepTheQuarantineMark() async throws {
        let folder = try TestFolder()
        let request = CreateRequest(inputs: [try folder.file("a.command")], outputPath: folder.url.appending(exactName: "a.zip"), format: .zip)
        let archive = try await RustEngine().create(request, job: EngineJob(), progress: { _ in }).outputPath
        let mark = "0083;5f000000;Safari;"
        XCTAssertEqual(setxattr(archive.exactPath, "com.apple.quarantine", mark, mark.utf8.count, 0, 0), 0)

        let temporary = TemporaryFolders(in: folder.folder("temporary")), opened = Shared<URL?>(nil), done = Signal()
        let browser = ArchiveBrowser(archive: archive, engine: RustEngine(), temporary: temporary, order: .init(), askPassword: { _ in nil }, confirmLarge: { _ in false },
                                     confirmOpen: { _ in .open }, openFile: { file in opened.change { $0 = file }; done.set(); return true }, showFile: { _ in })
        browser.load()
        while browser.state == .reading { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(browser.trouble)
        browser.open(browser.visible[0])
        await done.wait()
        let copy = try XCTUnwrap(opened.value)
        XCTAssertEqual(read(copy), "hello")
        var found = [CChar](repeating: 0, count: 200)
        XCTAssertGreaterThan(getxattr(copy.exactPath, "com.apple.quarantine", &found, 199, 0, 0), 0)
        XCTAssertTrue(String(cString: found).hasPrefix("0083;5f000000;Safari"), String(cString: found))
        browser.close()
    }

    func testAnEncryptedArchive() async throws {
        let folder = try TestFolder()
        let request = CreateRequest(inputs: [try folder.file("a.txt")], outputPath: folder.url.appending(exactName: "a.7z"), format: .sevenZ,
                                    password: "right", advanced: SevenZAdvanced(dictionarySize: 1 << 20, wordSize: 32, solidBlockSize: 1 << 20, encryptNames: true))
        let archive = try await RustEngine().create(request, job: EngineJob(), progress: { _ in }).outputPath
        var answers = ["wrong", "right"], asked: [Bool] = []
        let browser = ArchiveBrowser(archive: archive, engine: RustEngine(), temporary: TemporaryFolders(in: folder.folder("t")), order: .init(),
                                     askPassword: { asked.append($0.wrong); return answers.removeFirst() }, confirmLarge: { _ in false }, confirmOpen: { _ in .cancel }, openFile: { _ in true }, showFile: { _ in })
        browser.load()
        while browser.state == .reading { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(asked, [false, true])
        XCTAssertEqual(browser.visible.map(\.name), ["a.txt"])
        browser.close()
    }
}

final class ArchiveWindowSettingsTests: XCTestCase {
    func testAreRemembered() throws {
        let defaults = MemoryDefaults()
        XCTAssertEqual(ArchiveWindowSettings(from: defaults), ArchiveWindowSettings())
        var settings = ArchiveWindowSettings()
        settings.sortKey = .size
        settings.ascending = false
        settings.columns.swapAt(0, 3)
        settings.columns[0].isHidden = false
        settings.save(to: defaults)
        XCTAssertEqual(ArchiveWindowSettings(from: defaults), settings)

        // A name that can't be hidden, a missing column, one that is there twice, and a silly width.
        settings.columns = [.init(key: .name, width: -5, isHidden: true), .init(key: .name, width: 9, isHidden: false)]
        settings.save(to: defaults)
        let found = ArchiveWindowSettings(from: defaults)
        XCTAssertEqual(found.columns.map(\.key), SortKey.allCases)
        XCTAssertEqual(found.columns[0], .init(key: .name, width: 40, isHidden: false))
        defaults.set(Data("x".utf8), forKey: "archiveWindow")
        XCTAssertEqual(ArchiveWindowSettings(from: defaults), ArchiveWindowSettings())
    }

    func testIncomingFiles() async throws {
        let folder = try TestFolder()
        let zip = try folder.file("a.zip"), text = try folder.file("b.txt"), directory = folder.folder("c.zip")
        let files = await IncomingFiles([zip, text, directory])
        XCTAssertEqual(files.archives, [zip])
        XCTAssertEqual(files.others, [text, directory])
        XCTAssertEqual(symlink(zip.exactPath, folder.url.exactPath + "/link.zip"), 0)
        let (one, other) = (await fileIdentity(zip), await fileIdentity(folder.url.appending(exactName: "link.zip")))
        XCTAssertEqual(one, other)
        let gone = await fileIdentity(URL(exactPath: "/nowhere/a.zip"))
        XCTAssertEqual(gone, "/nowhere/a.zip")
    }
}
