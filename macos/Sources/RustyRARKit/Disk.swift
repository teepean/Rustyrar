import FinderShared
import Foundation

private let diskThreads = DispatchQueue(label: "dev.rustyrar.native.disk", qos: .userInitiated, attributes: .concurrent)

/// Runs something that can wait for a disk, on neither the main thread nor one of Swift's own.
func onDisk<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
        diskThreads.async { continuation.resume(with: Result(catching: work)) }
    }
}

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
    // The second counts what macOS can clear away, but is 0 on many external disks.
    let free = max(Int64(values.volumeAvailableCapacity ?? 0), values.volumeAvailableCapacityForImportantUsage ?? 0)
    return free > 0 ? UInt64(free) : nil
}

/// A name for a new archive that nothing else has. An empty file holds it until the engine puts the
/// archive there, because the engine itself would replace a file that came in between.
///
/// The volumes of a split archive are only looked for: the engine has no way to hold their names.
struct ReservedOutput: Sendable {
    private(set) var url: URL
    private var placeholder: stat?
    private var newFolders: [URL] = []

    /// Takes `wanted`, or the next free name with a number. Makes the folder if it is missing.
    init(_ wanted: URL, split: Bool) throws {
        let folder = wanted.deletingLastPathComponent()
        let name = wanted.lastPathComponent
        url = wanted
        do {
            try makeFolder(folder)
            if split {
                let names = try FileManager.default.contentsOfDirectory(atPath: folder.exactPath)
                url = uniqueURL(in: folder, name: name) { file in
                    names.contains { isVolume($0, of: file.lastPathComponent) }
                }
                return
            }
            var taken: Set<String> = []
            while true {
                url = uniqueURL(in: folder, name: name) { file in
                    var info = stat()
                    return taken.contains(file.exactPath) || lstat(file.exactPath, &info) == 0
                }
                let file = open(url.exactPath, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o666)
                if file >= 0 {
                    var info = stat()
                    fstat(file, &info)
                    close(file)
                    placeholder = info
                    return
                }
                guard errno == EEXIST else { throw diskError() }
                taken.insert(url.exactPath)
            }
        } catch {
            release()
            throw error
        }
    }

    /// Call when no archive was made. Leaves everything that is not from here.
    func release() {
        var now = stat()
        if let placeholder, lstat(url.exactPath, &now) == 0, now.st_size == 0,
           now.st_ino == placeholder.st_ino, now.st_dev == placeholder.st_dev {
            unlink(url.exactPath)
        }
        // Only empty ones can be removed like this.
        newFolders.reversed().forEach { rmdir($0.exactPath) }
    }

    /// Not with `FileManager`, which would change the bytes of the name.
    private mutating func makeFolder(_ folder: URL) throws {
        var missing: [URL] = []
        let existing = closestExisting(folder)
        var next = folder
        while next.exactPath != existing.exactPath {
            missing.append(next)
            next.deleteLastPathComponent()
        }
        for folder in missing.reversed() {
            if mkdir(folder.exactPath, 0o777) == 0 {
                newFolders.append(folder)
            } else if errno != EEXIST {
                throw diskError()
            }
        }
    }
}

private func diskError() -> EngineError {
    EngineError(code: "io", message: String(cString: strerror(errno)))
}

/// `a.7z.001` is a volume of `a.7z`.
private func isVolume(_ file: String, of archive: String) -> Bool {
    let file = file.lowercased(), start = archive.lowercased() + "."
    let number = file.dropFirst(start.count)
    return file.hasPrefix(start) && !number.isEmpty && number.allSatisfy { ("0"..."9").contains($0) }
}
