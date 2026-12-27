import Foundation

/// Paths byte for byte. `ä` can be one character or an `a` with a mark, and most of `URL` turns the
/// first into the second: `URL(fileURLWithPath:)`, `appendingPathComponent` and also
/// `withUnsafeFileSystemRepresentation`. Then a new file gets another name than the one it came from.
extension URL {
    /// A file URL for an absolute path. Does not look at the disk.
    public init(exactPath path: String) {
        self = path.withCString {
            URL(fileURLWithFileSystemRepresentation: $0, isDirectory: false, relativeTo: nil)
        }
    }

    public var exactPath: String { path }

    /// The item `name` in this folder.
    public func appending(exactName name: String) -> URL {
        URL(exactPath: path.hasSuffix("/") ? path + name : path + "/" + name)
    }
}
