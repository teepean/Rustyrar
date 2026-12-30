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
            // Something can still be looked at when the test is over.
            if let needed = me.value { work(needed, step, count) }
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
        try await came.untilFree()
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
            let isBlocked = try await arrival.isBlocked()
            XCTAssertTrue(isBlocked)
            let isFree = Shared(false)
            let waiting = Task { try await arrival.untilFree(); isFree.change { $0 = true } }
            // The other call is about another file.
            needed.endReplacement(call: otherCall)
            XCTAssertFalse(isFree.value)
            end()
            try await waiting.value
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
                let arrival = needed.hold(UUID(), [file]), isBlocked = try await arrival.isBlocked()
                XCTAssertEqual(isBlocked, isAbout, "\(file.exactPath) \(isDone)")
                if isAbout { XCTAssertEqual(arrival.changed()?.file.lastPathComponent, isDone ? volume.lastPathComponent : nil, file.exactPath) }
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
            let arrival = list.hold(UUID(), [needed]), isBlocked = try await arrival.isBlocked()
            XCTAssertTrue(isBlocked, needed.lastPathComponent)
            // It goes back.
            XCTAssertEqual(rename(aside.exactPath, noted.exactPath), 0)
            XCTAssertNil(arrival.changed())
            // The new one comes.
            try replace(noted)
            XCTAssertEqual(arrival.changed(), Arrival.Change(file: noted, archive: needed))
        }
    }

    /// It was not there when the volumes were looked at, a moment ago.
    func testANewVolume() throws {
        let first = try folder.file("s.7z.001"), needed = NeededArchives()
        needed.hold(UUID(), [first])
        XCTAssertTrue(needed.contains(first))
        XCTAssertFalse(needed.mayReplace(try folder.file("s.7z.002"), call: UUID()))
    }

    /// The archive is chosen through a link, and what that leads to is moved aside for a moment.
    func testALinkInTheMiddleOfAReplacement() async throws {
        let file = try folder.file("b.tar"), aside = path("aside"), alias = path("alias.tar"), step = path("step.tar")
        XCTAssertEqual(symlink("step.tar", alias.exactPath), 0)
        XCTAssertEqual(symlink("b.tar", step.exactPath), 0)
        for isReplaced in [false, true] {
            let needed = NeededArchives()
            XCTAssertTrue(needed.mayReplace(file, call: UUID()))
            XCTAssertEqual(rename(file.exactPath, aside.exactPath), 0)
            let arrival = needed.hold(UUID(), [alias]), isBlocked = try await arrival.isBlocked()
            XCTAssertTrue(isBlocked)
            if isReplaced { try folder.file("b.tar") } else { XCTAssertEqual(rename(aside.exactPath, file.exactPath), 0) }
            XCTAssertEqual(arrival.changed() != nil, isReplaced)
        }
    }

    /// The folder on the way is gone for a moment too, so nothing tells whether the note is about the same file.
    func testALinkThatCannotBeFollowed() async throws {
        let sub = folder.folder("sub"), file = sub.appending(exactName: "b.tar"), aside = path("aside"), alias = path("alias.tar")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.exactPath, contents: Data()))
        XCTAssertEqual(symlink("sub/b.tar", alias.exactPath), 0)
        let needed = NeededArchives()
        XCTAssertTrue(needed.mayReplace(file, call: UUID()))
        XCTAssertEqual(rename(sub.exactPath, aside.exactPath), 0)
        let arrival = needed.hold(UUID(), [alias]), isBlocked = try await arrival.isBlocked()
        XCTAssertTrue(isBlocked)
        XCTAssertEqual(rename(aside.exactPath, sub.exactPath), 0)
        XCTAssertNil(arrival.changed())
        try replace(file)
        XCTAssertEqual(arrival.changed()?.file, alias)
    }

    /// Without a note. The file that is there later is not the one that was meant.
    func testALinkWhoseTargetComesLater() async throws {
        let alias = path("alias.tar"), needed = NeededArchives()
        XCTAssertEqual(symlink("b.tar", alias.exactPath), 0)
        let arrival = needed.hold(UUID(), [alias])
        try await arrival.untilFree()
        XCTAssertNil(arrival.changed())
        try folder.file("b.tar")
        XCTAssertNotNil(arrival.changed())
    }

    /// The name that is replaced is another one of the same file, and this one still has it.
    func testAHardLinkIsStillTheSameArchive() async throws {
        let file = try folder.file("a.zip"), other = path("other.zip"), needed = NeededArchives()
        XCTAssertEqual(link(file.exactPath, other.exactPath), 0)
        XCTAssertTrue(needed.mayReplace(file, call: UUID()))
        let arrival = needed.hold(UUID(), [other]), isBlocked = try await arrival.isBlocked()
        XCTAssertTrue(isBlocked)
        try replace(file)
        XCTAssertNil(arrival.changed())
    }

    /// The first bytes of a RAR that has no other volumes, of both kinds.
    static let wholeRARs = [Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00, 0, 0, 0x73, 0x00, 0x00, 13, 0, 0, 0, 0, 0, 0, 0]),
                            Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00, 0, 0, 0, 0, 4, 1, 0, 0, 0, 0, 0, 0])]

    func testWhichRARsAreWhole() {
        let four = Self.wholeRARs[0], five = Self.wholeRARs[1]
        XCTAssertTrue(isWholeRAR([UInt8](four)) && isWholeRAR([UInt8](five)))
        func changed(_ data: Data, _ place: Int, _ value: UInt8) -> [UInt8] {
            var bytes = [UInt8](data)
            bytes[place] = value
            return bytes
        }
        // A volume, another first header (it is encrypted), and not a RAR.
        for bytes in [changed(four, 10, 1), changed(four, 9, 0x74), changed(four, 0, 0), changed(five, 15, 1), changed(five, 13, 4), changed(five, 6, 2)] {
            XCTAssertFalse(isWholeRAR(bytes))
        }
        // With an extra area, the flags come one number later. The size of the header can have two bytes.
        let start = [UInt8](five.prefix(12))
        XCTAssertTrue(isWholeRAR(start + [5, 1, 1, 0x81, 1, 0]))
        XCTAssertFalse(isWholeRAR(start + [5, 1, 1, 0x81, 1, 1]))
        XCTAssertTrue(isWholeRAR(start + [0x85, 1, 1, 0, 4]))
        XCTAssertFalse(isWholeRAR(start + [0x85, 1, 1, 0, 3]))
        for count in 0..<16 { XCTAssertFalse(isWholeRAR([UInt8](five.prefix(count))), "\(count)") }
    }

    /// Their names could be those of volumes, but the archives say that they are not.
    func testSeparateRARsWithNumbers() async throws {
        for (index, whole) in Self.wholeRARs.enumerated() {
            let first = try folder.file("photos\(index) 1.rar", whole), other = try folder.file("photos\(index) 2.rar", whole), needed = NeededArchives()
            let arrival = needed.hold(UUID(), [first])
            try await arrival.untilFree()
            try replace(other)
            XCTAssertNil(arrival.changed())
            let late = NeededArchives()
            XCTAssertTrue(late.mayReplace(other, call: UUID()))
            let isBlocked = try await late.hold(UUID(), [first]).isBlocked()
            XCTAssertFalse(isBlocked)
        }
    }

    func testAnArchiveThatIsAnotherFileNow() async throws {
        let file = try folder.file("a.zip"), first = try folder.file("s.7z.001"), last = try folder.file("s.7z.002"), needed = NeededArchives()
        let whole = needed.hold(UUID(), [file]), split = needed.hold(UUID(), [first])
        try await whole.untilFree()
        try await split.untilFree()
        XCTAssertNil(whole.changed())
        // Changed in place, it is still the same file.
        try Data("more".utf8).write(to: file)
        XCTAssertNil(whole.changed())
        try replace(file)
        XCTAssertEqual(whole.changed()?.file, file)
        XCTAssertNil(split.changed())
        try replace(last)
        XCTAssertEqual(split.changed()?.file, last)
        let again = needed.hold(UUID(), [file, first])
        try await again.untilFree()
        XCTAssertNil(again.changed())
        // The engine tells this better.
        XCTAssertEqual(unlink(file.exactPath), 0)
        XCTAssertNil(again.changed())
    }

    /// The user agreed to replace two files with a drag. Both can be put back until all is done, so nobody may use them until then.
    func testTheNotesOfADrag() async throws {
        let target = folder.folder("target"), files = ["a.zip", "b.zip"], needed = NeededArchives(), replacements = Replacements(needed)
        let staging = try Staging(in: target), arrivals = Shared<[Arrival]>([])
        for name in files { for parent in [target, staging.url] { XCTAssertTrue(FileManager.default.createFile(atPath: parent.appending(exactName: name).exactPath, contents: Data())) } }
        let moves = files.map { Move(from: staging.url.appending(exactName: $0), to: target.appending(exactName: $0), kind: .replace) }
        let places = try carryOut(moves, mayReplace: replacements.mayAlsoReplace) { a, b in
            // Between the last look and the exchange.
            arrivals.change { $0.append(needed.hold(UUID(), [b])) }
            return swapFiles(a, b)
        }
        XCTAssertEqual(places, moves.map(\.to))
        for arrival in arrivals.value {
            let isBlocked = try await arrival.isBlocked()
            XCTAssertTrue(isBlocked)
        }
        for move in moves {
            let isBlocked = try await needed.hold(UUID(), [move.to]).isBlocked()
            XCTAssertTrue(isBlocked, move.to.lastPathComponent)
        }
        replacements.end()
        for (arrival, move) in zip(arrivals.value, moves) {
            try await arrival.untilFree()
            XCTAssertEqual(arrival.changed()?.file, move.to)
        }
        XCTAssertFalse(replacements.mayAlsoReplace(moves[0].to))
        XCTAssertEqual(replacements.kept.map(\.reason), [.needed])
        staging.remove()
    }

    /// Neither side holds the lock while it looks at a disk.
    @MainActor func testTheMainThreadNeverWaitsForAReplacement() async throws {
        let reached = Signal(), goOn = Stop(), file = try folder.file("a.zip"), engine = FakeEngine()
        let needed = NeededArchives { step in
            // In the middle of the look itself.
            guard step == .looking, !reached.isDone else { return }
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
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 1...3 {
                group.addTask {
                    while counts.value.replaced < 300 {
                        let id = UUID(), arrival = needed.hold(id, [worker % 2 == 0 ? file : volume])
                        try await arrival.untilFree()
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
            try await group.waitForAll()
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
            try await arrival.untilFree()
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
        let files = [try folder.file("a.zip"), try folder.file("s.7z.001"), try folder.file("same.zip")], goOn = Stop()
        let blocker = try folder.file("blocker.zip"), name = blocker.lastPathComponent
        engine.onTest = { path, _, _ in
            if path.lastPathComponent == name { goOn.wait() }
            return RustyRARKitTests.tested(path)
        }
        queue.add(.test(blocker))
        let ids = files.map { queue.add(.test($0)) }
        for id in ids { try await queue.arrivals[id]?.untilFree() }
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
        queue.wasSeen([next])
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
        // Also the one that ended well must be seen.
        queue.wasSeen([queue.jobs[1].id])
        XCTAssertFalse(queue.isAllTold)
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
            let isAllTold = await queue.cancelToQuit()
            XCTAssertEqual(isAllTold, files.isEmpty)
        }
        XCTAssertEqual(queue.jobs.last?.details, ["An empty file may be left here: /x/a (why)"])
    }

    /// The first job left a file behind, and the second one runs now. The window shows only that one.
    func testCancellingToQuitAfterAnEarlierProblem() async throws {
        let archive = try folder.file("x.zip"), left = LeftFile(path: URL(exactPath: "/x/a"), now: nil, reason: ""), started = Signal()
        engine.onExtract = { _, _ in throw EngineError(code: "io", message: "", leftFiles: [left]) }
        engine.onTest = { path, _, call in
            started.set()
            call.cancelled.wait()
            throw cancelled
        }
        queue.add(.extract(ExtractRequest(archivePath: archive, target: .here)))
        queue.add(.test(archive))
        await started.wait()
        let isAllTold = await queue.cancelToQuit()
        XCTAssertFalse(isAllTold)
    }

    /// The answer that the system gets when the user quits.
    func testTheReplyAtQuitting() async throws {
        let archive = try folder.file("x.zip"), left = LeftFile(path: URL(exactPath: "/x/a"), now: nil, reason: ""), other = URL(exactPath: "/x/b.zip")
        for (leaves, comes, answer) in [(false, false, true), (true, false, true), (false, true, true), (true, true, true), (true, false, false)] {
            let started = Signal(), steps = Shared<[String]>([])
            engine.onExtract = { _, call in
                started.set()
                call.cancelled.wait()
                throw leaves ? EngineError(code: "io", message: "", leftFiles: [left]) : cancelled
            }
            let id = queue.add(.extract(ExtractRequest(archivePath: archive, target: .here)))
            await started.wait()
            let (ends, newer) = await quit(queue, ask: { answer }, begin: { steps.change { $0.append("begin") } }, end: {
                steps.change { $0.append("end") }
                var late = LateURLs()
                if comes { late.add(other) { _ in false } }
                return late
            }, tell: { steps.change { $0.append("tell") } })
            XCTAssertEqual(ends, answer && !leaves && !comes)
            XCTAssertEqual(newer.urls, comes ? [other] : [])
            XCTAssertEqual(steps.value, !answer ? [] : leaves ? ["begin", "end", "tell"] : ["begin", "end"])
            if !answer { XCTAssertEqual(state(id), .running) }
            // The next time, it ends.
            let isAllTold = await queue.cancelToQuit()
            XCTAssertEqual(isAllTold, answer || !leaves)
            XCTAssertTrue(queue.isAllTold)
        }
    }

    /// The job ends while the question is open, or nobody asks because nothing runs any more.
    func testAProblemThatNobodyHasSeen() async throws {
        let archive = try folder.file("x.zip"), left = LeftFile(path: URL(exactPath: "/x/a"), now: nil, reason: "")
        engine.onExtract = { _, _ in throw EngineError(code: "io", message: "", leftFiles: [left]) }
        let id = queue.add(.extract(ExtractRequest(archivePath: archive, target: .here)))
        await queue.waitUntilFinished()
        XCTAssertFalse(queue.isAllTold)
        let (ends, _) = await quit(queue, ask: { true }, begin: {}, end: { LateURLs() }, tell: {})
        XCTAssertFalse(ends)
        let again = queue.add(.extract(ExtractRequest(archivePath: archive, target: .here)))
        await queue.waitUntilFinished()
        queue.wasSeen([id])
        XCTAssertFalse(queue.isAllTold)
        queue.wasSeen([again])
        XCTAssertTrue(queue.isAllTold)
    }

    /// The queue forgets old jobs. With so many that were waiting behind it, that would be the one that matters.
    func testManyWaitingJobsHideNothing() async throws {
        let archive = try folder.file("x.zip"), left = LeftFile(path: URL(exactPath: "/x/a"), now: nil, reason: "")
        for quits in [false, true] {
            for (work, error) in [(JobWork.extract(ExtractRequest(archivePath: archive, target: .here)), EngineError(code: "cancelled", message: "", leftFiles: [left])),
                                  (.test(archive), EngineError(code: "damaged", message: "")), (.test(archive), nil)] as [(JobWork, EngineError?)] {
                queue = JobQueue(engine: engine, email: { _ in }, freeSpace: { _ in nil })
                let started = Signal(), goOn = Stop()
                engine.onExtract = { _, _ in started.set(); goOn.wait(); throw error! }
                engine.onTest = { path, _, _ in
                    started.set()
                    goOn.wait()
                    if let error { throw error }
                    return tested(path)
                }
                var session = ProgressSession()
                let id = queue.add(work)
                await started.wait()
                for _ in 1...150 { queue.add(.test(archive)) }
                session.update(queue.jobs)
                if quits {
                    async let isAllTold = queue.cancelToQuit()
                    while queue.jobs.contains(where: { $0.state == .waiting }) { await Task.yield() }
                    goOn.signal()
                    let mayQuit = await isAllTold
                    XCTAssertEqual(mayQuit, error?.leftFiles.isEmpty ?? true)
                } else {
                    async let end: Void = queue.cancelAll()
                    while queue.jobs.contains(where: { $0.state == .waiting }) { await Task.yield() }
                    goOn.signal()
                    await end
                }
                // The window looks only now.
                session.update(queue.jobs)
                XCTAssertEqual(session.problems.map(\.id), error?.leftFiles.isEmpty == false ? [id] : [])
                // It was too late to cancel, and the archive is fine.
                XCTAssertEqual(session.tested.map(\.id), error == nil ? [id] : [])
                XCTAssertEqual(session.ending, error?.leftFiles.isEmpty == true ? .closeNow : .stay)
                XCTAssertLessThanOrEqual(queue.jobs.count, 101)
                // Then it can go like the others.
                queue.wasTaken(queue.jobs)
                queue.wasSeen([id])
                engine.onTest = { path, _, _ in tested(path) }
                queue.add(.test(archive))
                await queue.waitUntilFinished()
                XCTAssertFalse(queue.jobs.contains { $0.id == id })
            }
        }
    }

    /// Not cancelled: many jobs end before the window looks again.
    func testManyJobsThatEndQuicklyHideNothing() async throws {
        let archive = try folder.file("x.zip"), bad = try folder.file("bad.zip")
        engine.onTest = { path, _, _ in
            if path == bad { throw EngineError(code: "damaged", message: "") }
            return tested(path)
        }
        let id = queue.add(.test(bad))
        for _ in 1...150 { queue.add(.checksum([archive], [.md5])) }
        await queue.waitUntilFinished()
        var session = ProgressSession()
        session.update(queue.jobs)
        XCTAssertEqual(session.problems.map(\.id), [id])
    }

    // ---- A disk that does not answer ----

    /// `isStuck` tells for which files. They are let go at the end.
    private func hangingQueue(limit: Duration = .seconds(10), _ isStuck: @escaping @Sendable (NeededArchives.Step) -> Bool) -> (JobQueue, Stop, Signal) {
        let goOn = Stop(), reached = Signal()
        let needed = NeededArchives(limit: limit, disk: { $0.folder.lastPathComponent }) { step in
            guard isStuck(step) else { return }
            reached.set()
            goOn.wait()
            // For the next one.
            goOn.signal()
        }
        return (JobQueue(engine: engine, email: { _ in }, freeSpace: { _ in nil }, needed: needed), goOn, reached)
    }

    func testOtherDisksDoNotWaitForOneThatHangs() async throws {
        let far = folder.folder("far"), near = try folder.file("near.zip")
        let (queue, goOn, reached) = hangingQueue { if case .arriving(let file) = $0 { return file.folder == far } else { return false } }
        // More than there are threads for.
        var stuck: [Arrival] = []
        for index in 0..<40 {
            stuck.append(queue.needed.hold(UUID(), [far.appending(exactName: "\(index).zip")]))
            if index % 10 == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
        await reached.wait()
        let id = queue.add(.test(near)), end = await queue.end(of: id)
        XCTAssertEqual(end, fine)
        // Whoever waits for the other disk can be cancelled.
        let waiting = Task { try await stuck[0].untilFree() }
        waiting.cancel()
        let result = await waiting.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        goOn.signal()
        for arrival in stuck { try await arrival.untilFree() }
    }

    func testQuittingDoesNotWaitForADisk() async throws {
        let archive = try folder.file("x.zip")
        let (queue, goOn, reached) = hangingQueue { if case .arriving = $0 { return true } else { return false } }
        let id = queue.add(.test(archive))
        await reached.wait()
        let start = ContinuousClock.now, isAllTold = await queue.cancelToQuit()
        XCTAssertTrue(isAllTold)
        XCTAssertLessThan(.now - start, .seconds(5))
        XCTAssertEqual(queue.jobs.last { $0.id == id }?.state, .cancelled)
        goOn.signal()
    }

    /// The engine itself hangs. Reading can be given up, but not what must be cleaned up.
    func testQuittingWaitsOnlyForWhatWrites() async throws {
        let archive = try folder.file("x.zip")
        for writes in [false, true] {
            let started = Signal(), goOn = Stop(), hasEnded = Shared(false)
            func work() {
                started.set()
                goOn.wait()
                hasEnded.change { $0 = true }
            }
            engine.onTest = { _, _, _ in work(); throw cancelled }
            engine.onExtract = { _, _ in work(); throw cancelled }
            queue.add(writes ? .extract(ExtractRequest(archivePath: archive, target: .here)) : .test(archive))
            await started.wait()
            if writes { DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { goOn.signal() } }
            _ = await queue.cancelToQuit(limit: .milliseconds(50))
            XCTAssertEqual(hasEnded.value, writes)
            goOn.signal()
            await queue.waitUntilFinished()
        }
    }

    /// The extraction goes on, and keeps the file. The next file does not wait at all.
    func testAReplacementDoesNotWaitForADisk() async throws {
        let archive = try folder.file("x.zip"), file = try folder.file("a"), kept = Shared<[Bool]>([])
        let (queue, goOn, _) = hangingQueue(limit: .milliseconds(200)) { $0 == .looking }
        engine.onExtract = { request, call in
            for _ in 0..<20 { kept.change { $0.append(!call.replace!(file)) } }
            return summary(request.archivePath)
        }
        let start = ContinuousClock.now, id = queue.add(.extract(ExtractRequest(archivePath: archive, target: .here)), existing: .replace)
        await queue.waitUntilFinished()
        XCTAssertLessThan(.now - start, .seconds(3))
        XCTAssertEqual(kept.value, Array(repeating: true, count: 20))
        XCTAssertEqual(queue.jobs.last { $0.id == id }?.skipped.map(\.reason),
                       ["saved with a number, because it could not be checked whether the file with this name is still needed"])
        goOn.signal()
        // When the disk answers again, all is as before.
        while !queue.needed.mayReplace(file, call: call) { try await Task.sleep(for: .milliseconds(5)) }
        queue.needed.endReplacement(call: call)
    }

    // ---- Several jobs ----

    /// A volume that somebody replaced. The user knows the job by the name of its archive.
    func testTheMessageNamesTheArchiveOfTheJob() async throws {
        let first = try folder.file("s.7z.001"), last = try folder.file("s.7z.002")
        XCTAssertTrue(queue.needed.mayReplace(last, call: call))
        let id = queue.add(.test(first))
        try replace(last)
        queue.needed.endReplacement(call: call)
        let end = await queue.end(of: id)
        XCTAssertEqual(end, .failed("\"s.7z.002\" can be a part of \"s.7z.001\", and was replaced by another file in the meantime. So nothing was done. Try again to use the new file."))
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
                                         confirmLarge: { _ in false }, confirmOpen: { _ in .cancel }, openFile: { _ in false }, showFile: { _ in }, freeSpace: { _ in nil }, searchDelay: .zero)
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

    /// Very many archives at once, also of one set as far as their names tell. With 1000 of them, a slow
    /// computer needs about as long as the tests wait.
    func testManyArchives() async throws {
        // Those that say that they are whole, and those that do not tell.
        for (name, content) in [("photos", ReplacementNotesTests.wholeRARs[1]), ("empty", Data())] {
            let files = try (1...300).map { try folder.file("\(name) \($0).rar", content) }
            let start = ContinuousClock.now
            let ids = files.map { queue.add(.test($0)) }
            let added = ContinuousClock.now
            await queue.waitUntilFinished()
            print("LAP 300 archives \(name) added: \(added - start), done: \(ContinuousClock.now - added)")
            XCTAssertEqual(state(ids[299]), fine)
            XCTAssertTrue(queue.jobs.allSatisfy { $0.state == fine })
        }
    }
}
