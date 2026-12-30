import FinderShared
import XCTest
@testable import RustyRARKit

/// What the window does with an archive, with the real engine. Most of these come from a review.
@MainActor final class WindowWorkTests: XCTestCase {
    private var folder: TestFolder!
    private var target: URL!
    private var browser: ArchiveBrowser!
    private var queue: JobQueue!
    private var prompter: FakePrompter!
    private var opened: [URL] = []

    override func setUp() async throws {
        folder = try TestFolder()
        target = folder.folder("target")
        prompter = FakePrompter()
        queue = JobQueue(engine: RustEngine())
        queue.prompter = prompter
        opened = []
    }

    override func tearDown() async throws {
        browser?.close()
        browser = nil
        queue = nil
        folder = nil
    }

    private func open(_ archive: URL, _ engine: ArchiveEngine = RustEngine()) async throws {
        browser = ArchiveBrowser(archive: archive, engine: engine, temporary: TemporaryFolders(in: folder.folder("tmp \(UUID().uuidString)")), order: .init(),
                                 askPassword: { _ in nil }, confirmLarge: { _ in false }, confirmOpen: { _ in .cancel }, openFile: { [unowned self] in opened.append($0); return true }, showFile: { _ in })
        browser.load()
        while browser.state == .reading { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(browser.state, .open)
    }

    private func settle() async throws {
        repeat { try await Task.sleep(for: .milliseconds(5)) } while !browser.activities.isEmpty
        try await Task.sleep(for: .milliseconds(5))
    }

    private func row(_ name: String, folder: Bool = false, size: UInt64? = nil) throws -> EntryNode {
        try XCTUnwrap(browser.visible.first { $0.name == name && $0.isFolder == folder && (size == nil || $0.size == size) })
    }

    func testAnEarlierEntryWithTheSameNameIsRefused() async throws {
        try await open(folder.tar([("doc.txt", "one"), ("doc.txt", "second!"), ("other", "x")]))
        let (old, new) = (try row("doc.txt", size: 3), try row("doc.txt", size: 7))
        browser.open(old)
        try await settle()
        XCTAssertEqual(opened, [])
        XCTAssertNotNil(browser.message)
        browser.preview(old)
        try await settle()
        XCTAssertEqual(browser.preview, .failed(old))
        let error = await browser.promise(of: old).keep(at: target.appending(exactName: "doc.txt"), in: queue)
        XCTAssertNotNil(error)
        XCTAssertEqual(folder.names(in: target), [])

        browser.open(new)
        try await settle()
        XCTAssertEqual(opened.compactMap(read), ["second!"])
        XCTAssertNil(browser.message)
        let none = await browser.promise(of: new).keep(at: target.appending(exactName: "doc.txt"), in: queue)
        XCTAssertNil(none)
        XCTAssertEqual(read(target.appending(exactName: "doc.txt")), "second!")
    }

    func testAFileAndAFolderWithTheSameNameAreRefused() async throws {
        for files in [[("x.app", "plain"), ("x.app/in", "bundle")], [("x.app/in", "bundle"), ("x.app", "plain")]] {
            try await open(folder.tar(files))
            for node in [try row("x.app"), try row("x.app", folder: true)] {
                browser.message = nil
                browser.open(node)
                try await settle()
                if !node.isFolder { XCTAssertNotNil(browser.message) }
                let error = await browser.promise(of: node).keep(at: target.appending(exactName: "x.app"), in: queue)
                XCTAssertNotNil(error)
            }
            XCTAssertEqual(opened, [])
            XCTAssertEqual(folder.names(in: target), [])
            browser.close()
        }
    }

    /// Whatever the reason, a row never gives something of another kind.
    func testSomethingElseThanTheRowShows() async throws {
        let engine = FakeEngine(), archive = try folder.file("x.zip")
        engine.onList = { path, _ in listing(path, entries: [entry("a", 5)]) }
        engine.onEntry = { name, _, dir, _ in
            mkdir(dir.exactPath + "/a", 0o755)
            return ExtractedEntry(path: dir.appending(exactName: name))
        }
        engine.onExtract = { request, _ in
            guard case .custom(let place) = request.target else { throw cancelled }
            mkdir(place.exactPath + "/a", 0o755)
            return summary(place)
        }
        try await open(archive, engine)
        browser.open(try row("a"))
        try await settle()
        XCTAssertEqual(opened, [])
        XCTAssertNotNil(browser.message)
        let queue = JobQueue(engine: engine)
        let error = await browser.promise(of: try row("a")).keep(at: target.appending(exactName: "a"), in: queue)
        XCTAssertNotNil(error)
        XCTAssertEqual(folder.names(in: target), [])
    }

    func testADragIsJudgedAsAWhole() async throws {
        let archive = try folder.file("a.zip"), engine = FakeEngine()
        let bomb = Shared<UInt64?>(500), size = Shared<UInt64>(60 << 20)
        engine.onList = { path, _ in listing(path, bomb: bomb.value, entries: ["a", "b", "c"].map { entry($0, size.value) }) }
        engine.onExtract = { request, _ in
            guard case .custom(let place) = request.target else { throw cancelled }
            FileManager.default.createFile(atPath: place.exactPath + "/" + request.selectedEntries[0], contents: nil)
            return summary(place)
        }
        let queue = JobQueue(engine: engine, email: { _ in }, freeSpace: { _ in .max })
        queue.prompter = prompter
        func dragAll() async throws -> [Bool] {
            let drag = Drag()
            let promises = browser.visible.map { ($0.name, browser.promise(of: $0, in: drag)) }
            var isDone: [Bool] = []
            for (name, promise) in promises { isDone.append(await promise.keep(at: target.appending(exactName: name), in: queue) == nil) }
            for name in folder.names(in: target) { unlink(target.exactPath + "/" + name) }
            return isDone
        }
        // Each one alone is below the limit.
        try await open(archive, engine)
        var isDone = try await dragAll()
        XCTAssertEqual(isDone, [false, false, false])
        XCTAssertEqual(prompter.warnings, [.zipBomb(ratio: 500)])
        prompter.onLarge = { true }
        isDone = try await dragAll()
        XCTAssertEqual(isDone, [true, true, true])
        XCTAssertEqual(prompter.warnings.count, 2)

        bomb.change { $0 = nil }
        size.change { $0 = 4_000_000_000 }
        prompter.warnings = []
        try await open(archive, engine)
        isDone = try await dragAll()
        XCTAssertEqual(isDone, [true, true, true])
        XCTAssertEqual(prompter.warnings, [.large(bytes: 12_000_000_000)])
        size.change { $0 = 1000 }
        try await open(archive, engine)
        isDone = try await dragAll()
        XCTAssertEqual(isDone, [true, true, true])
        XCTAssertEqual(prompter.warnings.count, 1)
    }

    /// Cancelling the job is no answer for the others.
    func testADragAsksAgainWithoutAnAnswer() async throws {
        let archive = try folder.file("a.zip"), engine = FakeEngine(), drag = Drag()
        drag.size = TotalSize(known: 20_000_000_000)
        engine.onExtract = { request, _ in
            guard case .custom(let place) = request.target else { throw cancelled }
            FileManager.default.createFile(atPath: place.exactPath + "/" + request.selectedEntries[0], contents: nil)
            return summary(place)
        }
        let queue = JobQueue(engine: engine, email: { _ in }, freeSpace: { _ in .max })
        queue.prompter = prompter
        let asked = Signal()
        prompter.onLarge = {
            asked.set()
            try? await Task.sleep(for: .seconds(60))
            return true
        }
        let jobs = ["a", "b"].map { name in
            queue.add(.deliver(DeliverRequest(archivePath: archive, entry: name, destination: target.appending(exactName: name), kind: .file, drag: drag)))
        }
        await asked.wait()
        prompter.onLarge = { true }
        queue.cancel(jobs[0])
        let ends = (await queue.end(of: jobs[0]), await queue.end(of: jobs[1]))
        XCTAssertEqual(ends.0, .cancelled)
        guard case .done = ends.1 else { return XCTFail("\(ends.1)") }
        XCTAssertEqual(prompter.warnings.count, 2)
    }

    func testAPasswordIsAskedOnceForAllDraggedItems() async throws {
        let files = try (1...4).map { try folder.file("f\($0).txt") }
        let archive = try await RustEngine().create(
            CreateRequest(inputs: files, outputPath: folder.url.appending(exactName: "a.zip"), format: .zip, password: "right"),
            job: EngineJob(), progress: { _ in }).outputPath
        try await open(archive)
        prompter.onPassword = { _ in "right" }
        for node in browser.visible {
            let error = await browser.promise(of: node).keep(at: target.appending(exactName: node.name), in: queue)
            XCTAssertNil(error)
        }
        XCTAssertEqual(prompter.asked, ["password"])
        XCTAssertEqual(folder.names(in: target).count, 4)
        // The window itself knows it now, and would ask otherwise.
        browser.open(try row("f1.txt"))
        try await settle()
        XCTAssertEqual(opened.count, 1)
        XCTAssertFalse("\(queue.jobs)".contains("right"))
        var text = ""
        dump(browser!, to: &text)
        dump(queue!, to: &text)
        XCTAssertFalse(text.contains("right"))
    }

    func testACopyWithoutItsMarkIsNotOpened() async throws {
        let engine = FakeEngine()
        engine.onList = { path, _ in listing(path, entries: [entry("run.command", 5)]) }
        engine.onEntry = { name, _, dir, _ in
            let file = dir.appending(exactName: name)
            FileManager.default.createFile(atPath: file.exactPath, contents: Data())
            return ExtractedEntry(path: file, skipped: [SkippedEntry(path: name, reason: "the mark could not be kept")])
        }
        try await open(try folder.file("x.zip"), engine)
        browser.open(try row("run.command"))
        try await settle()
        XCTAssertEqual(opened, [])
        XCTAssertTrue(browser.message?.contains("the mark could not be kept") ?? false)
        browser.message = nil
        browser.preview(try row("run.command"))
        try await settle()
        XCTAssertEqual(browser.preview, .failed(try row("run.command")))
        XCTAssertTrue(browser.message?.contains("the mark could not be kept") ?? false)
    }

    /// Selected on its own it would give the later one, but all together is the same as everything.
    func testSelectionsWithTheSameName() async throws {
        try await open(folder.tar([("doc.txt", "one"), ("doc.txt", "second!"), ("x.app", "plain"), ("x.app/in", "bundle"), ("other", "x")]))
        let old = try row("doc.txt", size: 3), other = try row("other")
        for nodes in [[old, other], [try row("x.app"), other], [try row("x.app", folder: true)]] {
            browser.message = nil
            let work = await browser.extraction(of: nodes, to: .here)
            XCTAssertNil(work)
            XCTAssertNotNil(browser.message)
        }
        browser.message = nil
        for nodes in [[], browser.visible, [try row("doc.txt", size: 7), other]] {
            let work = await browser.extraction(of: nodes, to: .here)
            XCTAssertNotNil(work)
        }
        XCTAssertNil(browser.message)
        // What is in the folder has a path of its own.
        let inside = try XCTUnwrap(browser.rows.tree.children(of: try row("x.app", folder: true)).first)
        XCTAssertNil(browser.refusal(of: inside))
    }

    /// Two jobs that were added before the first password was entered.
    func testAJobReadsThePasswordsWhenItStarts() async throws {
        let engine = FakeEngine(), tried = Shared<[String]>([])
        engine.onTest = { path, password, _ in
            tried.change { $0.append(password ?? "-") }
            guard password == "right" else { throw password == nil ? passwordRequired : invalidPassword }
            return tested(path)
        }
        engine.onList = { path, _ in listing(path, entries: [entry("a", 5)]) }
        try await open(try folder.file("x.zip"), engine)
        let queue = JobQueue(engine: engine)
        queue.prompter = prompter
        var answers = ["bad", "right"]
        prompter.onPassword = { _ in answers.removeFirst() }
        for _ in 1...2 { queue.add(browser.test, known: browser.passwords) }
        await queue.waitUntilFinished()
        XCTAssertEqual(tried.value, ["-", "bad", "right", "right"])
        XCTAssertEqual(prompter.asked, ["password", "wrong password"])
        // Known ones do not fit, and the user is not told that they were wrong.
        browser.passwords.remember("second")
        engine.onTest = { path, password, _ in
            guard password == "third" else { throw invalidPassword }
            return tested(path)
        }
        answers = ["third"]
        prompter.asked = []
        queue.add(browser.test, known: browser.passwords)
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.asked, ["password"])
        XCTAssertEqual(browser.passwords.all, ["right", "third", "second"])
        // Closed: nothing is kept, and nothing is learned.
        browser.close()
        XCTAssertEqual(browser.passwords.all, [])
        browser.passwords.remember("late")
        XCTAssertEqual(browser.passwords.all, [])
    }

    func testTheLimitForADrag() {
        XCTAssertEqual(ArchiveBrowser.dragLimit(.zip, .max), 500)
        XCTAssertEqual(ArchiveBrowser.dragLimit(.sevenZ, 0), 500)
        XCTAssertEqual(ArchiveBrowser.dragLimit(.sevenZ, 20_000_000), 500)
        XCTAssertEqual(ArchiveBrowser.dragLimit(.rar, 100_000_000), 100)
        XCTAssertEqual(ArchiveBrowser.dragLimit(.tarXz, .max), 10)
    }

    /// The other app may use the older file otherwise.
    func testKeepBothTellsWhereTheItemIs() async throws {
        try await open(folder.tar([("a.txt", "theirs")]))
        XCTAssertTrue(FileManager.default.createFile(atPath: target.exactPath + "/a.txt", contents: Data("mine".utf8)))
        prompter.onConflict = { _ in (.keepBoth, false) }
        let error = await browser.promise(of: try row("a.txt")).keep(at: target.appending(exactName: "a.txt"), in: queue)
        XCTAssertTrue(error?.localizedDescription.contains("a 2.txt") ?? false, "\(String(describing: error))")
        XCTAssertEqual(read(target.appending(exactName: "a.txt")), "mine")
        XCTAssertEqual(read(target.appending(exactName: "a 2.txt")), "theirs")
    }
}
