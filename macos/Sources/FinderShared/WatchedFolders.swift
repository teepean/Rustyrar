import Foundation

public struct MountedVolume: Equatable {
    public var path: String
    /// False for those that macOS does not show to the user.
    public var isBrowsable: Bool

    public init(path: String, isBrowsable: Bool) {
        self.path = path
        self.isBrowsable = isBrowsable
    }
}

/// The folders in which the Finder menu appears: the start disk, and each volume that the user can browse.
public func watchedFolders(for volumes: [MountedVolume]) -> Set<URL> {
    var folders: Set<URL> = [URL(fileURLWithPath: "/", isDirectory: true)]
    for volume in volumes where volume.isBrowsable && volume.path.hasPrefix("/") {
        let names = volume.path.split(separator: "/")
        if names.isEmpty || names.starts(with: ["System", "Volumes"]) || names.contains(where: { $0.hasPrefix(".") }) { continue }
        // With the exact bytes of the name, and without a look at the disk.
        folders.insert(("/" + names.joined(separator: "/")).withCString {
            URL(fileURLWithFileSystemRepresentation: $0, isDirectory: true, relativeTo: nil)
        })
    }
    return folders
}

/// Nil if the system does not tell. Asks only the kernel for what it knows already, so a network volume
/// that does not answer can't hold this up.
public func mountedVolumes() -> [MountedVolume]? {
    // Some more, in case volumes are mounted between the two calls.
    let capacity = Int(getfsstat(nil, 0, MNT_NOWAIT)) + 16
    guard capacity > 16 else { return nil }
    let list = UnsafeMutablePointer<statfs>.allocate(capacity: capacity)
    defer { list.deallocate() }
    let count = Int(getfsstat(list, Int32(capacity * MemoryLayout<statfs>.stride), MNT_NOWAIT))
    guard count > 0 else { return nil }
    return (0..<count).compactMap { index in
        let path = withUnsafeBytes(of: list[index].f_mntonname) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
        return path.map { MountedVolume(path: $0, isBrowsable: list[index].f_flags & UInt32(MNT_DONTBROWSE) == 0) }
    }
}
