import FinderShared
import XCTest
@testable import RustyRARKit

@MainActor
final class JobQueueTests: XCTestCase {
    private var folder: TestFolder!
    private var engine: FakeEngine!
    private var prompter: FakePrompter!
    private var queue: JobQueue!
    private var emailed: [URL] = []
    private let free = Shared<UInt64?>(.max)

    override func setUp() async throws {
        folder = try TestFolder()
        engine = FakeEngine()
        prompter = FakePrompter()
        emailed = []
        free.change { $0 = .max }
        queue = makeQueue(engine)
    }

    override func tearDown() async throws {
        await queue.cancelAll()
        queue = nil
        folder = nil
    }

    private func makeQueue(_ engine: ArchiveEngine) -> JobQueue {
        let queue = JobQueue(engine: engine, email: { [unowned self] in emailed.append($0.outputPath) },
                             freeSpace: { [free] _ in free.value })
        queue.prompter = prompter
        return queue
    }

    private func extraction(_ archive: URL, _ target: ExtractTarget = .toFolder) -> JobWork {
        .extract(ExtractRequest(archivePath: archive, target: target))
    }

    private func creation(_ name: String = "new.7z", in parent: URL? = nil, thenEmail: Bool = false) throws -> JobWork {
        let input = folder.url.appending(exactName: "input")
        if !folder.names.contains("input") { try folder.file("input") }
        let output = (parent ?? folder.url).appending(exactName: name)
        return .create(CreateRequest(inputs: [input], outputPath: output, format: .sevenZ), thenEmail: thenEmail)
    }

    // ---- The queue ----

    func testJobsRunOneAtATime() async throws {
        let archives = try ["1", "2", "3"].map { try folder.file($0) }
        let running = Shared(0), most = Shared(0), order = Shared<[String]>([])
        engine.onTest = { path, _, _ in
            let now = running.change { $0 += 1; return $0 }
            defer { running.change { $0 -= 1 } }
            most.change { $0 = max($0, now) }
            order.change { $0.append(path.lastPathComponent) }
            if path.lastPathComponent == "2" { throw EngineError(code: "damaged", message: "bad") }
            return tested(path)
        }
        archives.forEach { queue.add(.test($0)) }
        XCTAssertEqual(queue.jobs.map(\.state), [.running, .waiting, .waiting])
        await queue.waitUntilFinished()
        XCTAssertEqual(most.value, 1)
        XCTAssertEqual(order.value, ["1", "2", "3"])
        XCTAssertEqual(queue.jobs[1].state, .failed("The archive is damaged.\nbad"))
        XCTAssertEqual(queue.jobs[2].result, .tested(tested(archives[2])))
        guard case .done = queue.jobs[2].state else { return XCTFail() }
    }

    func testCancelAllFinishesBeforeReturning() async throws {
        let archive = try folder.file("a")
        let started = Signal(), ended = Shared(false), calls = Shared(0)
        engine.onTest = { _, _, call in
            calls.change { $0 += 1 }
            started.set()
            call.cancelled.wait()
            // The engine still has to clean up.
            _ = noise(5_000_000)
            ended.change { $0 = true }
            throw cancelled
        }
        (1...3).forEach { _ in queue.add(.test(archive)) }
        await started.wait()
        await queue.cancelAll()
        XCTAssertTrue(ended.value)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(queue.jobs.map(\.state), [.cancelled, .cancelled, .cancelled])
    }

    func testCancelOneWaitingJob() async throws {
        let archive = try folder.file("a")
        let calls = Shared(0)
        engine.onTest = { path, _, _ in calls.change { $0 += 1 }; return tested(path) }
        (1...3).forEach { _ in queue.add(.test(archive)) }
        queue.cancel(queue.jobs[1].id)
        XCTAssertEqual(queue.jobs[1].state, .cancelled)
        await queue.waitUntilFinished()
        XCTAssertEqual(calls.value, 2)
    }

    /// No question may keep a cancelled job alive, even if it is never answered.
    func testCancelWhileAQuestionIsOpen() async throws {
        let archive = try folder.file("a.zip")
        let locked = folder.folder("locked")
        chmod(locked.exactPath, 0o555)
        defer { chmod(locked.exactPath, 0o755) }
        let never = Signal()
        prompter.onPassword = { _ in await never.wait(); return "x" }
        prompter.onConflict = { _ in await never.wait(); return (.replace, true) }
        prompter.onDestination = { await never.wait(); return locked }
        prompter.onLarge = { await never.wait(); return true }

        let choice = Shared<ConflictChoice?>(nil)
        engine.onExtract = { request, call in
            let answer = call.conflict(request.archivePath)
            choice.change { $0 = answer }
            throw cancelled
        }
        for question in ["password", "destination locked", "large", "conflict a.zip"] {
            engine.onList = { path, _ in
                if question == "password" { throw passwordRequired }
                return listing(path, bomb: question == "large" ? 1000 : nil)
            }
            prompter.asked = []
            let asked = Signal()
            queue.add(extraction(archive, .custom(question == "destination locked" ? locked : folder.url)))
            let watch = Task { while prompter.asked.isEmpty { await Task.yield() }; asked.set() }
            await asked.wait()
            await watch.value
            XCTAssertEqual(prompter.asked, [question])
            await queue.cancelAll()
            XCTAssertEqual(queue.jobs.last?.state, .cancelled, question)
        }
        XCTAssertEqual(choice.value, .skip)
        never.set()
    }

    func testPauseAndProgress() async throws {
        let source = try folder.file("a.txt")
        let archive = folder.url.appending(exactName: "a.zip")
        _ = try await RustEngine().create(CreateRequest(inputs: [source], outputPath: archive, format: .zip),
                                          job: EngineJob(), progress: { _ in })
        queue = makeQueue(RustEngine())
        queue.add(.test(archive))
        let id = queue.jobs[0].id
        queue.pause(id)
        XCTAssertEqual(queue.jobs[0].state, .paused)
        await queue.wait { $0[0].progress?.paused == true }
        XCTAssertEqual(queue.jobs[0].state, .paused)
        queue.resume(id)
        XCTAssertEqual(queue.jobs[0].state, .running)
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs[0].progress?.operation, "test")
        guard case .done = queue.jobs[0].state else { return XCTFail() }
        // Too late for either.
        queue.pause(id)
        queue.cancel(id)
        guard case .done = queue.jobs[0].state else { return XCTFail() }
    }

    func testFinishedJobsDoNotPileUp() async throws {
        let archive = try folder.file("a")
        (0..<(JobQueue.finishedLimit + 20)).forEach { _ in queue.add(.test(archive)) }
        let last = queue.jobs.last?.id
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs.count, JobQueue.finishedLimit)
        XCTAssertEqual(queue.jobs.last?.id, last)
    }

    func testMissingFilesGiveAClearMessage() async throws {
        let gone = folder.url.appending(exactName: "gone.zip")
        queue.add(.test(gone))
        queue.add(extraction(gone))
        queue.add(.checksum([gone], [.md5]))
        queue.add(.create(CreateRequest(inputs: [gone], outputPath: folder.url.appending(exactName: "x.zip"), format: .zip),
                          thenEmail: false))
        await queue.waitUntilFinished()
        for job in queue.jobs { XCTAssertEqual(job.state, .failed("\"gone.zip\" no longer exists.")) }
        XCTAssertEqual(folder.names, [])
    }

    // ---- Passwords ----

    func testWrongPasswordAsksAgainThenSucceeds() async throws {
        engine.onList = { path, password in
            guard let password else { throw passwordRequired }
            guard password == "right" else { throw invalidPassword }
            return listing(path)
        }
        let answers = Shared(["bad", "right"])
        prompter.onPassword = { _ in answers.change { $0.removeFirst() } }
        queue.add(extraction(try folder.file("a.zip")))
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.asked, ["password", "wrong password"])
        XCTAssertEqual(engine.extracted.value.map(\.password), ["right"])
        guard case .done = queue.jobs[0].state else { return XCTFail() }
        XCTAssertFalse("\(queue.jobs)".contains("right"))
    }

    /// Many archives can be listed without a password, but not extracted or tested.
    func testPasswordNeededOnlyLater() async throws {
        let archive = try folder.file("a.zip")
        engine.onExtract = { request, _ in
            guard request.password == "right" else { throw request.password == nil ? passwordRequired : invalidPassword }
            return summary(request.archivePath)
        }
        engine.onTest = { path, password, _ in
            guard password == "right" else { throw password == nil ? passwordRequired : invalidPassword }
            return tested(path)
        }
        prompter.onPassword = { wrong in wrong ? "right" : "bad" }
        queue.add(extraction(archive))
        queue.add(.test(archive))
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.asked, ["password", "wrong password", "password", "wrong password"])
        for job in queue.jobs { guard case .done = job.state else { return XCTFail("\(job.state)") } }
    }

    func testCancelAtPasswordLeavesNothing() async throws {
        let source = try folder.file("a.txt")
        for format in [ArchiveFormat.zip, .sevenZ] {
            let archive = folder.url.appending(exactName: "secret.\(format.rawValue)")
            _ = try await RustEngine().create(CreateRequest(inputs: [source], outputPath: archive, format: format, password: "p"),
                                              job: EngineJob(), progress: { _ in })
            let before = folder.names
            let queue = makeQueue(RustEngine())
            prompter.onPassword = { wrong in wrong ? nil : "bad" }
            prompter.asked = []
            queue.add(extraction(archive))
            await queue.waitUntilFinished()
            XCTAssertEqual(queue.jobs[0].state, .cancelled)
            XCTAssertEqual(prompter.asked, ["password", "wrong password"])
            XCTAssertEqual(folder.names, before)
        }
    }

    // ---- Extracting ----

    func testApplyToAllAsksOnce() async throws {
        let archive = try folder.file("a.zip")
        let choices = Shared<[ConflictChoice]>([])
        engine.onExtract = { request, call in
            for name in ["1", "2", "3"] {
                let choice = call.conflict(URL(exactPath: "/x/\(name)"))
                choices.change { $0.append(choice) }
            }
            return summary(request.archivePath)
        }
        prompter.onConflict = { file in (file.lastPathComponent == "1" ? .replace : .keepBoth, file.lastPathComponent == "2") }
        // The next job asks again.
        queue.add(extraction(archive))
        queue.add(extraction(archive))
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.asked, ["conflict 1", "conflict 2", "conflict 1", "conflict 2"])
        XCTAssertEqual(choices.value, [.replace, .keepBoth, .keepBoth, .replace, .keepBoth, .keepBoth])
    }

    func testOverwriteDoesNotAsk() async throws {
        let archive = try folder.file("a.zip")
        let choice = Shared<ConflictChoice?>(nil)
        engine.onExtract = { request, call in
            let answer = call.conflict(request.archivePath)
            choice.change { $0 = answer }
            return summary(request.archivePath)
        }
        queue.add(.extract(ExtractRequest(archivePath: archive, target: .here, overwrite: true)))
        await queue.waitUntilFinished()
        XCTAssertEqual(choice.value, .replace)
        XCTAssertEqual(prompter.asked, [])
    }

    func testReadOnlyDestinationAsksForAnother() async throws {
        let locked = folder.folder("locked"), other = folder.folder("other")
        let archive = locked.appending(exactName: "\u{E4}.zip")
        XCTAssertTrue(FileManager.default.createFile(atPath: archive.exactPath, contents: Data()))
        chmod(locked.exactPath, 0o555)
        defer { chmod(locked.exactPath, 0o755) }

        // The first answer is not better.
        let answers = Shared([locked, other])
        prompter.onDestination = { answers.change { $0.removeFirst() } }
        queue.add(extraction(archive, .toFolder))
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.asked.count, 2)
        guard case .custom(let target)? = engine.extracted.value.last?.target else { return XCTFail() }
        // Still in a folder with the name of the archive.
        XCTAssertEqual(target.exactPath, other.exactPath + "/\u{E4}")

        answers.change { $0 = [other] }
        queue.add(extraction(archive, .here))
        queue.add(try creation(in: locked))
        answers.change { $0 = [other, other] }
        await queue.waitUntilFinished()
        XCTAssertEqual(engine.extracted.value.last?.target, .custom(other))
        XCTAssertEqual(engine.created.value.last?.outputPath, other.appending(exactName: "new.7z"))

        prompter.onDestination = { nil }
        queue.add(extraction(archive, .here))
        queue.add(try creation(in: locked))
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs.suffix(2).map(\.state), [.cancelled, .cancelled])
        XCTAssertEqual(engine.extracted.value.count, 2)
        XCTAssertEqual(engine.created.value.count, 1)
    }

    func testAFileInTheWayOfTheFolder() async throws {
        let archive = try folder.file("a.zip")
        try folder.file("a")
        let other = folder.folder("other")
        prompter.onDestination = { other }
        queue.add(extraction(archive, .toFolder))
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.asked, ["destination a"])
        XCTAssertEqual(engine.extracted.value.last?.target, .custom(other.appending(exactName: "a")))
    }

    func testLowSpaceAsksFirst() async throws {
        let archive = try folder.file("a.zip")
        engine.onList = { path, _ in listing(path, total: 1000) }
        free.change { $0 = 999 }
        queue.add(extraction(archive))
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.warnings, [.lowSpace(needed: 1000, free: 999)])
        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertEqual(engine.extracted.value.count, 0)

        prompter.onLarge = { true }
        queue.add(extraction(archive))
        await queue.waitUntilFinished()
        XCTAssertEqual(engine.extracted.value.count, 1)
    }

    func testOnlyTheMostImportantWarning() async throws {
        let archive = try folder.file("a.zip")
        let huge: UInt64 = 20 << 30
        func warning(total: UInt64, bomb: UInt64? = nil, free: UInt64?, selected: [String] = []) async -> ExtractWarning? {
            let entries = [("d/a", UInt64(7)), ("d/b", 8), ("dd", .max), ("d", 0)].map {
                ArchiveEntry(path: $0.0, name: "", parent: "", isDir: false, size: $0.1)
            }
            engine.onList = { path, _ in listing(path, total: total, bomb: bomb, entries: entries) }
            self.free.change { $0 = free }
            prompter.warnings = []
            queue.add(.extract(ExtractRequest(archivePath: archive, target: .here, selectedEntries: selected)))
            await queue.waitUntilFinished()
            XCTAssertLessThanOrEqual(prompter.warnings.count, 1)
            return prompter.warnings.first
        }
        var found = await warning(total: huge, bomb: 5000, free: 1)
        XCTAssertEqual(found, .zipBomb(ratio: 5000))
        found = await warning(total: huge, free: 1)
        XCTAssertEqual(found, .lowSpace(needed: huge, free: 1))
        found = await warning(total: huge, free: .max)
        XCTAssertEqual(found, .large(bytes: huge))
        // 10 GB is not over 10 GB.
        found = await warning(total: 10_000_000_000, free: .max)
        XCTAssertNil(found)
        // Unknown sizes.
        found = await warning(total: 0, free: 0)
        XCTAssertNil(found)
        found = await warning(total: 1000, free: nil)
        XCTAssertNil(found)
        // Only what is selected counts, and a sum can't overflow.
        found = await warning(total: huge, bomb: 5000, free: 15, selected: ["d"])
        XCTAssertNil(found)
        found = await warning(total: huge, free: 14, selected: ["d", "d/a"])
        XCTAssertEqual(found, .lowSpace(needed: 15, free: 14))
        found = await warning(total: huge, free: 14, selected: ["d", "dd"])
        XCTAssertEqual(found, .lowSpace(needed: .max, free: 14))
    }

    func testSkippedItemsAreToldAndKept() async throws {
        let archive = try folder.file("a.zip")
        let skipped = [SkippedEntry(path: "x", reason: "link"), SkippedEntry(path: "y", reason: "link")]
        engine.onExtract = { request, _ in summary(request.archivePath, skipped: skipped) }
        engine.onCreate = { request, _ in summary(request.outputPath, skipped: [skipped[0]]) }
        queue.add(extraction(archive))
        queue.add(try creation())
        await queue.waitUntilFinished()
        guard case .done(let two) = queue.jobs[0].state, case .done(let one) = queue.jobs[1].state else { return XCTFail() }
        XCTAssertTrue(two.contains("2 items were skipped or changed."), two)
        XCTAssertTrue(one.contains("1 item was skipped or changed."), one)
        XCTAssertEqual(queue.jobs.map(\.skipped), [skipped, [skipped[0]]])
    }

    /// The question about a file is open while the user cancels, with the real engine.
    func testRealCancelDuringAConflict() async throws {
        let source = try folder.file("a.txt")
        let archive = folder.url.appending(exactName: "x.zip")
        _ = try await RustEngine().create(CreateRequest(inputs: [source], outputPath: archive, format: .zip),
                                          job: EngineJob(), progress: { _ in })
        let before = folder.names
        let asked = Signal(), never = Signal()
        prompter.onConflict = { _ in asked.set(); await never.wait(); return (.replace, true) }
        queue = makeQueue(RustEngine())
        queue.add(extraction(archive, .here))
        await asked.wait()
        await queue.cancelAll()
        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertEqual(folder.names, before)
        never.set()
    }

    // ---- Creating ----

    func testCreatingTakesTheNextFreeName() async throws {
        try folder.file("new.7z")
        try folder.file("new 2.7z")
        // A link that leads nowhere has the name too.
        XCTAssertEqual(symlink("/nowhere", folder.url.exactPath + "/new 3.7z"), 0)
        queue = makeQueue(RustEngine())
        queue.add(try creation())
        await queue.waitUntilFinished()
        XCTAssertEqual(folder.names, ["input", "new 2.7z", "new 3.7z", "new 4.7z", "new.7z"])
        XCTAssertEqual(read(folder.url.appending(exactName: "new.7z")), "hello")
        guard case .created(let made)? = queue.jobs[0].result else { return XCTFail() }
        XCTAssertEqual(made.outputPath.lastPathComponent, "new 4.7z")
    }

    /// Many at once, so that names are taken between looking and creating.
    func testReservedNamesAreNeverShared() async throws {
        let wanted = folder.url.appending(exactName: "a.7z")
        let outputs = Shared<[URL]>([])
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            if let output = try? ReservedOutput(wanted, split: false) { outputs.change { $0.append(output.url) } }
        }
        XCTAssertEqual(outputs.value.count, 64)
        XCTAssertEqual(Set(outputs.value.map(\.exactPath)).count, 64)
        XCTAssertEqual(folder.names.count, 64)
    }

    func testSplitArchivesDoNotTouchOtherVolumes() async throws {
        try folder.file("new.7z.003")
        try folder.file("big", noise(20_000))
        queue = makeQueue(RustEngine())
        queue.add(.create(CreateRequest(inputs: [folder.url.appending(exactName: "big")],
                                        outputPath: folder.url.appending(exactName: "new.7z"),
                                        format: .sevenZ, volumeSize: 8192), thenEmail: false))
        await queue.waitUntilFinished()
        XCTAssertEqual(folder.names, ["big", "new 2.7z.001", "new 2.7z.002", "new 2.7z.003", "new.7z.003"])
        XCTAssertEqual(read(folder.url.appending(exactName: "new.7z.003")), "hello")
    }

    func testAFailedOrCancelledCreationLeavesNothing() async throws {
        let work = try creation("\u{E4}/deep/new.7z")
        let before = folder.names
        let started = Signal()
        engine.onCreate = { request, call in
            // The name is taken from the start.
            XCTAssertEqual(access(request.outputPath.exactPath, F_OK), 0)
            started.set()
            call.cancelled.wait()
            throw cancelled
        }
        queue.add(work)
        await started.wait()
        await queue.cancelAll()
        XCTAssertEqual(folder.names, before)

        engine.onCreate = { _, _ in throw EngineError(code: "io", message: "no space") }
        queue.add(work)
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs.map(\.state), [.cancelled, .failed("A disk or file could not be read or written.\nno space")])
        XCTAssertEqual(folder.names, before)
    }

    func testEmailOnlyAfterSuccess() async throws {
        queue.add(try creation("1.7z", thenEmail: true))
        queue.add(try creation("2.7z"))
        await queue.waitUntilFinished()
        engine.onCreate = { _, _ in throw EngineError(code: "io", message: "") }
        queue.add(try creation("3.7z", thenEmail: true))
        await queue.waitUntilFinished()
        XCTAssertEqual(emailed.map(\.lastPathComponent), ["1.7z"])
    }

    func testChecksumsAreKept() async throws {
        let file = try folder.file("a")
        let sums = [FileChecksums(path: file, size: 5, values: [.init(kind: .md5, value: "00")])]
        engine.onChecksum = { _, _ in sums }
        queue.add(.checksum([file], [.md5]))
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs[0].result, .checksums(sums))
    }

    func testFreeSpaceIsKnown() throws {
        let missing = folder.url.appending(exactName: "not/yet")
        XCTAssertGreaterThan(try XCTUnwrap(freeSpace(at: missing)), 0)
    }
}
