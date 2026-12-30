import Foundation

/// A row of the archive window: an entry, or a folder that the archive only names in other paths.
/// It never changes. Where it is in the tree, only the tree knows.
public final class EntryNode: Hashable, Sendable {
    let id: Int
    /// As in the archive, so show it only through `displayName`.
    public let name: String
    public let isFolder: Bool
    public let entry: ArchiveEntry?

    init(id: Int, name: String, isFolder: Bool, entry: ArchiveEntry?) {
        self.id = id
        self.name = name
        self.isFolder = isFolder
        self.entry = entry
    }

    /// Nil for a folder, or if it is not known.
    public var size: UInt64? { isFolder ? nil : entry?.knownSize }
    public var packedSize: UInt64? { isFolder ? nil : entry?.compressedSize }
    public var ratio: Double? { size == nil ? nil : entry?.ratio }
    public var crc32: UInt32? { isFolder ? nil : entry?.crc32 }
    public var method: String? { isFolder ? nil : entry?.method }
    public var isLink: Bool { entry?.linkKind != nil }
    public var kind: EntryKind { isFolder ? .folder : isLink ? .link : .file }

    public static func == (a: EntryNode, b: EntryNode) -> Bool { a === b }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// What a row shows, so that nothing else is handed out for it.
public enum EntryKind: Sendable {
    /// A hard link is extracted as an ordinary file, so a link can be both.
    case file, folder, link
}

/// Why an entry can't be had on its own: the engine finds entries by their path, and there are more with this one.
public enum SameName: Equatable, Sendable {
    /// A later entry replaces it when everything is extracted.
    case replaced
    case fileAndFolder
}

public enum SortKey: String, Codable, CaseIterable, Sendable {
    case name, size, modified, packed, ratio, crc, method
}

/// A sum of sizes of which some may not be known.
public struct TotalSize: Equatable, Sendable {
    public var known: UInt64 = 0
    public var isComplete = true

    public init(known: UInt64 = 0, isComplete: Bool = true) {
        self.known = known
        self.isComplete = isComplete
    }

    mutating func add(_ other: TotalSize) {
        let (sum, overflow) = known.addingReportingOverflow(other.known)
        known = overflow ? .max : sum
        isComplete = isComplete && other.isComplete
    }
}

/// The entries of an archive as folders and files, always sorted with folders first. A sorted copy
/// shares the nodes. Making, sorting and searching take time with many entries, so do that on another
/// thread; everything else is immediate.
public struct EntryTree: Sendable {
    /// Folders deeper than this are not made: the rest of the path is one name. The system can't
    /// extract such paths, and a few of them could fill the memory with folders.
    static let maxDepth = 512

    public private(set) var allNodes: [EntryNode] = []
    /// The archive has data of macOS that is not shown.
    public private(set) var hidesSomething = false
    /// Of all files.
    public var size: TotalSize { sizes[0] }
    public var count: Int { allNodes.count }

    // The place of a node in these is `id + 1`, and 0 is for the top.
    private var parents: [Int32] = [-1]
    private var sizes: [TotalSize] = [TotalSize()]
    /// By name, for the other orders to start from.
    private var byName: [[EntryNode]] = [[]]
    private var lists: [[EntryNode]] = [[]]
    /// The next entry with the same path, or the folder for a file and the other way round. There are few or none.
    private var rivals: [Int: Int] = [:]
    private var key = SortKey.name
    private var ascending = true

    public init(entries: [ArchiveEntry]) {
        // Without a check, it never throws.
        try! self.init(entries: entries, check: {})
    }

    /// Stops with a `CancellationError` when the task is cancelled.
    public init(checking entries: [ArchiveEntry]) throws {
        try self.init(entries: entries, check: { try Task.checkCancellation() })
    }

    private struct FolderKey: Hashable {
        let parent: Int32
        let name: String

        // Bytes: for `String`, both forms of `ä` are equal, but not for the engine.
        static func == (a: FolderKey, b: FolderKey) -> Bool {
            a.parent == b.parent && a.name.utf8.elementsEqual(b.name.utf8)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(parent)
            var name = name
            name.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }

    private init(entries: [ArchiveEntry], check: () throws -> Void) throws {
        struct Draft {
            var name: String
            var isFolder: Bool
            var entry: ArchiveEntry?
        }
        var drafts: [Draft] = []
        drafts.reserveCapacity(entries.count)
        var folders: [FolderKey: Int32] = [:]
        var files: [FolderKey: Int32] = [:]
        files.reserveCapacity(entries.count)

        for (number, entry) in entries.enumerated() {
            if number % 1024 == 0 { try check() }
            var parts = entry.path.split(separator: "/", maxSplits: Self.maxDepth, omittingEmptySubsequences: true).map(String.init)
            // Not from this engine, but nothing that it says may break the window.
            if entry.path.hasPrefix("/") { parts.insert("/", at: 0) }
            if parts.isEmpty { parts = [entry.path] }
            if parts[0] == "__MACOSX" || parts[parts.count - 1] == ".DS_Store" {
                hidesSomething = true
                continue
            }
            var parent: Int32 = 0
            for (index, part) in parts.enumerated() {
                let isLast = index == parts.count - 1
                // A RAR can call a link a folder. Nothing is in it.
                guard !isLast || entry.isDir && entry.linkKind == nil else {
                    parents.append(parent)
                    drafts.append(Draft(name: part, isFolder: false, entry: entry))
                    if let earlier = files.updateValue(Int32(drafts.count), forKey: FolderKey(parent: parent, name: part)) {
                        rivals[Int(earlier) - 1] = drafts.count - 1
                    }
                    break
                }
                let key = FolderKey(parent: parent, name: part)
                if let known = folders[key] {
                    parent = known
                } else {
                    parents.append(parent)
                    drafts.append(Draft(name: part, isFolder: true, entry: nil))
                    parent = Int32(drafts.count)
                    folders[key] = parent
                }
                if isLast, drafts[Int(parent) - 1].entry == nil { drafts[Int(parent) - 1].entry = entry }
            }
        }

        try check()
        for (key, folder) in folders {
            guard let file = files[key] else { continue }
            rivals[Int(file) - 1] = Int(folder) - 1
            rivals[Int(folder) - 1] = Int(file) - 1
        }
        allNodes = drafts.enumerated().map { EntryNode(id: $0, name: $1.name, isFolder: $1.isFolder, entry: $1.entry) }
        sizes = Array(repeating: TotalSize(), count: allNodes.count + 1)
        byName = Array(repeating: [], count: allNodes.count + 1)
        // A folder always comes before what is in it.
        for node in allNodes.reversed() {
            if !node.isFolder {
                sizes[node.id + 1] = TotalSize(known: node.size ?? 0, isComplete: node.size != nil)
            }
            sizes[Int(parents[node.id + 1])].add(sizes[node.id + 1])
        }
        for node in allNodes { byName[Int(parents[node.id + 1])].append(node) }
        for index in byName.indices where byName[index].count > 1 {
            try check()
            byName[index] = try sortedByName(byName[index], check)
        }
        lists = byName
    }

    // ---- Looking ----

    public var roots: [EntryNode] { lists[0] }

    /// A row can be from before the archive was read again. Then it has no place here.
    public func contains(_ node: EntryNode) -> Bool { node.id < allNodes.count && allNodes[node.id] === node }

    /// Empty for a file. Nil means the top.
    public func children(of node: EntryNode?) -> [EntryNode] {
        guard let node else { return lists[0] }
        return contains(node) ? lists[node.id + 1] : []
    }

    /// Nil for a node at the top.
    public func parent(of node: EntryNode) -> EntryNode? {
        guard contains(node) else { return nil }
        let parent = parents[node.id + 1]
        return parent == 0 ? nil : allNodes[Int(parent) - 1]
    }

    public func sameName(_ node: EntryNode) -> SameName? {
        guard contains(node), let rival = rivals[node.id] else { return nil }
        return node.isFolder || allNodes[rival].isFolder ? .fileAndFolder : .replaced
    }

    /// One of the nodes for which the engine would extract another entry. None if that other one is there too:
    /// then the result is the same as when everything is extracted.
    func misleading(_ nodes: [EntryNode]) -> EntryNode? {
        guard !rivals.isEmpty else { return nil }
        let ids = Set(nodes.lazy.map(\.id))
        return nodes.first { node in rivals[node.id].map { !ids.contains($0) } ?? false }
    }

    /// As the engine names it.
    public func path(of node: EntryNode) -> String {
        if let entry = node.entry { return entry.path }
        var names = [node.name]
        var next = parent(of: node)
        while let folder = next {
            names.append(folder.name)
            next = parent(of: folder)
        }
        return names.reversed().joined(separator: "/")
    }

    /// For finding the same folder again after the archive was read again.
    public func folder(at path: String) -> EntryNode? {
        var found: EntryNode?
        for part in path.split(separator: "/", maxSplits: Self.maxDepth) {
            let next = children(of: found).first { $0.isFolder && $0.name.utf8.elementsEqual(part.utf8) }
            guard let next else { return nil }
            found = next
        }
        return found
    }

    /// All files in it.
    public func size(of node: EntryNode) -> TotalSize { contains(node) ? sizes[node.id + 1] : TotalSize() }

    /// Without those that are in a folder that is there too.
    public func topmost(_ nodes: [EntryNode]) -> [EntryNode] {
        let folders = Set(nodes.lazy.filter(\.isFolder))
        guard !folders.isEmpty else { return nodes }
        return nodes.filter { node in
            var next = parent(of: node)
            while let folder = next {
                if folders.contains(folder) { return false }
                next = parent(of: folder)
            }
            return true
        }
    }

    // ---- Sorting and searching ----

    public func sorted(by key: SortKey, ascending: Bool) -> EntryTree {
        try! sorted(by: key, ascending: ascending, check: {})
    }

    /// Stops with a `CancellationError` when the task is cancelled.
    public func sorted(checkingBy key: SortKey, ascending: Bool) throws -> EntryTree {
        try sorted(by: key, ascending: ascending, check: { try Task.checkCancellation() })
    }

    private func sorted(by key: SortKey, ascending: Bool, check: () throws -> Void) throws -> EntryTree {
        if key == self.key, ascending == self.ascending { return self }
        var tree = self
        tree.key = key
        tree.ascending = ascending
        for index in byName.indices where byName[index].count > 1 {
            try check()
            tree.lists[index] = try ordered(byName[index], by: key, ascending: ascending, check)
        }
        return tree
    }

    /// The rows whose name has this text in it, in the order of the tree.
    public func search(_ text: String) -> [EntryNode] {
        try! search(text, check: {})
    }

    /// Stops with a `CancellationError` when the task is cancelled.
    public func search(checking text: String) throws -> [EntryNode] {
        try search(text, check: { try Task.checkCancellation() })
    }

    private func search(_ text: String, check: () throws -> Void) throws -> [EntryNode] {
        guard !text.isEmpty else { return [] }
        let found = try inParts(allNodes, check) { part in
            part.filter { ($0.name as NSString).localizedStandardContains(text) }
        }
        return try ordered(sortedByName(found.flatMap { $0 }, check), by: key, ascending: ascending, check)
    }
}

/// Folders first, and what is not known last. `nodes` are by name, and equal ones stay so.
private func ordered(_ nodes: [EntryNode], by key: SortKey, ascending: Bool, _ check: () throws -> Void) throws -> [EntryNode] {
    func by<Value>(_ value: (EntryNode) -> Value?, _ less: (Value, Value) -> Bool) throws -> [EntryNode] {
        var known: [(Value, EntryNode)] = [], unknown: [EntryNode] = []
        for node in nodes {
            if let value = value(node) { known.append((value, node)) } else { unknown.append(node) }
        }
        try check()
        known.sort { ascending ? less($0.0, $1.0) : less($1.0, $0.0) }
        let sorted = known.map(\.1) + unknown
        return sorted.filter(\.isFolder) + sorted.filter { !$0.isFolder }
    }
    switch key {
    case .name:
        guard !ascending else { return nodes }
        let reversed = Array(nodes.reversed())
        return reversed.filter(\.isFolder) + reversed.filter { !$0.isFolder }
    case .size: return try by(\.size, <)
    // Year, month, day and so on, so the text has the right order.
    case .modified: return try by(\.entry?.modified, <)
    case .packed: return try by(\.packedSize, <)
    case .ratio: return try by(\.ratio, <)
    case .crc: return try by(\.crc32, <)
    case .method: return try by(\.method, <)
    }
}

/// In Finder's order, with folders first.
private func sortedByName(_ nodes: [EntryNode], _ check: () throws -> Void) throws -> [EntryNode] {
    typealias Named = (name: NSString, node: EntryNode)
    @Sendable func isBefore(_ a: Named, _ b: Named) -> Bool {
        if a.node.isFolder != b.node.isFolder { return a.node.isFolder }
        switch a.name.localizedStandardCompare(b.name as String) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.node.id < b.node.id
        }
    }
    var parts = try inParts(nodes, check) { part in
        part.map { (name: $0.name as NSString, node: $0) }.sorted(by: isBefore)
    }
    while parts.count > 1 {
        try check()
        let pairs = stride(from: 0, to: parts.count, by: 2).map { Array(parts[$0..<min($0 + 2, parts.count)]) }
        parts = concurrentMap(pairs) { pair in
            guard pair.count == 2 else { return pair[0] }
            let (a, b) = (pair[0], pair[1])
            var merged: [Named] = []
            merged.reserveCapacity(a.count + b.count)
            var (i, j) = (0, 0)
            while i < a.count, j < b.count {
                if isBefore(b[j], a[i]) { merged.append(b[j]); j += 1 } else { merged.append(a[i]); i += 1 }
            }
            return merged + a[i...] + b[j...]
        }
    }
    return parts.first?.map(\.node) ?? []
}

/// Works on parts of the list at the same time if it is long. The order of the parts stays.
private func inParts<Part>(_ nodes: [EntryNode], _ check: () throws -> Void,
                           _ work: @Sendable ([EntryNode]) -> Part) throws -> [Part] {
    let size = 2000
    let parts = stride(from: 0, to: nodes.count, by: size).map { Array(nodes[$0..<min($0 + size, nodes.count)]) }
    let threads = max(ProcessInfo.processInfo.activeProcessorCount, 1)
    var done: [Part] = []
    // Not all at once, so that it can stop soon.
    for start in stride(from: 0, to: parts.count, by: threads) {
        try check()
        done += concurrentMap(Array(parts[start..<min(start + threads, parts.count)]), work)
    }
    return done
}

private func concurrentMap<Value, Result>(_ values: [Value], _ work: @Sendable (Value) -> Result) -> [Result] {
    guard values.count > 1 else { return values.map(work) }
    var results = [Result?](repeating: nil, count: values.count)
    results.withUnsafeMutableBufferPointer { buffer in
        // Each thread writes only to its own place.
        nonisolated(unsafe) let buffer = buffer
        nonisolated(unsafe) let values = values
        DispatchQueue.concurrentPerform(iterations: values.count) { buffer[$0] = work(values[$0]) }
    }
    return results.map { $0! }
}
