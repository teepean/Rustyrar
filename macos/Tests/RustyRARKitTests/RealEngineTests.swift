import FinderShared
import XCTest
@testable import RustyRARKit

/// The real engine, and notes when a listing has ended.
private final class WatchedEngine: ArchiveEngine, @unchecked Sendable {
    let engine = RustEngine()
    let started = Signal(), ended = Shared<[String]>([])

    func list(_ path: URL, password: String?) async throws -> ArchiveListing {
        started.set()
        do {
            let listing = try await engine.list(path, password: password)
            ended.change { $0.append("done") }
            return listing
        } catch {
            ended.change { $0.append((error as? EngineError)?.code ?? "\(error)") }
            throw error
        }
    }

    func extract(_ request: ExtractRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void,
                 conflict: @escaping @Sendable (URL) -> ConflictChoice, replace: (@Sendable (URL) -> Bool)?) async throws -> OperationSummary {
        try await engine.extract(request, job: job, progress: progress, conflict: conflict, replace: replace)
    }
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
    func sevenZDefaults(level: CompressionLevel, totalBytes: UInt64) throws -> SevenZAdvanced {
        try engine.sevenZDefaults(level: level, totalBytes: totalBytes)
    }
    func destination(of path: URL, target: ExtractTarget) throws -> URL { try engine.destination(of: path, target: target) }
}

/// Archives that other programs make, from the listing to the file on the disk.
@MainActor final class RealEngineTests: XCTestCase {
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
        queue = JobQueue(engine: RustEngine(), email: { _ in }, freeSpace: { _ in 1 })
        queue.prompter = prompter
        opened = []
    }

    override func tearDown() async throws {
        browser?.close()
        browser = nil
        queue = nil
        folder = nil
    }

    private func make(_ archive: URL, _ engine: ArchiveEngine = RustEngine()) -> ArchiveBrowser {
        ArchiveBrowser(archive: archive, engine: engine, temporary: TemporaryFolders(in: folder.folder("tmp \(UUID().uuidString)")), order: .init(),
                       askPassword: { _ in nil }, confirmLarge: { [unowned self] in await prompter.confirmLarge($0) },
                       confirmOpen: { _ in .cancel }, openFile: { [unowned self] in opened.append($0); return true }, showFile: { _ in })
    }

    private func open(_ archive: URL) async throws {
        browser?.close()
        browser = make(archive)
        browser.load()
        while browser.state == .reading { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(browser.state, .open, archive.lastPathComponent)
    }

    private func settle() async throws {
        repeat { try await Task.sleep(for: .milliseconds(5)) } while !browser.activities.isEmpty
        try await Task.sleep(for: .milliseconds(5))
    }

    private func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(exactPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = folder.url
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, tool)
    }

    private func row(_ name: String) throws -> EntryNode { try XCTUnwrap(browser.visible.first { $0.name == name }, name) }

    private func drag(_ name: String) async throws -> Error? {
        try await browser.promise(of: row(name)).keep(at: target.appending(exactName: name), in: queue)
    }

    private func link(_ file: URL) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: file.exactPath) }

    // ---- Links ----

    /// `a.txt`, `soft` and `hard` that lead to it, and `abs` that leads out.
    private func links(_ name: String) throws -> URL {
        try folder.file("a.txt")
        XCTAssertEqual(symlink("a.txt", folder.url.exactPath + "/soft"), 0)
        XCTAssertEqual(Darwin.link(folder.url.exactPath + "/a.txt", folder.url.exactPath + "/hard"), 0)
        XCTAssertEqual(symlink("/etc/hosts", folder.url.exactPath + "/abs"), 0)
        if name.hasSuffix(".zip") {
            try run("/usr/bin/zip", ["-qy", name, "a.txt", "soft", "abs"])
        } else {
            try run("/usr/bin/tar", ["-cf", name, "a.txt", "soft", "hard", "abs"])
        }
        return folder.url.appending(exactName: name)
    }

    func testLinks() async throws {
        for name in ["l.tar", "l.zip"] {
            folder = try TestFolder()
            target = folder.folder("target")
            try await open(links(name))
            XCTAssertEqual(try row("soft").displayName, "soft → a.txt")
            XCTAssertEqual(try row("abs").displayName, "abs → /etc/hosts")
            XCTAssertEqual(try row("soft").kind, .link)
            XCTAssertEqual(try row("a.txt").kind, .file)
            XCTAssertTrue(try row("soft").spokenText.contains("Link"))

            // Alone, there is nothing that it leads to. The user is told so, and nothing opens.
            browser.open(try row("soft"))
            try await settle()
            XCTAssertEqual(opened, [])
            XCTAssertTrue(browser.message?.contains("a.txt") ?? false, browser.message ?? "none")
            browser.preview(try row("soft"))
            XCTAssertEqual(browser.preview, .none)

            // Dragged, it stays the link that the row shows.
            prompter.onLarge = { true }
            var error = try await drag("soft")
            XCTAssertNil(error)
            XCTAssertEqual(link(target.appending(exactName: "soft")), "a.txt")
            error = try await drag("abs")
            XCTAssertTrue(error?.localizedDescription.contains("/etc/hosts") ?? false, "\(String(describing: error))")
            XCTAssertEqual(folder.names(in: target), ["soft"])
        }
    }

    func testHardLinks() async throws {
        try await open(links("l.tar"))
        prompter.onLarge = { true }
        XCTAssertEqual(try row("hard").displayName, "hard → a.txt")
        // The content is with the other one, so alone it can't be had, and that is said.
        browser.open(try row("hard"))
        try await settle()
        XCTAssertEqual(opened, [])
        XCTAssertTrue(browser.message?.contains("a.txt") ?? false, browser.message ?? "none")
        let error = try await drag("hard")
        XCTAssertTrue(error?.localizedDescription.contains("a.txt") ?? false, "\(String(describing: error))")
        XCTAssertEqual(folder.names(in: target), [])

        // Together with what they lead to, they are what the rows show.
        let nodes = try ["a.txt", "soft", "hard"].map(row)
        let work = await browser.extraction(of: nodes, to: .custom(target))
        queue.add(try XCTUnwrap(work), known: browser.passwords)
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs.last?.skipped, [])
        XCTAssertEqual(folder.names(in: target), ["a.txt", "hard", "soft"])
        XCTAssertEqual(link(target.appending(exactName: "soft")), "a.txt")
        XCTAssertNil(link(target.appending(exactName: "hard")))
        XCTAssertEqual(read(target.appending(exactName: "hard")), "hello")
    }

    // ---- Other names of the same types ----

    /// macOS has `.gzip` and `.bz` in the same types as `.gz` and `.bz2`.
    func testGzipAndBz() async throws {
        let engine = RustEngine()
        try folder.file("notes.txt")
        _ = try folder.tar([("a.txt", "one"), ("b.txt", "two")], as: "photos.tar")
        for file in ["notes.txt", "photos.tar"] {
            try run("/usr/bin/gzip", ["-k", "-S", ".gzip", file])
            try run("/bin/bash", ["-c", "/usr/bin/bzip2 -c \(file) > \(file).bz"])
        }
        let photos = ["a.txt": "one", "b.txt": "two"]
        let cases: [(name: String, own: String, files: [String: String])] = [
            ("notes.txt.gzip", "notes.txt", ["notes.txt": "hello"]), ("notes.txt.bz", "notes.txt", ["notes.txt": "hello"]),
            ("photos.tar.gzip", "photos", photos), ("photos.tar.bz", "photos", photos),
        ]
        for (name, own, files) in cases {
            let place = folder.folder("for " + name)
            let archive = place.appending(exactName: name)
            try FileManager.default.moveItem(at: folder.url.appending(exactName: name), to: archive)

            let listing = try await engine.list(archive, password: nil)
            XCTAssertEqual(listing.entries.map(\.path), files.keys.sorted(), name)
            let test = try await engine.test(archive, password: nil, job: EngineJob()) { _ in }
            XCTAssertEqual(Int(test.filesTested), files.count, name)
            XCTAssertEqual(try engine.destination(of: archive, target: .toFolder), place.appending(exactName: own), name)

            queue = JobQueue(engine: engine, email: { _ in }, freeSpace: { _ in nil })
            queue.prompter = prompter
            queue.add(.extract(ExtractRequest(archivePath: archive, target: .toFolder)))
            await queue.waitUntilFinished()
            XCTAssertEqual(folder.names(in: place), [own, name].sorted(), name)
            for (file, text) in files { XCTAssertEqual(read(place.appending(exactName: own).appending(exactName: file)), text, name) }
            // The file can have the name of that folder.
            try FileManager.default.removeItem(at: place.appending(exactName: own))
            queue.add(.extract(ExtractRequest(archivePath: archive, target: .here)))
            await queue.waitUntilFinished()
            for (file, text) in files {
                XCTAssertEqual(read(place.appending(exactName: file)), text, name)
            }
        }
    }

    /// The engine reports what it did not read of the whole image. That says nothing against a single file.
    func testDiscImagesThatAreReadInPart() async throws {
        let source = folder.folder("source")
        XCTAssertTrue(FileManager.default.createFile(atPath: source.exactPath + "/readme.txt", contents: Data("hello".utf8)))
        try run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-udf", "-o", "udf.iso", "source"])
        try run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-o", "plain.iso", "source"])
        // The dates in the Rock Ridge data become the mark for its end, which no program writes there.
        var odd = try Data(contentsOf: folder.url.appending(exactName: "plain.iso"))
        for place in odd.indices.dropLast(4) where odd[place] == 0x54 && odd[place + 1] == 0x46 && odd[place + 3] == 1 {
            odd.replaceSubrange(place...place + 1, with: [0x53, 0x54])
        }
        try folder.file("odd.iso", odd)
        for (name, reason) in [("udf.iso", "UDF"), ("odd.iso", "Rock Ridge")] {
            try await open(folder.url.appending(exactName: name))
            let file = try XCTUnwrap(browser.visible.first { $0.name.lowercased() == "readme.txt" }, name)
            browser.preview(file)
            try await settle()
            guard case .ready = browser.preview else { XCTFail("\(name): \(browser.preview)"); continue }
            opened = []
            browser.open(file)
            try await settle()
            XCTAssertEqual(opened.first.flatMap(read), "hello", "\(name): \(browser.message ?? "")")
            // The window tells it, and who tests or extracts is told too.
            XCTAssertEqual(browser.unreadParts, [name == "udf.iso" ? .udf : .rockRidge], name)
            queue = JobQueue(engine: RustEngine(), email: { _ in }, freeSpace: { _ in nil })
            queue.add(.test(browser.archive))
            await queue.waitUntilFinished()
            XCTAssertTrue(queue.jobs[0].isProblem, name)
            XCTAssertEqual(queue.jobs[0].details.count, 1)
            XCTAssertNotEqual(queue.jobs[0].state, .done("No problems were found."))
            queue = JobQueue(engine: RustEngine(), email: { _ in }, freeSpace: { _ in nil })
            queue.prompter = prompter
            queue.add(.extract(ExtractRequest(archivePath: browser.archive, target: .toFolder)))
            await queue.waitUntilFinished()
            XCTAssertTrue(queue.jobs[0].isProblem)
            XCTAssertTrue(queue.jobs[0].details.contains { $0.contains(reason) }, "\(queue.jobs[0].details)")
        }
    }

    // ---- Sizes ----

    func testKnownAndUnknownSizes() async throws {
        try folder.file("a.txt")
        try run("/usr/bin/gzip", ["-k", "a.txt"])
        try run("/usr/bin/bzip2", ["-k", "a.txt"])
        try run("/usr/bin/tar", ["-cJf", "a.txt.xz", "--format=raw", "a.txt"])
        // One frame that states its size, with one block that is not compressed.
        try folder.file("a.txt.zst", Data([0x28, 0xB5, 0x2F, 0xFD, 0x20, 5, 0x29, 0, 0]) + Data("hello".utf8))
        for (name, isKnown) in [("a.txt.gz", false), ("a.txt.bz2", false), ("a.txt.xz", true), ("a.txt.zst", true)] {
            try await open(folder.url.appending(exactName: name))
            let node = try row("a.txt")
            XCTAssertEqual(node.text(for: .size), isKnown ? sizeText(5) : "", name)
            XCTAssertEqual(node.text(for: .ratio).isEmpty, !isKnown, name)
            XCTAssertEqual(browser.status(selected: 0), isKnown ? "1 item, " + sizeText(5) : "1 item", name)
            // One byte is free. The user is asked only if the size is known, and says no.
            prompter.warnings = []
            queue.add(.extract(ExtractRequest(archivePath: browser.archive, target: .custom(target))))
            await queue.waitUntilFinished()
            XCTAssertEqual(prompter.warnings, isKnown ? [.lowSpace(needed: 5, free: 1)] : [], name)
            XCTAssertEqual(folder.names(in: target), isKnown ? [] : ["a.txt"], name)
            unlink(target.exactPath + "/a.txt")
            // The same for a drag.
            prompter.warnings = []
            let error = try await drag("a.txt")
            XCTAssertEqual(prompter.warnings, isKnown ? [.lowSpace(needed: 5, free: 1)] : [], name)
            XCTAssertEqual(error == nil, !isKnown, name)
            XCTAssertEqual(read(target.appending(exactName: "a.txt")), isKnown ? nil : "hello", name)
            unlink(target.exactPath + "/a.txt")
        }
    }

    /// Repeated blocks, of 4 bytes for 128 KB each, with a window of 2 MB, so that the engine really unpacks them.
    private func repeated(_ blocks: Int, states size: UInt64?, isCutOff: Bool = false) -> Data {
        var data = Data([0x28, 0xB5, 0x2F, 0xFD, size == nil ? 0x00 : 0xC0, 0x58])
        if let size { withUnsafeBytes(of: size.littleEndian) { data.append(contentsOf: $0) } }
        for block in 1...blocks {
            let header = UInt32(131072 << 3 | 1 << 1 | (block == blocks && !isCutOff ? 1 : 0))
            data.append(contentsOf: [UInt8(header & 0xFF), UInt8(header >> 8 & 0xFF), UInt8(header >> 16 & 0xFF), 0])
        }
        return data
    }

    /// The size is not known then, but it is at least so much that the user is warned.
    func testABombThatIsNotConfirmed() async throws {
        let blocks = 1600, least = UInt64(blocks * 131072)
        for (name, data, size) in [("cut", repeated(blocks, states: least + 131072, isCutOff: true), least + 131072),
                                   ("silent", repeated(blocks, states: nil), least)] {
            // It really unpacks to that much, up to the end that may be missing.
            let probe = try folder.file("\(name)-probe.zst", data), unpacked = Shared<UInt64>(0)
            let code = await engineCode {
                _ = try await RustEngine().test(probe, password: nil, job: EngineJob()) { event in unpacked.change { $0 = max($0, event.bytesDone) } }
            }
            XCTAssertEqual(code == nil, name == "silent", "\(name) \(code ?? "")")
            XCTAssertGreaterThan(unpacked.value, 100 << 20, name)

            prompter.warnings = []
            try await open(folder.file("\(name).zst", data))
            XCTAssertEqual(try row(name).text(for: .size), "")
            queue.add(.extract(ExtractRequest(archivePath: browser.archive, target: .custom(target))))
            await queue.waitUntilFinished()
            queue.add(.extract(ExtractRequest(archivePath: browser.archive, target: .custom(target), selectedEntries: [name])))
            await queue.waitUntilFinished()
            _ = try await drag(name)
            browser.open(try row(name))
            try await settle()
            XCTAssertEqual(prompter.warnings, Array(repeating: .zipBomb(ratio: size / UInt64(data.count)), count: 4), name)
            XCTAssertEqual(folder.names(in: target), [], name)
            XCTAssertEqual(opened, [], name)
            browser.preview(try row(name))
            try await settle()
            guard case .explained = browser.preview else { return XCTFail("\(browser.preview)") }
            XCTAssertEqual(prompter.warnings.count, 4, name)
        }
    }

    /// About 6 KB that unpack to 200 MB.
    func testABombIsNotOpenedWithoutAQuestion() async throws {
        let blocks = 1600, size = UInt64(blocks * 131072), data = repeated(blocks, states: size)
        try await open(folder.file("z.zst", data))
        browser.preview(try row("z"))
        try await settle()
        guard case .explained = browser.preview else { return XCTFail("\(browser.preview)") }
        browser.open(try row("z"))
        try await settle()
        XCTAssertEqual(prompter.warnings, [.zipBomb(ratio: size / UInt64(data.count))])
        XCTAssertEqual(opened, [])
        prompter.onLarge = { true }
        browser.open(try row("z"))
        try await settle()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: XCTUnwrap(opened.first).exactPath)[.size] as? UInt64, size)
    }

    /// A GZ does not tell its size, so nobody could be warned before.
    func testACopyOfUnknownSizeStopsWhenTheDiskGetsFull() async throws {
        let big = try folder.file("big")
        XCTAssertEqual(truncate(big.exactPath, 400 << 20), 0)
        try run("/usr/bin/gzip", ["-1", "big"])
        let free = Shared<UInt64?>(10_000_000_000), looks = Shared(0)
        let copies = folder.folder("copies"), temporary = TemporaryFolders(in: copies)
        browser = ArchiveBrowser(archive: folder.url.appending(exactName: "big.gz"), engine: RustEngine(), temporary: temporary,
                                 askPassword: { _ in nil }, confirmLarge: { _ in false }, confirmOpen: { _ in .cancel }, openFile: { [unowned self] in opened.append($0); return true }, showFile: { _ in },
                                 freeSpace: { _ in
                                     // Once before and once at the start, and then another program fills the disk.
                                     looks.change { $0 += 1; return $0 } > 2 ? 100_000_000 : free.value
                                 }, searchDelay: .zero)
        browser.load()
        while browser.state == .reading { try await Task.sleep(for: .milliseconds(5)) }
        browser.open(try row("big"))
        try await settle()
        XCTAssertEqual(opened, [])
        XCTAssertGreaterThan(looks.value, 2)
        XCTAssertTrue(browser.message?.contains("The disk is almost full.") ?? false, browser.message ?? "none")
        for _ in 1...1000 where !folder.names(in: temporary.own(.opened)).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(folder.names(in: temporary.own(.opened)), [])
    }

    // ---- Unsafe paths ----

    func testUnsafePaths() async throws {
        let tar = try folder.tar([("ok.txt", "fine"), ("../out.txt", "bad"), ("/abs.txt", "bad")], as: "u.tar")
        try run("/usr/bin/gzip", ["-k", "u.tar"])
        for archive in [tar, folder.url.appending(exactName: "u.tar.gz")] {
            try await open(archive)
            XCTAssertEqual(browser.visible.map(\.name), ["ok.txt"])
            XCTAssertEqual(browser.unsafePaths.sorted(), ["../out.txt", "/abs.txt"])
            XCTAssertEqual(browser.unsafeCount, 2)
            XCTAssertFalse(browser.isUsable)
            browser.open(try row("ok.txt"))
            try await settle()
            XCTAssertEqual(opened, [])
            let error = try await drag("ok.txt")
            XCTAssertNotNil(error)
            XCTAssertTrue(queue.jobs.allSatisfy { if case .deliver = $0.work { false } else { true } })
            // From Finder there is no window, and the engine refuses it.
            prompter.onLarge = { true }
            queue.add(.extract(ExtractRequest(archivePath: archive, target: .custom(target))))
            await queue.waitUntilFinished()
            guard case .failed(let reason)? = queue.jobs.last?.state else { return XCTFail("\(String(describing: queue.jobs.last?.state))") }
            XCTAssertTrue(reason.hasPrefix(EngineError(code: "unsafe_path", message: "").userText), reason)
            XCTAssertEqual(folder.names(in: target), [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.url.exactPath + "/out.txt"))
        }
    }

    // ---- Closing ----

    func testClosingEndsTheListing() async throws {
        // 50 MB that take a moment to unpack: four random bits in each byte.
        var data = Data(count: 50 << 20)
        data.withUnsafeMutableBytes { bytes in
            var state: UInt64 = 88172645463325252
            for index in bytes.bindMemory(to: UInt64.self).indices {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                bytes.storeBytes(of: state & 0x0F0F_0F0F_0F0F_0F0F, toByteOffset: index * 8, as: UInt64.self)
            }
        }
        try folder.file("big", data)
        try run("/usr/bin/tar", ["-cJf", "big.tar.xz", "--options", "xz:compression-level=0,xz:threads=0", "big"])
        unlink(folder.url.exactPath + "/big")
        let archive = folder.url.appending(exactName: "big.tar.xz")

        let all = ContinuousClock.now
        _ = try await RustEngine().list(archive, password: nil)
        let whole = ContinuousClock.now - all

        let engine = WatchedEngine()
        browser = make(archive, engine)
        browser.load()
        await engine.started.wait()
        try await Task.sleep(for: whole / 10)
        XCTAssertEqual(engine.ended.value, [])
        let start = ContinuousClock.now
        browser.close()
        // This is when the call into the engine returns, and not only when nobody waits for it any more.
        while engine.ended.value.isEmpty, ContinuousClock.now - start < .seconds(30) { try await Task.sleep(for: .milliseconds(1)) }
        let time = ContinuousClock.now - start
        print("LAP listing a large TAR.XZ: \(whole), ended \(time) after closing")
        XCTAssertEqual(engine.ended.value, ["cancelled"])
        XCTAssertLessThan(time, whole / 3)
    }
}
