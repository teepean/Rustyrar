import FinderShared
import XCTest
@testable import RustyRARKit

@MainActor final class ChecksumTests: XCTestCase {
    private var folder: TestFolder!
    private var reports: [ChecksumReport] = []

    override func setUp() async throws {
        folder = try TestFolder()
        reports = []
    }

    /// Removes it. XCTest keeps the test itself until the end.
    override func tearDown() async throws {
        folder = nil
        reports = []
    }

    private func queue(_ engine: ArchiveEngine = RustEngine()) -> JobQueue {
        JobQueue(engine: engine, email: { _ in }, checksums: { [unowned self] in reports.append($0) })
    }

    private func report(_ files: [URL], _ kinds: [ChecksumKind], _ engine: ArchiveEngine = RustEngine()) async throws -> ChecksumReport {
        let queue = queue(engine)
        queue.add(.checksum(files, kinds))
        await queue.waitUntilFinished()
        guard case .checksums(let report)? = queue.jobs[0].result else {
            XCTFail("\(queue.jobs[0].state)")
            return ChecksumReport(kinds: kinds)
        }
        return report
    }

    private func write(_ file: URL, _ text: String) { XCTAssertTrue(FileManager.default.createFile(atPath: file.exactPath, contents: Data(text.utf8))) }

    func testFilesFoldersAndProblems() async throws {
        let top = folder.folder("top")
        mkdir(top.exactPath + "/b", 0o755)
        for name in ["b/2", "b/1", "a", "c", "b.txt"] { write(top.appending(exactName: name), "abc") }
        XCTAssertEqual(symlink("a", top.exactPath + "/link"), 0)
        chmod(top.exactPath + "/c", 0)
        mkdir(top.exactPath + "/locked", 0)
        defer { chmod(top.exactPath + "/locked", 0o700) }
        let gone = folder.url.appending(exactName: "gone")
        // The folder comes before the file that is in it too, which is not there twice.
        let report = try await report([gone, top, top.appending(exactName: "a")], [.crc32, .md5])
        XCTAssertEqual(reports, [report])
        let names = report.files.map { $0.file.exactPath.replacingOccurrences(of: folder.url.exactPath + "/", with: "") }
        XCTAssertEqual(names, ["gone", "top/a", "top/b/1", "top/b/2", "top/b.txt", "top/c", "top/locked"])
        XCTAssertEqual(report.leftOut, 1)
        for (index, file) in report.files.enumerated() {
            switch file.outcome {
            case .values(let values):
                XCTAssertEqual(values, [.init(kind: .crc32, value: "352441C2"), .init(kind: .md5, value: "900150983cd24fb0d6963f7d28e17f72")])
            case .failed(let reason):
                XCTAssertTrue([0, 5, 6].contains(index), names[index])
                XCTAssertFalse(reason.contains("\n"))
                XCTAssertTrue(reason.contains(index == 0 ? "no longer exists" : "ermission denied"), reason)
            }
        }
        XCTAssertEqual(report.failures, 3)
    }

    /// The same values, whether a file is asked for alone or not.
    func testTheEngineAgrees() async throws {
        let top = folder.folder("top")
        for number in 1...20 { write(top.appending(exactName: "f \(number)"), "\(number)") }
        let ours = try await report([top], ChecksumKind.allCases)
        let all = try await RustEngine().checksum([top], kinds: ChecksumKind.allCases, job: EngineJob(), progress: { _ in })
        XCTAssertEqual(ours.files.map(\.file), all.map(\.path))
        XCTAssertEqual(ours.files.map(\.outcome), all.map { .values($0.values) })
    }

    func testManySmallFiles() async throws {
        let top = folder.folder("top")
        for number in 1...3000 { write(top.appending(exactName: "\(number)"), "x") }
        let start = ContinuousClock.now
        let report = try await report([top], [.sha256])
        print("LAP checksums of 3000 small files: \(ContinuousClock.now - start)")
        XCTAssertEqual(report.files.count, 3000)
        XCTAssertEqual(report.failures, 0)
    }

    func testCancelling() async throws {
        let engine = FakeEngine(), started = Signal()
        let calls = Shared(0)
        engine.onChecksum = { _, _, call in
            calls.change { $0 += 1 }
            started.set()
            // It ends only when it is told to.
            guard call.cancelled.wait(timeout: .now() + 10) == .success else { throw EngineError(code: "io", message: "not cancelled") }
            throw cancelled
        }
        let files = try (1...3).map { try folder.file("\($0)") }
        let queue = queue(engine)
        queue.add(.checksum(files, [.md5]))
        await started.wait()
        await queue.cancelAll()
        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertEqual(reports, [])
        XCTAssertEqual(calls.value, 1)
    }

    /// 400 MB that take no place on the disk.
    func testCancellingTheRealEngine() async throws {
        let file = try folder.file("big")
        XCTAssertEqual(truncate(file.exactPath, 400 << 20), 0)
        let queue = queue()
        queue.add(.checksum([file], ChecksumKind.allCases))
        await queue.wait { $0[0].progress.map { $0.bytesDone > 0 && $0.bytesDone < 200 << 20 } ?? false || $0[0].state.isFinished }
        XCTAssertFalse(queue.jobs[0].state.isFinished)
        await queue.cancelAll()
        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertLessThan(queue.jobs[0].progress?.bytesDone ?? .max, 300 << 20)
        XCTAssertEqual(reports, [])
    }

    func testProgressIsForAllFiles() {
        let events = Shared<[ProgressEvent]>([])
        let sum = SummedProgress(files: 2, bytes: 100, gap: .zero) { event in events.change { $0.append(event) } }
        func event(_ bytes: UInt64) -> ProgressEvent {
            ProgressEvent(operation: "checksum", currentFile: "/x/a", filesDone: 0, filesTotal: 1, bytesDone: bytes, bytesTotal: 40, elapsedMs: 5, speedMbS: 0, percent: 1, paused: false)
        }
        sum.show(event(20))
        sum.finish(40)
        sum.show(event(30))
        // It has grown since it was counted.
        sum.show(event(90))
        XCTAssertEqual(events.value.map(\.percent), [20, 70, 100])
        XCTAssertEqual(events.value.map(\.filesDone), [0, 1, 1])
        XCTAssertEqual(events.value[1].bytesTotal, 100)
    }

    // ---- Copying ----

    private func check(_ tool: String, _ arguments: [String], _ text: String) throws -> (status: Int32, output: String) {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(exactPath: tool)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        input.fileHandleForWriting.write(Data(text.utf8))
        try input.fileHandleForWriting.close()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, result)
    }

    func testShasumAcceptsTheCopy() async throws {
        let names = ["plain.txt", " leading and trailing ", "line\nbreak", "back\\slash", "\\n", "家 \u{E4} 🎉", "a) = b (c", "*star", "#hash", "tab\there", "cr\rx"]
        var files: [URL] = []
        for name in names { files.append(try folder.file(name, Data(name.utf8))) }
        for kind in [ChecksumKind.sha1, .sha256, .sha512] {
            let text = try await report(files, [kind]).text
            let result = try check("/usr/bin/shasum", ["-c", "-"], text)
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertEqual(result.output.components(separatedBy: ": OK").count - 1, names.count, result.output)
            XCTAssertFalse(result.output.contains("WARNING"), result.output)
        }
        // What can't be read is a comment there, and all others are still checked.
        let some = try await report([files[0], folder.url.appending(exactName: "gone\nx")], [.sha256]).text
        XCTAssertTrue(some.contains("\n# "), some)
        let result = try check("/usr/bin/shasum", ["-c", "-"], some)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(result.output.contains("WARNING"), result.output)

        // Several kinds have their names in each line, which it reads too.
        let all = try await report(files, ChecksumKind.allCases).text
        XCTAssertTrue(all.hasPrefix("CRC32 (\(files[0].exactPath)) = "), all)
        let checked = try check("/usr/bin/shasum", ["-c", "-"], all)
        XCTAssertEqual(checked.status, 0, checked.output)
        XCTAssertEqual(checked.output.components(separatedBy: ": OK").count - 1, 3 * names.count, checked.output)
    }
}
