import FinderShared
import XCTest
@testable import RustyRARKit

private let mib: UInt32 = 1 << 20

@MainActor final class CompressFormTests: XCTestCase {
    private var folder: TestFolder!
    private var defaults: MemoryDefaults!
    private var form: CompressForm!

    override func setUp() async throws {
        folder = try TestFolder()
        defaults = MemoryDefaults()
    }

    override func tearDown() async throws {
        form?.close()
        form = nil
        folder = nil
    }

    @discardableResult
    private func make(_ files: [URL], email: URL? = nil, memory: UInt64 = 32 << 30, cores: Int = 10,
                      taken: @escaping () -> Set<String> = { [] }) async -> CompressForm {
        form?.close()
        form = await CompressForm.make(for: files, emailFolder: email, engine: RustEngine(), defaults: defaults, memory: memory, cores: cores, taken: taken)
        await form.settle()
        return form
    }

    // ---- Formats and levels ----

    func testUltraOnlyFor7z() async throws {
        await make([try folder.file("notes.txt")])
        for format in form.formats {
            form.format = format
            XCTAssertEqual(form.levels.contains(.ultra), format == .sevenZ, format.rawValue)
        }
        form.format = .sevenZ
        XCTAssertEqual(form.levels, [.store, .fast, .normal, .maximum, .ultra])
        form.format = .zip
        XCTAssertEqual(form.levels, [.store, .fast, .normal, .maximum])
        // Nothing is compressed there.
        form.format = .tar
        XCTAssertEqual(form.levels, [])
    }

    func testSwitchingFormatDropsUltra() async throws {
        await make([try folder.file("notes.txt")])
        for format in [ArchiveFormat.zip, .tar, .tarGz, .gz] {
            form.format = .sevenZ
            form.level = .ultra
            XCTAssertEqual(form.request().level, .ultra)
            form.format = format
            XCTAssertEqual(form.level, .maximum)
            XCTAssertNotEqual(form.request().level, .ultra)
        }
        form.format = .sevenZ
        form.level = .fast
        form.format = .zip
        XCTAssertEqual(form.level, .fast)
    }

    func testGZAndZSTOnlyForOneFile() async throws {
        let one = try folder.file("one.txt"), two = try folder.file("two.txt")
        let general: [ArchiveFormat] = [.zip, .sevenZ, .tar, .tarGz, .tarZst]
        await make([one])
        XCTAssertEqual(form.formats, general + [.gz, .zst])
        await make([one, two])
        XCTAssertEqual(form.formats, general)
        await make([folder.folder("d")])
        XCTAssertEqual(form.formats, general)
    }

    // ---- Passwords ----

    func testPasswordsMustMatch() async throws {
        await make([try folder.file("a.txt")])
        XCTAssertEqual(form.problems, [])
        form.password = "one"
        XCTAssertEqual(form.problems, ["Enter the password a second time."])
        form.passwordAgain = "two"
        XCTAssertEqual(form.problems, ["The two passwords are not the same."])
        form.passwordAgain = "one"
        XCTAssertEqual(form.problems, [])
        XCTAssertEqual(form.request().password, "one")
        form.password = ""
        XCTAssertEqual(form.problems, ["The two passwords are not the same."])
    }

    func testPasswordOnlyForZipAnd7z() async throws {
        await make([try folder.file("a.txt")])
        form.password = "p"
        form.passwordAgain = "p"
        for format in form.formats {
            form.format = format
            let can = format == .zip || format == .sevenZ
            XCTAssertEqual(form.canEncrypt, can)
            XCTAssertEqual(form.request().password, can ? "p" : nil, format.rawValue)
            // The password that was typed would otherwise just vanish.
            XCTAssertEqual(form.ignoresPassword, !can)
            XCTAssertEqual(form.canEncryptNames, format == .sevenZ)
        }
        // What the archive tells without the password.
        form.format = .zip
        XCTAssertTrue(form.namesStayReadable)
        form.format = .sevenZ
        XCTAssertFalse(form.namesStayReadable)
        form.advanced.encryptNames = false
        XCTAssertTrue(form.namesStayReadable)
        form.advanced.encryptNames = true
        form.format = .tar
        XCTAssertFalse(form.namesStayReadable)
        form.format = .tarGz
        form.passwordAgain = "x"
        XCTAssertEqual(form.problems, [])
        form.format = .sevenZ
        form.password = ""
        form.passwordAgain = ""
        XCTAssertFalse(form.canEncryptNames)
        XCTAssertNil(form.request().password)
        XCTAssertEqual(form.request().advanced?.encryptNames, false)
    }

    // ---- Advanced ----

    func testLevelRefillsAdvanced() async throws {
        await make([try folder.file("a", noise(5 << 20))])
        form.format = .sevenZ
        for level in CompressionLevel.allCases {
            form.level = level
            let expected = try RustEngine().sevenZDefaults(level: level, totalBytes: 5 << 20)
            XCTAssertEqual(form.advanced.dictionarySize, expected.dictionarySize)
            XCTAssertEqual(form.advanced.wordSize, expected.wordSize)
            XCTAssertEqual(form.advanced.solidBlockSize, expected.solidBlockSize)
            // As in the engine.
            XCTAssertEqual(form.threads, [.store, .ultra].contains(level) ? 1 : 10)
            form.advanced.dictionarySize = mib
            form.advanced.wordSize = 8
            form.advanced.solidBlockSize = 0
            form.threads = 3
        }
        XCTAssertEqual(form.level, .ultra)
        XCTAssertEqual(form.advanced.wordSize, 8)
        form.level = .normal
        XCTAssertEqual(form.advanced.wordSize, 32)
        // The choice about names is no matter of the level.
        form.advanced.encryptNames = false
        form.level = .ultra
        XCTAssertFalse(form.advanced.encryptNames)
        XCTAssertEqual(form.advanced.wordSize, 273)
        XCTAssertEqual(form.request().advanced, form.advanced)
        form.format = .zip
        XCTAssertNil(form.request().advanced)
        XCTAssertEqual(form.request().threads, 0)
    }

    /// Before the size is known, the request asks for the most, and the engine lowers it to what the files need.
    func testAdvancedWhileCounting() async throws {
        let file = try folder.file("a", noise(3 << 20))
        form = await CompressForm.make(for: [file], engine: RustEngine(), defaults: defaults, memory: 32 << 30, cores: 4)
        form.format = .sevenZ
        form.level = .ultra
        if form.count == nil { XCTAssertNil(form.memoryNeeded) }
        // Changed by the user before the size is known, so it stays.
        form.advanced.wordSize = 64
        await form.settle()
        XCTAssertEqual(form.count?.bytes, 3 << 20)
        XCTAssertEqual(form.advanced.dictionarySize, 4 * mib)
        XCTAssertEqual(form.advanced.wordSize, 64)
        XCTAssertEqual(form.dictionaryChoices.last, 4 * mib)
        XCTAssertTrue(form.dictionaryChoices.contains(3 * mib))
    }

    func testMemory() async throws {
        let big = try folder.file("big")
        XCTAssertEqual(truncate(big.exactPath, 400 << 20), 0)
        await make([big], memory: 8 << 30)
        form.format = .sevenZ
        form.level = .ultra
        XCTAssertEqual(form.advanced.dictionarySize, 256 * mib)
        XCTAssertEqual(form.memoryNeeded, 11 * 256 << 20)
        // It is one block, so more threads have nothing to do.
        form.threads = 10
        XCTAssertEqual(form.memoryNeeded, 11 * 256 << 20)
        XCTAssertFalse(form.usesFewerThreads)
        XCTAssertEqual(form.threadChoices, Array(1...10))
        form.level = .store
        XCTAssertNil(form.memoryNeeded)
        form.format = .zip
        XCTAssertNil(form.memoryNeeded)
    }

    /// As in `blocks_at_once` of the engine.
    func testMemoryOfSeveralBlocks() async throws {
        let files = try (1...4).map { try folder.file("\($0)") }
        for file in files { XCTAssertEqual(truncate(file.exactPath, 400 << 20), 0) }
        let encoder: UInt64 = 11 * 256 << 20
        await make(files, memory: 32 << 30)
        form.format = .sevenZ
        form.level = .ultra
        XCTAssertEqual(form.memoryNeeded, encoder)
        form.threads = 10
        // 1.6 GB in blocks of 1 GB.
        XCTAssertEqual(form.memoryNeeded, 2 * encoder)
        XCTAssertFalse(form.usesFewerThreads)
        form.advanced.solidBlockSize = 0
        XCTAssertEqual(form.memoryNeeded, 4 * encoder)
        XCTAssertFalse(form.usesFewerThreads)
        form.advanced.solidBlockSize = 1 << 20
        XCTAssertEqual(form.memoryNeeded, 4 * encoder, "a file is never in two blocks")
        form.threads = 3
        XCTAssertEqual(form.memoryNeeded, 3 * encoder)

        // Never more than half, and then it says so.
        await make(files, memory: 8 << 30)
        form.format = .sevenZ
        form.level = .ultra
        form.advanced.solidBlockSize = 0
        form.threads = 1
        XCTAssertFalse(form.usesFewerThreads)
        form.threads = 4
        XCTAssertEqual(form.memoryNeeded, 4 << 30)
        XCTAssertTrue(form.usesFewerThreads)
        XCTAssertEqual(form.problems, [])
        // The encoders alone would fit here, but not together with their results.
        await make(files, memory: 24 << 30)
        form.format = .sevenZ
        form.level = .ultra
        form.advanced.solidBlockSize = 0
        form.threads = 4
        XCTAssertEqual(form.memoryNeeded, 4 * encoder)
        XCTAssertTrue(form.usesFewerThreads)
        // A small computer: a larger dictionary is not offered, as the engine would make it smaller.
        await make(files, memory: 4 << 30)
        form.format = .sevenZ
        form.level = .ultra
        form.advanced.dictionarySize = mib
        XCTAssertEqual(form.dictionaryChoices.last, 128 * mib)
    }

    // ---- Splitting ----

    func testSplitSizesParse() async throws {
        let mb: UInt64 = 1 << 20, gb: UInt64 = 1 << 30
        for (text, size) in [("700 MB", 700 * mb), ("4 GB", 4 * gb), ("10M", 10 * mb), ("10 mib", 10 * mb), ("1.5 GB", 3 * gb / 2), ("1,5 GB", 3 * gb / 2),
                             (" 64k ", 64 << 10), ("5000", 5000), ("5000 B", 5000), ("1T", 1 << 40), ("4092\u{A0}MB", 4092 * mb)] {
            XCTAssertEqual(splitSize(text), size, text)
        }
        for text in ["", "MB", "-5 MB", "5 PB", "1.2.3 MB", "five", "99999999999 TB", "0x10 MB", "1e3 MB", "inf", "nan", "."] {
            XCTAssertNil(splitSize(text), text)
        }
        let file = try folder.file("big")
        XCTAssertEqual(truncate(file.exactPath, 25 << 20), 0)
        await make([file])
        XCTAssertNil(form.request().volumeSize)
        XCTAssertNil(form.mostVolumes)
        form.split = "10M"
        await form.settle()
        XCTAssertEqual(form.request().volumeSize, 10 * mb)
        XCTAssertEqual(form.mostVolumes, 3)
        form.split = "  "
        XCTAssertNil(form.request().volumeSize)
        XCTAssertEqual(form.problems, [])
        form.split = "700"
        XCTAssertEqual(form.problems, ["Each file must have at least 4 KB. Write a size with its unit, such as 700 MB."])
        form.split = "lots"
        XCTAssertEqual(form.problems, ["\"lots\" is not a size. Write one such as 700 MB or 4 GB."])
    }

    // ---- Names ----

    func testExistingNameGetsNumber() async throws {
        let file = try folder.file("holiday.txt")
        try folder.file("holiday.7z")
        await make([file])
        form.format = .sevenZ
        await form.settle()
        XCTAssertEqual(form.name, "holiday.7z")
        XCTAssertEqual(form.shownName, "holiday 2.7z")
        XCTAssertTrue(form.isNameTaken)
        // The queue gives the number, as another job can take the name first.
        XCTAssertEqual(form.request().outputPath, folder.url.appending(exactName: "holiday.7z"))
        XCTAssertFalse(form.request().overwrite)
        form.name = "other"
        await form.settle()
        XCTAssertEqual(form.shownName, "other.7z")
        XCTAssertFalse(form.isNameTaken)
        // In another folder it is free.
        form.name = "holiday"
        form.folder = folder.folder("sub")
        await form.settle()
        XCTAssertEqual(form.shownName, "holiday.7z")
        // Volumes count for a split archive, and a file with the name does not.
        try Data().write(to: folder.url.appendingPathComponent("sub/holiday.7z.001"))
        form.split = "10 MB"
        await form.settle()
        XCTAssertEqual(form.shownName, "holiday 2.7z")

        let queue = JobQueue(engine: RustEngine())
        form.folder = folder.url
        form.split = ""
        await form.settle()
        queue.add(form.work)
        await queue.waitUntilFinished()
        XCTAssertEqual(queue.jobs[0].state, .done("Created \"holiday 2.7z\"."))
        XCTAssertEqual(queue.jobs[0].work.name, "holiday 2.7z")
        XCTAssertEqual(read(folder.url.appending(exactName: "holiday.7z")), "hello")
    }

    /// Names that waiting jobs will take.
    func testNamesOfWaitingJobs() async throws {
        let file = try folder.file("a.txt"), taken = folder.url.exactPath + "/a.zip"
        await make([file], taken: { [taken] })
        form.format = .zip
        await form.settle()
        XCTAssertEqual(form.shownName, "a 2.zip")
    }

    func testTheExtensionFollowsTheFormat() async throws {
        await make([try folder.file("notes.txt")])
        form.format = .zip
        XCTAssertEqual(form.name, "notes.zip")
        form.format = .tarZst
        XCTAssertEqual(form.name, "notes.tar.zst")
        // It is the only place where the name of the file can stay.
        form.format = .gz
        XCTAssertEqual(form.name, "notes.txt.gz")
        form.format = .sevenZ
        XCTAssertEqual(form.name, "notes.7z")
        for (typed, name) in [("name.zip", "name.7z"), ("name.zip.7z", "name.7z"), ("name", "name.7z"), ("NAME.7Z", "NAME.7z"), ("a.tar.gz", "a.7z"),
                              ("a.tgz", "a.7z"), ("report.2024", "report.2024.7z"), (" a ", "a.7z"), ("a.7z.001", "a.7z"), ("a.txt", "a.txt.7z"),
                              ("家\u{E4}.rar", "家\u{E4}.7z")] {
            form.name = typed
            XCTAssertEqual(form.outputName, name, typed)
        }
        form.name = "mine.7z"
        form.format = .tarGz
        XCTAssertEqual(form.name, "mine.tar.gz")
        form.format = .gz
        XCTAssertEqual(form.name, "mine.gz")
        form.name = "mine.tar.gz"
        // That would be read as another format.
        XCTAssertEqual(form.outputName, "mine.gz")

        await make([try folder.file("old.zip")])
        form.format = .gz
        XCTAssertEqual(form.outputName, "old.zip.gz")
        form.format = .sevenZ
        XCTAssertEqual(form.outputName, "old.7z")
        await make([folder.folder("photos.zip")])
        form.format = .sevenZ
        XCTAssertEqual(form.outputName, "photos.7z")
    }

    func testNamesThatCannotBe() async throws {
        await make([try folder.file("a.txt")])
        for name in ["", "  ", ".zip", "a/b", "a:b", ".hidden", "a\nb", String(repeating: "ä", count: 125)] {
            form.name = name
            XCTAssertEqual(form.problems.count, 1, name)
        }
        form.name = String(repeating: "a", count: 200)
        XCTAssertEqual(form.problems, [])
    }

    func testAFolderThatCannotBeWritten() async throws {
        let locked = folder.folder("locked")
        chmod(locked.exactPath, 0o500)
        defer { chmod(locked.exactPath, 0o700) }
        await make([try folder.file("a.txt")])
        XCTAssertEqual(form.problems, [])
        form.folder = locked
        await form.settle()
        XCTAssertEqual(form.problems, ["You don't have permission to write to this folder."])
        form.folder = folder.url
        await form.settle()
        XCTAssertEqual(form.problems, [])
        XCTAssertEqual(folder.names, ["a.txt", "locked"])
    }

    // ---- What is remembered ----

    /// Format and level come from Settings each time. The sheet remembers only whether names are encrypted.
    func testWhatTheSheetStartsWith() async throws {
        let file = try folder.file("a.txt"), other = try folder.file("b.txt")
        await make([file])
        XCTAssertEqual(form.format, .sevenZ)
        XCTAssertEqual(form.level, .normal)
        XCTAssertTrue(form.advanced.encryptNames)

        var general = GeneralSettings()
        general.format = .zip
        general.level = .maximum
        general.save(to: defaults)
        await make([file, other])
        XCTAssertEqual(form.format, .zip)
        XCTAssertEqual(form.level, .maximum)
        form.format = .sevenZ
        form.level = .ultra
        form.advanced.encryptNames = false
        form.password = "secret"
        form.passwordAgain = "secret"
        form.split = "10 MB"
        form.save()
        XCTAssertFalse(String(decoding: defaults.data(forKey: "compress") ?? Data(), as: UTF8.self).contains("secret"))
        XCTAssertEqual(GeneralSettings(defaults: defaults), general)
        await make([file])
        XCTAssertEqual(form.format, .zip)
        XCTAssertEqual(form.level, .maximum)
        XCTAssertFalse(form.advanced.encryptNames)
        XCTAssertEqual(form.password + form.passwordAgain + form.split, "")

        general.format = .sevenZ
        general.level = .ultra
        general.save(to: defaults)
        await make([file])
        XCTAssertEqual(form.level, .ultra)
        XCTAssertEqual(form.advanced.wordSize, 273)
        XCTAssertEqual(form.request().level, .ultra)
    }

    /// Earlier versions saved the last format and level with it. They count no more.
    func testChoicesSavedByEarlierVersions() async throws {
        let file = try folder.file("a.txt")
        defaults.set(Data(#"{"format":"zip","level":"store","encryptNames":false}"#.utf8), forKey: "compress")
        await make([file])
        XCTAssertEqual(form.format, .sevenZ)
        XCTAssertEqual(form.level, .normal)
        XCTAssertFalse(form.advanced.encryptNames)
        defaults.set(Data("no".utf8), forKey: "compress")
        await make([file])
        XCTAssertTrue(form.advanced.encryptNames)
    }

    // ---- The files ----

    func testCounting() async throws {
        let top = folder.folder("top"), locked = top.appending(exactName: "locked")
        mkdir(locked.exactPath, 0o700)
        try Data(count: 10).write(to: URL(fileURLWithPath: top.exactPath + "/a"))
        try Data(count: 1000).write(to: URL(fileURLWithPath: top.exactPath + "/.DS_Store"))
        // The engine stores a link as such.
        let outside = try folder.file("outside", Data(count: 5000))
        XCTAssertEqual(symlink(outside.exactPath, top.exactPath + "/link"), 0)
        XCTAssertEqual(symlink("/", top.exactPath + "/root"), 0)
        chmod(locked.exactPath, 0)
        defer { chmod(locked.exactPath, 0o700) }
        await make([top, try folder.file("b", Data(count: 7))])
        let count = try XCTUnwrap(form.count)
        XCTAssertLessThan(count.bytes, 200)
        XCTAssertGreaterThanOrEqual(count.bytes, 17)
        XCTAssertEqual(count.files, 4)
        XCTAssertEqual(count.unreadable, ["locked"])
        XCTAssertEqual(form.problems, [])

        await make([outside])
        unlink(outside.exactPath)
        await make([outside])
        XCTAssertEqual(form.problems, ["\"outside\" no longer exists."])
    }

    /// `fts` can stop in the middle, for example when a disk is pulled out.
    func testAWalkThatEndsTooEarly() throws {
        let top = folder.folder("top")
        for number in 1...3 { try Data().write(to: top.appending(exactName: "\(number)")) }
        var left = 2, visits: [(String, Bool, Int32?)] = []
        try walk(top, {}, read: { files in
            left -= 1
            if left >= 0 { return fts_read(files) }
            errno = EIO
            return nil
        }) { path, isInside, item in
            var error: Int32?
            if case .unreadable(let number) = item { error = number }
            visits.append((path, isInside, error))
        }
        XCTAssertEqual(visits.count, 3)
        XCTAssertEqual(visits.last?.0, top.exactPath)
        XCTAssertEqual(visits.last?.1, true)
        XCTAssertEqual(visits.last?.2, EIO)
        // A whole one says nothing.
        errno = EIO
        visits = []
        try walk(top, {}) { path, isInside, item in
            if case .unreadable(let number) = item { visits.append((path, isInside, number)) }
        }
        XCTAssertEqual(visits.count, 0)
    }

    func testCountingCanBeStopped() async throws {
        let stopped = Signal()
        let counting = Task {
            do {
                _ = try await onDisk { check in
                    while true { try check(); usleep(100) }
                } as Int
            } catch { stopped.set() }
        }
        try await Task.sleep(for: .milliseconds(10))
        counting.cancel()
        await stopped.wait()
        // A form that is closed does not change any more.
        form = await CompressForm.make(for: [try folder.file("a")], engine: RustEngine(), defaults: defaults)
        form.close()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(form.count)
    }

    // ---- Email ----

    func testForEmail() async throws {
        let mail = folder.url.appending(exactName: "email")
        try folder.file("a.7z")
        await make([try folder.file("a.txt")], email: mail)
        form.split = "10 MB"
        await form.settle()
        guard case .create(let request, thenEmail: true) = form.work else { return XCTFail() }
        // In a new folder, so its name is always free. A message needs one file.
        XCTAssertEqual(request.outputPath.deletingLastPathComponent().deletingLastPathComponent().exactPath, mail.exactPath)
        XCTAssertEqual(request.outputPath.lastPathComponent, "a.7z")
        XCTAssertEqual(form.shownName, "a.7z")
        XCTAssertNil(request.volumeSize)
        XCTAssertFalse(folder.names.contains("email"))
    }
}

/// The archives that the sheet makes, looked at by 7-Zip.
@MainActor final class UltraTests: XCTestCase {
    private func sevenZip(_ arguments: [String]) throws -> (status: Int32, text: String) {
        let process = Process(), output = Pipe()
        process.executableURL = URL(exactPath: "/opt/homebrew/bin/7z")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text)
    }

    func testUltraWith7z() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/7z") else { throw XCTSkip("7z is not installed") }
        let folder = try TestFolder(), files = folder.folder("data")
        // 3 MB that repeat over more than one file: only a solid archive finds that.
        let block = noise(1 << 20)
        for name in ["a.txt", "b.txt", "c.txt"] { try block.write(to: URL(fileURLWithPath: files.exactPath + "/" + name)) }
        for (password, names) in [(nil, false), ("p\u{E4}ss w", false), ("p\u{E4}ss w", true)] as [(String?, Bool)] {
            let form = await CompressForm.make(for: [files], engine: RustEngine(), defaults: MemoryDefaults())
            form.format = .sevenZ
            form.level = .ultra
            form.password = password ?? ""
            form.passwordAgain = form.password
            form.advanced.encryptNames = names
            form.name = "u \(password == nil) \(names)"
            await form.settle()
            XCTAssertEqual(form.problems, [])
            let queue = JobQueue(engine: RustEngine())
            queue.add(form.work)
            await queue.waitUntilFinished()
            let archive = try XCTUnwrap(queue.jobs[0].result?.summary?.outputPath, "\(queue.jobs[0].state)").exactPath
            let secret = password.map { ["-p" + $0] } ?? ["-p"]
            let test = try sevenZip(["t"] + secret + [archive])
            XCTAssertEqual(test.status, 0, test.text)
            XCTAssertTrue(test.text.contains("Everything is Ok"), test.text)
            let list = try sevenZip(["l", "-slt"] + secret + [archive]).text
            print("LAP 7z about password \(password != nil), names \(names):",
                  list.split(separator: "\n").filter { $0.hasPrefix("Method") || $0.hasPrefix("Solid") || $0.hasPrefix("Blocks") || $0.hasPrefix("Physical") || $0.hasPrefix("Encrypted") }.joined(separator: " | "))
            XCTAssertTrue(list.contains("Solid = +"), list)
            XCTAssertTrue(list.contains("Blocks = 1\n"), list)
            // 7-Zip shows a power of two as its exponent.
            let dictionary = form.advanced.dictionarySize
            XCTAssertEqual(dictionary, 4 << 20)
            XCTAssertTrue(list.contains("LZMA2:\(dictionary.trailingZeroBitCount)"), list)
            XCTAssertEqual(list.contains("7zAES"), password != nil)
            XCTAssertLessThan(try FileManager.default.attributesOfItem(atPath: archive)[.size] as? Int ?? .max, 1_200_000)
            if password != nil {
                XCTAssertNotEqual(try sevenZip(["t", "-pwrong", archive]).status, 0)
                // Without the password the names show only if they are not encrypted.
                XCTAssertEqual(try sevenZip(["l", "-p", archive]).text.contains("a.txt"), !names)
            }
        }
    }

    /// All that the sheet offers is something that the engine takes.
    func testEveryChoiceMakesAnArchive() async throws {
        let folder = try TestFolder(), file = try folder.file("a.txt", noise(300_000)), queue = JobQueue(engine: RustEngine())
        let form = await CompressForm.make(for: [file], engine: RustEngine(), defaults: MemoryDefaults(), cores: 4)
        await form.settle()
        var archives: [URL] = []
        func make(_ name: String) async throws {
            form.name = "\(archives.count) \(name)"
            await form.settle()
            XCTAssertEqual(form.problems, [])
            queue.add(form.work)
            await queue.waitUntilFinished()
            let job = try XCTUnwrap(queue.jobs.last)
            guard let output = job.result?.summary?.outputPath else { return XCTFail("\(name): \(job.state)") }
            XCTAssertEqual(output.lastPathComponent, form.shownName)
            archives.append(output)
        }
        for format in form.formats {
            form.format = format
            for level in format.levels.isEmpty ? [form.level] : format.levels {
                form.level = level
                try await make("\(format) \(level)")
            }
        }
        form.format = .sevenZ
        form.level = .ultra
        for (dictionary, word, block) in [(form.dictionaryChoices[0], form.wordChoices[0], form.solidBlockChoices[0]),
                                          (form.dictionaryChoices.last!, form.wordChoices.last!, form.solidBlockChoices.last!)] {
            form.advanced.dictionarySize = dictionary
            form.advanced.wordSize = word
            form.advanced.solidBlockSize = block
            form.threads = 4
            try await make("changed")
        }
        XCTAssertEqual(archives.count, 5 + 4 + 1 + 4 * 4 + 2)
        guard FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/7z") else { return }
        for archive in archives where !archive.lastPathComponent.hasSuffix("zst") {
            let result = try sevenZip(["t", archive.exactPath])
            XCTAssertEqual(result.status, 0, result.text)
        }
    }
}
