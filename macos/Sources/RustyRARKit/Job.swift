import FinderShared
import Foundation

public enum JobWork: Equatable, Sendable {
    case extract(ExtractRequest)
    /// Never replaces a file: if the name of the output is taken, the archive gets a number.
    case create(CreateRequest, thenEmail: Bool)
    case test(URL)
    /// One entry of an archive to a place of its own, for a drag to Finder.
    case deliver(DeliverRequest)
    case checksum([URL], [ChecksumKind])
}

extension JobWork {
    /// An extraction to another place, that tries this password first. An empty one is none.
    public func with(target: ExtractTarget, ownFolder: String?, password: String) -> JobWork {
        guard case .extract(var request) = self else { return self }
        request.target = target
        request.ownFolder = ownFolder
        if !password.isEmpty { request.password = password }
        return .extract(request)
    }

    /// Which must stay until the job has ended.
    var archives: [URL] {
        switch self {
        case .extract(let request): return [request.archivePath]
        case .deliver(let request): return [request.archivePath]
        case .test(let archive): return [archive]
        case .create(let request, _): return request.inputs.filter(isArchive)
        case .checksum(let files, _): return files.filter(isArchive)
        }
    }

    mutating func forgetPassword() {
        switch self {
        case .extract(var request):
            request.password = nil
            self = .extract(request)
        case .create(var request, let thenEmail):
            request.password = nil
            self = .create(request, thenEmail: thenEmail)
        case .test, .deliver, .checksum: break
        }
    }
}

public struct DeliverRequest: Equatable, Sendable {
    public var archivePath: URL
    /// A path as in the listing. A folder comes with all that is in it.
    public var entry: String
    /// Where the entry itself will be, whatever folders it is in.
    public var destination: URL
    /// Anything else is not moved there.
    public var kind: EntryKind
    /// The known sizes, for the warnings.
    public var size: TotalSize
    public var zipBombRatio: UInt64?
    /// What was dragged together with it.
    public var drag: Drag?

    public init(archivePath: URL, entry: String, destination: URL, kind: EntryKind, size: TotalSize = TotalSize(),
                zipBombRatio: UInt64? = nil, drag: Drag? = nil) {
        self.archivePath = archivePath
        self.entry = entry
        self.destination = destination
        self.kind = kind
        self.size = size
        self.zipBombRatio = zipBombRatio
        self.drag = drag
    }
}

/// Items that are dragged together. Each one is a job of its own, but the user is asked once for all.
@MainActor public final class Drag: Sendable {
    /// Of all items.
    var size = TotalSize()
    /// Nil until the first of them is extracted.
    var answer: Answer?

    enum Answer: Equatable {
        case no
        /// With what the user was warned about, if there was a reason to.
        case yes(ExtractWarning?)
    }

    nonisolated public init() {}
}

extension Drag: Equatable {
    nonisolated public static func == (a: Drag, b: Drag) -> Bool { a === b }
}

public enum JobResult: Equatable, Sendable {
    case extracted(OperationSummary)
    case created(OperationSummary)
    case tested(TestSummary)
    case checksums(ChecksumReport)
}

public struct Job: Identifiable, Sendable {
    public let id = UUID()
    /// Without its password when the job has finished.
    public internal(set) var work: JobWork
    /// What the user has chosen for all files that exist already. Nil asks.
    public let existing: ConflictChoice?
    /// The same for all archives that were extracted together.
    let request: UUID
    public internal(set) var state = JobQueue.State.waiting
    public internal(set) var progress: ProgressEvent?
    /// What was left out or altered.
    public internal(set) var skipped: [SkippedEntry] = []
    /// Files of the user that an extraction could not put back when it failed or was cancelled.
    public internal(set) var leftFiles: [LeftFile] = []
    /// It failed because its archive is another file now. `JobQueue.tryAgain` takes that one.
    public internal(set) var canTryAgain = false
    /// Only when done.
    public internal(set) var result: JobResult?

    init(work: JobWork, existing: ConflictChoice? = nil, request: UUID = UUID()) {
        self.work = work
        self.request = request
        self.existing = existing
    }
}

/// Why the user should think twice before an extraction.
public enum ExtractWarning: Equatable, Sendable {
    case zipBomb(ratio: UInt64), large(bytes: UInt64), lowSpace(needed: UInt64, free: UInt64)
}

/// The passwords for one archive that the user has entered and that did not work.
public enum RefusedPasswords: Sendable {
    case none, one
    /// The files may have different passwords, which the user should be told.
    case several
}

/// Asks the user. When the job is cancelled, the task of the open question is cancelled too, and its
/// answer no longer counts, so the question should then go away.
@MainActor public protocol JobPrompter: AnyObject {
    /// Nil cancels the job.
    func password(for archive: URL, _ refused: RefusedPasswords) async -> String?
    /// `refusal` tells why it can't be replaced, for example because a job or a window still needs it. Then `.replace` counts as `.keepBoth`.
    func conflict(_ file: URL, refusal: NeededArchives.Refusal?) async -> (ConflictChoice, applyToAll: Bool)
    /// Another folder, because `insteadOf` can't be used. Nil cancels the job.
    func destination(insteadOf: URL, reason: String) async -> URL?
    /// False cancels the job.
    func confirmLarge(_ warning: ExtractWarning) async -> Bool
}
