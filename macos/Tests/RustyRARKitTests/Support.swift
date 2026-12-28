import FinderShared
import XCTest
@testable import RustyRARKit

/// A new folder for one test. Removed by its full path.
final class TestFolder {
    let url: URL

    init() throws {
        let parent = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        // Resolved, because the engine and `lstat` see through /tmp and /var.
        let path = try XCTUnwrap(realpath(parent, nil))
        defer { free(path) }
        url = URL(exactPath: String(cString: path) + "/RustyRARKitTests-\(UUID().uuidString)")
        XCTAssertEqual(mkdir(url.exactPath, 0o700), 0)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    /// Written with its exact name, which `Data.write(to:)` would change.
    @discardableResult
    func file(_ name: String, _ content: Data = Data("hello".utf8)) throws -> URL {
        let file = url.appending(exactName: name)
        let descriptor = open(file.exactPath, O_CREAT | O_EXCL | O_WRONLY, 0o644)
        XCTAssertGreaterThanOrEqual(descriptor, 0, String(cString: strerror(errno)))
        try FileHandle(fileDescriptor: descriptor, closeOnDealloc: true).write(contentsOf: content)
        return file
    }

    func folder(_ name: String) -> URL {
        let folder = url.appending(exactName: name)
        XCTAssertEqual(mkdir(folder.exactPath, 0o755), 0)
        return folder
    }

    var names: [String] { names(in: url) }

    func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.exactPath)) ?? []).sorted()
    }
}

func read(_ file: URL) -> String? {
    (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) }
}

/// Bytes that do not get smaller, always the same.
func noise(_ count: Int) -> Data {
    var state: UInt64 = 88172645463325252
    var data = Data(capacity: count + 8)
    while data.count < count {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        withUnsafeBytes(of: state) { data.append(contentsOf: $0) }
    }
    return data.prefix(count)
}

/// Something that happens once, and that others can wait for.
final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func set() {
        let waiting = lock.withLock {
            isSet = true
            defer { self.waiting = [] }
            return self.waiting
        }
        waiting.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let now = lock.withLock {
                if !isSet { waiting.append(continuation) }
                return isSet
            }
            if now { continuation.resume() }
        }
    }
}

/// A value for several threads.
final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }

    @discardableResult
    func change<Result>(_ change: (inout Value) -> Result) -> Result { lock.withLock { change(&stored) } }
}

func engineCode(_ work: () async throws -> some Any, line: UInt = #line) async -> String? {
    do {
        _ = try await work()
        return nil
    } catch let error as EngineError {
        return error.code
    } catch {
        XCTFail("\(error)", line: line)
        return "?"
    }
}

/// An entry for `TestFolder.tar`.
struct TarItem {
    var name: String, text = "", link = "", type = "0"

    init(_ name: String, _ text: String) { (self.name, self.text) = (name, text) }
    init(_ name: String, linkTo link: String) { (self.name, self.link, type) = (name, link, "2") }
    init(_ name: String, hardLinkTo link: String) { (self.name, self.link, type) = (name, link, "1") }
}

extension TestFolder {
    /// The files in this order, also with the same name.
    func tar(_ files: [(String, String)], as archiveName: String = "d.tar") throws -> URL { try tar(files.map { TarItem($0.0, $0.1) }, as: archiveName) }

    func tar(_ items: [TarItem], as archiveName: String) throws -> URL {
        var data = Data()
        for item in items {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, at place: Int) { header.replaceSubrange(place..<place + text.utf8.count, with: text.utf8) }
            put(item.name, at: 0)
            put("0000644\0", at: 100)
            put("0000765\0", at: 108)
            put("0000024\0", at: 116)
            put(String(format: "%011o", item.text.utf8.count) + "\0", at: 124)
            put("14000000000\0", at: 136)
            put("        ", at: 148)
            put(item.type, at: 156)
            put(item.link, at: 157)
            put("ustar\u{0}00", at: 257)
            put(String(format: "%06o", header.reduce(0) { $0 + Int($1) }) + "\0 ", at: 148)
            data += header + item.text.utf8 + [UInt8](repeating: 0, count: (512 - item.text.utf8.count % 512) % 512)
        }
        let archive = url.appending(exactName: archiveName)
        try (data + Data(count: 1024)).write(to: archive)
        return archive
    }
}

/// Settings that are never written to the disk.
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}
