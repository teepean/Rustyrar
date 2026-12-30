import CoreGraphics
import FinderShared
import Foundation

/// The order and the columns of archive windows, for the next one.
public struct ArchiveWindowSettings: Codable, Equatable, Sendable {
    public struct Column: Codable, Equatable, Sendable {
        public var key: SortKey
        public var width: Double
        public var isHidden: Bool

        public init(key: SortKey, width: Double, isHidden: Bool) {
            self.key = key
            self.width = width
            self.isHidden = isHidden
        }
    }

    private static let defaultsKey = "archiveWindow"
    public var sortKey = SortKey.name
    public var ascending = true
    /// Of the content of the window. Nil until the user changes it.
    public var windowSize: CGSize?
    /// All columns, from left to right.
    public var columns: [Column] = [
        Column(key: .name, width: 340, isHidden: false), Column(key: .size, width: 90, isHidden: false),
        Column(key: .modified, width: 160, isHidden: false), Column(key: .packed, width: 90, isHidden: true),
        Column(key: .ratio, width: 70, isHidden: true), Column(key: .crc, width: 90, isHidden: true),
        Column(key: .method, width: 120, isHidden: true),
    ]

    public init() {}

    /// The usual ones if nothing usable is saved.
    public init(from defaults: UserDefaults) {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode(Self.self, from: data) else { return }
        sortKey = saved.sortKey
        ascending = saved.ascending
        if let size = saved.windowSize, (100...10_000).contains(size.width), (100...10_000).contains(size.height) { windowSize = size }
        var seen: Set<SortKey> = []
        var known = saved.columns.filter { seen.insert($0.key).inserted }
        known += columns.filter { !seen.contains($0.key) }
        for index in known.indices {
            known[index].width = known[index].width.isFinite ? min(max(known[index].width, 40), 2000) : 100
            if known[index].key == .name { known[index].isHidden = false }
        }
        columns = known
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

/// Files that were dropped or chosen: archives are opened, and others become a new archive.
public struct IncomingFiles: Equatable, Sendable {
    public var archives: [URL] = []
    public var others: [URL] = []

    public init(_ files: [URL]) async {
        let folders = (try? await onDisk { files.map(isFolder) }) ?? []
        for (file, isFolder) in zip(files, folders) {
            if !isFolder, isArchive(file) { archives.append(file) } else { others.append(file) }
        }
    }
}

private func isFolder(_ file: URL) -> Bool {
    var info = stat()
    return stat(file.exactPath, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
}

/// The same text for all ways to name a file, so that it gets only one window.
public func fileIdentity(_ file: URL) async -> String {
    let path = try? await onDisk { () -> String? in
        guard let path = realpath(file.exactPath, nil) else { return nil }
        defer { free(path) }
        return String(cString: path)
    }
    return (path ?? nil) ?? file.exactPath
}
