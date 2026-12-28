import FinderShared
import XCTest
@testable import RustyRARKit

/// An engine whose operations are closures. They run on a thread of their own and may block.
final class FakeEngine: ArchiveEngine, @unchecked Sendable {
    struct Call {
        /// Signalled when the call is cancelled.
        let cancelled = Stop()
        var progress: @Sendable (ProgressEvent) -> Void = { _ in }
        var conflict: @Sendable (URL) -> ConflictChoice = { _ in .skip }
        var replace: (@Sendable (URL) -> Bool)?
    }

    var onList: (URL, String?) throws -> ArchiveListing = { path, _ in listing(path) }
    var onListCancelled: () -> Void = {}
    var onExtract: (ExtractRequest, Call) throws -> OperationSummary = { request, _ in summary(request.archivePath) }
    var onCreate: (CreateRequest, Call) throws -> OperationSummary = { request, _ in summary(request.outputPath) }
    var onTest: (URL, String?, Call) throws -> TestSummary = { path, _, _ in tested(path) }
    var onEntry: (String, String?, URL, Call) throws -> ExtractedEntry = { _, _, dir, _ in ExtractedEntry(path: dir) }
    var onChecksum: ([URL], [ChecksumKind], Call) throws -> [FileChecksums] = { _, _, _ in [] }

    let extracted = Shared<[ExtractRequest]>([])
    let created = Shared<[CreateRequest]>([])

    private func run<Value: Sendable>(_ call: Call, _ work: @escaping () throws -> Value) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(with: Result(catching: work)) }
            }
        } onCancel: {
            call.cancelled.signal()
        }
    }

    func list(_ path: URL, password: String?) async throws -> ArchiveListing {
        try await withTaskCancellationHandler {
            try await run(Call()) { try self.onList(path, password) }
        } onCancel: {
            onListCancelled()
        }
    }

    func extract(_ request: ExtractRequest, job: EngineJob, progress: @escaping @Sendable (ProgressEvent) -> Void,
                 conflict: @escaping @Sendable (URL) -> ConflictChoice, replace: (@Sendable (URL) -> Bool)?) async throws -> OperationSummary {
        extracted.change { $0.append(request) }
        let call = Call(progress: progress, conflict: conflict, replace: replace)
        return try await run(call) { try self.onExtract(request, call) }
    }

    func create(_ request: CreateRequest, job: EngineJob,
                progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> OperationSummary {
        created.change { $0.append(request) }
        let call = Call(progress: progress)
        return try await run(call) { try self.onCreate(request, call) }
    }

    func test(_ path: URL, password: String?, job: EngineJob,
              progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> TestSummary {
        let call = Call(progress: progress)
        return try await run(call) { try self.onTest(path, password, call) }
    }

    func extractEntry(_ path: URL, entry: String, password: String?, to dir: URL, job: EngineJob,
                      progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> ExtractedEntry {
        let call = Call(progress: progress)
        return try await run(call) { try self.onEntry(entry, password, dir, call) }
    }

    func checksum(_ paths: [URL], kinds: [ChecksumKind], job: EngineJob,
                  progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> [FileChecksums] {
        let call = Call(progress: progress)
        return try await run(call) { try self.onChecksum(paths, kinds, call) }
    }

    func sevenZDefaults(level: CompressionLevel, totalBytes: UInt64) throws -> SevenZAdvanced {
        throw EngineError(code: "internal", message: "not in the fake")
    }

    func destination(of path: URL, target: ExtractTarget) throws -> URL {
        try RustEngine().destination(of: path, target: target)
    }
}

func listing(_ path: URL, total: UInt64 = 5, bomb: UInt64? = nil, entries: [ArchiveEntry] = []) -> ArchiveListing {
    ArchiveListing(archivePath: path, format: .zip, formatLabel: "ZIP", archiveSize: 5, volumeCount: 1,
                   totalUncompressed: total, totalCompressed: 5, entryCount: 1, folderCount: 0,
                   hasEncryptedEntries: false, entries: entries, zipBombRatio: bomb)
}

func summary(_ output: URL, skipped: [SkippedEntry] = []) -> OperationSummary {
    OperationSummary(outputPath: output, format: .zip, filesProcessed: 1, bytesProcessed: 5, elapsedMs: 1,
                     averageSpeedMbS: 1, volumeCount: 1, skipped: skipped)
}

func tested(_ path: URL) -> TestSummary {
    TestSummary(archivePath: path, format: .zip, filesTested: 1, bytesVerified: 5, elapsedMs: 1, ok: true)
}

let passwordRequired = EngineError(code: "password_required", message: "")
let invalidPassword = EngineError(code: "invalid_password", message: "")
let cancelled = EngineError(code: "cancelled", message: "")

/// Notes the questions and gives the answers of the closures.
@MainActor final class FakePrompter: JobPrompter {
    var asked: [String] = []
    /// The question had the hint about several passwords.
    var hints: [Bool] = []
    var onPassword: (Bool) async -> String? = { _ in nil }
    var onConflict: (URL) async -> (ConflictChoice, Bool) = { _ in (.skip, false) }
    var onDestination: () async -> URL? = { nil }
    /// Those that could not be replaced.
    var needed: [String] = []
    var onLarge: () async -> Bool = { false }
    var warnings: [ExtractWarning] = []

    func password(for archive: URL, _ refused: RefusedPasswords) async -> String? {
        let wrong = refused != .none
        hints.append(refused == .several)
        asked.append(wrong ? "wrong password" : "password")
        return await onPassword(wrong)
    }

    func conflict(_ file: URL, refusal: NeededArchives.Refusal?) async -> (ConflictChoice, applyToAll: Bool) {
        asked.append("conflict \(file.lastPathComponent)")
        if refusal != nil { needed.append(file.lastPathComponent) }
        return await onConflict(file)
    }

    func destination(insteadOf: URL, reason: String) async -> URL? {
        asked.append("destination \(insteadOf.lastPathComponent)")
        XCTAssertFalse(reason.isEmpty)
        return await onDestination()
    }

    func confirmLarge(_ warning: ExtractWarning) async -> Bool {
        asked.append("large")
        warnings.append(warning)
        return await onLarge()
    }
}

extension JobQueue {
    /// Returns when `condition` is true for the jobs.
    func wait(until condition: @escaping ([Job]) -> Bool) async {
        let reached = Signal()
        let watching = $jobs.first(where: condition).sink { _ in reached.set() }
        await reached.wait()
        watching.cancel()
        // `$jobs` tells before the change is there.
        await Task.yield()
    }

    func waitUntilFinished() async {
        await wait { jobs in jobs.allSatisfy(\.state.isFinished) }
    }
}
