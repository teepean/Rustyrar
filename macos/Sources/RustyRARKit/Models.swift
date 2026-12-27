import FinderShared
import Foundation

// The requests and replies of the engine, with its names. `rustyrar.h` describes them.

public enum ArchiveFormat: String, Codable, CaseIterable, Sendable {
    case zip, sevenZ = "seven_z", rar, tar, tarGz = "tar_gz", tarZst = "tar_zst", gz, zst
    // Only for reading.
    case bz2, xz, tarBz2 = "tar_bz2", tarXz = "tar_xz", iso, cab, lha
}

public enum CompressionLevel: String, Codable, CaseIterable, Sendable {
    case store, fast, normal, maximum, ultra
}

/// What to do with a file that exists already.
public enum ConflictChoice: Sendable, Equatable {
    case replace, keepBoth, skip
}

// ---- list ----

struct ArchiveRequest: Codable {
    @EnginePath var path: URL
    @Secret var password: String?
}

public enum LinkKind: String, Codable, Sendable {
    case symbolic, hard
    /// One that is newer than this app.
    case other

    public init(from decoder: Decoder) throws {
        self = LinkKind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }
}

public struct ArchiveEntry: Codable, Equatable, Sendable {
    public var path: String
    public var name: String
    public var parent: String
    public var isDir: Bool
    public var size: UInt64
    public var compressedSize: UInt64?
    public var ratio: Double?
    public var modified: String?
    public var encrypted: Bool
    public var method: String?
    public var crc32: UInt32?
    /// `size` is then not the real one.
    public var sizeUnknown: Bool?
    public var linkKind: LinkKind?
    /// Can be missing although it is a link.
    public var linkTarget: String?

    public var knownSize: UInt64? { sizeUnknown == true ? nil : size }

    public init(path: String, name: String, parent: String, isDir: Bool, size: UInt64, compressedSize: UInt64? = nil,
                ratio: Double? = nil, modified: String? = nil, encrypted: Bool = false, method: String? = nil,
                crc32: UInt32? = nil) {
        self.path = path
        self.name = name
        self.parent = parent
        self.isDir = isDir
        self.size = size
        self.compressedSize = compressedSize
        self.ratio = ratio
        self.modified = modified
        self.encrypted = encrypted
        self.method = method
        self.crc32 = crc32
    }
}

public struct ArchiveListing: Codable, Equatable, Sendable {
    @EnginePath public var archivePath: URL
    public var format: ArchiveFormat
    public var formatLabel: String
    public var archiveSize: UInt64
    public var volumeCount: Int
    /// 0 if the archive does not tell.
    public var totalUncompressed: UInt64
    public var totalCompressed: UInt64
    public var entryCount: Int
    public var folderCount: Int
    public var hasEncryptedEntries: Bool
    public var entries: [ArchiveEntry]
    /// Only there if the user should be warned.
    public var zipBombRatio: UInt64?
    public var sizesIncomplete: Bool?
    /// Raw paths of entries that would be written outside of the destination. They are not in `entries`.
    /// The first ones, if there are very many.
    public var unsafeEntries: [String]?
    public var unsafeEntryCount: Int?

    /// `zipBombRatio`, but by the rule of the engine from the known sizes if there are others: its own is made
    /// from placeholders then. Looks at every entry.
    public var knownZipBombRatio: UInt64? {
        guard zipBombRatio != nil, hasUnknownSizes else { return zipBombRatio }
        var total = TotalSize()
        for entry in entries where !entry.isDir { total.add(TotalSize(known: entry.knownSize ?? 0)) }
        let ratio = total.known / max(archiveSize, 1)
        return ratio >= 100 && total.known >= 100 << 20 ? ratio : nil
    }

    public var hasUnknownSizes: Bool { sizesIncomplete == true || entries.contains { $0.sizeUnknown == true } }
    public var unsafePaths: [String] { unsafeEntries ?? [] }
    public var unsafeCount: Int { max(unsafeEntryCount ?? 0, unsafePaths.count) }
}

// ---- extract ----

public enum ExtractTarget: Codable, Equatable, Sendable {
    /// The folder of the archive.
    case here
    /// A folder there with the name of the archive.
    case toFolder
    case custom(URL)

    private enum Mode: String, Codable { case here, toFolder = "to_folder", custom }
    private enum Keys: String, CodingKey { case mode, path }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        switch try container.decode(Mode.self, forKey: .mode) {
        case .here: self = .here
        case .toFolder: self = .toFolder
        case .custom: self = .custom(URL(exactPath: try container.decode(String.self, forKey: .path)))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .here: try container.encode(Mode.here, forKey: .mode)
        case .toFolder: try container.encode(Mode.toFolder, forKey: .mode)
        case .custom(let folder):
            try container.encode(Mode.custom, forKey: .mode)
            try container.encode(folder.exactPath, forKey: .path)
        }
    }
}

public struct ExtractRequest: Codable, Equatable, Sendable {
    @EnginePath public var archivePath: URL
    public var target: ExtractTarget
    @Secret public var password: String?
    /// Paths as in the listing. Empty means everything.
    public var selectedEntries: [String]
    /// In a job: replace existing files without asking.
    public var overwrite: Bool

    public init(archivePath: URL, target: ExtractTarget, password: String? = nil, selectedEntries: [String] = [],
                overwrite: Bool = false) {
        self.archivePath = archivePath
        self.target = target
        self.password = password
        self.selectedEntries = selectedEntries
        self.overwrite = overwrite
    }
}

/// Something that was left out or altered.
public struct SkippedEntry: Codable, Equatable, Sendable {
    public var path: String
    public var reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

public struct OperationSummary: Codable, Equatable, Sendable {
    /// The folder, or the new archive. If that is split, its first volume.
    @EnginePath public var outputPath: URL
    public var format: ArchiveFormat
    public var filesProcessed: UInt64
    public var bytesProcessed: UInt64
    public var elapsedMs: UInt64
    public var averageSpeedMbS: Double
    public var volumeCount: Int
    public var skipped: [SkippedEntry]
}

// ---- create ----

public struct SevenZAdvanced: Codable, Equatable, Sendable {
    public var dictionarySize: UInt32
    public var wordSize: UInt32
    public var solidBlockSize: UInt64
    public var encryptNames: Bool

    public init(dictionarySize: UInt32, wordSize: UInt32, solidBlockSize: UInt64, encryptNames: Bool) {
        self.dictionarySize = dictionarySize
        self.wordSize = wordSize
        self.solidBlockSize = solidBlockSize
        self.encryptNames = encryptNames
    }
}

public struct CreateRequest: Codable, Equatable, Sendable {
    @EnginePath public var inputs: [URL]
    @EnginePath public var outputPath: URL
    public var format: ArchiveFormat
    public var level: CompressionLevel
    /// Only for ZIP and 7Z.
    @Secret public var password: String?
    /// 0 chooses the number.
    public var threads: Int
    public var volumeSize: UInt64?
    /// Only for 7Z. Without it, the level decides.
    public var advanced: SevenZAdvanced?
    /// Without it, a taken name gives `already_exists`. In a job it is always false.
    public var overwrite: Bool

    public init(inputs: [URL], outputPath: URL, format: ArchiveFormat, level: CompressionLevel = .normal,
                password: String? = nil, threads: Int = 0, volumeSize: UInt64? = nil, advanced: SevenZAdvanced? = nil,
                overwrite: Bool = false) {
        self.inputs = inputs
        self.outputPath = outputPath
        self.format = format
        self.level = level
        self.password = password
        self.threads = threads
        self.volumeSize = volumeSize
        self.advanced = advanced
        self.overwrite = overwrite
    }
}

// ---- The others ----

public struct TestSummary: Codable, Equatable, Sendable {
    @EnginePath public var archivePath: URL
    public var format: ArchiveFormat
    public var filesTested: UInt64
    public var bytesVerified: UInt64
    public var elapsedMs: UInt64
    public var ok: Bool
}

struct EntryRequest: Codable {
    @EnginePath var path: URL
    var entry: String
    @Secret var password: String?
    @EnginePath var dir: URL
}

public struct ExtractedEntry: Codable, Equatable, Sendable {
    /// Where the entry is. The name can have a number, if it was taken.
    @EnginePath public var path: URL
    public var skipped: [SkippedEntry]

    public init(path: URL, skipped: [SkippedEntry] = []) {
        self.path = path
        self.skipped = skipped
    }
}

struct ChecksumRequest: Codable {
    @EnginePath var paths: [URL]
    var kinds: [ChecksumKind]
}

public struct FileChecksums: Codable, Equatable, Sendable {
    public struct Value: Codable, Equatable, Sendable {
        public var kind: ChecksumKind
        public var value: String

        public init(kind: ChecksumKind, value: String) {
            self.kind = kind
            self.value = value
        }

        // A pair in the JSON.
        public init(from decoder: Decoder) throws {
            var pair = try decoder.unkeyedContainer()
            kind = try pair.decode(ChecksumKind.self)
            value = try pair.decode(String.self)
        }

        public func encode(to encoder: Encoder) throws {
            var pair = encoder.unkeyedContainer()
            try pair.encode(kind)
            try pair.encode(value)
        }
    }

    @EnginePath public var path: URL
    public var size: UInt64
    /// In the order of the kinds that were asked for.
    public var values: [Value]
}

struct DefaultsRequest: Codable {
    var level: CompressionLevel
    var totalBytes: UInt64
}

struct DestinationRequest: Codable {
    @EnginePath var path: URL
    var target: ExtractTarget
}

struct DestinationReply: Codable {
    @EnginePath var path: URL
}

// ---- Progress ----

public struct ProgressEvent: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        /// Before an extraction, while the numbers stand still.
        case checkingPassword = "checking_password"
        /// One that is newer than this app.
        case other

        public init(from decoder: Decoder) throws {
            self = Phase(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
        }
    }

    public var operation: String
    public var currentFile: String
    public var filesDone: UInt64
    /// This and `bytesTotal` are 0 while not known.
    public var filesTotal: UInt64
    public var bytesDone: UInt64
    public var bytesTotal: UInt64
    public var elapsedMs: UInt64
    public var etaMs: UInt64?
    public var speedMbS: Double
    /// Use this for a progress bar.
    public var percent: Double
    public var paused: Bool
    public var phase: Phase?
}
