import FinderShared
import Foundation
import Security

/// Does what a `rustyrar://` URL asks for. Any app or web page can open one, so the user confirms
/// those that do not have the token of the Finder extension.
@MainActor public final class RequestHandler {
    private let token: () -> String
    private let queue: JobQueue
    private let emailFolder: URL
    private let confirm: @MainActor (FinderCommand, [String]) async -> Bool
    private let openWindow: @MainActor (FinderCommand, [URL]) -> Void
    private let showCompress: @MainActor ([URL], _ thenEmail: Bool) -> Void
    private let showError: @MainActor (String, _ isTrusted: Bool) -> Void
    private let partTimeout: Duration

    /// The large requests of which some parts have arrived, by their id.
    private var incomplete: [String: Incomplete] = [:]
    /// Those that are done with, so that a part that comes late or twice does not begin them again.
    private var closed: [String] = []
    var isWaitingForParts: Bool { !incomplete.isEmpty }

    /// Requests that were trusted or confirmed, and still look at their files.
    private(set) var acceptedRequests = 0
    /// Changes when all requests are cancelled.
    private var generation = 0

    /// Whether there are requests that will become jobs. One that the user has not confirmed does not count.
    public var isWorking: Bool { acceptedRequests > 0 || isWaitingForParts }

    /// Requests that have come so far do nothing any more.
    public func cancelAll() {
        generation += 1
        acceptedRequests = 0
        Array(incomplete.keys).forEach(close)
    }

    private var isConfirming = false

    private struct Incomplete {
        /// The first part that came, for what all have in common.
        let first: FinderRequest
        var paths: [Int: [String]] = [:]

        func fits(_ request: FinderRequest) -> Bool {
            request.command == first.command && request.checksum == first.checksum && request.part?.count == first.part?.count
        }
    }

    /// - Parameters:
    ///   - token: from `finderToken(in:domain:)`. Read for each request, as it can be made anew.
    ///   - emailFolder: gets a new folder for each archive that is to be emailed.
    ///   - partTimeout: how long to wait for the next part of a large request.
    ///   - confirm: shows the command and the paths of a request from elsewhere. The paths are
    ///     strings, because not even their existence may be looked up.
    ///   - openWindow: for `.open`, and for `.extractFiles`, which asks for the destination.
    ///   - showCompress: for "Add to Archive…" and "Compress and Email…".
    ///   - showError: not trusted if any app or web page can cause it as often as it likes.
    public init(token: @escaping @autoclosure () -> String, queue: JobQueue, emailFolder: URL = RequestHandler.emailFolder,
                partTimeout: Duration = .seconds(30),
                confirm: @escaping @MainActor (FinderCommand, [String]) async -> Bool,
                openWindow: @escaping @MainActor (FinderCommand, [URL]) -> Void,
                showCompress: @escaping @MainActor ([URL], _ thenEmail: Bool) -> Void,
                showError: @escaping @MainActor (String, _ isTrusted: Bool) -> Void) {
        self.token = token
        self.queue = queue
        self.emailFolder = emailFolder
        self.partTimeout = partTimeout
        self.confirm = confirm
        self.openWindow = openWindow
        self.showCompress = showCompress
        self.showError = showError
    }

    public nonisolated static var emailFolder: URL {
        URL(exactPath: NSTemporaryDirectory()).appending(exactName: "dev.rustyrar.native.email")
    }

    /// Whether it comes from our Finder extension.
    public func isTrusted(_ request: FinderRequest) -> Bool { tokensMatch(token(), request.token) }

    /// Trusted, and not a part of a request that is done with or cancelled.
    public func canUse(_ request: FinderRequest) -> Bool {
        isTrusted(request) && !(request.part.map { closed.contains($0.id) } ?? false)
    }

    /// A URL that is not a request is ignored.
    public func handle(_ url: URL) async {
        guard var request = FinderRequest(url: url) else { return }
        if let part = request.part {
            guard let whole = collect(request, part) else { return }
            request = whole
        }
        if !isTrusted(request) {
            // One question at a time, or a web page could cover the screen with them.
            guard !isConfirming else { return }
            isConfirming = true
            defer { isConfirming = false }
            guard await confirm(request.command, request.paths) else { return }
        }

        let current = generation
        acceptedRequests += 1
        defer { if generation == current { acceptedRequests -= 1 } }
        let files = request.paths.map(URL.init(exactPath:))
        switch request.command {
        // In the queue, each job tells on its own if its file is missing.
        case .extractHere:
            files.forEach { queue.add(.extract(ExtractRequest(archivePath: $0, target: .here))) }
        case .extractToFolder:
            files.forEach { queue.add(.extract(ExtractRequest(archivePath: $0, target: .toFolder))) }
        case .test:
            files.forEach { queue.add(.test($0)) }
        case .checksum:
            queue.add(.checksum(files, request.checksum.map { [$0] } ?? ChecksumKind.allCases))
        case .open, .extractFiles:
            if await allExist(files) { openWindow(request.command, files) }
        case .add, .email:
            if await allExist(files) { showCompress(files, request.command == .email) }
        case .add7z: await create(files, .sevenZ, "7z", thenEmail: false)
        case .addZip: await create(files, .zip, "zip", thenEmail: false)
        case .email7z: await create(files, .sevenZ, "7z", thenEmail: true)
        case .emailZip: await create(files, .zip, "zip", thenEmail: true)
        }
    }

    /// The whole request, once its last part is here. Only the Finder extension may send parts:
    /// others could fill the memory with them.
    private func collect(_ request: FinderRequest, _ part: FinderRequest.Part) -> FinderRequest? {
        guard isTrusted(request) else {
            if part.number == 1 {
                showError(L("These are too many items for a request that has to be confirmed. Open RustyRAR once, then try again."), false)
            }
            return nil
        }
        guard !closed.contains(part.id) else { return nil }
        var all = incomplete[part.id] ?? Incomplete(first: request)
        guard all.fits(request) else { return nil }
        all.paths[part.number] = request.paths
        incomplete[part.id] = all
        let arrived = all.paths.count
        guard arrived == part.count else {
            Task { [weak self, partTimeout] in
                try? await Task.sleep(for: partTimeout)
                // Still the same number, so nothing came in the meantime.
                guard let self, incomplete[part.id]?.paths.count == arrived else { return }
                close(part.id)
                showError(L("Not all of the selected items arrived, so nothing was done. Please try again."), true)
            }
            return nil
        }
        close(part.id)
        var whole = request
        whole.part = nil
        whole.paths = all.paths.sorted { $0.key < $1.key }.flatMap(\.value)
        return whole
    }

    private func close(_ id: String) {
        incomplete[id] = nil
        closed.append(id)
        if closed.count > 100 { closed.removeFirst() }
    }

    private func allExist(_ files: [URL]) async -> Bool {
        let current = generation
        let missing = try? await onDisk { firstMissing(of: files) }
        guard generation == current else { return false }
        guard let missing else { return true }
        showError(missingText(missing), true)
        return false
    }

    /// The queue adds a number if the name is taken when it begins.
    private func create(_ files: [URL], _ format: ArchiveFormat, _ suffix: String, thenEmail: Bool) async {
        let current = generation
        guard await allExist(files) else { return }
        let name = try? await onDisk {
            archiveBaseName(for: files) { file in
                var info = stat()
                return lstat(file.exactPath, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            }
        }
        guard let name, generation == current else { return }
        let folder = thenEmail ? emailFolder.appending(exactName: UUID().uuidString) : files[0].deletingLastPathComponent()
        let output = folder.appending(exactName: name + "." + suffix)
        queue.add(.create(CreateRequest(inputs: files, outputPath: output, format: format), thenEmail: thenEmail))
    }
}

/// The secret that the Finder extension puts in its requests. It reads it from the app's defaults,
/// where the first call puts it. `domain` is their name: only what is saved there counts, because
/// `defaults` alone would also look at the launch arguments, which other apps can choose. Empty if there is no good randomness, and then nothing matches.
public func finderToken(in defaults: UserDefaults, domain: String) -> String {
    let key = "finderToken"
    // 32 bytes in base64 without padding.
    if let token = defaults.persistentDomain(forName: domain)?[key] as? String, token.utf8.count == 43 { return token }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return "" }
    let token = Data(bytes).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    defaults.set(token, forKey: key)
    // The extension waits for it.
    defaults.synchronize()
    return token
}

/// Takes the same time wherever the two differ, so that a token can't be found piece by piece.
func tokensMatch(_ stored: String, _ sent: String?) -> Bool {
    let stored = Array(stored.utf8), sent = Array((sent ?? "").utf8)
    guard !stored.isEmpty, stored.count == sent.count else { return false }
    return zip(stored, sent).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
}

/// What another app or a web page asks for, as the end of "asks RustyRAR to …".
public func requestText(_ command: FinderCommand) -> String {
    switch command {
    case .extractHere: return L("extract these archives into the folders that they are in")
    case .extractToFolder: return L("extract these archives into new folders beside them")
    case .extractFiles: return L("extract these archives into a folder that you choose")
    case .test: return L("test these archives")
    case .open: return L("show what is in these archives")
    case .add: return L("put these items into a new archive")
    case .add7z, .addZip: return L("put these items into a new archive beside them")
    case .email, .email7z, .emailZip: return L("compress these items and prepare an email with them")
    case .checksum: return L("compute checksums of these items")
    }
}
