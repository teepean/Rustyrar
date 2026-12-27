import FinderShared
import Foundation

/// The archives that must not be replaced now: those of jobs that have not ended, and of open windows, with all
/// their volumes.
public final class NeededArchives: @unchecked Sendable {
    private struct FileID: Hashable {
        let disk: dev_t
        let number: ino_t
        init(_ info: stat) { disk = info.st_dev; number = info.st_ino }
    }

    private struct Found {
        var ids: Set<FileID> = []
        /// By their names, as the disk may see them.
        var paths: [String: [URL]] = [:]
        var generation = 0
        /// It is made anew after this.
        var end = ContinuousClock.now
    }

    private let lock = NSLock()
    private var archives: [UUID: [URL]] = [:]
    private var generation = 0

    /// For `found`, which can wait for a disk. The main thread never takes this one.
    private let diskLock = NSLock()
    private var found: Found?

    /// Until `release`.
    public func hold(_ id: UUID, _ files: [URL]) {
        lock.withLock {
            archives[id] = files
            generation += 1
        }
    }

    public func release(_ id: UUID) {
        lock.withLock {
            if archives.removeValue(forKey: id) != nil { generation += 1 }
        }
    }

    /// Whether this is one of them now, whatever path leads to it. A link that was chosen as an archive counts, and so
    /// does the file that it leads to. Can wait for a disk.
    func contains(_ file: URL) -> Bool {
        var info = stat()
        guard lstat(file.exactPath, &info) == 0 else { return false }
        let id = FileID(info)
        return diskLock.withLock {
            let (archives, generation) = lock.withLock { (archives, generation) }
            if found == nil || found?.generation != generation || found.map({ $0.end < .now }) ?? true {
                let start = ContinuousClock.now
                var new = Self.look(for: Set(archives.values.joined()))
                new.generation = generation
                // Mostly not twice for files that come right after each other, as there can be very many of both.
                new.end = .now + max(.milliseconds(100), (.now - start) * 20)
                found = new
            }
            guard let found else { return false }
            // Those with the same name are looked at in any case, as one can be another file since.
            return found.ids.contains(id) || (found.paths[Self.folded(file.lastPathComponent)] ?? []).contains { Self.ids(of: $0).contains(id) }
        }
    }

    private static func folded(_ name: String) -> String { name.lowercased().precomposedStringWithCanonicalMapping }

    private static func ids(of file: URL) -> [FileID] {
        var info = stat(), ids: [FileID] = []
        if lstat(file.exactPath, &info) == 0 { ids.append(FileID(info)) }
        if stat(file.exactPath, &info) == 0 { ids.append(FileID(info)) }
        return ids
    }

    private static func look(for archives: Set<URL>) -> Found {
        var found = Found(), sets: [URL: Set<String>] = [:]
        func add(_ file: URL) {
            found.ids.formUnion(ids(of: file))
            found.paths[folded(file.lastPathComponent), default: []].append(file)
        }
        for archive in archives {
            add(archive)
            if let set = volumeSet(archive.lastPathComponent) { sets[archive.folder, default: []].insert(set) }
        }
        // Each folder once, also for a thousand archives in it.
        for (folder, sets) in sets {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.exactPath)) ?? [] {
                if let set = volumeSet(name), sets.contains(set) { add(folder.appending(exactName: name)) }
            }
        }
        return found
    }
}

/// The same for all volumes of an archive. Nil if the name is not that of a volume. A `.rar` can be the first one of
/// `.r00`, `.r01` and so on.
func volumeSet(_ name: String) -> String? {
    let name = name.lowercased().precomposedStringWithCanonicalMapping
    func isNumber(_ text: Substring, _ length: ClosedRange<Int>) -> Bool {
        length.contains(text.utf8.count) && text.utf8.allSatisfy { (48...57).contains($0) }
    }
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
    let stem = name[..<dot], ending = name[name.index(after: dot)...]
    if isNumber(ending, 3...6) { return stem + "/number" }
    if ending == "rar" {
        if let part = stem.range(of: ".part", options: .backwards), part.lowerBound != stem.startIndex, isNumber(stem[part.upperBound...], 1...6) {
            return stem[..<part.lowerBound] + "/part"
        }
        return stem + "/old"
    }
    // After .r99 comes .s00.
    if let first = ending.utf8.first, (UInt8(ascii: "r")...UInt8(ascii: "z")).contains(first), isNumber(ending.dropFirst(), 2...3) { return stem + "/old" }
    return nil
}
