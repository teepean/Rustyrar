import Combine
import FinderShared
import Foundation

/// What the Extract Files… sheet knows, without its views.
@MainActor public final class ExtractForm: ObservableObject {
    public enum Existing: String, CaseIterable, Sendable {
        case ask, replace, keepBoth, skip

        /// Nil asks for each file.
        public var choice: ConflictChoice? {
            switch self {
            case .ask: return nil
            case .replace: return .replace
            case .keepBoth: return .keepBoth
            case .skip: return .skip
            }
        }
    }

    public struct Extraction: Equatable, Sendable {
        public let work: JobWork
        public let existing: ConflictChoice?
    }

    private static let key = "extractFolders"
    private static let folderLimit = 5

    public let archives: [URL]
    /// The last ones that were used and are still there.
    public let recentFolders: [URL]
    @Published public var folder: URL { didSet { trouble = nil } }
    @Published public var existing = Existing.ask
    @Published public var password = ""
    /// Gives each archive a folder with its name, as 7-Zip does.
    @Published public var usesOwnFolders = true { didSet { trouble = nil } }
    /// Why the extraction could not start, for the user.
    @Published public private(set) var trouble: String?
    @Published public private(set) var isStarting = false

    private let engine: ArchiveEngine
    private let defaults: UserDefaults

    public static func make(for archives: [URL], engine: ArchiveEngine, defaults: UserDefaults) async -> ExtractForm {
        let saved = (defaults.stringArray(forKey: key) ?? []).filter { $0.hasPrefix("/") }.map(URL.init(exactPath:))
        let there = try? await onDisk {
            saved.filter { folder in
                var info = stat()
                return stat(folder.exactPath, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            }
        }
        return ExtractForm(archives, there ?? [], engine, defaults)
    }

    private init(_ archives: [URL], _ recent: [URL], _ engine: ArchiveEngine, _ defaults: UserDefaults) {
        self.archives = archives
        self.engine = engine
        self.defaults = defaults
        let usual = archives.first?.folder ?? URL(exactPath: NSHomeDirectory())
        folder = usual
        recentFolders = Array(recent.filter { $0 != usual }.prefix(Self.folderLimit))
        ownFolderName = archives.count == 1 ? Self.folderName(of: archives[0], engine) : nil
    }

    private static func folderName(of archive: URL, _ engine: ArchiveEngine) -> String? {
        try? engine.ownFolder(of: archive).lastPathComponent
    }

    /// The folder that the first archive is in.
    public var usualFolder: URL { archives.first?.folder ?? folder }
    /// The name of the folder for a single archive. Nil for several.
    public let ownFolderName: String?
    /// Where the files of a single archive go. For several, the folder that all of them are put into.
    public var target: URL { usesOwnFolders ? ownFolderName.map { folder.appending(exactName: $0) } ?? folder : folder }
    /// Then the button to extract is not on the Return key.
    public var replaces: Bool { existing == .replace }

    /// Whether it can start now. If not, `trouble` says why. `problem` finds what only the caller knows.
    public func canStart(_ problem: @MainActor () -> String? = { nil }) async -> Bool {
        guard !isStarting else { return false }
        isStarting = true
        defer { isStarting = false }
        trouble = nil
        let found = try? await onDisk { [archives, target] in firstMissing(of: archives).map(missingText) ?? RustyRARKit.problem(withFolder: target) }
        trouble = found ?? problem()
        return trouble == nil
    }

    /// One for each archive.
    public func jobs() -> [Extraction] {
        var used: Set<String> = []
        return archives.map { archive in
            var target = folder, ownFolder: String?
            if usesOwnFolders, let name = Self.folderName(of: archive, engine) {
                // Archives with the same name get folders of their own too.
                var number = 1
                repeat {
                    target = folder.appending(exactName: number == 1 ? name : "\(name) \(number)")
                    number += 1
                } while !used.insert(target.exactPath.lowercased()).inserted
                ownFolder = target.lastPathComponent
            }
            return Extraction(work: .extract(ExtractRequest(archivePath: archive, target: .custom(target), password: password.isEmpty ? nil : password, ownFolder: ownFolder)),
                              existing: existing.choice)
        }
    }

    /// The folder for the next time.
    public func save() {
        let older = (defaults.stringArray(forKey: Self.key) ?? []).filter { $0 != folder.exactPath }
        // Some more, as those that are gone are left out later.
        defaults.set(Array(([folder.exactPath] + older).prefix(2 * Self.folderLimit)), forKey: Self.key)
    }
}
