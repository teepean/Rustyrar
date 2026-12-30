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

    /// Why a file is kept.
    public enum Refusal: Sendable {
        case needed
        /// The disk did not answer, or too much was going on.
        case unclear
    }

    /// `looking` is inside the look, and `arriving` before the look at what came.
    enum Step: Equatable { case noted, looking, looked, arriving(URL) }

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

    /// For the arrivals, one for each disk. A disk that does not answer takes only its own, and few of the threads.
    private var queues: [String: OperationQueue] = [:]
    private let disk: @Sendable (URL) -> String

    /// So long the engine waits for a look.
    private let limit: Duration
    /// Looks that took longer, and have not ended yet. The next ones do not even begin.
    private var hanging = 0

    /// Comes between the steps. For tests.
    private let onStep: @Sendable (Step) -> Void

    public convenience init() { self.init(onStep: { _ in }) }

    init(limit: Duration = .seconds(10), disk: (@Sendable (URL) -> String)? = nil, onStep: @escaping @Sendable (Step) -> Void) {
        self.limit = limit
        self.disk = disk ?? { Mounts.shared.place(of: $0) }
        self.onStep = onStep
    }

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
        if isFirst { Self.sorting.async { [self] in lookAtArrivals() } }
        return arrival
    }

    public func release(_ id: UUID) {
        lock.withLock {
            if archives.removeValue(forKey: id) != nil { generation += 1 }
        }
    }

    private static let sorting = DispatchQueue(label: "dev.rustyrar.native.arrivals", qos: .userInitiated)

    /// Never waits for a disk itself.
    private func lookAtArrivals() {
        let new = lock.withLock {
            defer { arriving = [] }
            return arriving
        }
        // A job can have files on several disks. Then it waits only with others like it.
        for (disks, group) in Dictionary(grouping: new, by: { Set($0.files.map(disk)).sorted().joined(separator: "\n") }) {
            let queue = lock.withLock {
                if let known = queues[disks] { return known }
                let new = OperationQueue()
                new.maxConcurrentOperationCount = 4
                new.qualityOfService = .userInitiated
                queues[disks] = new
                return new
            }
            for group in Dictionary(grouping: group, by: { $0.files.first?.folder }).values {
                queue.addOperation { [onStep] in
                    var volumes = Volumes.Known()
                    for arrival in group {
                        if let file = arrival.files.first { onStep(.arriving(file)) }
                        arrival.look(&volumes)
                    }
                }
            }
        }
    }

    // ---- Who replaces a file ----

    /// Before an agreed replacement: why it is not done after all. Nil allows it, and then the file is noted until
    /// `endReplacement`, or until this is asked again for the same call. Waits for a disk, but not longer than `limit`.
    func refusal(toReplace file: URL, call: UUID) -> Refusal? {
        endReplacement(call: call)
        guard let note = withinLimit({ Note(file) }) ?? nil else { return .unclear }
        lock.withLock { notes[call] = note }
        onStep(.noted)
        var refusal = Refusal.unclear
        // Something new can come each time, but the extraction must go on.
        for _ in 0..<10 {
            let looked = look(for: file)
            onStep(.looked)
            guard let looked else { break }
            if looked.isNeeded {
                refusal = .needed
                break
            }
            // From here on, whoever adds an archive gets the note.
            if lock.withLock({ generation == looked.generation }) { return nil }
        }
        endReplacement(call: call)
        return refusal
    }

    func mayReplace(_ file: URL, call: UUID) -> Bool { refusal(toReplace: file, call: call) == nil }

    /// The replacement is over, whether it was done or not.
    func endReplacement(call: UUID) {
        lock.withLock { notes.removeValue(forKey: call) }?.isGone.open()
    }

    /// Whether this is one of the archives now, whatever path leads to it, or can't be told. A link that was chosen as an
    /// archive counts, and so does the file that it leads to. Waits for a disk, but not longer than `limit`.
    func contains(_ file: URL) -> Bool { refusal(of: file) != nil }

    func refusal(of file: URL) -> Refusal? {
        guard let looked = look(for: file) else { return .unclear }
        return looked.isNeeded ? .needed : nil
    }

    /// Runs `work` on another thread. Nil if it takes too long, and then it goes on without anybody waiting for it.
    private func withinLimit<Value>(_ work: @escaping @Sendable () -> Value) -> Value? {
        guard lock.withLock({ hanging == 0 }) else { return nil }
        let result = Late<Value>(), done = DispatchSemaphore(value: 0)
        Self.looks.async { [self] in
            let value = work()
            lock.withLock {
                result.value = value
                if result.isLate { hanging -= 1 }
            }
            done.signal()
        }
        let end = DispatchTime.now() + .nanoseconds(Int(limit / .nanoseconds(1)))
        _ = done.wait(timeout: end)
        return lock.withLock {
            if result.value == nil {
                result.isLate = true
                hanging += 1
            }
            return result.value
        }
    }

    private static let looks = DispatchQueue(label: "dev.rustyrar.native.looks", qos: .userInitiated, attributes: .concurrent)

    /// Used only under `lock`.
    private final class Late<Value>: @unchecked Sendable {
        var value: Value?
        var isLate = false
    }

    /// Also tells which `generation` that was. Nil if the disk does not answer.
    private func look(for file: URL) -> (isNeeded: Bool, generation: Int)? {
        withinLimit { [self] in
            onStep(.looking)
            return lookNow(for: file)
        }
    }

    private func lookNow(for file: URL) -> (isNeeded: Bool, generation: Int) {
        let id = FileID(file)
        return diskLock.withLock {
            // With `self`, as some older compilers take the constants for the properties.
            let (archives, generation) = lock.withLock { (self.archives, self.generation) }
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
        for archive in archives.flatMap(steps) {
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

/// The replacements of one call of the engine, or of one drag.
final class Replacements: @unchecked Sendable {
    typealias Kept = (file: URL, reason: NeededArchives.Refusal)

    private let needed: NeededArchives
    private let call = UUID()
    private let lock = NSLock()
    private var others: [UUID] = []
    private var refused: [Kept] = []

    init(_ needed: NeededArchives) { self.needed = needed }

    /// For the callback of the engine. The replacement before this one is over.
    func mayReplace(_ file: URL) -> Bool { mayReplace(file, call) }

    /// Those before this one can still be taken back, so their notes stay.
    func mayAlsoReplace(_ file: URL) -> Bool {
        let call = UUID()
        lock.withLock { others.append(call) }
        return mayReplace(file, call)
    }

    private func mayReplace(_ file: URL, _ call: UUID) -> Bool {
        guard let refusal = needed.refusal(toReplace: file, call: call) else { return true }
        lock.withLock { refused.append((file, refusal)) }
        return false
    }

    /// All replacements are over: the engine asks something else, or the call has returned.
    func end() {
        let others = lock.withLock {
            defer { self.others = [] }
            return self.others
        }
        ([call] + others).forEach(needed.endReplacement)
    }

    /// Files that were kept, although the user had agreed to replace them.
    var kept: [Kept] { lock.withLock { refused } }

    /// Before the extraction begins anew.
    func forgetKept() { lock.withLock { refused = [] } }
}

/// A file that is being replaced, as it was before.
final class Note: Sendable {
    fileprivate let file: URL
    fileprivate let id: FileID
    fileprivate let place: Place?
    fileprivate let set: Place?
    let isGone = Gate()

    /// Nil if there is no such file, or it can't be looked at. Can wait for a disk.
    init?(_ file: URL) {
        guard let id = FileID(file) else { return nil }
        self.file = file
        self.id = id
        place = Place(file)
        set = Place(setOf: file)
    }

    /// Whether another file is at the place now.
    fileprivate var isReplaced: Bool { FileID(file).map { $0 != id } ?? false }
}

/// The archives of a job or a window, as they were when it came.
public final class Arrival: @unchecked Sendable {
    /// One archive or volume.
    private struct Known {
        let file: URL
        /// The archive of the job that it belongs to.
        let archive: URL
        let ids: [FileID]
        /// The file at this place was being replaced. The look can have been too late, but the note tells which one it was.
        let notes: [Note]
    }

    struct Change: Equatable {
        /// It is another file now.
        let file: URL
        /// The one that the job was added for. The same, or `file` can be a volume of it.
        let archive: URL
    }

    fileprivate let files: [URL]
    /// All of that moment. Most have nothing to do with the files.
    private let notes: [Note]
    private let hasLooked = Gate()
    // Written before `hasLooked` opens, and read after.
    private var known: [Known] = []
    private var volumes: [(archive: URL, Volumes)] = []
    private var met: [Note] = []

    fileprivate init(_ files: [URL], _ notes: [Note]) {
        self.files = files
        self.notes = notes
        if files.isEmpty { hasLooked.open() }
    }

    /// Whether `untilFree` can take longer than a moment. If not, nothing will replace the files.
    var mayHaveToWait: Bool { !notes.isEmpty && !files.isEmpty }

    /// Can wait for a disk.
    fileprivate func look(_ all: inout Volumes.Known) {
        guard !files.isEmpty else { return }
        // Many volumes of one set can be in one job.
        var seen: Set<ObjectIdentifier> = [], ids: Set<FileID> = [], sets: Set<Place> = [], isUnclear = false
        for file in files {
            let steps = steps(from: file), own = FileID.all(of: file)
            ids.formUnion(own)
            let places = notes.isEmpty ? [] : steps.map(Place.init(_:))
            known.append(Known(file: file, archive: file, ids: own, notes: notes.filter { $0.place != nil && places.contains($0.place) }))
            // It leads nowhere, or its folder can't be looked at. Perhaps only at this moment.
            if FileID(file, followsLink: true) == nil, steps.count > 1 || places.contains(nil) { isUnclear = true }
            for step in steps where !isWholeRAR(step) {
                guard let set = all.volumes(of: step) else { continue }
                if !notes.isEmpty, let place = Place(setOf: step) { sets.insert(place) }
                guard seen.insert(ObjectIdentifier(set)).inserted else { continue }
                volumes.append((file, set))
                if !notes.isEmpty { set.files.forEach { ids.formUnion($0.ids) } }
            }
        }
        // `ids` are from before the look at the files of the notes. So if one is replaced meanwhile, they have the old one, or
        // this finds the new one.
        let disks = Set(ids.map(\.disk))
        met = notes.filter { note in
            isUnclear || ids.contains(note.id)
                // Not on other disks, as one of them may not answer.
                || disks.contains(note.id.disk) && FileID(note.file).map(ids.contains) ?? false
                // For the moment in which nothing is there, and for sets.
                || known.contains { $0.notes.contains { $0 === note } } || note.set.map(sets.contains) ?? false
        }
        hasLooked.open()
    }

    /// Whether one of the files is just being replaced. Ends with an error when the task is cancelled, like `untilFree`.
    func isBlocked() async throws -> Bool {
        try await hasLooked.wait()
        return !met.isEmpty
    }

    /// Returns when none of the files is being replaced any more. Nothing starts to replace them after that.
    func untilFree() async throws {
        try await hasLooked.wait()
        for note in met { try await note.isGone.wait() }
    }

    /// The first one that is another file now than when it came. One that is missing does not count, as the engine tells
    /// that better. Can wait for a disk, and only after `untilFree`.
    func changed() -> Change? {
        if let known = known.first(where: isOther) { return Change(file: known.file, archive: known.archive) }
        let names = met.isEmpty ? [] : Set(volumes.flatMap { $0.1.files.map { folded($0.file.lastPathComponent) } })
        for (archive, set) in volumes {
            for (file, ids) in set.files {
                let place = met.isEmpty ? nil : Place(file)
                let volume = Known(file: file, archive: archive, ids: ids, notes: met.filter { $0.place != nil && $0.place == place })
                if isOther(volume) { return Change(file: file, archive: archive) }
            }
            // It was just moved aside when the folder was read.
            let set = met.isEmpty ? nil : Place(setOf: set.files.first?.file ?? archive)
            if let note = met.first(where: { $0.set != nil && $0.set == set && !names.contains(folded($0.file.lastPathComponent)) && $0.isReplaced }) {
                return Change(file: note.file, archive: archive)
            }
        }
        return nil
    }

    private func isOther(_ known: Known) -> Bool {
        let now = FileID.all(of: known.file)
        guard let last = now.last else { return false }
        // The old one is back at its place, or never left it.
        if met.contains(where: { $0.id == last }) { return false }
        if known.notes.contains(where: \.isReplaced) { return true }
        if !known.notes.isEmpty { return false }
        // Also one that was missing then.
        return now.count > known.ids.count || zip(known.ids, now).contains { $0 != $1 }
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

/// Whether this is a RAR which says that it has no other volumes. Names with numbers do not tell that.
private func isWholeRAR(_ file: URL) -> Bool {
    var info = stat()
    guard file.lastPathComponent.lowercased().hasSuffix(".rar"), stat(file.exactPath, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          // One in iCloud would be loaded first.
          info.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
    let descriptor = open(file.exactPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    var bytes = [UInt8](repeating: 0, count: 64)
    let count = read(descriptor, &bytes, bytes.count)
    return count > 0 && isWholeRAR(Array(bytes.prefix(count)))
}

/// The same for the start of the file. False if that does not tell, as when the names are encrypted.
func isWholeRAR(_ bytes: [UInt8]) -> Bool {
    let start: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]
    // RAR 4: the main header has the type 0x73, and its lowest flag is for a volume.
    if bytes.count >= 12, bytes.starts(with: start + [0]) { return bytes[9] == 0x73 && bytes[10] & 1 == 0 }
    guard bytes.starts(with: start + [1, 0]) else { return false }
    // RAR 5: after a checksum of 4 bytes, numbers of 7 bits in each byte.
    var place = 12
    func number() -> UInt64? {
        var value: UInt64 = 0, shift: UInt64 = 0
        while place < bytes.count, shift < 63 {
            defer { place += 1; shift += 7 }
            value |= UInt64(bytes[place] & 0x7F) << shift
            if bytes[place] & 0x80 == 0 { return value }
        }
        return nil
    }
    guard number() != nil, number() == 1, let flags = number() else { return false }
    // The sizes of the extra area and of the data.
    for flag in [UInt64(1), 2] where flags & flag != 0 { if number() == nil { return false } }
    return number().map { $0 & 1 == 0 } ?? false
}

/// Which disk a path is on, as far as the path tells. Never waits for one.
private final class Mounts: Sendable {
    static let shared = Mounts()

    func place(of file: URL) -> String {
        var list: UnsafeMutablePointer<statfs>?
        // From what the system remembers. The list belongs to this thread.
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        guard count > 0, let list else { return "/" }
        let path = file.exactPath
        return (0..<Int(count)).lazy.map { index in
            withUnsafeBytes(of: &list[index].f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }.filter { $0 == "/" || path == $0 || path.hasPrefix($0 + "/") }.max { $0.utf8.count < $1.utf8.count } ?? "/"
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

/// The file, and if it is a link, also what that leads to, one step after the other. The last one can be missing.
private func steps(from file: URL) -> [URL] {
    var steps = [file]
    // As many as the system follows.
    while steps.count <= 32 {
        var target = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        guard let last = steps.last, readlink(last.exactPath, &target, Int(PATH_MAX)) > 0 else { break }
        let path = String(cString: target)
        steps.append(path.hasPrefix("/") ? URL(exactPath: path) : last.folder.appending(exactName: path))
    }
    return steps
}

/// Something that happens once, and that tasks can wait for. Opening it never waits.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [UUID: CheckedContinuation<Void, Error>] = [:]

    func open() {
        let waiting = lock.withLock {
            isOpen = true
            defer { self.waiting = [:] }
            return self.waiting
        }
        waiting.values.forEach { $0.resume() }
    }

    /// Throws `CancellationError` as soon as the task is cancelled.
    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Looked at under the lock: the handler may have run already, and found nothing.
                let end: Result<Void, Error>? = lock.withLock {
                    if isOpen { return .success(()) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiting[id] = continuation
                    return nil
                }
                if let end { continuation.resume(with: end) }
            }
        } onCancel: {
            lock.withLock { waiting.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
        // What was written before `open` can be read after this. The lock says so itself, and the Thread Sanitizer sees it too:
        // not all of what the continuation does is visible to it.
        lock.withLock {}
    }

    /// False if it does not happen in time.
    func wait(atMost limit: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await self.wait()) != nil }
            group.addTask {
                try? await Task.sleep(for: limit)
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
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
