import Combine
import FinderShared
import Foundation

// What the compress sheet knows, without its views.

extension ArchiveFormat {
    /// Those for new archives that take any files. GZ and ZST hold one file and no more.
    static let general: [ArchiveFormat] = [.zip, .sevenZ, .tar, .tarGz, .tarZst]
    static let forOneFile: [ArchiveFormat] = [.gz, .zst]

    public var label: String {
        switch self {
        case .sevenZ: return "7Z"
        default: return rawValue.uppercased().replacingOccurrences(of: "_", with: ".")
        }
    }

    /// Of a new archive.
    var suffix: String { "." + (self == .sevenZ ? "7z" : rawValue.replacingOccurrences(of: "_", with: ".")) }
    var canEncrypt: Bool { self == .zip || self == .sevenZ }

    /// None for a TAR, which compresses nothing.
    var levels: [CompressionLevel] {
        switch self {
        case .sevenZ: return CompressionLevel.allCases
        case .tar: return []
        default: return [.store, .fast, .normal, .maximum]
        }
    }
}

/// The bytes of a size such as "700 MB", "4 GB" or "10M". Nil if it is none.
///
/// The units are those of 7-Zip, also there written as MB or M: 1 MB is 1,048,576 bytes. "700 MB" then fills a CD
/// of 700 MB, and the engine and its command line read it the same way. Finder counts with 1,000,000 bytes, so it
/// shows such a file as 734 MB. The sheet says so.
func splitSize(_ text: String) -> UInt64? {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let digits = text.prefix { ("0"..."9").contains($0) || $0 == "." || $0 == "," }
    let parts = digits.split(whereSeparator: { $0 == "." || $0 == "," })
    let separators = digits.filter { $0 == "." || $0 == "," }.count
    // "1,000 MB" can be a thousand or one, so it is neither.
    guard parts.count == separators + 1, parts.count <= 2, parts.count < 2 || parts[1].count != 3,
          let number = Double(parts.joined(separator: ".")) else { return nil }
    let units = ["": 0, "b": 0, "k": 1, "m": 2, "g": 3, "t": 4]
    var unit = text.dropFirst(digits.count).trimmingCharacters(in: .whitespacesAndNewlines)
    if unit.count > 1 {
        for ending in ["ib", "b"] where unit.hasSuffix(ending) {
            unit = String(unit.dropLast(ending.count))
            break
        }
        if unit.isEmpty || unit == "b" { return nil }
    }
    guard let power = units[unit] else { return nil }
    let bytes = (number * pow(1024, Double(power))).rounded()
    return bytes < pow(2, 62) ? UInt64(bytes) : nil
}

/// The choices of the last archive. A password is not one of them.
struct CompressSettings: Codable, Equatable {
    private static let key = "compress"
    var format = ArchiveFormat.sevenZ
    var level = CompressionLevel.normal
    var encryptNames = true

    init() {}

    /// The usual ones if nothing usable is saved.
    init(from defaults: UserDefaults) {
        guard let data = defaults.data(forKey: Self.key), let saved = try? JSONDecoder().decode(Self.self, from: data) else { return }
        self = saved
        if !(ArchiveFormat.general + ArchiveFormat.forOneFile).contains(format) { format = .sevenZ }
        if level == .ultra, format != .sevenZ { level = .maximum }
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

@MainActor public final class CompressForm: ObservableObject {
    public let files: [URL]
    /// The archive goes to a new message, from a folder of its own.
    public let isForEmail: Bool
    public let formats: [ArchiveFormat]

    @Published public var format: ArchiveFormat {
        didSet {
            guard format != oldValue else { return }
            let isDefault = name == defaultName(oldValue)
            let stem = stem(of: name, oldValue)
            if level == .ultra, format != .sevenZ { level = .maximum }
            name = isDefault ? defaultName(format) : stem.isEmpty ? "" : stem + format.suffix
        }
    }
    @Published public var level: CompressionLevel {
        didSet { if level != oldValue { fillAdvanced() } }
    }
    @Published public var password = ""
    @Published public var passwordAgain = ""
    /// Such as "700 MB". Empty for one file.
    @Published public var split = "" { didSet { if volumeSize != oldVolumeSize { lookForName() } } }
    /// As the user types it. `outputName` is what becomes of it.
    @Published public var name: String { didSet { if name != oldValue { lookForName() } } }
    @Published public var folder: URL {
        didSet {
            guard folder != oldValue else { return }
            lookAtFolder()
            lookForName()
        }
    }
    /// Only for 7Z. The level fills all but `encryptNames`, which counts only with a password.
    @Published public var advanced: SevenZAdvanced
    @Published public var threads = 1

    /// Nil while the files are still being counted.
    @Published public private(set) var count: FileCount?
    /// What is wrong with the folder.
    @Published private var folderProblem: String?
    @Published private var found: FoundName?

    private struct FoundName {
        /// The name that was looked for, and whether for volumes.
        let wanted: URL
        let isSplit: Bool
        let free: String
    }

    private let engine: ArchiveEngine
    private let defaults: UserDefaults
    private let memory: UInt64
    private let cores: Int
    private let taken: () -> Set<String>
    /// The name of a new archive without its extension.
    private let baseName: String
    /// Of the one file for a GZ.
    private let fileName: String?
    /// What the level has filled in.
    private var filled = SevenZAdvanced(dictionarySize: 0, wordSize: 0, solidBlockSize: 0, encryptNames: true)
    private var oldVolumeSize: UInt64?
    private var counting: Task<Void, Never>?
    private var lookingForName: Task<Void, Never>?
    private var lookingAtFolder: Task<Void, Never>?

    /// - Parameters:
    ///   - emailFolder: gets a new folder for the archive, which is then emailed. Nil for a usual archive.
    ///   - taken: the paths that waiting jobs will use.
    public static func make(for files: [URL], emailFolder: URL? = nil, engine: ArchiveEngine, defaults: UserDefaults,
                            memory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                            cores: Int = ProcessInfo.processInfo.activeProcessorCount,
                            taken: @escaping () -> Set<String> = { [] }) async -> CompressForm {
        // Not on the main thread, as the disk may be slow.
        let facts = try? await onDisk {
            func mode(_ file: URL) -> mode_t {
                var info = stat()
                return lstat(file.exactPath, &info) == 0 ? info.st_mode & S_IFMT : 0
            }
            return (name: archiveBaseName(for: files) { mode($0) == S_IFDIR }, isOneFile: files.count == 1 && mode(files[0]) == S_IFREG)
        }
        let form = CompressForm(files, emailFolder, facts?.name ?? L("Archive"), facts?.isOneFile ?? false, engine, defaults, memory, cores, taken)
        form.start()
        return form
    }

    private init(_ files: [URL], _ emailFolder: URL?, _ baseName: String, _ isOneFile: Bool, _ engine: ArchiveEngine,
                 _ defaults: UserDefaults, _ memory: UInt64, _ cores: Int, _ taken: @escaping () -> Set<String>) {
        self.files = files
        isForEmail = emailFolder != nil
        formats = ArchiveFormat.general + (isOneFile ? ArchiveFormat.forOneFile : [])
        self.engine = engine
        self.defaults = defaults
        self.memory = memory
        self.cores = max(cores, 1)
        self.taken = taken
        self.baseName = withoutSuffix(baseName) ?? baseName
        fileName = isOneFile ? files.first.map { String($0.lastPathComponent.drop { $0 == "." }).replacingOccurrences(of: ":", with: "-") } : nil
        folder = emailFolder?.appending(exactName: UUID().uuidString) ?? files.first?.folder ?? URL(exactPath: NSHomeDirectory())
        let settings = CompressSettings(from: defaults)
        let format = formats.contains(settings.format) ? settings.format : .sevenZ
        self.format = format
        level = settings.level
        advanced = filled
        name = ""
        name = defaultName(format)
        advanced.encryptNames = settings.encryptNames
        fillAdvanced()
    }

    private func start() {
        counting = Task { [weak self, files] in
            let count = try? await onDisk(checking: { check in try countFiles(files, check) })
            guard let self, let count, !Task.isCancelled else { return }
            self.count = count
            updateAdvanced()
        }
        lookAtFolder()
        lookForName()
    }

    /// Ends what is still being looked up.
    public func close() {
        [counting, lookingForName, lookingAtFolder].forEach { $0?.cancel() }
    }

    /// Returns when nothing is being looked up.
    func settle() async {
        while true {
            let tasks = [counting, lookingForName, lookingAtFolder]
            for task in tasks { await task?.value }
            if tasks == [counting, lookingForName, lookingAtFolder] { return }
        }
    }

    // ---- Levels ----

    public var levels: [CompressionLevel] { format.levels }

    /// The user has chosen a level: its settings replace all others.
    private func fillAdvanced() {
        filled = defaultsOfLevel()
        advanced = SevenZAdvanced(dictionarySize: filled.dictionarySize, wordSize: filled.wordSize, solidBlockSize: filled.solidBlockSize,
                                  encryptNames: advanced.encryptNames)
        // As the engine does it when it chooses: the blocks of Ultra are large, and each thread needs one in memory.
        threads = level == .ultra || level == .store ? 1 : cores
    }

    /// The size is known now. What the user has changed meanwhile stays.
    private func updateAdvanced() {
        let old = filled
        filled = defaultsOfLevel()
        advanced.dictionarySize = advanced.dictionarySize == old.dictionarySize ? filled.dictionarySize : min(advanced.dictionarySize, largestDictionary)
        if advanced.wordSize == old.wordSize { advanced.wordSize = filled.wordSize }
        if advanced.solidBlockSize == old.solidBlockSize { advanced.solidBlockSize = filled.solidBlockSize }
    }

    /// As long as the size is not known, those for the most. The engine makes the dictionary smaller if the files
    /// need less.
    private func defaultsOfLevel() -> SevenZAdvanced {
        (try? engine.sevenZDefaults(level: level, totalBytes: count?.bytes ?? .max)) ?? filled
    }

    /// The engine lowers all that is above. It has the same rule: not more than the files need, and an encoder with
    /// 11 times the size has to stay below half of the memory.
    private var largestDictionary: UInt32 {
        var needed: UInt64 = 1 << 20
        while needed < count?.bytes ?? .max, needed < 1 << 30 { needed *= 2 }
        let limit = min(needed, memory / 22, 768 << 20)
        return Self.dictionaries.last { UInt64($0) <= limit } ?? Self.dictionaries[0]
    }

    /// From 1 MB on, 2^n and 3 * 2^n, which are the sizes that a 7Z can name.
    private static let dictionaries: [UInt32] = [64 << 10, 256 << 10] + (20...29).flatMap { [1 << $0, 3 << ($0 - 1)] }

    public var dictionaryChoices: [UInt32] { choices(Self.dictionaries.filter { $0 <= largestDictionary }, advanced.dictionarySize) }
    public var wordChoices: [UInt32] { choices([8, 12, 16, 24, 32, 48, 64, 96, 128, 192, 256, 273], advanced.wordSize) }
    /// 0 compresses each file on its own.
    public var solidBlockChoices: [UInt64] { choices([0] + [1, 4, 16, 64, 128, 256, 512, 1024, 2048, 4096, 16384, 65536].map { $0 << 20 }, advanced.solidBlockSize) }
    public var threadChoices: [Int] { Array(1...cores) }

    /// With the present one, whatever that is.
    private func choices<Number: BinaryInteger>(_ usual: [Number], _ present: Number) -> [Number] {
        usual.contains(present) ? usual : (usual + [present]).sorted()
    }

    /// Whether dictionary, words, blocks and threads have a meaning.
    public var hasCompressionSettings: Bool { format == .sevenZ && level != .store }

    /// One encoder takes 11 times its dictionary.
    private var encoderMemory: UInt64 { 11 * UInt64(advanced.dictionarySize) }

    /// How many solid blocks the files need: about, as the engine sorts them first. A file is never in two blocks.
    private var blocks: UInt64 {
        guard let count else { return 1 }
        let block = advanced.solidBlockSize, files = UInt64(max(count.files, 1))
        return max(block == 0 ? files : min(count.bytes / block + (count.bytes % block == 0 ? 0 : 1), files), 1)
    }

    /// Each thread compresses a block.
    private var parallelBlocks: UInt64 { min(blocks, UInt64(threads)) }

    /// About the most that the compression takes. The engine stays below half of the memory. Nil if there is nothing
    /// to say, or not yet.
    public var memoryNeeded: UInt64? {
        hasCompressionSettings && count != nil ? min(encoderMemory * parallelBlocks, memory / 2) : nil
    }

    /// Whether the engine will use fewer threads because of the memory. In its `blocks_at_once`, each block also needs
    /// room for its result, twice its size.
    public var usesFewerThreads: Bool {
        guard hasCompressionSettings, let count, parallelBlocks > 1 else { return false }
        let each = Double(encoderMemory) + 2 * Double(count.bytes) / Double(blocks)
        return each * Double(parallelBlocks) > Double(memory / 2)
    }

    // ---- Passwords ----

    public var canEncrypt: Bool { format.canEncrypt }
    public var canEncryptNames: Bool { format == .sevenZ && !password.isEmpty }
    /// One was typed, and then another format was chosen.
    public var ignoresPassword: Bool { !canEncrypt && !password.isEmpty }

    /// With a password. A ZIP can't hide them.
    public var namesStayReadable: Bool { canEncrypt && !password.isEmpty && !(canEncryptNames && advanced.encryptNames) }

    private var passwordProblem: String? {
        guard canEncrypt, password != passwordAgain else { return nil }
        return passwordAgain.isEmpty ? L("Enter the password a second time.") : L("The two passwords are not the same.")
    }

    // ---- Splitting ----

    /// A message has one attachment.
    public var canSplit: Bool { !isForEmail }
    private var hasSplit: Bool { canSplit && !split.allSatisfy(\.isWhitespace) }
    public var volumeSize: UInt64? { hasSplit ? splitSize(split).flatMap { $0 >= 4096 ? $0 : nil } : nil }

    private var splitProblem: String? {
        guard hasSplit, volumeSize == nil else { return nil }
        if splitSize(split) != nil { return L("Each file must have at least 4 KB. Write a size with its unit, such as 700 MB.") }
        return fill(L("\"%@\" is not a size. Write one such as 700 MB or 4 GB."), shortName(split))
    }

    /// How many files a split archive has if nothing gets smaller. The real number is known when it is done.
    public var mostVolumes: UInt64? {
        guard let volumeSize, let count else { return nil }
        return max((count.bytes / volumeSize) + (count.bytes % volumeSize == 0 ? 0 : 1), 1)
    }

    // ---- The name ----

    private func defaultName(_ format: ArchiveFormat) -> String {
        // Such an archive has no other place for the whole name.
        (ArchiveFormat.forOneFile.contains(format) ? fileName ?? baseName : baseName) + format.suffix
    }

    /// Without the extension of this or any other format.
    private func stem(of typed: String, _ format: ArchiveFormat) -> String {
        var stem = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        // The first volume of a split archive.
        if stem.hasSuffix(".001"), withoutSuffix(String(stem.dropLast(4))) != nil { stem.removeLast(4) }
        if ArchiveFormat.forOneFile.contains(format), let fileName {
            // "old.zip.gz" for the file "old.zip" is right.
            if stem == fileName || stem.lowercased() == (fileName + format.suffix).lowercased() { return fileName }
        }
        while let shorter = withoutSuffix(stem) { stem = shorter }
        return stem
    }

    /// The name of the archive, with the extension of its format.
    public var outputName: String { stem(of: name, format) + format.suffix }

    private var wanted: URL { folder.appending(exactName: outputName) }

    /// With a number if the name is taken. The queue looks again when it begins.
    public var shownName: String {
        guard let found, found.wanted == wanted, found.isSplit == (volumeSize != nil) else { return outputName }
        return found.free
    }

    public var isNameTaken: Bool { shownName != outputName }

    private var nameProblem: String? {
        let stem = stem(of: name, format)
        if stem.isEmpty { return L("Enter a name for the archive.") }
        if stem.hasPrefix(".") { return L("The name can't begin with a dot, because Finder would not show the archive.") }
        if stem.unicodeScalars.contains(where: { $0 == "/" || $0 == ":" }) { return L("The name can't have a slash or a colon.") }
        if stem.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return L("The name can't have line breaks or tabs.") }
        // A file name can have 255 bytes, and a number and ".001" must still fit.
        return outputName.utf8.count > 245 ? L("The name is too long.") : nil
    }

    private func lookForName() {
        lookingForName?.cancel()
        oldVolumeSize = volumeSize
        // Its folder is new.
        guard !isForEmail, nameProblem == nil else { return }
        let wanted = wanted, isSplit = volumeSize != nil, taken = taken()
        lookingForName = Task { [weak self] in
            let free = try? await onDisk { freeOutput(wanted, split: isSplit, taken: taken).lastPathComponent }
            guard let self, let free, !Task.isCancelled else { return }
            found = FoundName(wanted: wanted, isSplit: isSplit, free: free)
        }
    }

    private func lookAtFolder() {
        lookingAtFolder?.cancel()
        folderProblem = nil
        guard !isForEmail else { return }
        lookingAtFolder = Task { [weak self, folder] in
            let problem = try? await onDisk { problem(withFolder: folder) }
            guard let self, !Task.isCancelled else { return }
            folderProblem = problem ?? nil
        }
    }

    /// Something else may have been saved there in the meantime.
    public func lookAgain() { lookForName() }

    // ---- The archive ----

    /// Why no archive can be made now, for the user.
    public var problems: [String] {
        [count?.missing.map(missingText), nameProblem, folderProblem, passwordProblem, splitProblem].compactMap { $0 }
    }

    /// Only if there are no problems. The name is the one that the user wants: the queue adds a number if it is
    /// taken, and never replaces anything.
    public func request() -> CreateRequest {
        var advanced = advanced
        advanced.encryptNames = advanced.encryptNames && canEncryptNames
        return CreateRequest(
            inputs: files, outputPath: wanted, format: format, level: level, password: canEncrypt && !password.isEmpty ? password : nil,
            threads: hasCompressionSettings ? threads : 0, volumeSize: volumeSize, advanced: format == .sevenZ ? advanced : nil, overwrite: false)
    }

    public var work: JobWork { .create(request(), thenEmail: isForEmail) }

    /// The choices for the next archive.
    public func save() {
        var settings = CompressSettings(from: defaults)
        settings.format = format
        // A TAR has none.
        if !levels.isEmpty { settings.level = level }
        settings.encryptNames = advanced.encryptNames
        settings.save(to: defaults)
    }
}

/// Nil if the name has none of the extensions that new archives, or a RAR, can have.
private func withoutSuffix(_ name: String) -> String? {
    let suffixes = [".tar.gz", ".tar.zst", ".tgz", ".tzst", ".zip", ".7z", ".rar", ".tar", ".gz", ".zst"]
    let lower = name.lowercased()
    guard let suffix = suffixes.first(where: lower.hasSuffix) else { return nil }
    return String(name.dropLast(suffix.count))
}

private func shortName(_ text: String) -> String {
    let line = displayName(text)
    return line.count > 40 ? line.prefix(40) + "…" : line
}

// ---- Texts ----

/// Dictionaries, blocks and split sizes are in units of 1024.
public func memoryText(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
}

extension FileCount {
    /// "128 files, 240 MB"
    public var text: String {
        (files == 1 ? L("1 file") : fill(L("%@ files"), files.formatted())) + ", " + sizeText(bytes)
    }

    public var unreadableText: String? {
        guard let first = unreadable.first else { return nil }
        return unreadable.count == 1 ? fill(L("\"%@\" can't be read."), shortName(first))
            : fill(L("\"%@\" and other items can't be read."), shortName(first))
    }
}

extension CompressForm {
    public var title: String {
        files.count == 1 ? fill(L("Compress \"%@\""), displayName(files[0].lastPathComponent)) : fill(L("Compress %@ Items"), files.count.formatted())
    }

    /// What the archive will really be called, if that is not what the field says.
    public var nameNote: String? {
        guard !problems.contains(where: { $0 == nameProblem }) else { return nil }
        let first = volumeSize == nil ? "" : ".001"
        if isNameTaken { return fill(L("\"%@\" exists already. The new archive will be \"%@\"."), displayName(outputName), displayName(shownName + first)) }
        if volumeSize != nil { return fill(L("The first file will be \"%@\"."), displayName(shownName + first)) }
        return outputName == name ? nil : fill(L("The archive will be \"%@\"."), displayName(outputName))
    }

    public var splitNote: String? {
        guard let volumeSize else { return nil }
        let size = fill(L("%@ in Finder for each file."), sizeText(volumeSize))
        guard let most = mostVolumes else { return size }
        return (most == 1 ? L("Probably 1 file.") : fill(L("Up to about %@ files."), most.formatted())) + " " + size
    }
}
