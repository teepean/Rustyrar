import FinderShared
import Foundation

// How a dragged entry gets to its place. The engine keeps the folders that an entry is in, so it is
// extracted into a hidden folder first and then moved out of it.

/// The hidden folder. It is beside the destination, so that moving is only a rename.
struct Staging: Sendable {
    let url: URL

    init(in folder: URL) throws {
        var template = Array(folder.appending(exactName: ".rustyrar-XXXXXX").exactPath.utf8CString)
        guard mkdtemp(&template) != nil else { throw EngineError(code: "io", message: String(cString: strerror(errno))) }
        url = URL(exactPath: String(cString: template))
    }

    func remove() { removeTree(url) }
}

/// What is at the place where something is to go.
enum Meeting: Equatable, Sendable {
    case free
    /// Both are folders. These names go into the one that is there.
    case folders([String])
    case folderOnFile
    case taken(byFolder: Bool)
}

struct Move: Equatable, Sendable {
    enum Kind: Sendable { case new, keepBoth, replace }
    var from: URL
    var to: URL
    var kind: Kind
}

func meeting(of from: URL, with to: URL) throws -> Meeting {
    guard let there = try mode(of: to) else { return .free }
    let isFolder = try mode(of: from).map { $0 & S_IFMT == S_IFDIR } ?? false
    let onFolder = there & S_IFMT == S_IFDIR
    guard isFolder else { return .taken(byFolder: onFolder) }
    return onFolder ? .folders(try FileManager.default.contentsOfDirectory(atPath: from.exactPath)) : .folderOnFile
}

/// Does all moves, or none if one fails. Returns the new places. Without the user's `.replace`, nothing is
/// ever replaced: a name that was taken in the meantime gets a number.
func carryOut(_ moves: [Move]) throws -> [URL] {
    var undo: [() -> Void] = []
    do {
        return try moves.map { move in
            if move.kind == .replace {
                // The old file goes into the hidden folder, and back if something fails.
                if renamex_np(move.from.exactPath, move.to.exactPath, UInt32(RENAME_SWAP)) == 0 {
                    undo.append { _ = renamex_np(move.from.exactPath, move.to.exactPath, UInt32(RENAME_SWAP)) }
                    return move.to
                }
                if errno == ENOTSUP || errno == EINVAL {
                    guard rename(move.from.exactPath, move.to.exactPath) == 0 else { throw failure() }
                    return move.to
                }
                // It may be gone by now.
                guard errno == ENOENT else { throw failure() }
            }
            var place = move.to
            var isPlaced = move.kind == .keepBoth ? false : try renameToFree(move.from, place)
            while !isPlaced {
                place = uniqueURL(in: move.to.deletingLastPathComponent(), name: move.to.lastPathComponent) {
                    (try? mode(of: $0)) != .some(nil)
                }
                isPlaced = try renameToFree(move.from, place)
            }
            undo.append { [place] in rename(place.exactPath, move.from.exactPath) }
            return place
        }
    } catch {
        undo.reversed().forEach { $0() }
        throw error
    }
}

private func failure() -> EngineError { EngineError(code: "io", message: String(cString: strerror(errno))) }

/// Nil if there is nothing. Does not follow links.
private func mode(of file: URL) throws -> mode_t? {
    var info = stat()
    if lstat(file.exactPath, &info) == 0 { return info.st_mode }
    guard errno == ENOENT else { throw failure() }
    return nil
}

/// False if the name is taken.
private func renameToFree(_ from: URL, _ to: URL) throws -> Bool {
    let mode = try mode(of: from) ?? 0
    let isFolder = mode & S_IFMT == S_IFDIR
    // A folder that can't be written can't be moved either.
    let isLocked = isFolder && mode & S_IWUSR == 0
    if isLocked { chmod(from.exactPath, mode & 0o7777 | S_IRWXU) }
    defer {
        if isLocked {
            // Only one of the two is there.
            if chmod(to.exactPath, mode & 0o7777) != 0 { chmod(from.exactPath, mode & 0o7777) }
        }
    }
    if renamex_np(from.exactPath, to.exactPath, UInt32(RENAME_EXCL)) == 0 { return true }
    if errno == EEXIST { return false }
    guard errno == ENOTSUP || errno == EINVAL else { throw failure() }
    // Some disks can't do that, such as those for Windows. There something empty takes the name first.
    if isFolder {
        guard mkdir(to.exactPath, 0o700) == 0 else {
            if errno == EEXIST { return false }
            throw failure()
        }
    } else {
        let file = open(to.exactPath, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard file >= 0 else {
            if errno == EEXIST { return false }
            throw failure()
        }
        close(file)
    }
    guard rename(from.exactPath, to.exactPath) == 0 else {
        let error = failure()
        _ = isFolder ? rmdir(to.exactPath) : unlink(to.exactPath)
        throw error
    }
    return true
}

/// Removes a folder and all that is in it, also what is in folders that can't be written. Links are removed
/// and never followed.
func removeTree(_ folder: URL) {
    guard let path = strdup(folder.exactPath) else { return }
    defer { free(path) }
    var paths: [UnsafeMutablePointer<CChar>?] = [path, nil]
    guard let files = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return }
    defer { fts_close(files) }
    while let file = fts_read(files) {
        switch Int32(file.pointee.fts_info) {
        case FTS_D:
            // Before its contents are read.
            if let info = file.pointee.fts_statp?.pointee, info.st_mode & S_IRWXU != S_IRWXU {
                fchmodat(AT_FDCWD, file.pointee.fts_accpath, info.st_mode & 0o7777 | S_IRWXU, AT_SYMLINK_NOFOLLOW)
            }
        case FTS_DP, FTS_DNR: rmdir(file.pointee.fts_accpath)
        case FTS_ERR, FTS_NS: break
        default: unlink(file.pointee.fts_accpath)
        }
    }
}

/// How Finder's request for a dragged item ends. Nil if all is well.
public func promiseError(for state: JobQueue.State) -> Error? {
    switch state {
    case .done: return nil
    case .failed(let text):
        return NSError(domain: "dev.rustyrar.native", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    case .cancelled, .waiting, .running, .paused: return CocoaError(.userCancelled)
    }
}
