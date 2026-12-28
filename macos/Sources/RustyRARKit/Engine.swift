import CRustyRAR
import FinderShared
import Foundation

/// Lets others pause and cancel one call of the engine. Cancelling is for good, so make a new one
/// for each task.
public final class EngineJob: @unchecked Sendable {
    // The engine lets all threads use it. It is freed with this object, and each call keeps that alive.
    fileprivate let handle: OpaquePointer?

    public init() { handle = rr_job_new() }
    deinit { rr_job_free(handle) }

    /// Does not wait until the call has ended.
    public func cancel() { rr_job_cancel(handle) }

    public func setPaused(_ paused: Bool) { rr_job_set_paused(handle, paused) }
}

/// What the app needs from the engine. Errors are `EngineError`. The callbacks come from other
/// threads. When the task that waits for a call is cancelled, so is the job of the call.
public protocol ArchiveEngine: Sendable {
    /// An older engine ends only when it has read everything, also when the task is cancelled.
    func list(_ path: URL, password: String?) async throws -> ArchiveListing
    /// `conflict` may block. The extraction waits for it, also when it is cancelled.
    ///
    /// `replace` is asked immediately before each agreed replacement. False keeps both files. It must not wait for the
    /// main thread or the user. That replacement is over when one of the two is called again, or this has returned.
    /// Without it, the first answer stands.
    func extract(_ request: ExtractRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void,
                 conflict: @escaping @Sendable (URL) -> ConflictChoice,
                 replace: (@Sendable (URL) -> Bool)?) async throws -> OperationSummary
    /// Replaces an older file at the output path only if the request says so.
    func create(_ request: CreateRequest, job: EngineJob,
                progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> OperationSummary
    func test(_ path: URL, password: String?, job: EngineJob,
              progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> TestSummary
    func extractEntry(_ path: URL, entry: String, password: String?, to dir: URL, job: EngineJob,
                      progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> ExtractedEntry
    func checksum(_ paths: [URL], kinds: [ChecksumKind], job: EngineJob,
                  progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> [FileChecksums]
    /// Quick, so it does not need a background thread.
    func sevenZDefaults(level: CompressionLevel, totalBytes: UInt64) throws -> SevenZAdvanced
    /// The folder that `extract` would use. Nothing is read or made.
    func destination(of path: URL, target: ExtractTarget) throws -> URL
}

extension ArchiveEngine {
    func extract(_ request: ExtractRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void,
                 conflict: @escaping @Sendable (URL) -> ConflictChoice) async throws -> OperationSummary {
        try await extract(request, job: job, progress: progress, conflict: conflict, replace: nil)
    }
}

public final class RustEngine: ArchiveEngine {
    // The calls block, so they must not use Swift's own threads. Concurrent, so that a listing does
    // not wait for a long job.
    private let threads = DispatchQueue(label: "dev.rustyrar.native.engine", qos: .userInitiated, attributes: .concurrent)

    public init() {}

    public func list(_ path: URL, password: String?) async throws -> ArchiveListing {
        try await run("list", ArchiveRequest(path: path, password: password), EngineJob())
    }

    public func extract(_ request: ExtractRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void,
                        conflict: @escaping @Sendable (URL) -> ConflictChoice,
                        replace: (@Sendable (URL) -> Bool)?) async throws -> OperationSummary {
        var request = request
        request.target = named(request.target, for: request.archivePath)
        return try await run("extract", request, job, Callbacks(progress: progress, conflict: conflict, replace: replace))
    }

    public func create(_ request: CreateRequest, job: EngineJob,
                       progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> OperationSummary {
        try await run("create", request, job, Callbacks(progress: progress))
    }

    public func test(_ path: URL, password: String?, job: EngineJob,
                     progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> TestSummary {
        try await run("test", ArchiveRequest(path: path, password: password), job, Callbacks(progress: progress))
    }

    public func extractEntry(_ path: URL, entry: String, password: String?, to dir: URL, job: EngineJob,
                             progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> ExtractedEntry {
        try await run("extract_entry", EntryRequest(path: path, entry: entry, password: password, dir: dir), job,
                      Callbacks(progress: progress))
    }

    public func checksum(_ paths: [URL], kinds: [ChecksumKind], job: EngineJob,
                         progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> [FileChecksums] {
        try await run("checksum", ChecksumRequest(paths: paths, kinds: kinds), job, Callbacks(progress: progress))
    }

    public func sevenZDefaults(level: CompressionLevel, totalBytes: UInt64) throws -> SevenZAdvanced {
        try call("sevenz_defaults", DefaultsRequest(level: level, totalBytes: totalBytes), EngineJob())
    }

    public func destination(of path: URL, target: ExtractTarget) throws -> URL {
        let reply: DestinationReply = try call("destination", DestinationRequest(path: path, target: named(target, for: path)), EngineJob())
        return reply.path
    }

    /// The folder with the name of the archive is the one that the Finder menu shows. The engine would call the
    /// one for `a.tar.gzip` "a.tar".
    private func named(_ target: ExtractTarget, for archive: URL) -> ExtractTarget {
        guard target == .toFolder else { return target }
        return .custom(archive.deletingLastPathComponent().appending(exactName: archiveFolderStem(archive)))
    }

    private func run<Request: Encodable & Sendable, Reply: Decodable & Sendable>(
        _ operation: String, _ request: Request, _ job: EngineJob, _ callbacks: Callbacks = Callbacks()
    ) async throws -> Reply {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                threads.async {
                    continuation.resume(with: Result { try call(operation, request, job, callbacks) })
                }
            }
        } onCancel: {
            job.cancel()
        }
    }
}

/// Where the engine finds the closures of a call.
private final class Callbacks: Sendable {
    let progress: (@Sendable (ProgressEvent) -> Void)?
    let conflict: (@Sendable (URL) -> ConflictChoice)?
    let replace: (@Sendable (URL) -> Bool)?

    init(progress: (@Sendable (ProgressEvent) -> Void)? = nil, conflict: (@Sendable (URL) -> ConflictChoice)? = nil,
         replace: (@Sendable (URL) -> Bool)? = nil) {
        self.progress = progress
        self.conflict = conflict
        self.replace = replace
    }
}

private enum Reply<Value: Decodable>: Decodable {
    case ok(Value)
    case error(EngineError)

    private enum Keys: String, CodingKey { case ok, error }
    private struct Failure: Decodable {
        let code, message: String
        let leftFiles: [LeftFile]?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        if let failure = try container.decodeIfPresent(Failure.self, forKey: .error) {
            self = .error(EngineError(code: failure.code, message: failure.message, leftFiles: failure.leftFiles ?? []))
        } else {
            self = .ok(try container.decode(Value.self, forKey: .ok))
        }
    }
}

/// Blocks until the work is done.
private func call<Request: Encodable, Value: Decodable>(
    _ operation: String, _ request: Request, _ job: EngineJob, _ callbacks: Callbacks = Callbacks()
) throws -> Value {
    guard let handle = job.handle, let json = try? JSONEncoder().encode(request) else {
        throw EngineError(code: "internal", message: "the request could not be made")
    }
    let onProgress: rr_progress_cb = { context, event in
        guard let context else { return }
        let callbacks = Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue()
        // One that can't be read is left out. It is only for display.
        if let event = try? JSONDecoder().decode(ProgressEvent.self, from: Data(bytes: event, count: strlen(event))) {
            callbacks.progress?(event)
        }
    }
    let onConflict: rr_conflict_cb = { context, path in
        guard let context else { return RR_CONFLICT_SKIP }
        let callbacks = Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue()
        switch callbacks.conflict?(URL(exactPath: String(cString: path))) {
        case .replace: return RR_CONFLICT_REPLACE
        case .keepBoth: return RR_CONFLICT_KEEP_BOTH
        case .skip, nil: return RR_CONFLICT_SKIP
        }
    }
    let onReplace: rr_replace_cb = { context, path in
        guard let context else { return false }
        let callbacks = Unmanaged<Callbacks>.fromOpaque(context).takeUnretainedValue()
        return callbacks.replace?(URL(exactPath: String(cString: path))) ?? false
    }
    // Both must live until the call has returned.
    let reply = withExtendedLifetime((job, callbacks)) {
        let reply = rr_call_checked(operation, String(decoding: json, as: UTF8.self), handle,
                                    callbacks.progress == nil ? nil : onProgress,
                                    callbacks.conflict == nil ? nil : onConflict,
                                    callbacks.replace == nil ? nil : onReplace,
                                    Unmanaged.passUnretained(callbacks).toOpaque())
        defer { rr_string_free(reply) }
        return Data(bytes: reply, count: strlen(reply))
    }
    switch try? JSONDecoder().decode(Reply<Value>.self, from: reply) {
    case .ok(let value): return value
    case .error(let error): throw error
    case nil: throw EngineError(code: "internal", message: "the reply of the engine could not be read")
    }
}
