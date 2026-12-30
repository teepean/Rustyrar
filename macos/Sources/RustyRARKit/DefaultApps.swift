import AppKit
import Combine
import FinderShared
import os
import UniformTypeIdentifiers

public struct DefaultApp: Equatable, Sendable {
    public var identifier: String?
    public var name: String

    public init(identifier: String?, name: String) {
        self.identifier = identifier
        self.name = name
    }

    init(at url: URL) {
        let name = FileManager.default.displayName(atPath: url.exactPath)
        self.init(identifier: Bundle(url: url)?.bundleIdentifier, name: singleLine(name.hasSuffix(".app") ? String(name.dropLast(4)) : name))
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
    public enum Note: Equatable, Sendable {
        /// The user said no to macOS, or may have.
        case notChanged
        /// macOS could not do it, with the domain and the code of its error.
        case failed(String)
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

    /// What has become of `useAll`.
    public struct AllResult: Equatable, Sendable {
        public var changed = 0
        /// Those that were tried without success.
        public var failed: [Row] = []
        /// The user said no, or may have, and some types were not tried.
        public var isStopped = false
    }

    private enum Outcome { case ours, declined, failed, cancelled }

    @Published public private(set) var rows: [Row] = []
    /// While `useAll` works.
    @Published private var isUsingAll = false

    private let identifier: String
    private let system: DefaultAppService
    private let turns = Turns()
    private let quickestAnswer: Duration
    private static let log = Logger(subsystem: "dev.rustyrar.native", category: "DefaultApps")

    /// - Parameters:
    ///   - suffixes: from `declaredSuffixes(in:)`.
    ///   - identifier: of this app.
    ///   - quickestAnswer: nobody reads and answers a question of macOS in less time.
    public init(suffixes: [String], identifier: String, system: DefaultAppService, quickestAnswer: Duration = .milliseconds(500)) {
        self.identifier = identifier
        self.quickestAnswer = quickestAnswer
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

    /// All but disk images. Goes on after a failure, but not after a No of the user, or when the task is cancelled.
    @discardableResult
    public func useAll() async -> AllResult {
        var result = AllResult()
        guard canUseAll else { return result }
        isUsingAll = true
        defer { isUsingAll = false }
        // Last what did not work before, and before that types that no app declares, which macOS may not be able to change.
        func doubt(_ row: Row) -> Int { (row.note == nil ? 0 : 2) + (row.type.isDynamic ? 1 : 0) }
        let all = (0...3).flatMap { level in others.filter { doubt($0) == level } }
        for (index, row) in all.enumerated() {
            // The user can have ticked it in the meantime.
            if rows.first(where: { $0.id == row.id })?.isTicked ?? true { continue }
            guard !Task.isCancelled else { break }
            let outcome = await makeDefault(row.id)
            if outcome == .ours { result.changed += 1 }
            if outcome == .declined || outcome == .failed, let now = rows.first(where: { $0.id == row.id }) { result.failed.append(now) }
            if outcome == .declined || outcome == .cancelled {
                result.isStopped = index < all.count - 1
                break
            }
        }
        return result
    }

    private func makeDefault(_ id: Row.ID) async -> Outcome {
        guard let row = rows.first(where: { $0.id == id }), !row.isAsking else { return .cancelled }
        if row.isOurs { return .ours }
        change(id) {
            $0.isAsking = true
            $0.note = nil
        }
        // macOS asks one question at a time.
        await turns.take()
        let isWanted = !Task.isCancelled, start = ContinuousClock.now
        var error: NSError?
        if isWanted {
            do { try await system.makeDefault(for: row.type) } catch let found { error = found as NSError }
        }
        let time = ContinuousClock.now - start
        turns.give()
        // What counts is not what macOS answers, but what is true afterwards.
        refresh()
        let outcome: Outcome
        if rows.first(where: { $0.id == id })?.isOurs ?? false {
            outcome = .ours
        } else if !isWanted {
            outcome = .cancelled
        } else {
            // macOS promises no certain error for a No. So all that took long enough for one counts as one.
            outcome = error.map(isCancel) ?? false || time >= quickestAnswer ? .declined : .failed
            Self.log.notice("The default app for \(row.id, privacy: .public) is not changed: \(error?.domain ?? "no error", privacy: .public) \(error?.code ?? 0) after \(time.description, privacy: .public)")
        }
        change(id) {
            $0.isAsking = false
            switch outcome {
            case .ours, .cancelled: break
            case .declined: $0.note = .notChanged
            case .failed: $0.note = error.map { .failed("\($0.domain) \($0.code)") } ?? .notChanged
            }
        }
        return outcome
    }

    private func change(_ id: Row.ID, _ change: (inout Row) -> Void) {
        if let index = rows.firstIndex(where: { $0.id == id }) { change(&rows[index]) }
    }
}

/// Whether the user has said no.
private func isCancel(_ error: NSError) -> Bool {
    if error.domain == NSCocoaErrorDomain, error.code == NSUserCancelledError { return true }
    if error.domain == NSOSStatusErrorDomain, error.code == userCanceledErr { return true }
    return error.underlyingErrors.contains { isCancel($0 as NSError) }
}

/// The default apps of the user.
@MainActor public final class SystemDefaultApps: DefaultAppService {
    /// This app.
    private let app: URL

    public init(app: URL = Bundle.main.bundleURL) { self.app = app }

    public func type(for suffix: String) -> UTType? { UTType(filenameExtension: suffix) }

    public func app(for type: UTType) -> DefaultApp? {
        guard let url = NSWorkspace.shared.urlForApplication(toOpen: type) else { return nil }
        return DefaultApp(at: url)
    }

    public func makeDefault(for type: UTType) async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type)
    }
}
