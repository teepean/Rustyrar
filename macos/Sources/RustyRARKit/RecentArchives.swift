import FinderShared
import Foundation

/// The archives of Open Recent. macOS keeps the list, and the app no list of its own.
public enum RecentArchives {
    /// Whether an archive that was opened belongs there: not a temporary copy, nor one that was made for an email.
    public static func isKept(_ archive: URL, temporary: [URL] = temporaryFolders) async -> Bool {
        // Not on the main thread, as the disk can be slow.
        await Task.detached { !isInside(archive, temporary) }.value
    }

    /// Of this app, and of all others.
    public static var temporaryFolders: [URL] {
        [URL(exactPath: NSTemporaryDirectory()), URL(exactPath: "/private/var/folders"), URL(exactPath: "/private/tmp"), URL(exactPath: "/private/var/tmp")]
    }

    private static func isInside(_ archive: URL, _ folders: [URL]) -> Bool {
        // `/var` and `/tmp` are links. The file itself may be gone already, but not all folders above it.
        func real(_ url: URL) -> [String] {
            guard let path = realpath(url.exactPath, nil) else {
                let folder = url.deletingLastPathComponent()
                return folder.pathComponents.count < url.pathComponents.count ? real(folder) + [url.lastPathComponent] : url.pathComponents
            }
            defer { free(path) }
            return URL(exactPath: String(cString: path)).pathComponents
        }
        let place = real(archive)
        return folders.contains { place.starts(with: real($0)) }
    }

    /// The names, with the folder for those that are there twice.
    public static func titles(of archives: [URL]) -> [String] {
        let names = archives.map { displayName($0.lastPathComponent) }
        let count = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +)
        return zip(archives, names).map { archive, name in
            count[name] == 1 ? name : name + " – " + displayName(archive.deletingLastPathComponent().lastPathComponent)
        }
    }
}
