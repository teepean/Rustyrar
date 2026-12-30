import FinderShared
import XCTest
@testable import RustyRARKit

/// Dragging entries out, with the real engine.
@MainActor final class DeliveryTests: XCTestCase {
    private var folder: TestFolder!
    private var target: URL!
    private var prompter: FakePrompter!
    private var queue: JobQueue!

    override func setUp() async throws {
        folder = try TestFolder()
        target = folder.folder("target")
        prompter = FakePrompter()
        queue = JobQueue(engine: RustEngine(), email: { _ in }, freeSpace: { _ in .max })
        queue.prompter = prompter
    }

    override func tearDown() async throws {
        await queue.cancelAll()
        queue = nil
        folder = nil
    }

    /// `top/sub/{a.txt,b.txt,deep/c.txt}`, each with its own name as its content.
    private func archive(password: String? = nil, format: ArchiveFormat = .zip) async throws -> URL {
        let top = folder.folder("top")
        for name in ["sub", "sub/deep"] { XCTAssertEqual(mkdir(top.exactPath + "/" + name, 0o755), 0) }
        for name in ["sub/a.txt", "sub/b.txt", "sub/deep/c.txt"] { write(top.appending(exactName: name), name) }
        let request = CreateRequest(inputs: [top], outputPath: folder.url.appending(exactName: "x.zip"), format: format, password: password)
        return try await RustEngine().create(request, job: EngineJob(), progress: { _ in }).outputPath
    }

    private func write(_ file: URL, _ text: String) {
        XCTAssertTrue(FileManager.default.createFile(atPath: file.exactPath, contents: Data(text.utf8)))
    }

    private func deliver(_ archive: URL, _ entry: String, as name: String? = nil, known: KnownPasswords? = nil) async -> JobQueue.State {
        let place = target.appending(exactName: name ?? URL(exactPath: "/" + entry).lastPathComponent)
        let kind = entry.hasSuffix(".txt") ? EntryKind.file : .folder
        return await queue.end(of: queue.add(.deliver(DeliverRequest(archivePath: archive, entry: entry, destination: place, kind: kind)), known: known))
    }

    /// All files below the target, with their contents.
    private var files: [String: String] {
        var files: [String: String] = [:]
        for case let name as String in FileManager.default.enumerator(atPath: target.exactPath)! {
            if let text = read(target.appending(exactName: name)) { files[name] = text }
        }
        return files
    }

    func testAFileAndAFolder() async throws {
        let archive = try await archive()
        var state = await deliver(archive, "top/sub/a.txt")
        XCTAssertNil(promiseError(for: state))
        XCTAssertEqual(queue.jobs.last?.place, .item(target.appending(exactName: "a.txt")))
        state = await deliver(archive, "top/sub")
        XCTAssertNil(promiseError(for: state))
        XCTAssertEqual(files, ["a.txt": "sub/a.txt", "sub/a.txt": "sub/a.txt", "sub/b.txt": "sub/b.txt", "sub/deep/c.txt": "sub/deep/c.txt"])
        XCTAssertEqual(folder.names(in: target), ["a.txt", "sub"])
    }

    func testAConflictIsAsked() async throws {
        let archive = try await archive()
        for (choice, expected) in [(ConflictChoice.skip, ["a.txt": "mine"]), (.keepBoth, ["a.txt": "mine", "a 2.txt": "sub/a.txt"]),
                                   (.replace, ["a.txt": "sub/a.txt", "a 2.txt": "sub/a.txt"])] {
            write(target.appending(exactName: "a.txt"), "mine")
            prompter.onConflict = { _ in (choice, false) }
            let state = await deliver(archive, "top/sub/a.txt")
            // Without a file, it did not succeed.
            XCTAssertEqual(state == .cancelled, choice == .skip)
            XCTAssertEqual(files, expected)
            // No note is left.
            XCTAssertFalse(queue.needed.hold(UUID(), [archive]).mayHaveToWait)
        }
        XCTAssertEqual(prompter.asked, Array(repeating: "conflict a.txt", count: 3))
        XCTAssertEqual(folder.names(in: target), ["a 2.txt", "a.txt"])
    }

    func testAFolderGoesIntoTheOneThatIsThere() async throws {
        let archive = try await archive()
        XCTAssertEqual(mkdir(target.exactPath + "/sub", 0o755), 0)
        write(target.appending(exactName: "sub/a.txt"), "mine")
        write(target.appending(exactName: "sub/other"), "other")
        write(target.appending(exactName: "sub/deep"), "a file")
        prompter.onConflict = { _ in (.skip, false) }
        let state = await deliver(archive, "top/sub")
        XCTAssertNil(promiseError(for: state))
        XCTAssertEqual(files, ["sub/a.txt": "mine", "sub/other": "other", "sub/deep": "a file", "sub/b.txt": "sub/b.txt"])
        XCTAssertEqual(queue.jobs.last?.skipped.map(\.path).sorted(), ["top/sub/a.txt", "top/sub/deep"])
        XCTAssertEqual(folder.names(in: target), ["sub"])
    }

    func testAFolderNeverReplacesAFileNorTheOtherWayRound() async throws {
        let archive = try await archive()
        write(target.appending(exactName: "sub"), "mine")
        let state = await deliver(archive, "top/sub")
        XCTAssertNotNil(promiseError(for: state))
        XCTAssertEqual(files, ["sub": "mine"])
        XCTAssertEqual(mkdir(target.exactPath + "/a.txt", 0o755), 0)
        prompter.onConflict = { _ in (.replace, false) }
        _ = await deliver(archive, "top/sub/a.txt")
        XCTAssertEqual(files, ["sub": "mine", "a 2.txt": "sub/a.txt"])
    }

    func testACancelledQuestionLeavesNothing() async throws {
        let archive = try await archive()
        XCTAssertEqual(mkdir(target.exactPath + "/sub", 0o755), 0)
        write(target.appending(exactName: "sub/b.txt"), "mine")
        let asked = Signal(), never = Signal.never
        prompter.onConflict = { _ in asked.set(); await never.wait(); return (.replace, true) }
        let place = target.appending(exactName: "sub")
        let id = queue.add(.deliver(DeliverRequest(archivePath: archive, entry: "top/sub", destination: place, kind: .folder)))
        await asked.wait()
        queue.cancel(id)
        let state = await queue.end(of: id)
        XCTAssertEqual((promiseError(for: state) as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(files, ["sub/b.txt": "mine"])
        XCTAssertEqual(folder.names(in: target), ["sub"])
        never.set()
    }

    func testWhatCannotWork() async throws {
        let archive = try await archive()
        var state = await deliver(archive, "top/none")
        XCTAssertNotNil(promiseError(for: state))
        state = await deliver(folder.url.appending(exactName: "gone.zip"), "top/sub")
        XCTAssertNotNil(promiseError(for: state))
        XCTAssertEqual(folder.names(in: target), [])
        XCTAssertEqual(chmod(target.exactPath, 0o555), 0)
        state = await deliver(archive, "top/sub/a.txt")
        XCTAssertNotNil(promiseError(for: state))
        XCTAssertEqual(chmod(target.exactPath, 0o755), 0)
        XCTAssertEqual(folder.names(in: target), [])
    }

    func testPasswordAndReadOnlyFolder() async throws {
        XCTAssertEqual(mkdir(folder.url.exactPath + "/ro", 0o755), 0)
        write(folder.url.appending(exactName: "ro/a"), "a")
        XCTAssertEqual(chmod(folder.url.exactPath + "/ro", 0o555), 0)
        addTeardownBlock { [folder] in chmod(folder!.url.exactPath + "/ro", 0o755) }
        let request = CreateRequest(inputs: [folder.url.appending(exactName: "ro")], outputPath: folder.url.appending(exactName: "ro.zip"),
                                    format: .zip, password: "right")
        let archive = try await RustEngine().create(request, job: EngineJob(), progress: { _ in }).outputPath
        prompter.onPassword = { _ in "right" }
        let known = KnownPasswords()
        known.remember("wrong")
        let state = await deliver(archive, "ro", known: known)
        XCTAssertNil(promiseError(for: state))
        XCTAssertEqual(prompter.asked, ["password"])
        XCTAssertEqual(known.all, ["wrong", "right"])
        XCTAssertEqual(files, ["ro/a": "a"])
        var info = stat()
        XCTAssertEqual(stat(target.exactPath + "/ro", &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o555)
        chmod(target.exactPath + "/ro", 0o755)
    }

    // ---- The moves ----

    func testAFailedMoveTakesTheOthersBack() throws {
        let staging = try Staging(in: target)
        for name in ["new", "both", "over"] { write(staging.url.appending(exactName: name), "theirs") }
        for name in ["both", "over"] { write(target.appending(exactName: name), "mine") }
        let before = files
        func move(_ name: String, _ kind: Move.Kind) -> Move {
            Move(from: staging.url.appending(exactName: name), to: target.appending(exactName: name), kind: kind)
        }
        let moves = [move("new", .new), move("both", .keepBoth), move("over", .replace)]
        XCTAssertThrowsError(try carryOut(moves + [move("missing", .new)]))
        XCTAssertEqual(files, before)
        XCTAssertEqual(try carryOut(moves).map(\.lastPathComponent), ["new", "both 2", "over"])
        staging.remove()
        XCTAssertEqual(files, ["new": "theirs", "both": "mine", "both 2": "theirs", "over": "theirs"])
    }

    /// The user agreed, and since then a job needs the file.
    func testAFileThatIsNeededByNowIsNotReplaced() throws {
        let staging = try Staging(in: target)
        write(staging.url.appending(exactName: "a"), "theirs")
        write(target.appending(exactName: "a"), "mine")
        let move = Move(from: staging.url.appending(exactName: "a"), to: target.appending(exactName: "a"), kind: .replace)
        XCTAssertEqual(try carryOut([move], mayReplace: { $0 != move.to }).map(\.lastPathComponent), ["a 2"])
        staging.remove()
        XCTAssertEqual(files, ["a": "mine", "a 2": "theirs"])
    }

    /// The hidden folder has the user's file then, so it stays and the user is told.
    func testAFileThatCannotBePutBackIsNotLost() throws {
        let staging = try Staging(in: target)
        write(staging.url.appending(exactName: "a"), "theirs")
        write(target.appending(exactName: "a"), "mine")
        let moves = [Move(from: staging.url.appending(exactName: "a"), to: target.appending(exactName: "a"), kind: .replace),
                     Move(from: staging.url.appending(exactName: "missing"), to: target.appending(exactName: "b"), kind: .new)]
        var swaps = 0
        XCTAssertThrowsError(try carryOut(moves, swap: { a, b in
            swaps += 1
            return swaps == 1 ? swapFiles(a, b) : EIO
        })) { error in
            XCTAssertTrue(error is NotPutBack)
            XCTAssertTrue(error.localizedDescription.contains(staging.url.exactPath + "/a"), error.localizedDescription)
        }
        XCTAssertEqual(read(staging.url.appending(exactName: "a")), "mine")
    }

    /// The user agreed to replace a file, and a folder is there by now.
    func testAFolderIsNotReplacedByALateSwap() throws {
        let staging = try Staging(in: target)
        write(staging.url.appending(exactName: "a"), "theirs")
        XCTAssertEqual(mkdir(target.exactPath + "/a", 0o755), 0)
        write(target.appending(exactName: "a/kept"), "mine")
        _ = try carryOut([Move(from: staging.url.appending(exactName: "a"), to: target.appending(exactName: "a"), kind: .replace)])
        staging.remove()
        XCTAssertEqual(files, ["a/kept": "mine", "a 2": "theirs"])
    }

    /// Taken after it was looked at.
    func testANameThatWasJustTaken() throws {
        let staging = try Staging(in: target)
        write(staging.url.appending(exactName: "a"), "theirs")
        write(target.appending(exactName: "a"), "mine")
        _ = try carryOut([Move(from: staging.url.appending(exactName: "a"), to: target.appending(exactName: "a"), kind: .new)])
        staging.remove()
        XCTAssertEqual(files, ["a": "mine", "a 2": "theirs"])
    }
}
