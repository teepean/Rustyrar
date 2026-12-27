import AppKit
import Combine
import FinderShared
import UniformTypeIdentifiers

public struct DefaultApp: Equatable, Sendable {
    public var identifier: String?
    public var name: String

    public init(identifier: String?, name: String) {
        self.identifier = identifier
        self.name = name
    }
}

/// The apps that open files when the user double-clicks them. In tests, something else stands in for the system.
@MainActor public protocol DefaultAppService {
    func type(for suffix: String) -> UTType?
    func app(for type: UTType) -> DefaultApp?
    /// Makes this app the default one. macOS can ask the user first, and this returns after the answer.
    func makeDefault(for type: UTType) async throws
}

/// The types of archives, and whether RustyRAR opens them. Nothing changes unless the user ticks it.
@MainActor public final class DefaultApps: ObservableObject {
    /// Why a tick is not as the user wanted.
    public enum Note: Sendable {
        /// The user said no to macOS, or it did not work.
        case notChanged
        /// A tick can't be taken away here.
        case chooseInFinder
    }

    public struct Row: Identifiable, Equatable, Sendable {
        public let type: UTType
        /// macOS can count several as one type. Then they have one app.
        public internal(set) var suffixes: [String]
        /// Nil if no app opens it.
        public internal(set) var appName: String?
        public internal(set) var isOurs = false
        /// macOS is changing it now, and perhaps asks the user.
        public internal(set) var isAsking = false
        public internal(set) var note: Note?

        public var id: String { type.identifier }
        public var isTicked: Bool { isOurs || isAsking }
        /// macOS opens these itself. Only an own tick changes them, and never the one for all.
        public var isDiskImage: Bool { suffixes.contains("iso") }
    }

    @Published public private(set) var rows: [Row] = []
    /// While `useAll` works.
    @Published private var isUsingAll = false

    private let identifier: String
    private let system: DefaultAppService
    private let turns = Turns()

    /// - Parameters:
    ///   - suffixes: from `declaredSuffixes(in:)`.
    ///   - identifier: of this app.
    public init(suffixes: [String], identifier: String, system: DefaultAppService) {
        self.identifier = identifier
        self.system = system
        for suffix in suffixes {
            guard let type = system.type(for: suffix) else { continue }
            if let index = rows.firstIndex(where: { $0.type == type }) {
                rows[index].suffixes.append(suffix)
            } else {
                rows.append(Row(type: type, suffixes: [suffix]))
            }
        }
    }

    /// Of the files that the app opens, without those that can only be dropped on its icon.
    public static func declaredSuffixes(in info: [String: Any]?) -> [String] {
        (info?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []).filter { $0["LSHandlerRank"] as? String != "None" }
            .flatMap { $0["CFBundleTypeExtensions"] as? [String] ?? [] }
    }

    /// Reads who opens them now. The user can change it in Finder at any time.
    public func refresh() {
        var new = rows
        for index in new.indices {
            let app = system.app(for: new[index].type)
            let isOurs = app?.identifier?.lowercased() == identifier.lowercased()
            // It is no longer about what the row shows.
            if isOurs != new[index].isOurs { new[index].note = nil }
            new[index].isOurs = isOurs
            new[index].appName = app?.name
        }
        if new != rows { rows = new }
    }

    public var isAsking: Bool { isUsingAll || rows.contains(where: \.isAsking) }

    /// The user has ticked it.
    public func use(_ row: Row) async { _ = await makeDefault(row.id) }

    /// The user wants to take a tick away. macOS has no way back to the app before, so that has to be chosen in Finder.
    public func explain(_ row: Row) {
        // Again, as Finder may have changed it.
        refresh()
        change(row.id) { if $0.isOurs { $0.note = .chooseInFinder } }
    }

    private var others: [Row] { rows.filter { !$0.isTicked && !$0.isDiskImage } }
    public var canUseAll: Bool { !isAsking && !others.isEmpty }

    /// All but disk images. Ends when the user says no to one, or when the task is cancelled.
    public func useAll() async {
        guard canUseAll else { return }
        isUsingAll = true
        defer { isUsingAll = false }
        for row in others {
            // The user can have ticked it in the meantime.
            if rows.first(where: { $0.id == row.id })?.isTicked ?? true { continue }
            guard !Task.isCancelled, await makeDefault(row.id) else { return }
        }
    }

    /// Whether RustyRAR is the default app now.
    private func makeDefault(_ id: Row.ID) async -> Bool {
        guard let row = rows.first(where: { $0.id == id }), !row.isAsking else { return false }
        if row.isOurs { return true }
        change(id) {
            $0.isAsking = true
            $0.note = nil
        }
        // macOS asks one question at a time.
        await turns.take()
        let isWanted = !Task.isCancelled
        // What counts is not what macOS answers, but what is true afterwards.
        if isWanted { try? await system.makeDefault(for: row.type) }
        turns.give()
        refresh()
        change(id) {
            $0.isAsking = false
            if isWanted, !$0.isOurs { $0.note = .notChanged }
        }
        return rows.first { $0.id == id }?.isOurs ?? false
    }

    private func change(_ id: Row.ID, _ change: (inout Row) -> Void) {
        if let index = rows.firstIndex(where: { $0.id == id }) { change(&rows[index]) }
    }
}

/// The default apps of the user.
@MainActor public final class SystemDefaultApps: DefaultAppService {
    /// This app.
    private let app: URL

    public init(app: URL = Bundle.main.bundleURL) { self.app = app }

    public func type(for suffix: String) -> UTType? { UTType(filenameExtension: suffix) }

    public func app(for type: UTType) -> DefaultApp? {
        guard let url = NSWorkspace.shared.urlForApplication(toOpen: type) else { return nil }
        let name = FileManager.default.displayName(atPath: url.exactPath)
        return DefaultApp(identifier: Bundle(url: url)?.bundleIdentifier, name: singleLine(name.hasSuffix(".app") ? String(name.dropLast(4)) : name))
    }

    public func makeDefault(for type: UTType) async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type)
    }
}
