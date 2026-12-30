/// A command of the Finder menu, in menu order.
public enum FinderCommand: String, CaseIterable, Codable, Sendable {
    case open, extractFiles, extractHere, extractToFolder, test
    case add, email, add7z, email7z, addZip, emailZip
    case checksum
}

public enum ChecksumKind: String, CaseIterable, Codable, Sendable {
    case crc32, md5, sha1, sha256, sha512
}
