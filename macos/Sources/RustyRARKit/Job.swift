import FinderShared
import Foundation

public enum JobWork: Equatable, Sendable {
    case extract(ExtractRequest)
    /// Never replaces a file: if the name of the output is taken, the archive gets a number.
    case create(CreateRequest, thenEmail: Bool)
    case test(URL, password: Secret = Secret(wrappedValue: nil))
    /// One entry of an archive to a place of its own, for a drag to Finder.
    case deliver(DeliverRequest)
    case checksum([URL], [ChecksumKind])
}

extension JobWork {
    mutating func forgetPassword() {
        switch self {
        case .extract(var request):
            request.password = nil
            self = .extract(request)
        case .create(var request, let thenEmail):
            request.password = nil
            self = .create(request, thenEmail: thenEmail)
        case .test(let archive, _): self = .test(archive)
        case .deliver(var request):
            request.password = nil
            self = .deliver(request)
        case .checksum: break
        }
    }
}

public struct DeliverRequest: Equatable, Sendable {
    public var archivePath: URL
    /// A path as in the listing. A folder comes with all that is in it.
    public var entry: String
    /// Where the entry itself will be, whatever folders it is in.
    public var destination: URL
    @Secret public var password: String?
    /// The known sizes, for the warnings.
    public var neededBytes: UInt64
    public var zipBombRatio: UInt64?

    public init(archivePath: URL, entry: String, destination: URL, password: String? = nil, neededBytes: UInt64 = 0,
                zipBombRatio: UInt64? = nil) {
        self.archivePath = archivePath
        self.entry = entry
        self.destination = destination
        self.password = password
        self.neededBytes = neededBytes
        self.zipBombRatio = zipBombRatio
    }
}

public enum JobResult: Equatable, Sendable {
    case extracted(OperationSummary)
    case created(OperationSummary)
    case tested(TestSummary)
    case checksums([FileChecksums])
}

public struct Job: Identifiable, Sendable {
    public let id = UUID()
    /// Without its password when the job has finished.
    public internal(set) var work: JobWork
    public internal(set) var state = JobQueue.State.waiting
    public internal(set) var progress: ProgressEvent?
    /// What was left out or altered.
    public internal(set) var skipped: [SkippedEntry] = []
    /// Only when done.
    public internal(set) var result: JobResult?

    init(work: JobWork) { self.work = work }
}

/// Why the user should think twice before an extraction.
public enum ExtractWarning: Equatable, Sendable {
    case zipBomb(ratio: UInt64), large(bytes: UInt64), lowSpace(needed: UInt64, free: UInt64)
}

/// Asks the user. When the job is cancelled, the task of the open question is cancelled too, and its
/// answer no longer counts, so the question should then go away.
@MainActor public protocol JobPrompter: AnyObject {
    /// Nil cancels the job. `wrong` if a password was tried already.
    func password(for archive: URL, wrong: Bool) async -> String?
    func conflict(_ file: URL) async -> (ConflictChoice, applyToAll: Bool)
    /// Another folder, because `insteadOf` can't be used. Nil cancels the job.
    func destination(insteadOf: URL, reason: String) async -> URL?
    /// False cancels the job.
    func confirmLarge(_ warning: ExtractWarning) async -> Bool
}
