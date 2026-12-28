import Combine
import FinderShared
import XCTest
@testable import RustyRARKit

/// Both sides of `NeededArchives`, with something between their steps.
final class ReplacementNotesTests: XCTestCase {
    private var folder: TestFolder!

    override func setUpWithError() throws { folder = try TestFolder() }
    override func tearDown() { folder = nil }

    private func path(_ name: String) -> URL { folder.url.appending(exactName: name) }

    /// Puts another file at its place, as many programs do when they save.
    private func replace(_ file: URL) throws {
        let new = try folder.file("new \(UUID().uuidString)")
        XCTAssertEqual(rename(new.exactPath, file.exactPath), 0)
    }

    /// `work` gets each step, and how often there was one of its kind.
    private func stepped(_ work: @escaping (NeededArchives, NeededArchives.Step, Int) -> Void) -> (needed: NeededArchives, looks: Shared<Int>) {
        let looks = Shared(0), me = Shared<NeededArchives?>(nil)
        let needed = NeededArchives { step in
            let count = step == .looked ? looks.change { $0 += 1; return $0 } : 1
            work(me.value!, step, count)
        }
        me.change { $0 = needed }
        addTeardownBlock { me.change { $0 = nil } }
        return (needed, looks)
    }

    /// It is found by the first look.
    func testAnArchiveThatComesAfterTheNote() async throws {
        let file = try folder.file("a.zip"), arrival = Shared<Arrival?>(nil)
        let (needed, looks) = stepped { needed, step, _ in
            if step == .noted { arrival.change { $0 = needed.hold(UUID(), [file]) } }
        }
        XCTAssertFalse(needed.mayReplace(file, call: UUID()))
        XCTAssertEqual(looks.value, 1)
        // It has met the note, but that was withdrawn, so this returns.
        let came = try XCTUnwrap(arrival.value)
        XCTAssertTrue(came.mayHaveToWait)
        await came.untilFree()
        XCTAssertNil(came.changed())
    }

    /// The first look was too early, so there is another one.
    func testAnArchiveThatComesAfterTheLook() throws {
        let file = try folder.file("a.zip")
        let (needed, looks) = stepped { needed, step, count in
            if step == .looked, count == 1 { needed.hold(UUID(), [file]) }
        }
        XCTAssertFalse(needed.mayReplace(file, call: UUID()))
        XCTAssertEqual(looks.value, 2)
    }

    func testOtherArchivesThatComeAfterTheLook() throws {
        let file = try folder.file("a.zip"), other = try folder.file("b.zip")
        let (needed, looks) = stepped { needed, step, count in
            if step == .looked, count == 1 { needed.hold(UUID(), [other]) }
        }
        XCTAssertTrue(needed.mayReplace(file, call: UUID()))
        XCTAssertEqual(looks.value, 2)
        // Each time something new, without an end.
        let (busy, more) = stepped { needed, step, _ in
            if step == .looked { needed.hold(UUID(), [other]) }
        }
        XCTAssertFalse(busy.mayReplace(file, call: UUID()))
        XCTAssertEqual(more.value, 10)
        XCTAssertFalse(busy.hold(UUID(), [file]).mayHaveToWait)
    }

    /// One that can't be looked at could be anything.
    func testAFileThatIsNotThere() {
        XCTAssertFalse(NeededArchives().mayReplace(path("missing"), call: UUID()))
    }

    func testWhenANoteGoes() async throws {
        let needed = NeededArchives(), file = try folder.file("a.zip"), other = try folder.file("b.txt"), call = UUID(), otherCall = UUID()
        for end in [{ needed.endReplacement(call: call) }, { XCTAssertTrue(needed.mayReplace(other, call: call)) }] {
            let id = UUID()
            XCTAssertTrue(needed.mayReplace(file, call: call))
            XCTAssertTrue(needed.mayReplace(other, call: otherCall))
            let arrival = needed.hold(id, [file])
            let isBlocked = await arrival.isBlocked()
            XCTAssertTrue(isBlocked)
            let isFree = Shared(false)
            let waiting = Task { await arrival.untilFree(); isFree.change { $0 = true } }
            // The other call is about another file.
            needed.endReplacement(call: otherCall)
            XCTAssertFalse(isFree.value)
            end()
            await waiting.value
            // From now on, it is safe.
            XCTAssertFalse(needed.mayReplace(file, call: call))
            needed.release(id)
        }
    }

    func testWhichFilesANoteIsAbout() async throws {
        let volume = try folder.file("s.7z.002"), first = try folder.file("s.7z.001"), other = try folder.file("t.7z.001"), sub = folder.folder("sub")
        let link = sub.appending(exactName: "x.7z.001"), hard = sub.appending(exactName: "hard.zip"), alias = path("alias")
        XCTAssertEqual(symlink(first.exactPath, link.exactPath), 0)
        XCTAssertEqual(Darwin.link(volume.exactPath, hard.exactPath), 0)
        XCTAssertEqual(symlink(folder.url.exactPath, alias.exactPath), 0)
        let cases = [(volume, true), (first, true), (path("S.7Z.001"), true), (link, true), (hard, true), (alias.appending(exactName: "s.7z.001"), true),
                     (other, false), (sub.appending(exactName: "s.7z.002"), false), (path("s.7z"), false)]
        // Also when the new file is there already, but the note is too.
        for isDone in [false, true] {
            for (file, isAbout) in cases where !(isDone && file == hard) {
                let needed = NeededArchives()
                XCTAssertTrue(needed.mayReplace(volume, call: UUID()))
                if isDone { try replace(volume) }
                let arrival = needed.hold(UUID(), [file]), isBlocked = await arrival.isBlocked()
                XCTAssertEqual(isBlocked, isAbout, "\(file.exactPath) \(isDone)")
                if isAbout { XCTAssertEqual(arrival.changed(), isDone ? volume : nil, file.exactPath) }
                // The other side sees the same.
                XCTAssertEqual(needed.mayReplace(volume, call: UUID()), !isAbout, file.exactPath)
            }
        }
    }

    /// A link moves the old file aside first, so nothing is there for a moment.
    func testInTheMiddleOfAReplacement() async throws {
        let archive = try folder.file("a.zip"), first = try folder.file("s.7z.001"), last = try folder.file("s.7z.002"), aside = path("aside")
        for (noted, needed) in [(archive, archive), (last, first)] {
            let list = NeededArchives()
            XCTAssertTrue(list.mayReplace(noted, call: UUID()))
            XCTAssertEqual(rename(noted.exactPath, aside.exactPath), 0)
            let arrival = list.hold(UUID(), [needed]), isBlocked = await arrival.isBlocked()
            XCTAssertTrue(isBlocked, needed.lastPathComponent)
            // It goes back.
            XCTAssertEqual(rename(aside.exactPath, noted.exactPath), 0)
            XCTAssertNil(arrival.changed())
        }
    }

    /// It was not there when the volumes were looked at, a moment ago.
    func testANewVolume() throws {
        let first = try folder.file("s.7z.001"), needed = NeededArchives()
        needed.hold(UUID(), [first])
        XCTAssertTrue(needed.contains(first))
        XCTAssertFalse(needed.mayReplace(try folder.file("s.7z.002"), call: UUID()))
    }

    func testAnArchiveThatIsAnotherFileNow() async throws {
        let file = try folder.file("a.zip"), first = try folder.file("s.7z.001"), last = try folder.file("s.7z.002"), needed = NeededArchives()
        let whole = needed.hold(UUID(), [file]), split = needed.hold(UUID(), [first])
        await whole.untilFree()
        await split.untilFree()
        XCTAssertNil(whole.changed())
        // Changed in place, it is still the same file.
        try Data("more".utf8).write(to: file)
        XCTAssertNil(whole.changed())
        try replace(file)
        XCTAssertEqual(whole.changed(), file)
        XCTAssertNil(split.changed())
        try replace(last)
        XCTAssertEqual(split.changed(), last)
        let again = needed.hold(UUID(), [file, first])
        await again.untilFree()
        XCTAssertNil(again.changed())
        // The engine tells this better.
        XCTAssertEqual(unlink(file.exactPath), 0)
        XCTAssertNil(again.changed())
    }

    /// Neither side holds the lock while it looks at a disk.
    @MainActor func testTheMainThreadNeverWaitsForAReplacement() async throws {
        let reached = Signal(), goOn = DispatchSemaphore(value: 0), file = try folder.file("a.zip"), engine = FakeEngine()
        let needed = NeededArchives { step in
            guard step == .noted else { return }
            reached.set()
            goOn.wait()
        }
        let replacing = Task.detached { await withCheckedContinuation { done in
            DispatchQueue.global().async { done.resume(returning: needed.mayReplace(file, call: UUID())) }
        } }
        await reached.wait()
        // The engine's thread stands still in the middle, as with a disk that does not answer.
        let queue = JobQueue(engine: engine, email: { _ in }, freeSpace: { _ in nil }, needed: needed), window = UUID()
        let id = queue.add(.test(file))
        needed.hold(window, [file])
        needed.release(window)
        XCTAssertEqual(queue.jobs.map(\.state), [.waiting])
        goOn.signal()
        let answer = await replacing.value
        XCTAssertFalse(answer)
        let end = await queue.end(of: id)
        XCTAssertEqual(end, .done("No problems were found."))
    }

    /// Many come and go while the file is replaced again and again. Whoever is free has it for as long as they need it.
    func testManyThreads() async throws {
        let needed = NeededArchives(), file = try folder.file("s.7z.001"), volume = try folder.file("s.7z.002")
        let users = Shared(0), problems = Shared<[String]>([]), counts = Shared((replaced: 0, kept: 0))
        await withTaskGroup(of: Void.self) { group in
            for worker in 1...3 {
                group.addTask {
                    while counts.value.replaced < 300 {
                        let id = UUID(), arrival = needed.hold(id, [worker % 2 == 0 ? file : volume])
                        await arrival.untilFree()
                        users.change { $0 += 1 }
                        let changed = arrival.changed()
                        await Task.yield()
                        // It was another file before, or it still is the same.
                        if arrival.changed() != changed { problems.change { $0.append("replaced while it was used") } }
                        users.change { $0 -= 1 }
                        needed.release(id)
                        for _ in 0..<(worker * 40) { await Task.yield() }
                    }
                }
            }
            for name in ["x", "y"] {
                group.addTask { [folder] in
                    let call = UUID(), new = folder!.url.appending(exactName: name)
                    while counts.value.replaced < 300 {
                        if needed.mayReplace(volume, call: call) {
                            if users.value != 0 { problems.change { $0.append("allowed while it was used") } }
                            FileManager.default.createFile(atPath: new.exactPath, contents: nil)
                            rename(new.exactPath, volume.exactPath)
                            if users.value != 0 { problems.change { $0.append("used while it was replaced") } }
                            needed.endReplacement(call: call)
                            counts.change { $0.replaced += 1 }
                        } else {
                            counts.change { $0.kept += 1 }
                        }
                        await Task.yield()
                    }
                }
            }
        }
        XCTAssertEqual(problems.value, [])
        XCTAssertGreaterThan(counts.value.kept, 0)
        print("LAP replaced and kept: \(counts.value)")
    }
}

/// Jobs that wait for a replacement, and jobs whose archives have changed.
@MainActor final class PostponedTests: XCTestCase {
    private var folder: TestFolder!
    private var engine: FakeEngine!
    private var queue: JobQueue!
    private var prompter: FakePrompter!
    private let call = UUID()

    override func setUp() async throws {
        folder = try TestFolder()
        engine = FakeEngine()
        prompter = FakePrompter()
        queue = JobQueue(engine: engine, email: { _ in }, freeSpace: { _ in nil })
        queue.prompter = prompter
    }

    override func tearDown() async throws {
        queue.needed.endReplacement(call: call)
        await queue.cancelAll()
        queue = nil
        folder = nil
    }

    private func replace(_ file: URL) throws {
        XCTAssertEqual(rename(try folder.file("new \(UUID().uuidString)").exactPath, file.exactPath), 0)
    }

    private let fine = JobQueue.State.done("No problems were found.")
    private func state(_ id: Job.ID) -> JobQueue.State? { queue.jobs.last { $0.id == id }?.state }

    func testAPostponedJobStartsWhenTheNoteIsGone() async throws {
        let file = try folder.file("a.zip"), other = try folder.file("b.zip")
        XCTAssertTrue(queue.needed.mayReplace(file, call: call))
        let first = queue.add(.test(file)), second = queue.add(.test(other))
        // It does not hold up the one behind it, which had to look first too.
        let end = await queue.end(of: second)
        XCTAssertEqual(end, fine)
        XCTAssertEqual(state(first), .waiting)
        queue.needed.endReplacement(call: call)
        // Nothing was replaced after all.
        let late = await queue.end(of: first)
        XCTAssertEqual(late, fine)
    }

    func testAPostponedJobIsCancelled() async throws {
        let file = try folder.file("a.zip"), tested = Shared(0)
        engine.onTest = { path, _, _ in
            tested.change { $0 += 1 }
            return RustyRARKitTests.tested(path)
        }
        for all in [false, true] {
            XCTAssertTrue(queue.needed.mayReplace(file, call: call))
            let id = queue.add(.test(file)), arrival = try XCTUnwrap(queue.arrivals[id])
            if all { await queue.cancelAll() } else { queue.cancel(id) }
            XCTAssertEqual(state(id), .cancelled)
            XCTAssertFalse(queue.needed.contains(file))
            XCTAssertNil(queue.arrivals[id])
            queue.needed.endReplacement(call: call)
            await arrival.untilFree()
            let next = await queue.end(of: queue.add(.test(file)))
            XCTAssertEqual(next, fine)
            XCTAssertEqual(state(id), .cancelled)
        }
        XCTAssertEqual(tested.value, 2)
    }

    func testAnArchiveThatWasReplacedMeanwhile() async throws {
        let file = try folder.file("a.zip")
        XCTAssertTrue(queue.needed.mayReplace(file, call: call))
        let id = queue.add(.test(file))
        try replace(file)
        queue.needed.endReplacement(call: call)
        await queue.waitUntilFinished()
        guard case .failed(let text)? = state(id) else { return XCTFail("\(queue.jobs)") }
        XCTAssertTrue(text.contains("\"a.zip\" was replaced"), text)
        queue.tryAgain([id])
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs.map(\.state), [fine])
        XCTAssertFalse(queue.jobs[0].canTryAgain)
    }

    /// Without a note: another program saves the archive while other jobs run.
    func testAnArchiveThatChangesBetweenQueuingAndStarting() async throws {
        let volume = try folder.file("s.7z.002")
        let files = [try folder.file("a.zip"), try folder.file("s.7z.001"), try folder.file("same.zip")], goOn = DispatchSemaphore(value: 0)
        let blocker = try folder.file("blocker.zip"), name = blocker.lastPathComponent
        engine.onTest = { path, _, _ in
            if path.lastPathComponent == name { goOn.wait() }
            return RustyRARKitTests.tested(path)
        }
        queue.add(.test(blocker))
        let ids = files.map { queue.add(.test($0)) }
        for id in ids { await queue.arrivals[id]?.untilFree() }
        try replace(files[0])
        try replace(volume)
        goOn.signal()
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs.map(\.canTryAgain), [false, true, true, false])
        XCTAssertEqual(queue.jobs.map { $0.state == fine }, [true, false, false, true])
        guard case .failed(let text)? = state(ids[1]) else { return XCTFail("\(queue.jobs)") }
        XCTAssertTrue(text.contains("s.7z.002"), text)

        // As the progress window does it.
        var session = ProgressSession()
        session.update(queue.jobs)
        XCTAssertEqual(session.ending, .stay)
        session.forget(Array(ids[0...1]))
        queue.tryAgain(Array(ids[0...1]))
        session.update(queue.jobs)
        XCTAssertNil(session.ending)
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs.map(\.state), Array(repeating: fine, count: 4))
        session.update(queue.jobs)
        XCTAssertEqual(session.problems.count, 0)
    }

    /// A new archive must not lose its password because one of its files has changed.
    func testTryAgainKeepsThePassword() async throws {
        let file = try folder.file("a.zip"), output = folder.url.appending(exactName: "new.7z")
        XCTAssertTrue(queue.needed.mayReplace(file, call: call))
        let id = queue.add(.create(CreateRequest(inputs: [file], outputPath: output, format: .sevenZ, password: "secret"), thenEmail: false))
        try replace(file)
        queue.needed.endReplacement(call: call)
        await queue.waitUntilFinished()
        guard case .create(let shown, _) = queue.jobs[0].work else { return XCTFail() }
        XCTAssertNil(shown.password)
        XCTAssertEqual(engine.created.value.count, 0)
        queue.tryAgain([id])
        await queue.waitUntilFinished()
        XCTAssertEqual(engine.created.value.map(\.password), ["secret"])
        // Only once, and not after the window has closed.
        queue.tryAgain([id])
        XCTAssertEqual(queue.jobs.count, 1)
        XCTAssertTrue(queue.needed.mayReplace(file, call: call))
        let next = queue.add(.test(file))
        try replace(file)
        queue.needed.endReplacement(call: call)
        await queue.waitUntilFinished()
        queue.forgetRetries([next])
        queue.tryAgain([next])
        XCTAssertEqual(queue.jobs.last?.id, next)
        XCTAssertTrue(queue.jobs.allSatisfy(\.state.isFinished))
    }

    /// The note of an extraction goes with its next question, and when it ends in any way.
    func testTheNotesOfAnExtraction() async throws {
        let archive = try folder.file("x.zip"), file = try folder.file("a.zip"), other = try folder.file("b.txt"), needed = queue.needed
        func isNoted() -> Bool {
            let id = UUID()
            defer { needed.release(id) }
            return needed.hold(id, [file]).mayHaveToWait
        }
        enum End: CaseIterable { case question, replacement, done, error, cancel }
        for end in End.allCases {
            let noted = Shared<[Bool]>([])
            engine.onExtract = { request, call in
                let replace = try XCTUnwrap(call.replace)
                noted.change { $0.append(isNoted()) }
                XCTAssertTrue(replace(file))
                noted.change { $0.append(isNoted()) }
                switch end {
                case .question: _ = call.conflict(other)
                case .replacement: XCTAssertFalse(replace(archive))
                case .done: return summary(request.archivePath)
                case .error: throw EngineError(code: "io", message: "")
                case .cancel: throw cancelled
                }
                noted.change { $0.append(isNoted()) }
                return summary(request.archivePath)
            }
            queue.add(.extract(ExtractRequest(archivePath: archive, target: .here)), existing: .skip)
            await queue.waitUntilFinished()
            XCTAssertEqual(noted.value, [false, true] + ([.question, .replacement].contains(end) ? [false] : []), "\(end)")
            XCTAssertFalse(isNoted(), "\(end)")
            XCTAssertEqual(queue.jobs.last?.skipped.map(\.path), end == .replacement ? ["x.zip"] : [], "\(end)")
        }
    }

    /// The engine tells it with an error, but then the user enters another password and that works.
    func testLeftFilesOfAnEarlierAttempt() async throws {
        let archive = try folder.file("x.zip"), left = LeftFile(path: URL(exactPath: "/x/a"), now: URL(exactPath: "/x/a 2"), reason: "")
        let answers = Shared<[String?]>(["right", nil])
        prompter.onPassword = { _ in answers.change { $0.removeFirst() } }
        engine.onExtract = { request, _ in
            if request.password == nil { throw EngineError(code: "invalid_password", message: "", leftFiles: [left]) }
            return summary(request.archivePath)
        }
        for _ in 1...2 { queue.add(.extract(ExtractRequest(archivePath: archive, target: .here))) }
        await queue.waitUntilFinished()
        // The second time, the user gives up.
        XCTAssertEqual(queue.jobs[1].state, .cancelled)
        XCTAssertEqual(queue.jobs.map(\.leftFiles), [[left], [left]])
        XCTAssertTrue(queue.jobs.allSatisfy(\.isProblem))
    }

    /// The app must not end before the user has seen it.
    func testCancellingToQuit() async throws {
        let archive = try folder.file("x.zip"), left = LeftFile(path: URL(exactPath: "/x/a"), now: nil, reason: "why")
        for files in [[], [left]] {
            let started = Signal()
            engine.onExtract = { _, call in
                started.set()
                call.cancelled.wait()
                throw EngineError(code: "cancelled", message: "", leftFiles: files)
            }
            queue.add(.extract(ExtractRequest(archivePath: archive, target: .here)))
            await started.wait()
            let mustBeSeen = await queue.cancelAll()
            XCTAssertEqual(mustBeSeen, !files.isEmpty)
        }
        XCTAssertEqual(queue.jobs.last?.details, ["An empty file may be left here: /x/a (why)"])
    }

    /// The window reads the archive when nothing is replacing it any more.
    func testAWindowWaits() async throws {
        let file = try folder.file("a.zip"), needed = queue.needed, listed = Shared(0)
        engine.onList = { path, _ in
            listed.change { $0 += 1 }
            return listing(path)
        }
        func open() -> ArchiveBrowser {
            let browser = ArchiveBrowser(archive: file, engine: engine, temporary: TemporaryFolders(in: folder.url), order: .init(), askPassword: { _ in nil },
                                         confirmLarge: { _ in false }, openFile: { _ in false }, freeSpace: { _ in nil }, searchDelay: .zero)
            browser.load(after: needed.hold(UUID(), [file]))
            return browser
        }
        func wait(for browser: ArchiveBrowser, _ isReached: @escaping (Bool, ArchiveBrowser.State) -> Bool) async {
            let reached = Signal()
            let watching = browser.$isPostponed.combineLatest(browser.$state).first(where: isReached).sink { _ in reached.set() }
            await reached.wait()
            watching.cancel()
        }
        XCTAssertTrue(needed.mayReplace(file, call: call))
        let browser = open(), closed = open()
        await wait(for: browser) { isPostponed, _ in isPostponed }
        await wait(for: closed) { isPostponed, _ in isPostponed }
        // Reading it again does not go around that.
        browser.load()
        closed.close()
        XCTAssertEqual(browser.state, .reading)
        XCTAssertEqual(listed.value, 0)
        needed.endReplacement(call: call)
        await wait(for: browser) { _, state in state == .open }
        XCTAssertFalse(browser.isPostponed)
        XCTAssertEqual(listed.value, 1)
        browser.close()
    }

    /// Very many archives at once, also of one set as far as their names tell.
    func testManyArchives() async throws {
        let files = try (1...1000).map { try folder.file("photos \($0).rar", Data()) }
        let start = ContinuousClock.now
        let ids = files.map { queue.add(.test($0)) }
        let added = ContinuousClock.now
        await queue.waitUntilFinished()
        print("LAP 1000 archives added: \(added - start), done: \(ContinuousClock.now - added)")
        XCTAssertEqual(state(ids[999]), fine)
        XCTAssertTrue(queue.jobs.allSatisfy { $0.state == fine })
    }
}
