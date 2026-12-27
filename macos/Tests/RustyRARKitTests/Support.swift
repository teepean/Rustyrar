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
