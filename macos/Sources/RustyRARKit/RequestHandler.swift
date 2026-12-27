import FinderShared
import Foundation
import Security

/// Does what a `rustyrar://` URL asks for. Any app or web page can open one, so the user confirms
/// those that do not have the token of the Finder extension.
@MainActor public final class RequestHandler {
    private let token: String
    private let queue: JobQueue
    private let emailFolder: URL
    private let confirm: @MainActor (FinderCommand, [String]) async -> Bool
    private let openWindow: @MainActor (FinderCommand, [URL]) -> Void
    private let showCompress: @MainActor ([URL], _ thenEmail: Bool) -> Void
    private let showError: @MainActor (String) -> Void
    private let partTimeout: Duration

    /// The parts that have arrived of large requests, by the id of the request.
    private var parts: [String: [Int: FinderRequest]] = [:]
    public var isWaitingForParts: Bool { !parts.isEmpty }

    /// - Parameters:
    ///   - token: from `finderToken(in:)`.
    ///   - emailFolder: gets a new folder for each archive that is to be emailed.
    ///   - partTimeout: how long to wait for the next part of a large request.
    ///   - confirm: shows the command and the paths of a request from elsewhere. The paths are
    ///     strings, because not even their existence may be looked up.
    ///   - openWindow: for `.open`, and for `.extractFiles`, which asks for the destination.
    ///   - showCompress: for "Add to Archive…" and "Compress and Email…".
    public init(token: String, queue: JobQueue, emailFolder: URL = RequestHandler.emailFolder,
                partTimeout: Duration = .seconds(30),
                confirm: @escaping @MainActor (FinderCommand, [String]) async -> Bool,
                openWindow: @escaping @MainActor (FinderCommand, [URL]) -> Void,
                showCompress: @escaping @MainActor ([URL], _ thenEmail: Bool) -> Void,
                showError: @escaping @MainActor (String) -> Void) {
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

    /// A URL that is not a request is ignored.
    public func handle(_ url: URL) async {
        guard var request = FinderRequest(url: url) else { return }
        if let part = request.part {
            guard let whole = collect(request, part) else { return }
            request = whole
        }
        if !tokensMatch(token, request.token) {
            guard await confirm(request.command, request.paths) else { return }
        }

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
        guard tokensMatch(token, request.token) else {
            if part.number == 1 {
                showError(L("These are too many items for a request that has to be confirmed. Open RustyRAR once, then try again."))
            }
            return nil
        }
        parts[part.id, default: [:]][part.number] = request
        let arrived = parts[part.id]?.count ?? 0
        guard arrived == part.count else {
            Task { [weak self, partTimeout] in
                try? await Task.sleep(for: partTimeout)
                // Still the same number, so nothing came in the meantime.
                guard let self, parts[part.id]?.count == arrived else { return }
                parts[part.id] = nil
                showError(L("Not all of the selected items arrived. Please try again."))
            }
            return nil
        }
        var whole = request
        whole.part = nil
        whole.paths = (parts.removeValue(forKey: part.id) ?? [:]).sorted { $0.key < $1.key }.flatMap(\.value.paths)
        return whole
    }

    private func allExist(_ files: [URL]) async -> Bool {
        guard let missing = try? await onDisk({ firstMissing(of: files) }) else { return true }
        showError(missingText(missing))
        return false
    }

    /// The queue adds a number if the name is taken when it begins.
    private func create(_ files: [URL], _ format: ArchiveFormat, _ suffix: String, thenEmail: Bool) async {
        guard await allExist(files) else { return }
        let name = try? await onDisk {
            archiveBaseName(for: files) { file in
                var info = stat()
                return lstat(file.exactPath, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            }
        }
        guard let name else { return }
        let folder = thenEmail ? emailFolder.appending(exactName: UUID().uuidString) : files[0].deletingLastPathComponent()
        let output = folder.appending(exactName: name + "." + suffix)
        queue.add(.create(CreateRequest(inputs: files, outputPath: output, format: format), thenEmail: thenEmail))
    }
}

/// The secret that the Finder extension puts in its requests. It reads it from the app's defaults,
/// where the first call puts it. Empty if there is no good randomness, and then nothing matches.
public func finderToken(in defaults: UserDefaults) -> String {
    let key = "finderToken"
    // 32 bytes in base64 without padding.
    if let token = defaults.string(forKey: key), token.utf8.count == 43 { return token }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return "" }
    let token = Data(bytes).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    defaults.set(token, forKey: key)
    return token
}

/// Takes the same time wherever the two differ, so that a token can't be found piece by piece.
func tokensMatch(_ stored: String, _ sent: String?) -> Bool {
    let stored = Array(stored.utf8), sent = Array((sent ?? "").utf8)
    guard !stored.isEmpty, stored.count == sent.count else { return false }
    return zip(stored, sent).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
}
