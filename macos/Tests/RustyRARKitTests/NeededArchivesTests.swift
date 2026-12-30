import FinderShared
import XCTest
@testable import RustyRARKit

/// Extractions that would replace archives which are still needed, with the real engine.
@MainActor final class NeededArchivesTests: XCTestCase {
    private var folder: TestFolder!
    private var prompter: FakePrompter!
    private var queue: JobQueue!

    override func setUp() async throws {
        folder = try TestFolder()
        prompter = FakePrompter()
        queue = JobQueue(engine: RustEngine(), email: { _ in }, freeSpace: { _ in .max })
        queue.prompter = prompter
    }

    override func tearDown() async throws {
        await queue.cancelAll()
        queue = nil
        folder = nil
    }

    private func path(_ name: String) -> URL { folder.url.appending(exactName: name) }

    /// An archive in the test folder with these files. Each has its name as its content.
    private func archive(_ name: String, with files: [String], _ format: ArchiveFormat = .zip, size: Int = 0, split: UInt64? = nil) async throws -> URL {
        let source = folder.folder("source " + name)
        for file in files {
            XCTAssertTrue(FileManager.default.createFile(atPath: source.exactPath + "/" + file, contents: Data(("new " + file).utf8) + noise(size)))
        }
        let request = CreateRequest(inputs: files.map(source.appending), outputPath: path(name), format: format, level: .store, volumeSize: split)
        let made = try await RustEngine().create(request, job: EngineJob(), progress: { _ in }).outputPath
        removeTree(source)
        return made
    }

    private func add(_ archive: URL, _ existing: ConflictChoice? = nil, to target: URL? = nil) {
        queue.add(.extract(ExtractRequest(archivePath: archive, target: .custom(target ?? folder.url))), existing: existing)
    }

    private func data(_ file: URL) -> Data? { FileManager.default.contents(atPath: file.exactPath) }

    private func isDone(_ job: Job) -> Bool { if case .done = job.state { return true } else { return false } }

    func testAnArchiveDoesNotReplaceItself() async throws {
        let archive = try await archive("a.zip", with: ["a.zip", "b.txt"]), before = data(archive)
        try folder.file("b.txt")
        add(archive, .replace)
        await queue.waitUntilFinished()
        XCTAssertEqual(data(archive), before)
        XCTAssertEqual(read(path("a 2.zip")), "new a.zip")
        // All others are replaced, as the user wants.
        XCTAssertEqual(read(path("b.txt")), "new b.txt")
        XCTAssertEqual(queue.jobs[0].skipped.map(\.path), ["a.zip"])
        XCTAssertTrue(isDone(queue.jobs[0]))
    }

    func testAnArchiveDoesNotReplaceOneThatWaits() async throws {
        let first = try await archive("a.zip", with: ["b.zip"]), second = try await archive("b.zip", with: ["c.txt"]), before = data(second)
        add(first, .replace)
        add(second, .replace)
        await queue.waitUntilFinished()
        XCTAssertEqual(data(second), before)
        XCTAssertTrue(queue.jobs.allSatisfy(isDone), "\(queue.jobs.map(\.state))")
        XCTAssertEqual(folder.names, ["a.zip", "b 2.zip", "b.zip", "c.txt"])
        // Now nothing needs it any more.
        add(first, .replace)
        await queue.waitUntilFinished()
        XCTAssertEqual(read(second), "new b.zip")
    }

    /// The path is another one each time, and the file is the same.
    func testOtherPathsToTheSameFile() async throws {
        let real = folder.folder("real"), link = path("link")
        XCTAssertEqual(symlink(real.exactPath, link.exactPath), 0)
        let first = try await archive("x.zip", with: ["B.zip"]), second = real.appending(exactName: "b.zip")
        let made = try await archive("b.zip", with: ["c.txt"])
        XCTAssertEqual(rename(made.exactPath, second.exactPath), 0)
        let before = data(second)
        add(first, .replace, to: link)
        add(second, .replace)
        await queue.waitUntilFinished()
        XCTAssertEqual(data(second), before)
        XCTAssertTrue(isDone(queue.jobs[1]))

        // The waiting job has the path of a link, which must stay too.
        let alias = path("alias.zip")
        XCTAssertEqual(symlink(second.exactPath, alias.exactPath), 0)
        let third = try await archive("y.zip", with: ["alias.zip"])
        add(third, .replace)
        add(alias, .replace)
        await queue.waitUntilFinished()
        var info = stat()
        XCTAssertEqual(lstat(alias.exactPath, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
        XCTAssertTrue(isDone(queue.jobs[3]))
    }

    func testVolumes() async throws {
        let split = try await archive("s.7z", with: ["data"], .sevenZ, size: 20_000, split: 8192)
        XCTAssertEqual(split.lastPathComponent, "s.7z.001")
        let before = data(path("s.7z.002"))
        let first = try await archive("a.zip", with: ["S.7z.002", "s.7z.txt"])
        add(first, .replace)
        add(split, .replace)
        await queue.waitUntilFinished()
        XCTAssertEqual(data(path("s.7z.002")), before)
        XCTAssertTrue(queue.jobs.allSatisfy(isDone), "\(queue.jobs.map(\.state))")
        XCTAssertEqual(data(path("data"))?.count, 20_008)
    }

    /// Without ".part", nothing in the names says that they belong together.
    func testRenamedVolumesOfARAR() throws {
        let needed = NeededArchives(), first = try folder.file("v1.rar"), last = try folder.file("V10.rar"), other = try folder.file("w2.rar")
        needed.hold(UUID(), [first])
        XCTAssertTrue(needed.contains(last))
        XCTAssertFalse(needed.contains(other))
    }

    /// A drag can replace a file in Finder too.
    func testADragDoesNotReplaceOneThatWaits() async throws {
        let first = try await archive("a.zip", with: ["b.zip"]), second = try await archive("b.zip", with: ["c.txt"]), before = data(second)
        prompter.onConflict = { _ in (.replace, false) }
        queue.add(.deliver(DeliverRequest(archivePath: first, entry: "b.zip", destination: second, kind: .file)))
        add(second)
        await queue.waitUntilFinished()
        XCTAssertEqual(data(second), before)
        XCTAssertEqual(read(path("b 2.zip")), "new b.zip")
        XCTAssertTrue(queue.jobs.allSatisfy(isDone), "\(queue.jobs.map(\.state))")
    }

    /// The question does not offer to replace it, and a wrong answer does not either.
    func testTheQuestion() async throws {
        let first = try await archive("a.zip", with: ["a.zip", "b.txt"]), before = data(first)
        try folder.file("b.txt")
        prompter.onConflict = { _ in (.replace, false) }
        add(first)
        await queue.waitUntilFinished()
        XCTAssertEqual(Set(prompter.asked), ["conflict a.zip", "conflict b.txt"])
        XCTAssertEqual(prompter.needed, ["a.zip"])
        XCTAssertEqual(data(first), before)
        XCTAssertEqual(read(path("b.txt")), "new b.txt")
    }

    func testTheArchiveOfAWindow() async throws {
        let first = try await archive("a.zip", with: ["b.zip"]), second = try await archive("b.zip", with: ["c.txt"]), before = data(second), id = UUID()
        queue.needed.hold(id, [second])
        add(first, .replace)
        await queue.waitUntilFinished()
        XCTAssertEqual(data(second), before)
        queue.needed.release(id)
        add(first, .replace)
        await queue.waitUntilFinished()
        XCTAssertEqual(read(second), "new b.zip")
    }

    func testCancelledJobsNeedNothing() async throws {
        let first = try await archive("a.zip", with: ["b.zip"]), second = try folder.file("b.zip")
        prompter.onConflict = { [unowned self] _ in
            queue.jobs.filter { $0.state == .waiting }.forEach { queue.cancel($0.id) }
            return (.replace, false)
        }
        add(first)
        add(second)
        XCTAssertTrue(queue.needed.contains(second))
        await queue.waitUntilFinished()
        XCTAssertFalse(queue.needed.contains(first))
        XCTAssertFalse(queue.needed.contains(second))
    }

    /// The file under a needed path is another one a moment later.
    func testTheFileOfThisMoment() throws {
        let needed = NeededArchives(), archive = try folder.file("a.zip"), other = try folder.file("other")
        needed.hold(UUID(), [archive])
        XCTAssertTrue(needed.contains(archive))
        XCTAssertFalse(needed.contains(other))
        XCTAssertEqual(rename(other.exactPath, archive.exactPath), 0)
        XCTAssertTrue(needed.contains(archive))
        XCTAssertFalse(needed.contains(path("missing")))
    }

    func testVolumeSets() {
        for (a, b) in [("a.7z.001", "A.7z.002"), ("a.part1.rar", "a.PART12.rar"), ("a.rar", "a.r00"), ("a.r99", "a.s00"), ("a.7z.999", "a.7z.1000"),
                       // Renamed, but still in order. UnRAR counts up the last number, or the first of two.
                       ("v1.rar", "V2.rar"), ("v9.rar", "v10.rar"), ("a.01.rar", "a.02.rar"), ("a 1 (x).rar", "a 2 (x).rar"),
                       ("a.part1of3.rar", "a.part2of3.rar"), ("a.3of12.rar", "a.4of12.rar"), ("v1.rar", "v1.r00"), ("1.rar", "2.rar")] {
            XCTAssertNotNil(volumeSet(a))
            XCTAssertEqual(volumeSet(a), volumeSet(b), a)
        }
        for (a, b) in [("a.7z.001", "b.7z.001"), ("a.part1.rar", "a.rar"), ("a.zip.001", "a.7z.001"), ("v1.rar", "w2.rar"), ("v1.rar", "v.rar"),
                       ("v1.rar", "v1.001")] { XCTAssertNotEqual(volumeSet(a), volumeSet(b)) }
        for name in ["a.zip", "a.7z", "rar", ".rar", "a", "", "a.12", "a.r0x", "a.rtf"] { XCTAssertNil(volumeSet(name), name) }
    }

    /// Very many files that exist already, while very many archives wait.
    func testManyFilesAndArchives() throws {
        let needed = NeededArchives()
        for number in 0..<1000 { needed.hold(UUID(), [try folder.file("\(number).7z.001", Data())]) }
        let file = try folder.file("file.txt"), start = ContinuousClock.now
        for _ in 0..<20_000 { XCTAssertFalse(needed.contains(file)) }
        print("LAP 20,000 files that exist, 1000 archives that wait: \(ContinuousClock.now - start)")
    }

    /// It is only needed since the question was asked.
    func testAJobThatIsAddedDuringTheQuestion() async throws {
        let first = try await archive("a.zip", with: ["b.zip"]), second = try await archive("b.zip", with: ["c.txt"]), before = data(second)
        prompter.onConflict = { [unowned self] _ in
            add(second, .replace)
            return (.replace, true)
        }
        add(first)
        await queue.waitUntilFinished()
        XCTAssertEqual(data(second), before)
        XCTAssertEqual(queue.jobs[0].skipped.map(\.path), ["b.zip"])
    }
}
