import FinderShared
import Foundation

let diskThreads = DispatchQueue(label: "dev.rustyrar.native.disk", qos: .userInitiated, attributes: .concurrent)

/// Runs something that can wait for a disk, on neither the main thread nor one of Swift's own.
func onDisk<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
        diskThreads.async { continuation.resume(with: Result(catching: work)) }
    }
}

/// The same for a look that changes nothing. Ends as soon as the task is cancelled, also if the disk does not answer.
func lookOnDisk<Value: Sendable>(_ look: @escaping @Sendable () throws -> Value) async throws -> Value {
    let result = Looked<Value>(), isDone = Gate()
    diskThreads.async {
        result.value = Result(catching: look)
        isDone.open()
    }
    try await isDone.wait()
    guard let value = result.value else { throw CancellationError() }
    return try value.get()
}

/// Written before a gate opens, and read after.
private final class Looked<Value>: @unchecked Sendable { var value: Result<Value, Error>? }

/// The first of the files that is not there.
func firstMissing(of files: [URL]) -> URL? {
    files.first { file in
        var info = stat()
        return lstat(file.exactPath, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }
}

func missingText(_ file: URL) -> String {
    fill(L("\"%@\" no longer exists."), file.lastPathComponent)
}

/// The folder itself, or the closest one above it that exists. It can also be a file.
private func closestExisting(_ folder: URL) -> URL {
    var url = folder
    var info = stat()
    while stat(url.exactPath, &info) != 0, errno == ENOENT || errno == ENOTDIR, url.exactPath != "/" {
        url.deleteLastPathComponent()
    }
    return url
}

/// Why nothing can be written into this folder, or nil if it can. Folders that are missing are fine
/// if they can be made. Tries it with a new folder, because permissions do not tell everything: macOS
/// protects some folders on its own.
func problem(withFolder folder: URL) -> String? {
    let existing = closestExisting(folder)
    var info = stat()
    if stat(existing.exactPath, &info) == 0, info.st_mode & S_IFMT != S_IFDIR {
        return fill(L("\"%@\" is a file, not a folder."), existing.lastPathComponent)
    }
    var template = Array(existing.appending(exactName: ".rustyrar-XXXXXX").exactPath.utf8CString)
    guard mkdtemp(&template) != nil else {
        switch errno {
        case EROFS: return L("The disk is read-only.")
        case EACCES, EPERM: return L("You don't have permission to write to this folder.")
        case ENOSPC, EDQUOT: return L("The disk is full.")
        default: return String(cString: strerror(errno))
        }
    }
    rmdir(template)
    return nil
}

/// The free space where this folder is or will be. Nil if that is not known.
func freeSpace(at folder: URL) -> UInt64? {
    let keys: Set<URLResourceKey> = [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
    guard let values = try? closestExisting(folder).resourceValues(forKeys: keys) else { return nil }
    return freeSpace(plain: values.volumeAvailableCapacity, important: values.volumeAvailableCapacityForImportantUsage)
}

/// The second value counts what macOS can clear away, but is 0 on many external disks.
func freeSpace(plain: Int?, important: Int64?) -> UInt64? {
    [plain.map(Int64.init), important].compactMap { $0 }.max().map { UInt64(max($0, 0)) }
}

/// Tells when an extraction of unknown size has used up most of the free space.
final class SpaceGuard: @unchecked Sendable {
    /// So much stays free, or half of what was free at the start if that is less.
    static let reserve: UInt64 = 1_000_000_000
    private let folder: URL
    private let freeSpace: @Sendable (URL) -> UInt64?
    private let limit: UInt64
    private let lock = NSLock()
    private var isStopped = false

    init(_ folder: URL, _ freeSpace: @escaping @Sendable (URL) -> UInt64?) {
        self.folder = folder
        self.freeSpace = freeSpace
        limit = min(freeSpace(folder).map { $0 / 2 } ?? 0, Self.reserve)
    }

    var hasStopped: Bool { lock.withLock { isStopped } }

    /// Looks at the disk. For each event of the engine, which come about 13 times a second.
    func isLow() -> Bool {
        lock.withLock {
            guard !isStopped, limit > 0 else { return isStopped }
            // A new URL, as one keeps its values for a while.
            if let free = freeSpace(URL(exactPath: folder.exactPath)), free < limit { isStopped = true }
            return isStopped
        }
    }
}

/// The first free name for a new archive: `wanted`, or that with a number. Names in `taken` count as
/// not free. The engine looks again when it puts the archive in place, and never replaces anything.
///
/// This follows the engine's rules for the names of volumes.
func freeOutput(_ wanted: URL, split: Bool, taken: Set<String>) -> URL {
    let folder = wanted.deletingLastPathComponent()
    var name = wanted.lastPathComponent
    guard split else {
        return uniqueURL(in: folder, name: name) { taken.contains($0.exactPath) || exists($0) }
    }
    while let (archive, number) = volume(name), number == 1 { name = archive }
    // One that can't be listed is left to the engine.
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.exactPath)) ?? []
    let archives = Set(names.compactMap { volume($0)?.archive.lowercased() })
    return uniqueURL(in: folder, name: name) { file in
        taken.contains(file.exactPath) || archives.contains(file.lastPathComponent.lowercased())
            || exists(URL(exactPath: file.exactPath + ".001"))
    }
}

/// `a.7z.001` is volume 1 of `a.7z`.
private func volume(_ name: String) -> (archive: String, number: Int)? {
    let parts = name.unicodeScalars.split(separator: ".", omittingEmptySubsequences: false)
    guard let digits = parts.last, parts.count > 1, (3...6).contains(digits.count),
          digits.allSatisfy({ ("0"..."9").contains($0) }), let number = Int(String(digits)), number > 0
    else { return nil }
    let archive = String(name.unicodeScalars.dropLast(digits.count + 1))
    return archive.isEmpty ? nil : (archive, number)
}

/// Also true for a link that leads nowhere.
private func exists(_ file: URL) -> Bool {
    var info = stat()
    return lstat(file.exactPath, &info) == 0
}

/// Folders made for a new archive, to remove them again if there will be none.
struct NewFolders: Sendable {
    private var made: [URL] = []

    /// Makes this folder and those above it that are missing. Not with `FileManager`, which would
    /// change the bytes of the names.
    /// - Parameter isPrivate: only this user can look into them.
    init(_ folder: URL, isPrivate: Bool = false) throws {
        var missing: [URL] = []
        let existing = closestExisting(folder)
        var next = folder
        while next.exactPath != existing.exactPath {
            missing.append(next)
            next.deleteLastPathComponent()
        }
        for folder in missing.reversed() {
            if mkdir(folder.exactPath, isPrivate ? 0o700 : 0o777) == 0 {
                made.append(folder)
            } else if errno != EEXIST {
                let reason = String(cString: strerror(errno))
                remove()
                throw EngineError(code: "io", message: reason)
            }
        }
    }

    /// Only those that are empty.
    func remove() {
        made.reversed().forEach { rmdir($0.exactPath) }
    }
}

/// Deletes an archive that was just made, with all its volumes.
func deleteArchive(_ summary: OperationSummary, split: Bool) {
    let first = summary.outputPath
    guard split, let (archive, _) = volume(first.lastPathComponent) else {
        unlink(first.exactPath)
        return
    }
    let folder = first.deletingLastPathComponent()
    for number in 1...max(summary.volumeCount, 1) {
        let digits = String(number)
        let suffix = String(repeating: "0", count: max(3 - digits.count, 0)) + digits
        unlink(folder.appending(exactName: archive + "." + suffix).exactPath)
    }
}
