import FinderShared
import Foundation

/// Copies of entries, each in a new folder of its own. Those for Quick Look are in one folder of this process, and
/// are removed when it ends. Those that were opened in another app are in a second one, and stay: the user may
/// still work with them.
public final class TemporaryFolders: @unchecked Sendable {
    public enum Purpose: CaseIterable, Sendable {
        case preview, opened
        var prefix: String { self == .preview ? "dev.rustyrar.native.preview." : "dev.rustyrar.native.opened." }
    }

    /// How long an opened copy stays after its last change, when its process is gone.
    static let stay = TimeInterval(stayDays * 24 * 3600)
    public static let stayDays = 3
    private let parent: URL
    private let process: String
    private let lock = NSLock()
    private var count = 0

    public convenience init() { self.init(in: URL(exactPath: NSTemporaryDirectory())) }

    init(in parent: URL) {
        self.parent = parent
        // With the time of the start, as numbers of processes are used again.
        let pid = getpid()
        process = "\(pid).\(startTime(of: pid) ?? 0)"
    }

    func own(_ purpose: Purpose) -> URL { parent.appending(exactName: purpose.prefix + process) }

    /// A new empty folder that only this user can look into.
    public func make(for purpose: Purpose) throws -> URL {
        let own = own(purpose)
        return try lock.withLock {
            func failure() -> EngineError { EngineError(code: "io", message: String(cString: strerror(errno))) }
            if mkdir(own.exactPath, 0o700) != 0 {
                guard errno == EEXIST else { throw failure() }
                var info = stat()
                guard lstat(own.exactPath, &info) == 0 else { throw failure() }
                guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
                    throw EngineError(code: "io", message: L("The folder for temporary files can't be used."))
                }
            }
            while true {
                count += 1
                let folder = own.appending(exactName: "\(count)")
                if mkdir(folder.exactPath, 0o700) == 0 { return folder }
                guard errno == EEXIST else { throw failure() }
            }
        }
    }

    /// Only a folder that `make` has made.
    public func remove(_ folder: URL) {
        guard Purpose.allCases.contains(where: { folder.exactPath.hasPrefix(own($0).exactPath + "/") }) else { return }
        removeTree(folder)
    }

    /// Before the app ends.
    public func removePreviews() {
        let own = own(.preview)
        guard isFolderOfUser(own) else { return }
        removeTree(own)
    }

    /// What copies of this app have left that are not running any more.
    public func removeOld(now: Date = Date()) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.exactPath) else { return }
        for name in names {
            guard let purpose = Purpose.allCases.first(where: { name.hasPrefix($0.prefix) }) else { continue }
            let numbers = name.dropFirst(purpose.prefix.count).split(separator: ".", omittingEmptySubsequences: false)
            guard numbers.count == 2, let pid = pid_t(numbers[0]), pid > 0, let start = Int64(numbers[1]),
                  // Only names as they are made here.
                  name == purpose.prefix + "\(pid).\(start)" else { continue }
            let folder = parent.appending(exactName: name)
            guard !isRunning(pid, since: start), isFolderOfUser(folder) else { continue }
            switch purpose {
            case .preview: removeTree(folder)
            case .opened:
                for copy in (try? FileManager.default.contentsOfDirectory(atPath: folder.exactPath)) ?? [] {
                    let copy = folder.appending(exactName: copy)
                    if let last = lastChange(in: copy), now.timeIntervalSince(last) > Self.stay { removeTree(copy) }
                }
                // Only if it is empty.
                rmdir(folder.exactPath)
            }
        }
    }

    private func isRunning(_ pid: pid_t, since start: Int64) -> Bool {
        if kill(pid, 0) != 0, errno == ESRCH { return false }
        // If the time can't be read, it may well be the one.
        guard start != 0, let now = startTime(of: pid) else { return true }
        return now == start
    }
}

/// In microseconds since 1970. Nil if there is no such process.
func startTime(of pid: pid_t) -> Int64? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
    let time = info.kp_proc.p_starttime
    return Int64(time.tv_sec) * 1_000_000 + Int64(time.tv_usec)
}

/// The newest of all that is in it. Nil if a part can't be read. A file has the date of the archive, so this is
/// about when the system last changed it.
func lastChange(in folder: URL) -> Date? {
    guard let path = strdup(folder.exactPath) else { return nil }
    defer { free(path) }
    var paths: [UnsafeMutablePointer<CChar>?] = [path, nil]
    guard let files = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return nil }
    defer { fts_close(files) }
    var newest: Double?
    while true {
        errno = 0
        guard let file = fts_read(files) else {
            if errno != 0 { return nil }
            break
        }
        if [FTS_DNR, FTS_ERR, FTS_NS].contains(Int32(file.pointee.fts_info)) { return nil }
        guard let time = file.pointee.fts_statp?.pointee.st_ctimespec else { return nil }
        newest = max(newest ?? 0, Double(time.tv_sec))
    }
    return newest.map(Date.init(timeIntervalSince1970:))
}

/// A link to one does not count.
func isFolderOfUser(_ folder: URL) -> Bool {
    var info = stat()
    return lstat(folder.exactPath, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
}
