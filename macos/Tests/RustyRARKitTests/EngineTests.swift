import FinderShared
import XCTest
@testable import RustyRARKit

/// With the real engine.
final class EngineTests: XCTestCase {
    private let engine = RustEngine()
    private var folder: TestFolder!

    override func setUpWithError() throws { folder = try TestFolder() }
    override func tearDown() { folder = nil }

    private func create(_ inputs: [URL], _ name: String, _ format: ArchiveFormat, password: String? = nil) async throws -> URL {
        let request = CreateRequest(inputs: inputs, outputPath: folder.url.appending(exactName: name), format: format,
                                    password: password)
        return try await engine.create(request, job: EngineJob(), progress: { _ in }).outputPath
    }

    private func extract(_ archive: URL, to target: URL, password: String? = nil, job: EngineJob = EngineJob(),
                         conflict: @escaping @Sendable (URL) -> ConflictChoice = { _ in .skip }) async throws -> OperationSummary {
        let request = ExtractRequest(archivePath: archive, target: .custom(target), password: password)
        return try await engine.extract(request, job: job, progress: { _ in }, conflict: conflict)
    }

    /// Also `ä` in both forms: neither may turn into the other on the way.
    func testRealRoundTrip() async throws {
        for (number, letter) in ["\u{E4}", "a\u{308}"].enumerated() {
            let source = folder.folder("in\(number)-\(letter)")
            let file = source.appending(exactName: "\(letter) +&%#\n\u{1F600}.txt")
            XCTAssertTrue(FileManager.default.createFile(atPath: source.exactPath + "/plain", contents: Data()))
            let descriptor = open(file.exactPath, O_CREAT | O_EXCL | O_WRONLY, 0o644)
            try FileHandle(fileDescriptor: descriptor, closeOnDealloc: true).write(contentsOf: Data(letter.utf8))

            let events = Shared<[ProgressEvent]>([])
            let request = CreateRequest(inputs: [source], outputPath: folder.url.appending(exactName: "\(number)\(letter).7z"),
                                        format: .sevenZ, password: "s\u{E4}")
            let created = try await engine.create(request, job: EngineJob(), progress: { event in events.change { $0.append(event) } })
            XCTAssertEqual(events.value.last?.operation, "create")
            XCTAssertTrue(folder.names.contains { Array($0.utf8) == Array("\(number)\(letter).7z".utf8) })

            let archive = created.outputPath
            let listing = try await engine.list(archive, password: "s\u{E4}")
            let entry = try XCTUnwrap(listing.entries.first { $0.name.hasSuffix(".txt") })
            XCTAssertEqual(Array(entry.path.utf8), Array("in\(number)-\(letter)/\(letter) +&%#\n\u{1F600}.txt".utf8))

            let tested = try await engine.test(archive, password: "s\u{E4}", job: EngineJob(), progress: { _ in })
            XCTAssertTrue(tested.ok)

            let target = folder.url.appending(exactName: "out\(number)")
            let summary = try await extract(archive, to: target, password: "s\u{E4}")
            XCTAssertEqual(summary.skipped, [])
            let top = try XCTUnwrap(folder.names(in: target).first)
            XCTAssertEqual(Array(top.utf8), Array("in\(number)-\(letter)".utf8))
            let name = try XCTUnwrap(folder.names(in: target.appending(exactName: top)).first { $0.hasSuffix(".txt") })
            XCTAssertEqual(Array(name.utf8), Array("\(letter) +&%#\n\u{1F600}.txt".utf8))
            XCTAssertEqual(read(target.appending(exactName: top).appending(exactName: name)), letter)

            let one = try await engine.extractEntry(archive, entry: entry.path, password: "s\u{E4}",
                                                    to: folder.url.appending(exactName: "one\(number)"), job: EngineJob(), progress: { _ in })
            XCTAssertEqual(Array(one.path.lastPathComponent.utf8), Array(name.utf8))
            XCTAssertEqual(read(one.path), letter)
            XCTAssertEqual(one.skipped, [])
        }
    }

    func testRealCancel() async throws {
        let source = try folder.file("big", noise(64 << 20))
        let before = folder.names
        let job = EngineJob()
        let request = CreateRequest(inputs: [source], outputPath: folder.url.appending(exactName: "big.7z"),
                                    format: .sevenZ, level: .ultra)
        // Paused first, so that it can't be ready before the cancel.
        job.setPaused(true)
        let code = await engineCode { try await self.engine.create(request, job: job, progress: { _ in job.cancel() }) }
        XCTAssertEqual(code, "cancelled")
        XCTAssertEqual(folder.names, before)
        let again = await engineCode { try await self.engine.create(request, job: job, progress: { _ in }) }
        XCTAssertEqual(again, "cancelled")
    }

    func testCancellingTheTaskCancelsTheJob() async throws {
        let source = try folder.file("big", noise(1 << 20))
        let job = EngineJob()
        job.setPaused(true)
        let started = Signal()
        let request = CreateRequest(inputs: [source], outputPath: folder.url.appending(exactName: "a.zip"), format: .zip)
        let task = Task { try await engine.create(request, job: job, progress: { _ in started.set() }) }
        await started.wait()
        task.cancel()
        let code = await engineCode { try await task.value }
        XCTAssertEqual(code, "cancelled")
        XCTAssertEqual(folder.names, ["big"])
    }

    func testShortCallsDoNotWaitForALongOne() async throws {
        let archive = try await create([folder.file("a.txt")], "a.zip", .zip)
        let job = EngineJob()
        job.setPaused(true)
        let started = Signal()
        let long = Task { try await engine.test(archive, password: nil, job: job, progress: { _ in started.set() }) }
        await started.wait()
        // The long one can't end before these have.
        let listing = try await engine.list(archive, password: nil)
        XCTAssertEqual(listing.entries.map(\.path), ["a.txt"])
        let entry = try await engine.extractEntry(archive, entry: "a.txt", password: nil,
                                                  to: folder.url.appending(exactName: "p"), job: EngineJob(),
                                                  progress: { _ in })
        XCTAssertEqual(read(entry.path), "hello")
        XCTAssertGreaterThan(try engine.sevenZDefaults(level: .ultra, totalBytes: 1 << 30).dictionarySize, 0)
        job.setPaused(false)
        let tested = try await long.value
        XCTAssertTrue(tested.ok)
    }

    func testConflictsAndPasswords() async throws {
        let archive = try await create([folder.file("\u{E4}.txt")], "a.zip", .zip, password: "right")
        for (password, code) in [(nil, "password_required"), ("wrong", "invalid_password")] {
            let found = await engineCode { try await self.extract(archive, to: self.folder.url, password: password) }
            XCTAssertEqual(found, code)
        }
        let asked = Shared<[URL]>([])
        let summary = try await extract(archive, to: folder.url, password: "right") { file in
            asked.change { $0.append(file) }
            return .keepBoth
        }
        XCTAssertEqual(asked.value.map { Array($0.lastPathComponent.utf8) }, [Array("\u{E4}.txt".utf8)])
        XCTAssertEqual(summary.filesProcessed, 1)
        XCTAssertTrue(folder.names.contains("\u{E4} 2.txt"))
    }

    func testDestinationAndChecksums() async throws {
        let archive = URL(exactPath: "/x/\u{E4}.tar.gz")
        let destination = try engine.destination(of: archive, target: .toFolder)
        XCTAssertEqual(Array(destination.exactPath.utf8), Array("/x/\u{E4}".utf8))
        // The Finder menu shows the name before the engine is asked.
        for name in ["photos.tar.gzip", "Photos.TAR.GZIP", "photos.tar.bz", "notes.txt.gzip", "notes.txt.bz", "..gzip", "...gzip", ".gzip", ".tar.bz", "a.tar.zstd"] {
            let archive = URL(exactPath: "/x/" + name)
            XCTAssertEqual(try engine.destination(of: archive, target: .toFolder).lastPathComponent, archiveFolderStem(archive), name)
        }

        let file = try folder.file("abc", Data("abc".utf8))
        let sums = try await engine.checksum([file], kinds: [.crc32, .md5], job: EngineJob(), progress: { _ in })
        XCTAssertEqual(sums.first?.values, [.init(kind: .crc32, value: "352441C2"),
                                            .init(kind: .md5, value: "900150983cd24fb0d6963f7d28e17f72")])
    }

    func testAJobIsFreedAfterItsCall() async throws {
        let file = try folder.file("a")
        weak var weakJob: EngineJob?
        do {
            let job = EngineJob()
            weakJob = job
            _ = try await engine.checksum([file], kinds: [.crc32], job: job, progress: { _ in })
        }
        XCTAssertNil(weakJob)
    }
}
