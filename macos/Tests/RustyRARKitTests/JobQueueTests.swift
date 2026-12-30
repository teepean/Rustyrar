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

    /// One change for all that wait. One for each took seconds with thousands of jobs.
    func testCancelAllOfManyIsOneChange() async throws {
        let archive = try folder.file("a")
        let started = Signal()
        engine.onTest = { _, _, call in started.set(); call.cancelled.wait(); throw cancelled }
        (1...500).forEach { _ in queue.add(.test(archive)) }
        await started.wait()
        var changes = 0
        let watching = queue.$jobs.dropFirst().sink { _ in changes += 1 }
        await queue.cancelAll()
        watching.cancel()
        XCTAssertLessThan(changes, 10)
        XCTAssertEqual(queue.jobs.count, 100)
        XCTAssertTrue(queue.jobs.allSatisfy { $0.state == .cancelled })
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
        let never = Signal.never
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

    /// The answer comes while the job is paused, and the work then waits.
    func testPauseWhileAQuestionIsOpen() async throws {
        let archive = folder.url.appending(exactName: "a.zip")
        _ = try await RustEngine().create(CreateRequest(inputs: [try folder.file("a.txt")], outputPath: archive, format: .zip,
                                                        password: "p"), job: EngineJob(), progress: { _ in })
        let asked = Signal(), go = Signal()
        prompter.onPassword = { _ in asked.set(); await go.wait(); return "p" }
        queue = makeQueue(RustEngine())
        queue.add(extraction(archive))
        let id = queue.jobs[0].id
        await asked.wait()
        queue.pause(id)
        go.set()
        await queue.wait { $0[0].progress?.paused == true }
        XCTAssertEqual(queue.jobs[0].state, .paused)
        queue.resume(id)
        await queue.waitUntilFinished()
        guard case .done = queue.jobs[0].state else { return XCTFail("\(queue.jobs[0].state)") }
        XCTAssertEqual(read(folder.url.appending(exactName: "a").appending(exactName: "a.txt")), "hello")
    }

    func testCancelAllOnAPausedJob() async throws {
        let work = try creation()
        queue = makeQueue(RustEngine())
        queue.add(work)
        queue.pause(queue.jobs[0].id)
        await queue.wait { $0[0].progress?.paused == true }
        await queue.cancelAll()
        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertEqual(folder.names, ["input"])
    }

    func testWithoutAPrompterAQuestionCancels() async throws {
        let archive = try folder.file("a.zip")
        queue.prompter = nil
        let choice = Shared<ConflictChoice?>(nil)
        engine.onExtract = { request, call in
            let answer = call.conflict(request.archivePath)
            choice.change { $0 = answer }
            // The engine would notice the cancel now.
            call.cancelled.wait()
            throw cancelled
        }
        queue.add(extraction(archive))
        await queue.waitUntilFinished()
        XCTAssertEqual(choice.value, .skip)
        engine.onList = { _, _ in throw passwordRequired }
        queue.add(extraction(archive))
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs.map(\.state), [.cancelled, .cancelled])
    }

    func testFinishedJobsDoNotPileUp() async throws {
        let archive = try folder.file("a")
        (0..<(JobQueue.finishedLimit + 20)).forEach { _ in queue.add(.test(archive)) }
        await queue.waitUntilFinished()
        // The window has not looked yet.
        XCTAssertEqual(queue.jobs.count, JobQueue.finishedLimit + 20)
        queue.wasTaken(queue.jobs)
        let last = queue.add(.test(archive))
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs.count, JobQueue.finishedLimit)
        XCTAssertEqual(queue.jobs.last?.id, last)
    }

    func testMissingFilesGiveAClearMessage() async throws {
        let gone = folder.url.appending(exactName: "gone.zip")
        queue.add(.test(gone))
        queue.add(extraction(gone))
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

    /// After the second one, it can be that the files have different passwords.
    func testTheHintAfterTwoWrongPasswords() async throws {
        engine.onList = { path, password in
            guard let password else { throw passwordRequired }
            guard password.hasSuffix("right") else { throw invalidPassword }
            return listing(path)
        }
        engine.onExtract = { request, _ in
            guard request.password == "really right" else { throw invalidPassword }
            return summary(request.archivePath)
        }
        let answers = Shared(["bad", "right", "worse", "really right"])
        prompter.onPassword = { _ in answers.change { $0.removeFirst() } }
        let archive = try folder.file("a.zip")
        queue.add(extraction(archive))
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.asked, ["password", "wrong password", "wrong password", "wrong password"])
        XCTAssertEqual(prompter.hints, [false, false, true, true])
        // One from the sheet counts too, and the next archive starts anew.
        prompter.hints = []
        prompter.asked = []
        answers.change { $0 = ["really right"] }
        queue.add(.extract(ExtractRequest(archivePath: archive, target: .here, password: "from the sheet")))
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.asked, ["wrong password"])
        XCTAssertEqual(prompter.hints, [false])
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

    /// The old encryption of ZIP lets one wrong password in 256 through its first check, like an
    /// older RAR does with all of them. That must still be a question, not a damaged archive.
    func testTestAsksAgainWithOldEncryption() async throws {
        try folder.file("a.txt", noise(1000))
        let archive = folder.url.appending(exactName: "old.zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-j", "-P", "right", archive.exactPath, folder.url.exactPath + "/a.txt"]
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)

        var tries = 0
        prompter.onPassword = { wrong in
            XCTAssertEqual(wrong, tries > 0)
            tries += 1
            return tries > 600 ? "right" : "wrong\(tries)"
        }
        queue = makeQueue(RustEngine())
        queue.add(.test(archive))
        await queue.waitUntilFinished()
        XCTAssertEqual(tries, 601)
        XCTAssertEqual(queue.jobs[0].state, .done("No problems were found."))
    }

    /// An older engine says only in the label of the listing what it can't read of a disc image.
    func testATestTellsWhatWasLeftOut() async throws {
        let archive = try folder.file("a.iso"), note = SkippedEntry(path: "a.iso", reason: "its UDF part was not read"), lists = Shared(0)
        for (skipped, label, count) in [([note], "ISO", 1), (nil, "ISO • without its UDF part", 1), (nil, "ISO • without its UDF part • without its Rock Ridge part", 2),
                                        ([], "ISO", 0), (nil, "ISO", 0)] as [([SkippedEntry]?, String, Int)] {
            engine.onTest = { path, _, _ in
                var result = tested(path)
                result.format = .iso
                result.skipped = skipped
                return result
            }
            engine.onList = { path, _ in
                lists.change { $0 += 1 }
                var listing = listing(path)
                listing.formatLabel = label
                return listing
            }
            queue = makeQueue(engine)
            queue.add(.test(archive))
            await queue.waitUntilFinished()
            let job = queue.jobs[0]
            XCTAssertEqual(job.skipped.count, count, label)
            XCTAssertEqual(job.state, .done(count == 0 ? "No problems were found." : "No damage was found. There is something else to know:"))
            XCTAssertEqual(job.isProblem, count > 0)
            XCTAssertTrue(job.skipped.allSatisfy { $0.path == "a.iso" && !$0.reason.isEmpty })
        }
        // Not needed if the engine tells.
        XCTAssertEqual(lists.value, 3)
    }

    /// The engine also puts entries into `skipped` that it has extracted under another name.
    func testTheHeadingFitsAnEntryWithAnotherName() async throws {
        let archive = try folder.file("a.zip")
        for count in 1...2 {
            engine.onExtract = { request, _ in
                var result = summary(request.archivePath)
                result.skipped = (1...count).map { SkippedEntry(path: "X\($0).txt", reason: "extracted as 'X\($0) 2.txt': another entry has this name on this disk") }
                return result
            }
            queue.add(extraction(archive, .here))
            await queue.waitUntilFinished()
            guard case .done(let text)? = queue.jobs.last?.state else { return XCTFail() }
            XCTAssertTrue(text.hasSuffix(count == 1 ? "1 item was skipped or changed." : "2 items were skipped or changed."), text)
            XCTAssertEqual(queue.jobs.last?.details.count, count)
        }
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

    func testAPasswordFromTheSheetIsOnlyRememberedIfItWorked() async throws {
        let archive = try folder.file("a.zip"), known = KnownPasswords()
        func request(_ password: String) -> JobWork { .extract(ExtractRequest(archivePath: archive, target: .here, password: password)) }
        // It can be listed with any password.
        engine.onList = { path, _ in
            var listing = listing(path, entries: [ArchiveEntry(path: "a", name: "a", parent: "", isDir: false, size: 1, encrypted: true)])
            listing.hasEncryptedEntries = true
            return listing
        }
        engine.onExtract = { request, _ in
            guard request.password == "right" else { throw invalidPassword }
            return summary(request.archivePath)
        }
        prompter.onPassword = { _ in nil }
        queue.add(request("wrong"), known: known)
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.asked, ["wrong password"])
        XCTAssertEqual(known.all, [])
        queue.add(request("right"), known: known)
        await queue.waitUntilFinished()
        XCTAssertEqual(known.all, ["right"])
        XCTAssertEqual(prompter.asked, ["wrong password"])
    }

    /// The archive has encrypted files, but none of them was extracted.
    func testAPasswordIsNotProvedByOtherFiles() async throws {
        let archive = try folder.file("a.zip"), known = KnownPasswords()
        engine.onList = { path, _ in
            var listing = listing(path, entries: [ArchiveEntry(path: "open.txt", name: "open.txt", parent: "", isDir: false, size: 1),
                                                  ArchiveEntry(path: "secret/s.txt", name: "s.txt", parent: "secret", isDir: false, size: 1, encrypted: true)])
            listing.hasEncryptedEntries = true
            return listing
        }
        func extract(_ entries: [String]) async {
            queue.add(.extract(ExtractRequest(archivePath: archive, target: .here, password: "typo", selectedEntries: entries)), known: known)
            await queue.waitUntilFinished()
        }
        await extract(["open.txt"])
        XCTAssertEqual(known.all, [])
        engine.onExtract = { request, _ in summary(request.archivePath, skipped: [SkippedEntry(path: "secret/s.txt", reason: "exists")]) }
        await extract([])
        XCTAssertEqual(known.all, [])
        engine.onExtract = { request, _ in summary(request.archivePath) }
        await extract(["secret"])
        XCTAssertEqual(known.all, ["typo"])
    }

    func testAFileThatCouldNotBePutBackIsToldAfterACancel() {
        let file = URL(exactPath: "/x/.hidden/a")
        let error = NotPutBack(files: [(name: "a", place: file)])
        XCTAssertEqual(JobQueue.state(after: error, isCancelled: true), .failed(error.localizedDescription))
        XCTAssertEqual(JobQueue.state(after: EngineError(code: "io", message: "x"), isCancelled: true), .cancelled)
        XCTAssertEqual(JobQueue.state(after: CancellationError(), isCancelled: false), .cancelled)
    }

    /// Others on this Mac can't look into it.
    func testTheFolderForAnEmailIsPrivate() async throws {
        let output = folder.url.appending(exactName: "mail/x/a.zip")
        engine.onCreate = { request, _ in
            for path in ["mail", "mail/x"] {
                var info = stat()
                XCTAssertEqual(lstat(request.outputPath.exactPath.components(separatedBy: "/mail/")[0] + "/" + path, &info), 0)
                XCTAssertEqual(info.st_mode & 0o777, 0o700)
            }
            return summary(request.outputPath)
        }
        queue.add(.create(CreateRequest(inputs: [try folder.file("a")], outputPath: output, format: .zip), thenEmail: true))
        await queue.waitUntilFinished()
        XCTAssertTrue(queue.jobs[0].state.isFinished)
        guard case .done = queue.jobs[0].state else { return XCTFail("\(queue.jobs[0].state)") }
    }

    /// The choice of the Extract Files… sheet.
    func testAChoiceForAllExistingFiles() async throws {
        let archive = try folder.file("a.zip"), choices = Shared<[ConflictChoice]>([])
        engine.onExtract = { request, call in
            XCTAssertFalse(request.overwrite)
            for name in ["1", "2"] {
                let choice = call.conflict(URL(exactPath: "/x/\(name)"))
                choices.change { $0.append(choice) }
            }
            return summary(request.archivePath)
        }
        for choice in [ConflictChoice.keepBoth, .skip, .replace] {
            queue.add(extraction(archive), existing: choice)
            await queue.waitUntilFinished()
            XCTAssertEqual(choices.value, [choice, choice])
            choices.change { $0 = [] }
        }
        XCTAssertEqual(prompter.asked, [])
        prompter.onConflict = { _ in (.skip, false) }
        queue.add(extraction(archive))
        await queue.waitUntilFinished()
        XCTAssertEqual(prompter.asked, ["conflict 1", "conflict 2"])
    }

    func testOverwriteDoesNotAsk() async throws {
        let archive = try folder.file("a.zip")
        let choice = Shared<ConflictChoice?>(nil)
        engine.onExtract = { request, call in
            let answer = call.conflict(URL(exactPath: "/x/other"))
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

    /// The folder of a form was fine when the user agreed, but is not any more.
    func testAnotherPlaceKeepsTheNameOfTheFolder() async throws {
        let locked = folder.folder("locked"), other = folder.folder("other"), archive = try folder.file("a.zip")
        chmod(locked.exactPath, 0o555)
        defer { chmod(locked.exactPath, 0o755) }
        prompter.onDestination = { other }
        let form = await ExtractForm.make(for: [archive], engine: engine, defaults: MemoryDefaults())
        form.folder = locked
        for (isOn, target) in [(true, other.appending(exactName: "a")), (false, other)] {
            form.usesOwnFolders = isOn
            queue.add(form.jobs()[0].work)
            await queue.waitUntilFinished()
            XCTAssertEqual(engine.extracted.value.last?.target, .custom(target))
        }
        // From the window of an archive.
        queue.add(extraction(archive, .here).with(target: .custom(locked.appending(exactName: "a")), ownFolder: "a", password: ""))
        await queue.waitUntilFinished()
        XCTAssertEqual(engine.extracted.value.last?.target, .custom(other.appending(exactName: "a")))
    }

    /// The Finder menu and the window say the same name.
    func testTheFolderIsNoPackage() async throws {
        let archive = try folder.file("Foo.app.zip"), place = folder.url.appending(exactName: "Foo")
        queue.add(extraction(archive, .toFolder))
        await queue.waitUntilFinished()
        XCTAssertEqual(engine.extracted.value.last?.target, .custom(place))
        let form = await ExtractForm.make(for: [archive], engine: engine, defaults: MemoryDefaults())
        XCTAssertEqual(form.target, place)
        XCTAssertEqual(extractFolderName(archive), "Foo")
        let browser = ArchiveBrowser(archive: archive, engine: engine, temporary: TemporaryFolders(in: folder.url), order: .init(), askPassword: { _ in nil }, confirmLarge: { _ in false },
                                     confirmOpen: { _ in .cancel }, openFile: { _ in false }, showFile: { _ in })
        XCTAssertEqual(browser.folderName, "Foo")
        browser.close()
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

    /// What is known counts, and nothing is said about the rest.
    func testUnknownSizesAreNoClaim() async throws {
        let archive = try folder.file("a.gz")
        func warning(known: UInt64, free: UInt64?, selected: [String] = [], bomb: UInt64? = nil) async -> ExtractWarning? {
            var unknown = ArchiveEntry(path: "u", name: "u", parent: "", isDir: false, size: 50 << 30)
            unknown.sizeUnknown = true
            let entries = [unknown, ArchiveEntry(path: "k", name: "k", parent: "", isDir: false, size: known)]
            // The sum can have the wrong size in it.
            engine.onList = { path, _ in listing(path, total: 50 << 30, bomb: bomb, entries: entries) }
            self.free.change { $0 = free }
            prompter.warnings = []
            queue.add(.extract(ExtractRequest(archivePath: archive, target: .here, selectedEntries: selected)))
            await queue.waitUntilFinished()
            return prompter.warnings.first
        }
        var found = await warning(known: 0, free: 1)
        XCTAssertNil(found)
        found = await warning(known: 10, free: 10)
        XCTAssertNil(found)
        found = await warning(known: 10, free: 9)
        XCTAssertEqual(found, .lowSpace(needed: 10, free: 9))
        found = await warning(known: 20 << 30, free: .max)
        XCTAssertEqual(found, .large(bytes: 20 << 30))
        found = await warning(known: 10, free: 0, selected: ["u"])
        XCTAssertNil(found)
        // The engine leaves out unknown sizes, but not one that is stated and not confirmed. So it counts, but not
        // for a small file beside it.
        found = await warning(known: 10, free: .max, bomb: 1000)
        XCTAssertEqual(found, .zipBomb(ratio: 1000))
        found = await warning(known: 10, free: .max, selected: ["u"], bomb: 1000)
        XCTAssertEqual(found, .zipBomb(ratio: 1000))
        found = await warning(known: 10, free: .max, selected: ["k"], bomb: 1000)
        XCTAssertNil(found)
    }

    func testTheEndOfAJob() async throws {
        let archive = try folder.file("a")
        let started = Signal()
        engine.onTest = { path, _, call in
            started.set()
            call.cancelled.wait()
            throw cancelled
        }
        let ids = (1...3).map { _ in queue.add(.test(archive)) }
        await started.wait()
        async let first = queue.end(of: ids[0])
        async let second = queue.end(of: ids[1])
        async let third = queue.end(of: ids[2])
        for _ in 1...20 { await Task.yield() }
        queue.cancel(ids[1])
        await queue.cancelAll()
        let ends = await [first, second, third]
        XCTAssertEqual(ends, [.cancelled, .cancelled, .cancelled])
        let again = await queue.end(of: ids[0]), unknown = await queue.end(of: UUID())
        XCTAssertEqual([again, unknown], [.cancelled, .cancelled])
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
        found = await warning(total: 1000, free: 0)
        XCTAssertEqual(found, .lowSpace(needed: 1000, free: 0))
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
        let asked = Signal(), never = Signal.never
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

    private func split(_ name: String) throws -> JobWork {
        try folder.file("big", noise(20_000))
        return .create(CreateRequest(inputs: [folder.url.appending(exactName: "big")],
                                     outputPath: folder.url.appending(exactName: name),
                                     format: .sevenZ, volumeSize: 8192), thenEmail: false)
    }

    /// Volumes that are left over from a longer set would look like a part of the new one.
    func testSplitArchivesDoNotTouchOtherVolumes() async throws {
        for (number, old) in ["new.7z.003", "NEW.7z.0009", "new.7z.001"].enumerated() {
            folder = try TestFolder()
            try folder.file(old)
            queue = makeQueue(RustEngine())
            queue.add(try split("new.7z"))
            await queue.waitUntilFinished()
            XCTAssertEqual(Set(folder.names), ["big", "new 2.7z.001", "new 2.7z.002", "new 2.7z.003", old], "\(number)")
            XCTAssertEqual(read(folder.url.appending(exactName: old)), "hello")
        }
    }

    /// The engine takes a `.001` off, so `old.7z.001` means the set `old.7z`.
    func testSplitOutputThatEndsLikeAVolume() async throws {
        try folder.file("old.7z.001")
        try folder.file("old.7z.002")
        queue = makeQueue(RustEngine())
        queue.add(try split("old.7z.001"))
        await queue.waitUntilFinished()
        XCTAssertEqual(folder.names, ["big", "old 2.7z.001", "old 2.7z.002", "old 2.7z.003", "old.7z.001", "old.7z.002"])
        for name in ["old.7z.001", "old.7z.002"] { XCTAssertEqual(read(folder.url.appending(exactName: name)), "hello") }
        XCTAssertEqual(queue.jobs[0].state, .done("Created \"old 2.7z.001\" and the other files of this archive, 3 in all."))
        guard case .created(let made)? = queue.jobs[0].result else { return XCTFail() }
        XCTAssertEqual(made.outputPath, folder.url.appending(exactName: "old 2.7z.001"))
    }

    /// The other file comes when the engine has begun.
    func testANameTakenAtTheLastMoment() async throws {
        for (work, late, made) in [(try creation(), "new.7z", ["new 2.7z"]),
                                   (try split("new.7z"), "new.7z.005", ["new 2.7z.001", "new 2.7z.002", "new 2.7z.003"])] {
            queue = makeQueue(RustEngine())
            let before = folder.names
            queue.add(work)
            let id = queue.jobs[0].id
            queue.pause(id)
            await queue.wait { $0[0].progress?.paused == true }
            try folder.file(late)
            queue.resume(id)
            await queue.waitUntilFinished()
            XCTAssertEqual(Set(folder.names), Set(before + [late] + made))
            XCTAssertEqual(read(folder.url.appending(exactName: late)), "hello")
        }
    }

    func testAlreadyExistsLeadsToTheNextName() async throws {
        // A name that only the engine sees as taken.
        engine.onCreate = { request, _ in
            XCTAssertFalse(request.overwrite)
            let name = request.outputPath.lastPathComponent
            if name != "new 3.7z" { throw EngineError(code: "already_exists", message: name) }
            return summary(request.outputPath)
        }
        queue.add(try creation())
        await queue.waitUntilFinished()
        XCTAssertEqual(engine.created.value.map(\.outputPath.lastPathComponent), ["new.7z", "new 2.7z", "new 3.7z"])
        XCTAssertEqual(queue.jobs[0].state, .done("Created \"new 3.7z\"."))
    }

    /// An engine that always says so must not keep the job going for ever.
    func testAlreadyExistsGivesUpInTheEnd() async throws {
        engine.onCreate = { _, _ in throw EngineError(code: "already_exists", message: "") }
        queue.add(try creation("deep/new.7z"))
        await queue.waitUntilFinished()
        XCTAssertEqual(engine.created.value.count, 100)
        XCTAssertEqual(queue.jobs[0].state, .failed("A file with the same name is in the way."))
        XCTAssertEqual(folder.names, ["input"])
    }

    func testAFailedOrCancelledCreationLeavesNothing() async throws {
        let work = try creation("\u{E4}/deep/new.7z")
        let before = folder.names
        let started = Signal()
        engine.onCreate = { request, call in
            XCTAssertEqual(access(request.outputPath.deletingLastPathComponent().exactPath, F_OK), 0)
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

    /// The engine can be ready just when the user cancels.
    func testALateCancelOfAnEmailRemovesTheArchive() async throws {
        for volumes in [1, 2] {
            let started = Signal()
            engine.onCreate = { request, call in
                started.set()
                call.cancelled.wait()
                let output = request.outputPath.exactPath
                let files = volumes == 1 ? [output] : [output + ".001", output + ".002"]
                for file in files { close(open(file, O_CREAT | O_EXCL | O_WRONLY, 0o644)) }
                var made = summary(URL(exactPath: files[0]))
                made.volumeCount = volumes
                return made
            }
            guard case .create(var request, _) = try creation("mail/1/a.7z") else { return XCTFail() }
            request.volumeSize = volumes == 1 ? nil : 4096
            queue.add(.create(request, thenEmail: true))
            await started.wait()
            await queue.cancelAll()
            XCTAssertEqual(queue.jobs.last?.state, .cancelled)
            XCTAssertNil(queue.jobs.last?.result)
            XCTAssertEqual(folder.names, ["input"])
        }
        XCTAssertEqual(emailed, [])
    }

    func testPasswordsAreForgotten() async throws {
        let archive = try folder.file("a.zip")
        guard case .create(var secret, _) = try creation() else { return XCTFail() }
        secret.password = "p"
        let extract = JobWork.extract(ExtractRequest(archivePath: archive, target: .here, password: "p"))
        engine.onCreate = { _, _ in throw EngineError(code: "io", message: "") }
        // One that is done, one that failed, and two that never began.
        [extract, .create(secret, thenEmail: false), extract, extract].forEach { queue.add($0) }
        queue.cancel(queue.jobs[2].id)
        await queue.wait { $0[0].state.isFinished }
        await queue.cancelAll()
        XCTAssertEqual(engine.extracted.value.first?.password, "p")
        for job in queue.jobs {
            XCTAssertTrue(job.state.isFinished)
            switch job.work {
            case .extract(let request): XCTAssertNil(request.password)
            case .create(let request, _): XCTAssertNil(request.password)
            default: XCTFail()
            }
        }
    }

    func testChecksumsAreKept() async throws {
        let file = try folder.file("a")
        let values = [FileChecksums.Value(kind: .md5, value: "00")]
        engine.onChecksum = { files, _, _ in files.map { FileChecksums(path: $0, size: 5, values: values) } }
        queue.add(.checksum([file], [.md5]))
        await queue.waitUntilFinished()
        guard case .checksums(let report) = queue.jobs[0].result else { return XCTFail() }
        XCTAssertEqual(report.files, [.init(file: file, outcome: .values(values))])
    }

    func testFreeSpaceIsKnown() throws {
        let missing = folder.url.appending(exactName: "not/yet")
        XCTAssertGreaterThan(try XCTUnwrap(freeSpace(at: missing)), 0)
        // A full disk is not an unknown one.
        XCTAssertEqual(freeSpace(plain: 0, important: 0), 0)
        XCTAssertEqual(freeSpace(plain: 0, important: nil), 0)
        XCTAssertEqual(freeSpace(plain: 5, important: 0), 5)
        XCTAssertEqual(freeSpace(plain: 5, important: 7), 7)
        XCTAssertNil(freeSpace(plain: nil, important: nil))
    }

    // ---- What Finder shows afterwards ----

    private func watchedQueue(_ shown: Shared<[[Job.Place]]>) -> JobQueue {
        let queue = JobQueue(engine: engine, extracted: { places in shown.change { $0.append(places) } })
        queue.prompter = prompter
        return queue
    }

    func testSeveralArchivesAreShownOnceAtTheEnd() async throws {
        let shown = Shared<[[Job.Place]]>([]), archives = try ["a.zip", "b.zip", "c.zip"].map { try folder.file($0) }
        queue = watchedQueue(shown)
        let done = Shared(0)
        engine.onExtract = { request, _ in
            XCTAssertEqual(shown.value.count, 0)
            done.change { $0 += 1 }
            return summary(request.archivePath.deletingPathExtension())
        }
        queue.add(archives.map { extraction($0) })
        await queue.waitUntilFinished()
        XCTAssertEqual(done.value, 3)
        XCTAssertEqual(shown.value, [["a", "b", "c"].map { .item(folder.url.appending(exactName: $0)) }])
    }

    /// Something was extracted, but the message about the failure must not disappear behind Finder.
    func testNothingIsShownAfterAFailure() async throws {
        let shown = Shared<[[Job.Place]]>([]), archives = try ["a.zip", "b.zip", "c.zip"].map { try folder.file($0) }
        queue = watchedQueue(shown)
        engine.onExtract = { request, _ in
            if request.archivePath.lastPathComponent == "b.zip" { throw EngineError(code: "damaged", message: "") }
            return summary(request.archivePath)
        }
        queue.add(archives.map { extraction($0) })
        await queue.waitUntilFinished()
        queue.add(extraction(archives[1]))
        await queue.waitUntilFinished()
        XCTAssertEqual(shown.value, [])
        // The next request has nothing to do with it.
        queue.add(extraction(archives[0]))
        await queue.waitUntilFinished()
        XCTAssertEqual(shown.value.count, 1)
    }

    /// The progress window says what was left out, and Finder must not cover that.
    func testNothingIsShownIfFilesWereLeftOut() async throws {
        let shown = Shared<[[Job.Place]]>([]), archives = try ["a.zip", "b.zip"].map { try folder.file($0) }
        queue = watchedQueue(shown)
        engine.onExtract = { request, _ in
            summary(request.archivePath, skipped: request.archivePath.lastPathComponent == "a.zip" ? [SkippedEntry(path: "x", reason: "y")] : [])
        }
        queue.add(archives.map { extraction($0) })
        await queue.waitUntilFinished()
        XCTAssertEqual(shown.value, [])
    }

    func testCancelledExtractionsAreNotShown() async throws {
        let shown = Shared<[[Job.Place]]>([]), archives = try ["a.zip", "b.zip", "c.zip"].map { try folder.file($0) }
        queue = watchedQueue(shown)
        engine.onExtract = { request, _ in summary(request.archivePath.deletingPathExtension()) }
        // One that waits: the others count.
        queue.add(archives.map { extraction($0) })
        queue.cancel(queue.jobs[2].id)
        await queue.waitUntilFinished()
        XCTAssertEqual(shown.value, [["a", "b"].map { .item(folder.url.appending(exactName: $0)) }])
        // Also the last one that was still open.
        shown.change { $0 = [] }
        let second = Signal()
        engine.onExtract = { request, call in
            guard request.archivePath.lastPathComponent == "b.zip" else { return summary(request.archivePath.deletingPathExtension()) }
            second.set()
            call.cancelled.wait()
            throw cancelled
        }
        queue.add([extraction(archives[0]), extraction(archives[1])])
        await second.wait()
        queue.cancel(queue.jobs[4].id)
        await queue.waitUntilFinished()
        XCTAssertEqual(shown.value, [[.item(folder.url.appending(exactName: "a"))]])
        // Everything, for example to quit.
        shown.change { $0 = [] }
        let started = Signal()
        engine.onExtract = { request, call in
            guard request.archivePath.lastPathComponent == "b.zip" else { return summary(request.archivePath) }
            started.set()
            call.cancelled.wait()
            throw cancelled
        }
        queue.add([extraction(archives[0]), extraction(archives[1])])
        await started.wait()
        await queue.cancelAll()
        XCTAssertEqual(shown.value, [])
    }

    func testOnlyExtractionsIntoAFolderAreShown() async throws {
        let shown = Shared<[[Job.Place]]>([]), archive = try folder.file("a.zip")
        queue = watchedQueue(shown)
        engine.onExtract = { request, _ in
            // What the drag wants is there.
            if case .custom(let staging) = request.target { try Data().write(to: staging.appending(exactName: "x")) }
            return summary(archive)
        }
        queue.add(.deliver(DeliverRequest(archivePath: archive, entry: "x", destination: folder.url.appending(exactName: "x"), kind: .file)))
        queue.add(.test(archive))
        queue.add(try creation())
        await queue.waitUntilFinished()
        XCTAssertEqual(folder.names.contains("x"), true)
        XCTAssertEqual(shown.value, [])
    }

    /// More archives than finished jobs that the queue keeps.
    func testManyArchivesAreAllShown() async throws {
        let shown = Shared<[[Job.Place]]>([]), archives = try (0..<250).map { try folder.file("\($0).zip") }
        queue = watchedQueue(shown)
        engine.onExtract = { request, _ in summary(request.archivePath.deletingPathExtension()) }
        queue.add(archives.map { extraction($0) })
        await queue.waitUntilFinished()
        XCTAssertEqual(shown.value.map(\.count), [250])
    }
}
