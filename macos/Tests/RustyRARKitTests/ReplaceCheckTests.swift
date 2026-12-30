import FinderShared
import XCTest
@testable import RustyRARKit

/// The real engine, with a moment to do something after it was answered.
final class HookedEngine: ArchiveEngine, @unchecked Sendable {
    private let engine = RustEngine()
    /// On the main thread, after the question about the file was answered, while the engine waits.
    var afterConflict: @MainActor (String) -> Void = { _ in }
    /// On a thread of the engine, before the app is asked.
    var beforeReplace: @Sendable (String, EngineJob) -> Void = { _, _ in }
    /// The same after the app has answered, with the answer.
    var afterReplace: @Sendable (String, Bool) -> Void = { _, _ in }

    func extract(_ request: ExtractRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void,
                 conflict: @escaping @Sendable (URL) -> ConflictChoice, replace: (@Sendable (URL) -> Bool)?) async throws -> OperationSummary {
        try await engine.extract(request, job: job, progress: progress, conflict: { [self] file in
            let choice = conflict(file)
            DispatchQueue.main.sync { MainActor.assumeIsolated { afterConflict(file.lastPathComponent) } }
            return choice
        }, replace: replace.map { replace in
            { @Sendable [self] file in
                beforeReplace(file.lastPathComponent, job)
                let answer = replace(file)
                afterReplace(file.lastPathComponent, answer)
                return answer
            }
        })
    }

    func list(_ path: URL, password: String?) async throws -> ArchiveListing { try await engine.list(path, password: password) }
    func create(_ request: CreateRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> OperationSummary {
        try await engine.create(request, job: job, progress: progress)
    }
    func test(_ path: URL, password: String?, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> TestSummary {
        try await engine.test(path, password: password, job: job, progress: progress)
    }
    func extractEntry(_ path: URL, entry: String, password: String?, to dir: URL, job: EngineJob,
                      progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> ExtractedEntry {
        try await engine.extractEntry(path, entry: entry, password: password, to: dir, job: job, progress: progress)
    }
    func checksum(_ paths: [URL], kinds: [ChecksumKind], job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> [FileChecksums] {
        try await engine.checksum(paths, kinds: kinds, job: job, progress: progress)
    }
    func sevenZDefaults(level: CompressionLevel, totalBytes: UInt64) throws -> SevenZAdvanced { try engine.sevenZDefaults(level: level, totalBytes: totalBytes) }
    func destination(of path: URL, target: ExtractTarget) throws -> URL { try engine.destination(of: path, target: target) }
}

/// An archive that something needs only after the user has agreed to replace it, with the real engine.
@MainActor final class ReplaceCheckTests: XCTestCase {
    private var folder: TestFolder!
    private var prompter: FakePrompter!
    private var engine: HookedEngine!
    private var queue: JobQueue!

    override func setUp() async throws {
        folder = try TestFolder()
        prompter = FakePrompter()
        engine = HookedEngine()
        queue = JobQueue(engine: engine, email: { _ in }, freeSpace: { _ in .max })
        queue.prompter = prompter
    }

    override func tearDown() async throws {
        await queue.cancelAll()
        queue = nil
        folder = nil
    }

    private func path(_ name: String) -> URL { folder.url.appending(exactName: name) }
    private func data(_ file: URL) -> Data? { FileManager.default.contents(atPath: file.exactPath) }
    private func isDone(_ job: Job) -> Bool { if case .done = job.state { return true } else { return false } }

    private func extraction(_ archive: URL) -> JobWork { .extract(ExtractRequest(archivePath: archive, target: .custom(folder.url))) }

    /// A link with this name, which is made only at the end, and a larger file after it that exists too.
    private func archive(withLink name: String) throws -> URL {
        try folder.file("large", Data("old".utf8))
        return try folder.tar([TarItem(name, linkTo: "large"), TarItem("large", String(repeating: "x", count: 1 << 20))], as: "a.tar")
    }

    /// Calls `use` when the link and the larger file may both be replaced, and nothing was replaced yet.
    private func extract(_ archive: URL, _ use: @escaping @MainActor () -> Void) async {
        engine.afterConflict = { if $0 == "large" { use() } }
        queue.add(extraction(archive), existing: .replace)
        await queue.waitUntilFinished()
    }

    private func isLink(_ file: URL) -> Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: file.exactPath)) != nil }

    func testAnArchiveThatIsQueuedAfterReplaceForAll() async throws {
        let first = try archive(withLink: "b.tar"), second = try folder.tar([TarItem("c.txt", "c")], as: "b.tar"), before = data(second)
        await extract(first) { [unowned self] in queue.add(extraction(second)) }
        XCTAssertEqual(data(second), before)
        XCTAssertTrue(isLink(path("b 2.tar")))
        XCTAssertTrue(queue.jobs.allSatisfy(isDone), "\(queue.jobs.map(\.state))")
        XCTAssertEqual(read(path("c.txt")), "c")
        XCTAssertEqual(queue.jobs[0].skipped, [SkippedEntry(path: "b.tar", reason: "saved with a number, because the archive with this name is still needed")])
    }

    func testAnArchiveThatIsOpenedAfterReplaceForAll() async throws {
        let first = try archive(withLink: "b.tar"), second = try folder.tar([TarItem("c.txt", "c")], as: "b.tar"), before = data(second), window = UUID()
        await extract(first) { [unowned self] in queue.needed.hold(window, [second]) }
        XCTAssertEqual(data(second), before)
        XCTAssertEqual(queue.jobs[0].skipped.map(\.path), ["b.tar"])
        queue.needed.release(window)
        // Nothing needs it now.
        engine.afterConflict = { _ in }
        queue.add(extraction(first), existing: .replace)
        await queue.waitUntilFinished()
        XCTAssertTrue(isLink(second))
        XCTAssertEqual(queue.jobs[1].skipped, [])
    }

    func testAVolumeOfASetThatIsQueuedAfterReplaceForAll() async throws {
        let source = try folder.file("data", noise(20_000))
        let request = CreateRequest(inputs: [source], outputPath: path("s.7z"), format: .sevenZ, level: .store, volumeSize: 8192)
        let split = try await RustEngine().create(request, job: EngineJob(), progress: { _ in }).outputPath
        XCTAssertEqual(unlink(source.exactPath), 0)
        let first = try archive(withLink: "s.7z.002"), before = data(path("s.7z.002"))
        await extract(first) { [unowned self] in queue.add(extraction(split)) }
        XCTAssertEqual(data(path("s.7z.002")), before)
        XCTAssertTrue(queue.jobs.allSatisfy(isDone), "\(queue.jobs.map(\.state))")
        XCTAssertEqual(data(path("data"))?.count, 20_000)
    }

    // ---- The answer was yes ----

    /// The link becomes an archive too, so that there is something to do with it. Returns the job for it.
    private func queueDuringTheReplacement(cancels: Bool) async throws -> Job.ID {
        _ = try folder.tar([TarItem("new.txt", "new")], as: "new.tar")
        let archive = try folder.tar([TarItem("b.tar", linkTo: "new.tar")], as: "links.tar")
        let second = path("b.tar"), added = Shared<Job.ID?>(nil), queue = queue!, work = extraction(second)
        engine.afterReplace = { name, answer in
            guard name == "b.tar", answer else { return }
            // The engine still waits for the answer, and now nothing can take it back.
            DispatchQueue.main.sync { MainActor.assumeIsolated {
                let id = queue.add(work)
                added.change { $0 = id }
                if cancels { queue.cancel(queue.jobs[0].id) }
            } }
        }
        queue.add(extraction(archive), existing: .replace)
        await queue.waitUntilFinished()
        return try XCTUnwrap(added.value)
    }

    func testAnArchiveThatIsQueuedDuringItsReplacement() async throws {
        let second = try folder.tar([TarItem("old.txt", "old")], as: "b.tar")
        let id = try await queueDuringTheReplacement(cancels: false)
        XCTAssertTrue(isLink(second))
        let job = try XCTUnwrap(queue.jobs.last { $0.id == id })
        XCTAssertEqual(job.state, .failed("\"b.tar\" was replaced by another file in the meantime, so nothing was done. Try again to use the new file."))
        XCTAssertTrue(job.canTryAgain)
        XCTAssertNil(read(path("new.txt")))
        queue.tryAgain([id])
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs.count, 2)
        XCTAssertTrue(queue.jobs.allSatisfy(isDone), "\(queue.jobs.map(\.state))")
        XCTAssertEqual(read(path("new.txt")), "new")
    }

    /// Then the engine replaces nothing, and the job works on the archive that it was added for.
    func testACancelDuringTheReplacement() async throws {
        let second = try folder.tar([TarItem("old.txt", "old")], as: "b.tar"), before = data(second)
        let id = try await queueDuringTheReplacement(cancels: true)
        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertEqual(data(second), before)
        XCTAssertTrue(isDone(try XCTUnwrap(queue.jobs.last { $0.id == id })), "\(queue.jobs.map(\.state))")
        XCTAssertEqual(read(path("old.txt")), "old")
    }

    /// Each of the two would replace the archive of the other.
    func testTwoJobsForEachOthersArchives() async throws {
        for isLate in [false, true] {
            let place = folder.folder("\(isLate)")
            func make(_ name: String, _ other: String) throws -> URL {
                let made = try folder.tar([TarItem(other, linkTo: "x"), TarItem("large", "new")], as: name)
                XCTAssertEqual(rename(made.exactPath, place.exactPath + "/" + name), 0)
                return place.appending(exactName: name)
            }
            let first = try make("a.tar", "b.tar"), second = try make("b.tar", "a.tar"), before = data(second)
            XCTAssertTrue(FileManager.default.createFile(atPath: place.exactPath + "/large", contents: nil))
            let queue = queue!, count = queue.jobs.count
            func add(_ archive: URL) { queue.add(.extract(ExtractRequest(archivePath: archive, target: .custom(place))), existing: .replace) }
            engine.afterConflict = { [unowned self] in
                guard isLate, $0 == "large" else { return }
                engine.afterConflict = { _ in }
                add(second)
            }
            add(first)
            if !isLate { add(second) }
            await queue.waitUntilFinished()
            XCTAssertEqual(queue.jobs.count, count + 2)
            XCTAssertTrue(queue.jobs.allSatisfy(isDone), "\(queue.jobs.map(\.state))")
            XCTAssertEqual(data(second), before)
            // Its own job had ended, so nothing needed it any more.
            XCTAssertTrue(isLink(first))
        }
    }

    /// The archive has a name twice, and the second entry replaces the first. Nothing needs that file.
    func testAFileOfTheExtractionItselfIsReplaced() async throws {
        let archive = try folder.tar([("a", "1"), ("b", "2"), ("a", "3")], as: "d.tar")
        queue.add(extraction(archive), existing: .replace)
        await queue.waitUntilFinished()
        XCTAssertEqual(read(path("a")), "3")
        XCTAssertEqual(queue.jobs[0].skipped, [])
        XCTAssertEqual(folder.names, ["a", "b", "d.tar"])
    }

    // ---- What could not be put back ----

    /// The folder can't be written any more when the second link is to be replaced, so the first old file can't go back.
    func testAFileThatCannotGoBackIsTold() async throws {
        for cancels in [false, true] {
            let place = folder.folder("\(cancels)"), target = place.exactPath
            for name in ["hard", "soft"] { XCTAssertTrue(FileManager.default.createFile(atPath: target + "/" + name, contents: Data("old \(name)".utf8))) }
            let archive = try folder.tar([TarItem("first", "x"), TarItem("hard", hardLinkTo: "first"), TarItem("soft", linkTo: "first")], as: "\(cancels).tar")
            engine.beforeReplace = { name, job in
                guard name == "soft" else { return }
                chmod(target, 0o555)
                if cancels { job.cancel() }
            }
            let id = queue.add(.extract(ExtractRequest(archivePath: archive, target: .custom(place))), existing: .replace)
            await queue.waitUntilFinished()
            XCTAssertEqual(chmod(target, 0o755), 0)
            let job = try XCTUnwrap(queue.jobs.last { $0.id == id })
            if cancels { XCTAssertEqual(job.state, .cancelled) } else if case .failed = job.state {} else { XCTFail("\(job.state)") }
            XCTAssertEqual(job.leftFiles.map(\.path.lastPathComponent), ["hard"])
            let now = try XCTUnwrap(job.leftFiles.first?.now)
            XCTAssertEqual(read(now), "old hard")

            var session = ProgressSession()
            session.update([job])
            XCTAssertEqual(session.ending, .stay)
            XCTAssertEqual(session.leftPlaces, [.item(now)])
            XCTAssertEqual(job.details.count, 1)
            XCTAssertTrue(job.details[0].hasPrefix("Your file \"hard\" could not be put back. It is now here: \(now.exactPath)"), job.details[0])
        }
    }
}
