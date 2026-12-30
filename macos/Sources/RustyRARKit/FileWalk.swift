import FinderShared
import Foundation

// Looks through the files that the user has chosen, for their sizes and for their checksums.

extension URL {
    /// What it is in. Without the slash at the end that `deletingLastPathComponent` adds, so that it can be compared.
    var folder: URL { URL(exactPath: deletingLastPathComponent().exactPath) }
}

enum FoundItem {
    case file(size: UInt64)
    case link(size: UInt64)
    case folder
    /// A pipe, a device and the like.
    case other
    /// The number of the error.
    case unreadable(Int32)
}

/// Visits `root` and all that is in it, and follows no link. The folder comes before what is in it, and else
/// there is no order. `isInside` is false only for `root`. If it ends too early, that is an unreadable item with the
/// path of `root`. `read` is another one only in tests.
func walk(_ root: URL, _ check: () throws -> Void,
          read: (UnsafeMutablePointer<FTS>) -> UnsafeMutablePointer<FTSENT>? = { fts_read($0) },
          _ visit: (_ path: String, _ isInside: Bool, FoundItem) throws -> Void) throws {
    guard let path = strdup(root.exactPath) else { return }
    defer { free(path) }
    var paths: [UnsafeMutablePointer<CChar>?] = [path, nil]
    guard let files = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else {
        return try visit(root.exactPath, false, .unreadable(errno))
    }
    defer { fts_close(files) }
    while true {
        // It is the only sign of whether all was read.
        errno = 0
        guard let file = read(files) else {
            let error = errno
            if error != 0 { try visit(root.exactPath, true, .unreadable(error)) }
            return
        }
        try check()
        let item: FoundItem, size = UInt64(max(file.pointee.fts_statp?.pointee.st_size ?? 0, 0))
        switch Int32(file.pointee.fts_info) {
        case FTS_F: item = .file(size: size)
        case FTS_SL, FTS_SLNONE: item = .link(size: size)
        case FTS_D: item = .folder
        case FTS_DNR, FTS_ERR, FTS_NS: item = .unreadable(file.pointee.fts_errno)
        case FTS_DP: continue
        default: item = .other
        }
        try visit(String(cString: file.pointee.fts_path), file.pointee.fts_level > 0, item)
    }
}

/// How much there is to compress.
public struct FileCount: Equatable, Sendable {
    /// With links, but without folders.
    public internal(set) var files = 0
    public internal(set) var bytes: UInt64 = 0
    /// The names of some that could not be looked at. The job reports them when it gets there.
    public internal(set) var unreadable: [String] = []
    /// One of the chosen files that is not there any more.
    public internal(set) var missing: URL?
}

/// Counts as the engine does. That one gets its own number when it compresses.
func countFiles(_ roots: [URL], _ check: () throws -> Void) throws -> FileCount {
    var count = FileCount()
    for root in roots {
        try walk(root, check) { path, isInside, item in
            switch item {
            case .file(let size), .link(let size):
                // The engine leaves out what Finder puts into folders.
                if isInside, path.hasSuffix("/.DS_Store") { return }
                count.files += 1
                count.bytes = count.bytes.addingReportingOverflow(size).overflow ? .max : count.bytes + size
            case .unreadable(let error):
                if !isInside, error == ENOENT || error == ENOTDIR {
                    count.missing = count.missing ?? root
                } else if count.unreadable.count < 100 {
                    count.unreadable.append(URL(exactPath: path).lastPathComponent)
                }
            case .folder, .other: break
            }
        }
    }
    return count
}

/// Like `onDisk`, for work that takes long. It calls the closure often, which throws when the task is cancelled.
func onDisk<Value: Sendable>(checking work: @escaping @Sendable (_ check: () throws -> Void) throws -> Value) async throws -> Value {
    let flag = Flag()
    return try await withTaskCancellationHandler {
        try await onDisk { try work { if flag.isSet { throw CancellationError() } } }
    } onCancel: {
        flag.set()
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
