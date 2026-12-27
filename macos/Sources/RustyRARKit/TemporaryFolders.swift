import FinderShared
import Foundation

/// Copies of entries for Quick Look and for opening them. They are in a folder of this process, each in
/// a new folder of its own.
public final class TemporaryFolders: @unchecked Sendable {
    static let prefix = "dev.rustyrar.native.preview."
    private let parent: URL
    let own: URL
    private let lock = NSLock()
    private var count = 0

    public convenience init() { self.init(in: URL(exactPath: NSTemporaryDirectory())) }

    init(in parent: URL) {
        self.parent = parent
        // With the time of the start, as numbers of processes are used again.
        let pid = getpid()
        own = parent.appending(exactName: Self.prefix + "\(pid).\(startTime(of: pid) ?? 0)")
    }

    /// A new empty folder that only this user can look into.
    public func make() throws -> URL {
        try lock.withLock {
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
        guard folder.deletingLastPathComponent().exactPath == own.exactPath || folder.exactPath.hasPrefix(own.exactPath + "/")
        else { return }
        removeTree(folder)
    }

    /// Before the app ends.
    public func removeAll() {
        guard isFolderOfUser(own) else { return }
        removeTree(own)
    }

    /// What copies of this app have left that did not end as they should.
    public func removeOld() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.exactPath) else { return }
        for name in names where name.hasPrefix(Self.prefix) {
            let numbers = name.dropFirst(Self.prefix.count).split(separator: ".", omittingEmptySubsequences: false)
            guard numbers.count == 2, let pid = pid_t(numbers[0]), pid > 0, let start = Int64(numbers[1]),
                  // Only names as they are made here.
                  name == Self.prefix + "\(pid).\(start)" else { continue }
            let folder = parent.appending(exactName: name)
            if !isRunning(pid, since: start), isFolderOfUser(folder) { removeTree(folder) }
        }
    }

    private func isRunning(_ pid: pid_t, since start: Int64) -> Bool {
        if kill(pid, 0) != 0, errno == ESRCH { return false }
        // If the time can't be read, it may well be the one.
        guard start != 0, let now = startTime(of: pid) else { return true }
        return now == start
    }

    private func isFolderOfUser(_ folder: URL) -> Bool {
        var info = stat()
        return lstat(folder.exactPath, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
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
