import FinderShared
import Foundation

/// Does one job at a time and asks the user what it needs to know.
@MainActor public final class JobQueue: ObservableObject {
    public enum State: Equatable, Sendable {
        case waiting, running, paused
        /// With a text for the user, as in `failed`.
        case done(String)
        case failed(String)
        case cancelled

        public var isFinished: Bool {
            switch self {
            case .waiting, .running, .paused: return false
            case .done, .failed, .cancelled: return true
            }
        }
    }

    /// Older finished jobs are forgotten.
    static let finishedLimit = 100
    /// So many names are tried for a new archive when the engine says that they are taken.
    private static let nameTries = 100

    @Published public private(set) var jobs: [Job] = []
    /// Without one, a job that has a question is cancelled.
    public weak var prompter: JobPrompter?

    private let engine: ArchiveEngine
    private let email: @MainActor (OperationSummary) -> Void
    private let checksums: @MainActor (ChecksumReport) -> Void
    private let freeSpace: @Sendable (URL) -> UInt64?
    private var running: Running?
    /// For the jobs of archive windows that have not ended.
    private var known: [Job.ID: KnownPasswords] = [:]
    /// Those who wait for the end of a job.
    private var watchers: [Job.ID: [CheckedContinuation<State, Never>]] = [:]

    /// The job that has started and not ended.
    @MainActor private final class Running {
        let id: Job.ID
        let engineJob = EngineJob()
        var task: Task<Void, Never>?
        var isCancelled = false
        var dismissQuestion: (() -> Void)?
        var choiceForAll: ConflictChoice?
        /// How many passwords of the user did not work.
        var refused = 0
        let known: KnownPasswords?

        init(_ job: Job, known: KnownPasswords?) {
            id = job.id
            choiceForAll = job.existing
            self.known = known
        }
    }

    /// `email` gets each new archive that is to be emailed, and `checksums` those that are ready.
    public convenience init(engine: ArchiveEngine, email: @escaping @MainActor (OperationSummary) -> Void = { _ in },
                            checksums: @escaping @MainActor (ChecksumReport) -> Void = { _ in }) {
        self.init(engine: engine, email: email, checksums: checksums, freeSpace: { RustyRARKit.freeSpace(at: $0) })
    }

    init(engine: ArchiveEngine, email: @escaping @MainActor (OperationSummary) -> Void,
         checksums: @escaping @MainActor (ChecksumReport) -> Void = { _ in },
         freeSpace: @escaping @Sendable (URL) -> UInt64?) {
        self.engine = engine
        self.email = email
        self.checksums = checksums
        self.freeSpace = freeSpace
    }

    // ---- The queue ----

    /// - Parameters:
    ///   - known: are tried before the user is asked for a password, and learn a new one that works.
    ///   - existing: what to do with all files that exist already. Without it, the user is asked.
    @discardableResult
    public func add(_ work: JobWork, known passwords: KnownPasswords? = nil, existing: ConflictChoice? = nil) -> Job.ID {
        let job = Job(work: work, existing: existing)
        known[job.id] = passwords
        jobs.append(job)
        startNext()
        return job.id
    }

    /// The paths that new archives will have when their jobs are done.
    public var plannedArchives: Set<String> {
        Set(jobs.lazy.filter { !$0.state.isFinished }.compactMap { job in
            if case .create(let request, _) = job.work { return request.outputPath.exactPath }
            return nil
        })
    }

    /// Only a job that runs can be paused.
    public func pause(_ id: Job.ID) { setPaused(id, true) }
    public func resume(_ id: Job.ID) { setPaused(id, false) }

    private func setPaused(_ id: Job.ID, _ paused: Bool) {
        guard let running, running.id == id, !running.isCancelled else { return }
        running.engineJob.setPaused(paused)
        change(id) { $0.state = paused ? .paused : .running }
    }

    /// A job that runs is `cancelled` only when the engine has ended and cleaned up.
    public func cancel(_ id: Job.ID) {
        if let running, running.id == id {
            cancel(running)
        } else {
            guard jobs.contains(where: { $0.id == id && $0.state == .waiting }) else { return }
            finish(id, .cancelled)
        }
    }

    /// Returns when the engine has really ended.
    public func cancelAll() async {
        // Again if a job was added in the meantime.
        while true {
            cancelWaiting()
            guard let running else { return }
            cancel(running)
            await running.task?.value
        }
    }

    /// How the job ends. `cancelled` if the queue does not know it any more.
    public func end(of id: Job.ID) async -> State {
        guard let job = jobs.last(where: { $0.id == id }) else { return .cancelled }
        guard !job.state.isFinished else { return job.state }
        return await withCheckedContinuation { watchers[id, default: []].append($0) }
    }

    private func tellWatchers(of id: Job.ID, _ state: State) {
        watchers.removeValue(forKey: id)?.forEach { $0.resume(returning: state) }
    }

    /// All in one change, as there can be thousands.
    private func cancelWaiting() {
        let waiting = jobs.filter { $0.state == .waiting }.map(\.id)
        defer { waiting.forEach { tellWatchers(of: $0, .cancelled) } }
        guard !waiting.isEmpty else { return }
        waiting.forEach { known[$0] = nil }
        jobs = jobs.map { job in
            guard job.state == .waiting else { return job }
            var job = job
            job.work.forgetPassword()
            job.state = .cancelled
            return job
        }
        forgetOld()
    }

    private func cancel(_ running: Running) {
        running.isCancelled = true
        // First the engine, so that it knows when the question returns.
        running.engineJob.cancel()
        running.task?.cancel()
        running.dismissQuestion?()
    }

    private func change(_ id: Job.ID, _ change: (inout Job) -> Void) {
        if let index = jobs.lastIndex(where: { $0.id == id }) { change(&jobs[index]) }
    }

    private func finish(_ id: Job.ID, _ state: State, _ result: JobResult? = nil) {
        known[id] = nil
        change(id) { job in
            job.work.forgetPassword()
            job.result = result
            job.skipped = result?.summary?.skipped ?? []
            job.state = state
        }
        tellWatchers(of: id, state)
        forgetOld()
    }

    private func forgetOld() {
        var extra = jobs.filter(\.state.isFinished).count - Self.finishedLimit
        guard extra > 0 else { return }
        jobs.removeAll { job in
            guard extra > 0, job.state.isFinished else { return false }
            extra -= 1
            return true
        }
    }

    private func startNext() {
        guard running == nil, let index = jobs.firstIndex(where: { $0.state == .waiting }) else { return }
        jobs[index].state = .running
        let next = Running(jobs[index], known: known[jobs[index].id])
        let work = jobs[index].work
        running = next
        next.task = Task { await run(work, next) }
    }

    private func run(_ work: JobWork, _ running: Running) async {
        do {
            let result = try await perform(work, running)
            finish(running.id, .done(result.userText), result)
            if case .create(_, thenEmail: true) = work, let summary = result.summary { email(summary) }
            if case .checksums(let report) = result { checksums(report) }
        } catch {
            finish(running.id, Self.state(after: error, isCancelled: running.isCancelled))
        }
        self.running = nil
        startNext()
    }

    static func state(after error: Error, isCancelled: Bool) -> State {
        // The user must know where the file is, also after a cancel.
        if error is NotPutBack { return .failed(error.localizedDescription) }
        let isCancelled = isCancelled || error is CancellationError || (error as? EngineError)?.code == "cancelled"
        return isCancelled ? .cancelled : .failed(error.localizedDescription)
    }

    // ---- The work ----

    private func perform(_ work: JobWork, _ running: Running) async throws -> JobResult {
        let id = running.id
        let progress: @Sendable (ProgressEvent) -> Void = { [weak self] event in
            // In order, unlike new tasks.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.show(event, id) }
            }
        }
        switch work {
        case .extract(let request):
            try await check([request.archivePath], running)
            return .extracted(try await extract(request, running, progress))
        case .create(let request, let thenEmail):
            try await check(request.inputs, running)
            return .created(try await create(request, thenEmail, running, progress))
        case .deliver(let request):
            try await check([request.archivePath], running)
            return .extracted(try await deliver(request, running, progress))
        case .test(let archive):
            try await check([archive], running)
            var password: String?
            let summary = try await withPassword(&password, archive, running) { [engine] password in
                try await engine.test(archive, password: password, job: running.engineJob, progress: progress)
            }
            guard summary.ok else { throw EngineError(code: "damaged", message: "") }
            return .tested(summary)
        case .checksum(let files, let kinds):
            // A file that is missing or can't be read is in the report.
            return .checksums(try await RustyRARKit.checksums(of: files, kinds, engine, running.engineJob, progress))
        }
    }

    private func show(_ event: ProgressEvent, _ id: Job.ID) {
        guard running?.id == id else { return }
        change(id) { $0.progress = event }
    }

    private func check(_ files: [URL], _ running: Running) async throws {
        if let missing = try await onDisk({ firstMissing(of: files) }) { throw JobFailure(text: missingText(missing)) }
        try stopIfCancelled(running)
    }

    private func stopIfCancelled(_ running: Running) throws {
        if running.isCancelled { throw CancellationError() }
    }

    private func extract(_ request: ExtractRequest, _ running: Running,
                         _ progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> OperationSummary {
        var request = request
        let archive = request.archivePath
        let listing = try await withPassword(&request.password, archive, running) { [engine] password in
            try await engine.list(archive, password: password)
        }
        try stopIfCancelled(running)

        let destination = try engine.destination(of: archive, target: request.target)
        let folder = try await writableFolder(destination, running) { [target = request.target] chosen in
            target == .toFolder ? chosen.appending(exactName: destination.lastPathComponent) : chosen
        }
        if folder != destination { request.target = .custom(folder) }

        // Not on the main thread, as there can be very many entries.
        let need = try await onDisk { [selected = request.selectedEntries] in SpaceNeed(listing, selected: selected) }
        try await confirm(need, in: folder, running)

        let overwrite = request.overwrite
        let conflict: @Sendable (URL) -> ConflictChoice = { [weak self] file in
            if overwrite { return .replace }
            // The engine's thread waits here. `cancel` ends the question, so this always returns.
            let answer = Answer()
            Task { @MainActor in
                answer.choice = await self?.choice(for: file, running) ?? .skip
                answer.given.signal()
            }
            answer.given.wait()
            return answer.choice
        }
        // Files that are not encrypted say nothing about a password.
        return try await withPassword(&request.password, archive, running, provesFirst: listing.hasEncryptedEntries) { [engine, request] password in
            var request = request
            request.password = password
            return try await engine.extract(request, job: running.engineJob, progress: progress, conflict: conflict)
        }
    }

    /// Extracts into a hidden folder beside the destination, and moves the result there only when all of
    /// it is ready and the user has answered all questions. So nothing is left behind before that.
    private func deliver(_ request: DeliverRequest, _ running: Running,
                         _ progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> OperationSummary {
        var password: String?
        let folder = request.destination.deletingLastPathComponent()
        try await confirm(request, in: folder, running)
        let staging = try await onDisk { try Staging(in: folder) }
        do {
            try stopIfCancelled(running)
            var summary = try await withPassword(&password, request.archivePath, running) { [engine] password in
                let extraction = ExtractRequest(archivePath: request.archivePath, target: .custom(staging.url),
                                                password: password, selectedEntries: [request.entry])
                return try await engine.extract(extraction, job: running.engineJob, progress: progress, conflict: { _ in .keepBoth })
            }
            try stopIfCancelled(running)
            let source = staging.url.appending(exactName: request.entry)
            if try await onDisk({ firstMissing(of: [source]) }) != nil {
                throw JobFailure(text: summary.skipped.first?.reason ?? L("Something went wrong."))
            }
            guard try await onDisk({ try isKind(request.kind, source) }) else { throw JobFailure(text: anotherKindText) }

            var moves: [Move] = [], open = [(source, request.destination)]
            while let (from, to) = open.popLast() {
                switch try await onDisk({ try meeting(of: from, with: to) }) {
                case .free: moves.append(Move(from: from, to: to, kind: .new))
                case .folders(let names):
                    open += names.map { (from.appending(exactName: $0), to.appending(exactName: $0)) }
                case .folderOnFile:
                    let reason = fill(L("\"%@\" exists and is not a folder."), singleLine(to.lastPathComponent))
                    if to == request.destination { throw JobFailure(text: reason) }
                    summary.skipped.append(SkippedEntry(path: String(from.exactPath.dropFirst(staging.url.exactPath.count + 1)),
                                                        reason: reason))
                case .taken(let byFolder):
                    // As in an extraction: a file never replaces a folder.
                    switch await choice(for: to, running) {
                    case .replace where !byFolder: moves.append(Move(from: from, to: to, kind: .replace))
                    case .replace, .keepBoth: moves.append(Move(from: from, to: to, kind: .keepBoth))
                    case .skip:
                        if to == request.destination { throw CancellationError() }
                        summary.skipped.append(SkippedEntry(path: String(from.exactPath.dropFirst(staging.url.exactPath.count + 1)),
                                                            reason: L("a file with this name already exists")))
                    }
                }
                try stopIfCancelled(running)
            }
            let placed = try await onDisk { [moves] in try carryOut(moves) }
            summary.outputPath = placed.count == 1 && moves[0].from == source ? placed[0] : request.destination
            try await onDisk { staging.remove() }
            return summary
        } catch {
            // A file of the user can be in it.
            if !(error is NotPutBack) { try await onDisk { staging.remove() } }
            throw error
        }
    }

    private func create(_ request: CreateRequest, _ thenEmail: Bool, _ running: Running,
                        _ progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> OperationSummary {
        var request = request
        let name = request.outputPath.lastPathComponent
        let folder = try await writableFolder(request.outputPath.deletingLastPathComponent(), running) { $0 }
        let split = request.volumeSize != nil
        let newFolders = try await onDisk { try NewFolders(folder, isPrivate: thenEmail) }
        do {
            request.overwrite = false
            var taken: Set<String> = []
            while true {
                request.outputPath = try await onDisk { [taken] in
                    freeOutput(folder.appending(exactName: name), split: split, taken: taken)
                }
                try stopIfCancelled(running)
                // The name that it really gets.
                change(running.id) { $0.work = .create(request, thenEmail: thenEmail) }
                do {
                    let summary = try await engine.create(request, job: running.engineJob, progress: progress)
                    // Too late to stop it, but nobody will send it or look for it in a temporary folder.
                    if thenEmail, running.isCancelled {
                        try await onDisk { deleteArchive(summary, split: split) }
                        throw CancellationError()
                    }
                    return summary
                } catch let error as EngineError where error.code == "already_exists" {
                    // Taken in the meantime.
                    taken.insert(request.outputPath.exactPath)
                    if taken.count >= Self.nameTries { throw error }
                }
            }
        } catch {
            try await onDisk { newFolders.remove() }
            throw error
        }
    }

    /// The folder itself, or what `resolve` makes of the one that the user chooses instead.
    private func writableFolder(_ folder: URL, _ running: Running, _ resolve: (URL) -> URL) async throws -> URL {
        var folder = folder
        while let reason = try await onDisk({ [folder] in problem(withFolder: folder) }) {
            guard let chosen = try await ask(running, { [folder] in await $0.destination(insteadOf: folder, reason: reason) })
            else { throw CancellationError() }
            folder = resolve(chosen)
        }
        try stopIfCancelled(running)
        return folder
    }

    /// Asks first if there is a reason to.
    private func confirm(_ need: SpaceNeed, in folder: URL, _ running: Running) async throws {
        let free = try await onDisk { [freeSpace] in freeSpace(folder) }
        try stopIfCancelled(running)
        guard let warning = need.warning(free: free) else { return }
        guard try await ask(running, { await $0.confirmLarge(warning) }) else { throw CancellationError() }
    }

    /// The first item of a drag asks for all of them.
    private func confirm(_ request: DeliverRequest, in folder: URL, _ running: Running) async throws {
        guard let drag = request.drag else {
            return try await confirm(SpaceNeed(request.size, zipBombRatio: request.zipBombRatio), in: folder, running)
        }
        let free = try await onDisk { [freeSpace] in freeSpace(folder) }
        try stopIfCancelled(running)
        if drag.answer == nil {
            let warning = SpaceNeed(drag.size, zipBombRatio: request.zipBombRatio).warning(free: free)
            // Without an answer, because the job was cancelled, the next one asks.
            let isAllowed = warning == nil ? true : try await ask(running) { await $0.confirmLarge(warning!) }
            drag.answer = isAllowed ? .yes(warning) : .no
        } else if case .yes(let warning) = drag.answer, let free, request.size.known > free {
            // Something else has filled the disk since. The user may have agreed to exactly that.
            if case .lowSpace = warning { return }
            guard try await ask(running, { await $0.confirmLarge(.lowSpace(needed: request.size.known, free: free)) })
            else { throw CancellationError() }
        }
        if drag.answer == .no { throw CancellationError() }
    }

    // ---- Questions ----

    /// Does `work`. Tries the known passwords, and then asks until one is right or the user gives up.
    /// - Parameter provesFirst: whether the password that came with the request must be right if `work` succeeds.
    ///   Most archives can be listed with any.
    private func withPassword<Value>(_ password: inout String?, _ archive: URL, _ running: Running, provesFirst: Bool = false,
                                     _ work: (String?) async throws -> Value) async throws -> Value {
        var tried: Set<String> = []
        // Entered together with the request, or for an earlier step.
        var isAnswer = password.map { !(running.known?.all.contains($0) ?? false) } ?? false
        var isProven = provesFirst
        if password == nil { password = running.known?.all.first }
        while true {
            do {
                let value = try await work(password)
                if isAnswer, isProven, let password { running.known?.remember(password) }
                return value
            } catch let error as EngineError where isAboutPassword(error) {
                if let password { tried.insert(password) }
                if let next = running.known?.all.first(where: { !tried.contains($0) }) {
                    password = next
                    isAnswer = false
                    continue
                }
                // The user did not enter a known one now, so nothing is said about it.
                let isKnown = !isAnswer && password.map { running.known?.all.contains($0) ?? false } ?? false
                let wrong = error.code == "invalid_password" && !isKnown
                if wrong { running.refused += 1 }
                let refused: RefusedPasswords = !wrong ? .none : running.refused < 2 ? .one : .several
                guard let answer = try await ask(running, { await $0.password(for: archive, refused) })
                else { throw CancellationError() }
                password = answer
                isAnswer = true
                isProven = true
            }
        }
    }

    private func choice(for file: URL, _ running: Running) async -> ConflictChoice {
        if let choice = running.choiceForAll { return choice }
        guard let (choice, applyToAll) = try? await ask(running, { await $0.conflict(file) }) else {
            // Nobody answered, so nothing may be left out silently.
            cancel(running)
            return .skip
        }
        if applyToAll { running.choiceForAll = choice }
        return choice
    }

    /// Asks the user. Throws `CancellationError` as soon as the job is cancelled, even if the
    /// prompter never returns.
    private func ask<Value>(_ running: Running, _ question: @escaping @MainActor (JobPrompter) async -> Value) async throws -> Value {
        guard let prompter, !running.isCancelled else { throw CancellationError() }
        defer { running.dismissQuestion = nil }
        return try await withCheckedThrowingContinuation { continuation in
            // All of this is on the main actor, so only one of the two can be first.
            var open: CheckedContinuation<Value, Error>? = continuation
            let asking = Task { @MainActor in
                let answer = await question(prompter)
                open?.resume(returning: answer)
                open = nil
            }
            running.dismissQuestion = {
                asking.cancel()
                open?.resume(throwing: CancellationError())
                open = nil
            }
        }
    }
}

/// What an extraction takes on the disk, as far as the archive tells.
struct SpaceNeed: Sendable {
    /// Extracting more than this is confirmed first.
    private static let large: UInt64 = 10_000_000_000
    /// Only the sizes that are known. More may be needed, and then nobody can say how much.
    var bytes: UInt64
    var zipBombRatio: UInt64?

    /// For a part of an archive. The ratio is about all of it, and counts only for as much as the engine warns
    /// from, or if a size is not known.
    init(_ size: TotalSize, zipBombRatio: UInt64?) {
        bytes = size.known
        self.zipBombRatio = size.isComplete && size.known < 100 << 20 ? nil : zipBombRatio
    }

    init(_ listing: ArchiveListing, selected: [String]) {
        let chosen = Set(selected)
        var total = TotalSize()
        if chosen.isEmpty, !listing.hasUnknownSizes {
            total.known = listing.totalUncompressed
        } else {
            for entry in listing.entries where !entry.isDir && (chosen.isEmpty || Self.isSelected(entry.path, chosen)) {
                total.add(TotalSize(known: entry.knownSize ?? 0, isComplete: entry.knownSize != nil))
            }
        }
        self.init(total, zipBombRatio: listing.zipBombRatio)
        if chosen.isEmpty { zipBombRatio = listing.zipBombRatio }
    }

    /// Whether the entry or a folder that it is in was selected.
    private static func isSelected(_ path: String, _ selected: Set<String>) -> Bool {
        var path = Substring(path)
        while !selected.contains(String(path)) {
            guard let slash = path.lastIndex(of: "/") else { return false }
            path = path[..<slash]
        }
        return true
    }

    func warning(free: UInt64?) -> ExtractWarning? {
        if let zipBombRatio { return .zipBomb(ratio: zipBombRatio) }
        if let free, bytes > free { return .lowSpace(needed: bytes, free: free) }
        return bytes > Self.large ? .large(bytes: bytes) : nil
    }
}

/// Carries an answer from the main actor to a thread that waits for it.
private final class Answer: @unchecked Sendable {
    let given = DispatchSemaphore(value: 0)
    /// Written before `given` is signalled, and read after.
    var choice = ConflictChoice.skip
}

/// A problem that is not from the engine, with the text for the user.
private struct JobFailure: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

extension JobResult {
    var summary: OperationSummary? {
        switch self {
        case .extracted(let summary), .created(let summary): return summary
        case .tested, .checksums: return nil
        }
    }

    var userText: String {
        let text: String
        switch self {
        case .extracted(let summary): text = fill(L("Extracted to \"%@\"."), summary.outputPath.lastPathComponent)
        case .created(let summary):
            text = summary.volumeCount > 1 ? fill(L("Created \"%@\" and the other files of this archive, %@ in all."),
                                                  summary.outputPath.lastPathComponent, summary.volumeCount.formatted())
                : fill(L("Created \"%@\"."), summary.outputPath.lastPathComponent)
        case .tested: text = L("No problems were found.")
        case .checksums(let report):
            let count = report.failures
            text = count == 0 ? L("The checksums are ready.") : count == 1 ? L("1 item could not be read. The others are ready.")
                : fill(L("%@ items could not be read. The others are ready."), count.formatted())
        }
        switch summary?.skipped.count ?? 0 {
        case 0: return text
        case 1: return text + " " + L("1 item was skipped or changed.")
        case let count: return text + " " + fill(L("%@ items were skipped or changed."), "\(count)")
        }
    }
}
