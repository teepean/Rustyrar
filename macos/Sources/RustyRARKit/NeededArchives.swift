import FinderShared
import Foundation

/// The archives that must not be replaced now: those of jobs that have not ended, and of open windows, with all
/// their volumes. And the other side of it: the files that an extraction is replacing at this moment.
///
/// An extraction first notes a file, then looks for it among the archives, and replaces it only if nothing was added
/// since. Whoever needs an archive adds it, and gets the notes of that moment. Both happen under `lock`, so one of the
/// two always sees the other. The extraction never waits for them. They wait for it, until it is done with the file.
public final class NeededArchives: @unchecked Sendable {
    private struct Found {
        var ids: Set<FileID> = []
        /// By their names, as the disk may see them.
        var paths: [String: [URL]] = [:]
        /// Of the archives that are split.
        var sets: Set<Place> = []
        var generation = 0
        /// It is made anew after this.
        var end = ContinuousClock.now
    }

    enum Step { case noted, looked }

    /// Never held while something waits, also not for a disk. So the main thread can take it.
    private let lock = NSLock()
    private var archives: [UUID: [URL]] = [:]
    /// Changes with `archives`.
    private var generation = 0
    /// The file that each extraction is replacing.
    private var notes: [UUID: Note] = [:]
    /// Nobody has looked at their files yet.
    private var arriving: [Arrival] = []

    /// For `found`, which can wait for a disk. The main thread never takes this one.
    private let diskLock = NSLock()
    private var found: Found?

    /// So few that a disk which does not answer can't take all threads from the engine.
    private let arrivals: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 8
        queue.qualityOfService = .userInitiated
        return queue
    }()
    /// Comes between the steps of `mayReplace`. For tests.
    private let onStep: @Sendable (Step) -> Void

    public convenience init() { self.init(onStep: { _ in }) }
    init(onStep: @escaping @Sendable (Step) -> Void) { self.onStep = onStep }

    // ---- Who needs an archive ----

    /// Until `release`. Does not wait for a disk. The files are looked at soon, see `Arrival`.
    @discardableResult
    public func hold(_ id: UUID, _ files: [URL]) -> Arrival {
        let (arrival, isFirst) = lock.withLock {
            archives[id] = files
            generation += 1
            let arrival = Arrival(files, Array(notes.values))
            arriving.append(arrival)
            return (arrival, arriving.count == 1)
        }
        // Those that come together are looked at together.
        if isFirst { arrivals.addOperation { [self] in lookAtArrivals() } }
        return arrival
    }

    public func release(_ id: UUID) {
        lock.withLock {
            if archives.removeValue(forKey: id) != nil { generation += 1 }
        }
    }

    private func lookAtArrivals() {
        let new = lock.withLock {
            defer { arriving = [] }
            return arriving
        }
        // One folder can be on a disk that does not answer.
        for group in Dictionary(grouping: new, by: { $0.files.first?.folder }).values {
            arrivals.addOperation {
                var volumes = Volumes.Known()
                group.forEach { $0.look(&volumes) }
            }
        }
    }

    // ---- Who replaces a file ----

    /// Before an agreed replacement: false if the file is needed after all, or if that is not certain. After true, it is
    /// noted until `endReplacement`, or until this is asked again for the same call. Can wait for a disk.
    func mayReplace(_ file: URL, call: UUID) -> Bool {
        endReplacement(call: call)
        guard let note = Note(file) else { return false }
        lock.withLock { notes[call] = note }
        onStep(.noted)
        // Something new can come each time, but the extraction must go on.
        for _ in 0..<10 {
            let (isNeeded, looked) = look(for: file)
            onStep(.looked)
            if isNeeded { break }
            // From here on, whoever adds an archive gets the note.
            if lock.withLock({ generation == looked }) { return true }
        }
        endReplacement(call: call)
        return false
    }

    /// The replacement is over, whether it was done or not.
    func endReplacement(call: UUID) {
        lock.withLock { notes.removeValue(forKey: call) }?.isGone.open()
    }

    /// Whether this is one of the archives now, whatever path leads to it. A link that was chosen as an archive counts,
    /// and so does the file that it leads to. Can wait for a disk.
    func contains(_ file: URL) -> Bool { look(for: file).isNeeded }

    /// Also tells which `generation` that was.
    private func look(for file: URL) -> (isNeeded: Bool, generation: Int) {
        let id = FileID(file)
        return diskLock.withLock {
            let (archives, generation) = lock.withLock { (archives, generation) }
            guard let id else { return (false, generation) }
            if found == nil || found?.generation != generation || found.map({ $0.end < .now }) ?? true {
                let start = ContinuousClock.now
                var new = Self.look(for: Set(archives.values.joined()))
                new.generation = generation
                // Mostly not twice for files that come right after each other, as there can be very many of both.
                new.end = .now + max(.milliseconds(100), (.now - start) * 20)
                found = new
            }
            guard let found else { return (false, generation) }
            if found.ids.contains(id) { return (true, generation) }
            // Those with the same name are looked at in any case, as one can be another file since.
            if (found.paths[folded(file.lastPathComponent)] ?? []).contains(where: { FileID.all(of: $0).contains(id) }) { return (true, generation) }
            // The other way round: the file is a volume, and one of its set is needed, perhaps through a link elsewhere.
            return (Place(setOf: file).map(found.sets.contains) ?? false, generation)
        }
    }

    private static func look(for archives: Set<URL>) -> Found {
        var found = Found(), sets: [URL: Set<String>] = [:]
        func add(_ file: URL) {
            found.ids.formUnion(FileID.all(of: file))
            found.paths[folded(file.lastPathComponent), default: []].append(file)
        }
        for archive in archives.flatMap(withTarget) {
            add(archive)
            guard let set = volumeSet(archive.lastPathComponent) else { continue }
            sets[archive.folder, default: []].insert(set)
            if let place = Place(setOf: archive) { found.sets.insert(place) }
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

/// The replacements of one call of the engine. `mayReplace` and `end` are for its callbacks.
final class Replacements: @unchecked Sendable {
    private let needed: NeededArchives
    private let call = UUID()
    private let lock = NSLock()
    private var refused: [URL] = []

    init(_ needed: NeededArchives) { self.needed = needed }

    func mayReplace(_ file: URL) -> Bool {
        if needed.mayReplace(file, call: call) { return true }
        lock.withLock { refused.append(file) }
        return false
    }

    /// The last replacement is over: the engine asks something else, or the call has returned.
    func end() { needed.endReplacement(call: call) }

    /// Files that were kept, although the user had agreed to replace them.
    var kept: [URL] { lock.withLock { refused } }

    /// Before the extraction begins anew.
    func forgetKept() { lock.withLock { refused = [] } }
}

/// A file that is being replaced, as it was before.
final class Note: Sendable {
    let file: URL
    fileprivate let id: FileID
    private let place: Place?
    private let set: Place?
    let isGone = Gate()

    /// Nil if there is no such file, or it can't be looked at. Can wait for a disk.
    init?(_ file: URL) {
        guard let id = FileID(file) else { return nil }
        self.file = file
        self.id = id
        place = Place(file)
        set = Place(setOf: file)
    }

    /// `ids` must be from before this call. So if the file is replaced meanwhile, they have the old one, or this finds the
    /// new one.
    fileprivate func concerns(_ files: [URL], _ ids: Set<FileID>) -> Bool {
        if ids.contains(id) || FileID(file).map(ids.contains) ?? false { return true }
        // For the moment in which nothing is there, and for sets.
        return files.contains { isPlace(of: $0) || set != nil && set == Place(setOf: $0) }
    }

    fileprivate func isPlace(of file: URL) -> Bool { place != nil && place == Place(file) }

    fileprivate var isReplaced: Bool { FileID(file).map { $0 != id } ?? false }
}

/// The archives of a job or a window, as they were when it came.
public final class Arrival: @unchecked Sendable {
    fileprivate let files: [URL]
    /// All of that moment. Most have nothing to do with the files.
    private let notes: [Note]
    private let hasLooked = Gate()
    // Written before `hasLooked` opens, and read after.
    private var found: [(file: URL, ids: [FileID])] = []
    private var volumes: [Volumes] = []
    private var met: [Note] = []

    fileprivate init(_ files: [URL], _ notes: [Note]) {
        self.files = files
        self.notes = notes
        if files.isEmpty { hasLooked.open() }
    }

    /// Whether `untilFree` can take longer than a moment. If not, nothing will replace the files.
    var mayHaveToWait: Bool { !notes.isEmpty && !files.isEmpty }

    /// Can wait for a disk.
    fileprivate func look(_ known: inout Volumes.Known) {
        guard !files.isEmpty else { return }
        let all = files.flatMap(withTarget)
        found = files.map { ($0, FileID.all(of: $0)) }
        // Many volumes of one set can be in one job.
        var seen: Set<ObjectIdentifier> = []
        volumes = all.compactMap { known.volumes(of: $0) }.filter { seen.insert(ObjectIdentifier($0)).inserted }
        if !notes.isEmpty {
            let ids = Set(found.flatMap(\.ids)).union(volumes.flatMap { $0.files.flatMap(\.ids) })
            met = notes.filter { $0.concerns(all, ids) }
        }
        hasLooked.open()
    }

    /// Whether one of the files is just being replaced.
    func isBlocked() async -> Bool {
        await hasLooked.wait()
        return !met.isEmpty
    }

    /// Returns when none of the files is being replaced any more. Nothing starts to replace them after that.
    func untilFree() async {
        await hasLooked.wait()
        for note in met { await note.isGone.wait() }
    }

    /// One that is another file now than when it came. One that is missing does not count, as the engine tells that
    /// better. Can wait for a disk, and only after `untilFree`.
    func changed() -> URL? {
        if let note = met.first(where: \.isReplaced) { return note.file }
        let isOther = { [met] (file: URL, ids: [FileID]) -> Bool in
            zip(ids, FileID.all(of: file)).contains { $0 != $1 }
                // It may have been looked at in the middle of the replacement, and the note knows better.
                && !met.contains { $0.isPlace(of: file) }
        }
        return found.first(where: isOther)?.file ?? volumes.lazy.compactMap { $0.files.first(where: isOther)?.file }.first
    }
}

/// The volumes of one set. Shared by all who came with one of them at the same time.
private final class Volumes: Sendable {
    let files: [(file: URL, ids: [FileID])]
    init(_ files: [URL]) { self.files = files.map { ($0, FileID.all(of: $0)) } }

    /// Reads each folder once.
    struct Known {
        private var names: [URL: [String: [String]]] = [:]
        private var sets: [URL: [String: Volumes]] = [:]

        /// Nil if the name is not that of a volume.
        mutating func volumes(of file: URL) -> Volumes? {
            guard let set = volumeSet(file.lastPathComponent) else { return nil }
            let folder = file.folder
            if let known = sets[folder]?[set] { return known }
            if names[folder] == nil {
                let all = (try? FileManager.default.contentsOfDirectory(atPath: folder.exactPath)) ?? []
                names[folder] = Dictionary(grouping: all.lazy.compactMap { name in volumeSet(name).map { (name, $0) } }, by: \.1).mapValues { $0.map(\.0) }
            }
            let new = Volumes((names[folder]?[set] ?? []).map(folder.appending))
            sets[folder, default: [:]][set] = new
            return new
        }
    }
}

/// Tells one file from another, whatever its path is.
private struct FileID: Hashable, Sendable {
    let disk: dev_t
    let number: ino_t
    private let isLink: Bool

    private init(_ info: stat) { disk = info.st_dev; number = info.st_ino; isLink = info.st_mode & S_IFMT == S_IFLNK }

    /// Nil if it can't be looked at. Follows a link only if told.
    init?(_ file: URL, followsLink: Bool = false) {
        var info = stat()
        guard (followsLink ? stat(file.exactPath, &info) : lstat(file.exactPath, &info)) == 0 else { return nil }
        self.init(info)
    }

    /// That of the file, and that of what it leads to if it is a link.
    static func all(of file: URL) -> [FileID] {
        guard let id = FileID(file) else { return [] }
        return id.isLink ? [id] + (FileID(file, followsLink: true).map { [$0] } ?? []) : [id]
    }
}

/// A name in a folder, whether there is a file or not, or a set of volumes there.
private struct Place: Hashable, Sendable {
    private let folder: FileID
    private let name: String

    private init?(_ folder: URL, _ name: String) {
        guard let folder = FileID(folder, followsLink: true) else { return nil }
        self.folder = folder
        self.name = name
    }

    init?(_ file: URL) { self.init(file.folder, folded(file.lastPathComponent)) }

    /// Nil also if the name is not that of a volume.
    init?(setOf file: URL) {
        guard let set = volumeSet(file.lastPathComponent) else { return nil }
        self.init(file.folder, set)
    }
}

private func folded(_ name: String) -> String { name.lowercased().precomposedStringWithCanonicalMapping }

/// The file, and what it leads to if it is a link.
private func withTarget(_ file: URL) -> [URL] {
    var info = stat()
    guard lstat(file.exactPath, &info) == 0, info.st_mode & S_IFMT == S_IFLNK, let path = realpath(file.exactPath, nil) else { return [file] }
    defer { free(path) }
    return [file, URL(exactPath: String(cString: path))]
}

/// Something that happens once, and that tasks can wait for. Opening it never waits.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func open() {
        let waiting = lock.withLock {
            isOpen = true
            defer { self.waiting = [] }
            return self.waiting
        }
        waiting.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let isOpen = lock.withLock {
                if !self.isOpen { waiting.append(continuation) }
                return self.isOpen
            }
            if isOpen { continuation.resume() }
        }
    }
}

/// The same for all volumes of an archive. Nil if the name is not that of a volume.
///
/// A `.rar` can be the first one of `.r00`, `.r01` and so on, and any number in its name can be that of the volume:
/// `a.part1.rar`, but also `v1.rar` after renaming, or `a.part1of3.rar`. So all RARs whose names differ only in
/// numbers count as one set, also if they are not.
func volumeSet(_ name: String) -> String? {
    let name = name.lowercased().precomposedStringWithCanonicalMapping
    func isNumber(_ text: Substring, _ length: ClosedRange<Int>) -> Bool {
        length.contains(text.utf8.count) && text.utf8.allSatisfy { (48...57).contains($0) }
    }
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
    let stem = name[..<dot], ending = name[name.index(after: dot)...]
    if isNumber(ending, 3...6) { return stem + "/number" }
    // After .r99 comes .s00.
    let isOld = ending.utf8.first.map { (UInt8(ascii: "r")...UInt8(ascii: "z")).contains($0) } ?? false && isNumber(ending.dropFirst(), 2...3)
    guard ending == "rar" || isOld else { return nil }
    return stem.replacingOccurrences(of: "[0-9]+", with: "#", options: .regularExpression) + "/rar"
}
