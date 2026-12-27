import FinderShared
import Foundation

/// The checksums of all files that were chosen, and of those in chosen folders.
public struct ChecksumReport: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        /// In the order of `kinds`.
        case values([FileChecksums.Value])
        /// With the reason, on one line.
        case failed(String)
    }

    public struct File: Equatable, Sendable {
        /// A folder only if it can't be read.
        public let file: URL
        public let outcome: Outcome
    }

    public let kinds: [ChecksumKind]
    public internal(set) var files: [File] = []
    /// Links, pipes and the like in folders, which have no checksum.
    public internal(set) var leftOut = 0

    public var failures: Int {
        files.reduce(0) { sum, file in
            if case .failed = file.outcome { return sum + 1 }
            return sum
        }
    }

    /// For Copy All. `shasum -c` reads it, and also `md5sum -c` and the like.
    ///
    /// With one kind, a line is the value, two spaces and the path. With several it is "SHA256 (path) = value", as
    /// the value alone would not tell its kind. `shasum -c` reads its own kinds there and passes over the others.
    /// The path is whole, so that the check works from any folder. If it has a line break or a backslash, these are
    /// written as `\n` and `\\` and the line begins with a backslash, as in `shasum`. What could not be read is a
    /// comment. No common tool checks CRC-32; its lines look the same.
    public var text: String {
        files.map { file in
            let path = file.file.exactPath
            let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")
            let mark = escaped == path ? "" : "\\"
            switch file.outcome {
            case .failed(let reason): return "# \(escaped): \(reason)\n"
            case .values(let values):
                return values.map { value in
                    kinds.count == 1 ? "\(mark)\(value.value)  \(escaped)\n" : "\(mark)\(value.kind.rawValue.uppercased()) (\(escaped)) = \(value.value)\n"
                }.joined()
            }
        }.joined()
    }
}

extension ChecksumKind {
    public var label: String {
        switch self {
        case .crc32: return "CRC-32"
        case .md5: return "MD5"
        case .sha1: return "SHA-1"
        case .sha256: return "SHA-256"
        case .sha512: return "SHA-512"
        }
    }
}

/// What there is to read, in the order of the engine: as chosen, and in folders by name.
struct ChecksumPlan: Sendable {
    struct Item: Sendable {
        let file: URL
        var size: UInt64 = 0
        /// It is known already that it can't be read.
        var failure: String?
    }

    private(set) var items: [Item] = []
    private(set) var leftOut = 0
    var bytes: UInt64 { items.reduce(0) { $0.addingReportingOverflow($1.size).overflow ? .max : $0 + $1.size } }

    init(_ roots: [URL], _ check: () throws -> Void) throws {
        // By the path with all links resolved, so that a file in a chosen folder is there once.
        var seen: Set<[UInt8]> = []
        for root in roots {
            var info = stat()
            guard lstat(root.exactPath, &info) == 0 else {
                items.append(Item(file: root, failure: errno == ENOENT || errno == ENOTDIR ? singleLine(missingText(root)) : String(cString: strerror(errno))))
                continue
            }
            let real = realpath(root.exactPath, nil).map { path in
                defer { free(path) }
                return String(cString: path)
            } ?? root.exactPath
            guard info.st_mode & S_IFMT == S_IFDIR else {
                // The engine follows a link that was chosen itself, and tells what is wrong with it.
                var target = stat()
                let size = stat(root.exactPath, &target) == 0 ? target.st_size : 0
                if seen.insert(Array(real.utf8)).inserted { items.append(Item(file: root, size: UInt64(max(size, 0)))) }
                continue
            }
            var inside: [(key: [UInt8], item: Item)] = []
            try walk(root, check) { path, isInside, found in
                let part = Array(path.utf8.dropFirst(root.exactPath.utf8.count))
                // A folder comes with all that is in it before "folder.txt".
                let key = part.map { $0 == UInt8(ascii: "/") ? 0 : $0 }
                switch found {
                case .file(let size):
                    if seen.insert(Array(real.utf8) + part).inserted { inside.append((key, Item(file: URL(exactPath: path), size: size))) }
                case .unreadable(let error): inside.append((key, Item(file: URL(exactPath: path), failure: String(cString: strerror(error)))))
                case .link, .other: leftOut += 1
                case .folder: break
                }
            }
            try check()
            inside.sort { $0.key.lexicographicallyPrecedes($1.key) }
            items += inside.map(\.item)
        }
    }
}

/// Asks the engine for one file after the other, so that one that can't be read does not end it for the others.
func checksums(of files: [URL], _ kinds: [ChecksumKind], _ engine: ArchiveEngine, _ job: EngineJob,
               _ progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> ChecksumReport {
    let plan = try await onDisk(checking: { check in try ChecksumPlan(files, check) })
    var report = ChecksumReport(kinds: kinds)
    report.leftOut = plan.leftOut
    let sum = SummedProgress(files: plan.items.count, bytes: plan.bytes, progress)
    for item in plan.items {
        try Task.checkCancellation()
        let outcome: ChecksumReport.Outcome
        if let failure = item.failure {
            outcome = .failed(failure)
        } else {
            do {
                let values = try await engine.checksum([item.file], kinds: kinds, job: job, progress: sum.show).first?.values
                outcome = values.map(ChecksumReport.Outcome.values) ?? .failed(L("Something went wrong."))
            } catch let error as EngineError where error.code != "cancelled" {
                outcome = .failed(singleLine(error.userText))
            }
        }
        report.files.append(ChecksumReport.File(file: item.file, outcome: outcome))
        sum.finish(item.size)
    }
    return report
}

/// Makes one progress for all files from those of each single file.
final class SummedProgress: @unchecked Sendable {
    private let report: @Sendable (ProgressEvent) -> Void
    private let files: Int
    private let bytes: UInt64
    private let gap: Duration
    private let start = ContinuousClock.now
    private let lock = NSLock()
    private var last: ContinuousClock.Instant?
    private var filesDone = 0
    private var bytesDone: UInt64 = 0

    /// - Parameter gap: the least time between two events, as there is at least one for each small file.
    init(files: Int, bytes: UInt64, gap: Duration = .milliseconds(75), _ report: @escaping @Sendable (ProgressEvent) -> Void) {
        self.files = files
        self.bytes = bytes
        self.gap = gap
        self.report = report
    }

    @Sendable func show(_ event: ProgressEvent) {
        let all: ProgressEvent? = lock.withLock {
            let now = ContinuousClock.now
            if let last, now - last < gap { return nil }
            last = now
            var all = event
            let done = min(bytesDone.addingReportingOverflow(event.bytesDone).overflow ? .max : bytesDone + event.bytesDone, bytes)
            all.filesDone = UInt64(filesDone)
            all.filesTotal = UInt64(files)
            all.bytesDone = done
            all.bytesTotal = bytes
            all.percent = bytes == 0 ? 0 : Double(done) / Double(bytes) * 100
            let time = now - start
            all.elapsedMs = UInt64(time.components.seconds) * 1000 + UInt64(time.components.attoseconds / 1_000_000_000_000_000)
            // Those are about the one file.
            all.etaMs = nil
            return all
        }
        if let all { report(all) }
    }

    /// The next event is about the next file.
    func finish(_ size: UInt64) {
        lock.withLock {
            filesDone += 1
            bytesDone = bytesDone.addingReportingOverflow(size).overflow ? .max : bytesDone + size
        }
    }
}

extension ChecksumKind {
    /// How many characters a value has.
    public var digits: Int {
        switch self {
        case .crc32: return 8
        case .md5: return 32
        case .sha1: return 40
        case .sha256: return 64
        case .sha512: return 128
        }
    }
}

extension ChecksumReport {
    /// Below the list.
    public var summary: String {
        var parts = [files.count == 1 ? L("1 item") : fill(L("%@ items"), files.count.formatted())]
        if failures > 0 { parts.append(fill(L("%@ could not be read"), failures.formatted())) }
        if leftOut > 0 { parts.append(fill(L("links and special files left out: %@"), leftOut.formatted())) }
        return parts.joined(separator: ", ")
    }
}

/// The rows of the list: one for each value, and one for a file that could not be read.
public struct ChecksumRows: Sendable {
    public struct Row: Equatable, Sendable {
        /// For the user, with its folders below the one that all files are in.
        public let name: String
        public let path: String
        /// Nil if `value` is the reason why there is none.
        public let kind: ChecksumKind?
        public let value: String
    }

    public let report: ChecksumReport
    /// The first row of each file, and at the end the number of all rows.
    private var starts: [Int] = [0]
    /// The bytes of the common folder, with its slash.
    private let common: Int

    public init(_ report: ChecksumReport) {
        self.report = report
        for file in report.files {
            if case .values(let values) = file.outcome { starts.append(starts[starts.count - 1] + values.count) } else { starts.append(starts[starts.count - 1] + 1) }
        }
        var shared: ArraySlice<UInt8>?
        for file in report.files {
            let path = Array(file.file.exactPath.utf8), folder = path[...(path.lastIndex(of: UInt8(ascii: "/")) ?? 0)]
            guard let known = shared else { shared = folder; continue }
            let same = zip(known, folder).prefix { $0 == $1 }.count
            shared = known.prefix(same)
            // Only whole names.
            while let last = shared?.last, last != UInt8(ascii: "/") { shared?.removeLast() }
        }
        common = shared?.count ?? 0
    }

    public var count: Int { starts[starts.count - 1] }

    public subscript(row: Int) -> Row {
        var low = 0, high = report.files.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= row { low = middle } else { high = middle - 1 }
        }
        let file = report.files[low], path = file.file.exactPath
        let name = displayName(String(decoding: path.utf8.dropFirst(common), as: UTF8.self))
        switch file.outcome {
        case .values(let values):
            let value = values[row - starts[low]]
            return Row(name: name, path: path, kind: value.kind, value: value.value)
        case .failed(let reason): return Row(name: name, path: path, kind: nil, value: reason)
        }
    }
}
