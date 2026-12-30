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
    private let extracted: @MainActor ([Job.Place]) -> Void
    private let freeSpace: @Sendable (URL) -> UInt64?
    /// What no extraction replaces. Windows add theirs.
    public let needed: NeededArchives
    private var running: Running?
    /// For the jobs of archive windows that have not ended.
    private var known: [Job.ID: KnownPasswords] = [:]
    /// The archives of the jobs that have not ended, as they were when the job was added.
    private(set) var arrivals: [Job.ID: Arrival] = [:]
    /// Waiting jobs that can't start yet, because an extraction may just be replacing an archive of theirs. The jobs
    /// behind them can. They wait only for that extraction, which runs already and never waits for a job.
    private var postponed: [Job.ID: Task<Void, Never>] = [:]
    /// Jobs that found another archive than they were added for. With their passwords, as an archive that is made
    /// without one would not be encrypted. Until the user tries again or closes the window.
    private var retries: [Job.ID: Retry] = [:]
    /// Jobs that left a file of the user somewhere else, until the user has seen it.
    private var untold: Set<Job.ID> = []
    /// Finished jobs with something to read, until the progress window has taken them.
    private var unseen: Set<Job.ID> = []
    /// The extractions that have not all ended, by their request.
    private var extractions: [UUID: Extractions] = [:]
    /// Those who wait for the end of a job.
    private var watchers: [Job.ID: [CheckedContinuation<State, Never>]] = [:]

    private struct Retry {
        let work: JobWork
        let known: KnownPasswords?
        let existing: ConflictChoice?
    }

    private struct Extractions {
        var open: Int
        var places: [Job.Place] = []
        /// Something failed or was left out, and the progress window tells it.
        var hasProblem = false
    }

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
        /// Files that the user wanted to replace, and that are still needed.
        var kept: [Replacements.Kept] = []
        /// Files of the user that the engine could not put back, from all attempts.
        var left: [LeftFile] = []
        /// While this is not 0, stopping in the middle would leave something behind. Otherwise it only looks and reads.
        var writes = 0
        let hasEnded = Gate()
        let known: KnownPasswords?
        let arrival: Arrival?

        init(_ job: Job, known: KnownPasswords?, arrival: Arrival?) {
            id = job.id
            choiceForAll = job.existing
            self.known = known
            self.arrival = arrival
        }
    }

    /// - Parameters:
    ///   - email: gets each new archive that is to be emailed.
    ///   - checksums: gets those that are ready.
    ///   - extracted: gets what one request has extracted into folders, when all of it has ended and there is no
    ///     message to read: as much as one window of Finder can show.
    public convenience init(engine: ArchiveEngine, email: @escaping @MainActor (OperationSummary) -> Void = { _ in },
                            checksums: @escaping @MainActor (ChecksumReport) -> Void = { _ in },
                            extracted: @escaping @MainActor ([Job.Place]) -> Void = { _ in }) {
        self.init(engine: engine, email: email, checksums: checksums, extracted: extracted, freeSpace: { RustyRARKit.freeSpace(at: $0) })
    }

    init(engine: ArchiveEngine, email: @escaping @MainActor (OperationSummary) -> Void,
         checksums: @escaping @MainActor (ChecksumReport) -> Void = { _ in },
         extracted: @escaping @MainActor ([Job.Place]) -> Void = { _ in },
         freeSpace: @escaping @Sendable (URL) -> UInt64?, needed: NeededArchives = NeededArchives()) {
        self.engine = engine
        self.needed = needed
        self.email = email
        self.checksums = checksums
        self.extracted = extracted
        self.freeSpace = freeSpace
    }

    // ---- The queue ----

    /// - Parameters:
    ///   - known: are tried before the user is asked for a password, and learn a new one that works.
    ///   - existing: what to do with all files that exist already. Without it, the user is asked.
    @discardableResult
    public func add(_ work: JobWork, known passwords: KnownPasswords? = nil, existing: ConflictChoice? = nil) -> Job.ID {
        add(work, passwords, existing, request: UUID(), of: 1)
    }

    /// Several archives that the user extracts together.
    public func add(_ works: [JobWork], existing: ConflictChoice? = nil) {
        let request = UUID()
        works.forEach { add($0, nil, existing, request: request, of: works.count) }
    }

    @discardableResult
    private func add(_ work: JobWork, _ passwords: KnownPasswords?, _ existing: ConflictChoice?, request: UUID, of count: Int) -> Job.ID {
        let job = Job(work: work, existing: existing, request: request)
        if case .extract = work, extractions[request] == nil { extractions[request] = Extractions(open: count) }
        known[job.id] = passwords
        let id = job.id, arrival = needed.hold(id, work.archives)
        arrivals[id] = arrival
        if arrival.mayHaveToWait {
            postponed[id] = Task { [weak self] in
                // Cancelled together with the job.
                if (try? await arrival.untilFree()) != nil { self?.canStart(id) }
            }
        }
        jobs.append(job)
        startNext()
        return id
    }

    private func canStart(_ id: Job.ID) {
        // It may have been cancelled.
        if postponed.removeValue(forKey: id) != nil { startNext() }
    }

    /// Adds jobs again whose archives have changed, for the files that are there now.
    public func tryAgain(_ ids: [Job.ID]) {
        let ids = ids.filter { retries[$0] != nil }
        let again = ids.compactMap { retries.removeValue(forKey: $0) }
        unseen.subtract(ids)
        jobs.removeAll { ids.contains($0.id) }
        let request = UUID(), count = again.filter { if case .extract = $0.work { return true } else { return false } }.count
        again.forEach { add($0.work, $0.known, $0.existing, request: request, of: count) }
    }

    /// The user has seen how these ended, and will not try them again. `jobs` stays as it is, because the progress window is
    /// just closing, and news would keep it.
    public func wasSeen(_ ids: [Job.ID]) {
        ids.forEach { retries[$0] = nil }
        untold.subtract(ids)
    }

    /// The progress window has its own copies of these now, so they can be forgotten.
    public func wasTaken(_ jobs: [Job]) { unseen.subtract(jobs.lazy.filter(\.state.isFinished).map(\.id)) }

    /// False if a job left a file of the user somewhere else, and the user may not have seen that.
    public var isAllTold: Bool { untold.isEmpty }

    /// The user is told now, instead of quitting.
    public func tell() { untold = [] }

    /// The paths that new archives will have when their jobs are done.
    public var plannedArchives: Set<String> {
        Set(jobs.lazy.filter { !$0.state.isFinished }.compactMap { job in
            if case .create(let request, _) = job.work { return request.outputPath.exactPath }
            return nil
        })
    }

    /// The archive of a finished job has another place now.
    public func moved(_ old: URL, to new: URL) {
        for index in jobs.indices {
            guard case .created(var summary)? = jobs[index].result, summary.outputPath == old else { continue }
            summary.outputPath = new
            jobs[index].result = .created(summary)
        }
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
    public func cancelAll() async { await cancelAll(limit: nil) }

    /// The same before the app ends. Whether it can: not if the user must be told where a file is, once. A disk that does
    /// not answer must not keep the app, so a job that only looks and reads gets no longer than `limit`. One that writes gets
    /// its time, because it removes what is not finished, and puts files of the user back.
    public func cancelToQuit(limit: Duration = .seconds(10)) async -> Bool {
        await cancelAll(limit: limit)
        defer { tell() }
        return isAllTold
    }

    private func cancelAll(limit: Duration?) async {
        // Again if a job was added in the meantime.
        while true {
            // The user, who perhaps quits, wants to see none of it.
            extractions = [:]
            cancelWaiting()
            guard let running else { return }
            cancel(running)
            guard let limit else {
                await running.task?.value
                continue
            }
            while await !running.hasEnded.wait(atMost: limit) { if running.writes == 0 { return } }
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
        waiting.forEach(letGo)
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

    /// The job needs nothing any more.
    private func letGo(_ id: Job.ID) {
        known[id] = nil
        arrivals[id] = nil
        postponed.removeValue(forKey: id)?.cancel()
        needed.release(id)
    }

    private func finish(_ id: Job.ID, _ state: State, _ result: JobResult? = nil, left: [LeftFile] = []) {
        letGo(id)
        change(id) { job in
            job.work.forgetPassword()
            job.leftFiles = left
            job.canTryAgain = retries[id] != nil
            job.result = result
            job.skipped = result?.skipped ?? []
            job.state = state
            if job.mustBeRead { unseen.insert(id) }
        }
        tellWatchers(of: id, state)
        noteExtraction(id)
        forgetOld()
    }

    private func noteExtraction(_ id: Job.ID) {
        guard let job = jobs.last(where: { $0.id == id }), var all = extractions.removeValue(forKey: job.request) else { return }
        all.open -= 1
        if job.isProblem { all.hasProblem = true }
        if let place = job.place { all.places.append(place) }
        if all.open > 0 {
            extractions[job.request] = all
        } else if !all.hasProblem, !all.places.isEmpty {
            extracted(inOneWindow(all.places))
        }
    }

    private func forgetOld() {
        var extra = jobs.filter(\.state.isFinished).count - Self.finishedLimit
        guard extra > 0 else { return }
        // Not what the user still has to be told, or can try again.
        let needed = unseen.union(untold).union(retries.keys)
        jobs.removeAll { job in
            guard extra > 0, job.state.isFinished, !needed.contains(job.id) else { return false }
            extra -= 1
            return true
        }
    }

    private func startNext() {
        guard running == nil, let index = jobs.firstIndex(where: { $0.state == .waiting && postponed[$0.id] == nil }) else { return }
        jobs[index].state = .running
        let next = Running(jobs[index], known: known[jobs[index].id], arrival: arrivals[jobs[index].id])
        let work = jobs[index].work
        running = next
        next.task = Task { await run(work, next) }
    }

    private func run(_ work: JobWork, _ running: Running) async {
        do {
            let result = try await perform(work, running)
            if !running.left.isEmpty { untold.insert(running.id) }
            finish(running.id, .done(result.userText), result, left: running.left)
            if case .create(_, thenEmail: true) = work, let summary = result.summary { email(summary) }
            if case .checksums(let report) = result { checksums(report) }
        } catch {
            if !running.left.isEmpty || error is NotPutBack { untold.insert(running.id) }
            let state = Self.state(after: error, isCancelled: running.isCancelled)
            if error is ArchiveChanged, state != .cancelled, let job = jobs.last(where: { $0.id == running.id }) {
                retries[job.id] = Retry(work: job.work, known: running.known, existing: job.existing)
            }
            finish(running.id, state, left: running.left)
        }
        self.running = nil
        startNext()
        running.hasEnded.open()
    }

    /// Does what must not be stopped in the middle, not even to quit.
    private func writing<Value>(_ running: Running, _ work: () async throws -> Value) async rethrows -> Value {
        running.writes += 1
        defer { running.writes -= 1 }
        return try await work()
    }

    static func state(after error: Error, isCancelled: Bool) -> State {
        // The user must know where the file is, also after a cancel.
        if error is NotPutBack { return .failed(error.localizedDescription) }
        let isCancelled = isCancelled || error is CancellationError || (error as? EngineError)?.code == "cancelled"
        return isCancelled ? .cancelled : .failed(error.localizedDescription)
    }

    // ---- The work ----

    private func perform(_ work: JobWork, _ running: Running) async throws -> JobResult {
        try await checkArrival(running)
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
            return .created(try await writing(running) { try await create(request, thenEmail, running, progress) })
        case .deliver(let request):
            try await check([request.archivePath], running)
            return .extracted(try await deliver(request, running, progress))
        case .test(let archive):
            try await check([archive], running)
            var password: String?
            var summary = try await withPassword(&password, archive, running) { [engine] password in
                try await engine.test(archive, password: password, job: running.engineJob, progress: progress)
            }
            guard summary.ok else { throw EngineError(code: "damaged", message: "") }
            // An engine that does not tell what it has left out of a disk image says it in the listing.
            if summary.skipped == nil, summary.format == .iso {
                summary.skipped = try await engine.list(archive, password: password).unreadParts
                    .map { SkippedEntry(path: archive.lastPathComponent, reason: $0.testText) }
            }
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

    /// The archives must still be the files that the user meant. From here on, no extraction replaces them.
    private func checkArrival(_ running: Running) async throws {
        guard let arrival = running.arrival else { return }
        try await arrival.untilFree()
        if let change = try await lookOnDisk({ arrival.changed() }) { throw ArchiveChanged(change: change) }
        try stopIfCancelled(running)
    }

    private func check(_ files: [URL], _ running: Running) async throws {
        if let missing = try await lookOnDisk({ firstMissing(of: files) }) { throw JobFailure(text: missingText(missing)) }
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

        let usual = try engine.destination(of: archive, target: request.target)
        let destination = request.target == .toFolder ? try engine.ownFolder(of: archive) : usual
        let ownFolder = request.target == .toFolder ? destination.lastPathComponent : request.ownFolder
        let folder = try await writableFolder(destination, running) { chosen in ownFolder.map { chosen.appending(exactName: $0) } ?? chosen }
        if folder != usual { request.target = .custom(folder) }

        // Not on the main thread, as there can be very many entries.
        let need = try await onDisk { [selected = request.selectedEntries] in SpaceNeed(listing, selected: selected) }
        try await confirm(need, in: folder, running)

        // Files that are not encrypted say nothing about a password.
        let encrypted = try await onDisk { [selected = Set(request.selectedEntries)] in
            listing.entries.filter { $0.encrypted && !$0.isDir && (selected.isEmpty || isSelected($0.path, selected)) }.map(\.path)
        }
        let proves: (OperationSummary) -> Bool = { summary in
            let skipped = Set(summary.skipped.map(\.path))
            return encrypted.contains { !skipped.contains($0) }
        }
        if request.overwrite { running.choiceForAll = .replace }
        let overwrite = request.overwrite
        let replacements = Replacements(needed)
        let conflict: @Sendable (URL) -> ConflictChoice = { [weak self, needed] file in
            replacements.end()
            let refusal = needed.refusal(of: file)
            if overwrite, refusal == nil { return .replace }
            // The engine's thread waits here. `cancel` ends the question, so this always returns.
            let answer = Answer()
            Task { @MainActor in
                answer.choice = await self?.choice(for: file, refusal, running) ?? .skip
                answer.given.signal()
            }
            answer.given.wait()
            return answer.choice
        }
        var summary = try await withPassword(&request.password, archive, running, proves: proves) { [engine, request] password in
            var request = request
            request.password = password
            // It begins anew after a wrong password.
            running.kept = []
            replacements.forgetKept()
            // Also after an error or a cancel.
            defer { replacements.end() }
            do {
                return try await writing(running) {
                    try await engine.extract(request, job: running.engineJob, progress: progress, conflict: conflict,
                                             replace: { replacements.mayReplace($0) })
                }
            } catch let error as EngineError {
                // Also if the user is asked for another password now, and the next attempt works.
                running.left += error.leftFiles
                throw error
            }
        }
        for kept in replacements.kept { keep(kept, running) }
        let start = folder.exactPath.hasSuffix("/") ? folder.exactPath : folder.exactPath + "/"
        summary.skipped += running.kept.map { file, reason in
            let path = file.exactPath
            return SkippedEntry(path: path.hasPrefix(start) ? String(path.dropFirst(start.count)) : file.lastPathComponent, reason: reason.text)
        }
        return summary
    }

    /// Extracts into a hidden folder beside the destination, and moves the result there only when all of
    /// it is ready and the user has answered all questions. So nothing is left behind before that.
    private func deliver(_ request: DeliverRequest, _ running: Running,
                         _ progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> OperationSummary {
        var password: String?
        let folder = request.destination.deletingLastPathComponent()
        try await confirm(request, in: folder, running)
        let staging = try await writing(running) { try await onDisk { try Staging(in: folder) } }
        do {
            try stopIfCancelled(running)
            var summary = try await withPassword(&password, request.archivePath, running) { [engine] password in
                let extraction = ExtractRequest(archivePath: request.archivePath, target: .custom(staging.url),
                                                password: password, selectedEntries: [request.entry])
                return try await writing(running) {
                    try await engine.extract(extraction, job: running.engineJob, progress: progress, conflict: { _ in .keepBoth })
                }
            }
            try stopIfCancelled(running)
            let source = staging.url.appending(exactName: request.entry)
            if try await lookOnDisk({ firstMissing(of: [source]) }) != nil {
                throw JobFailure(text: (summary.skipped.first { !$0.isAbout(request.archivePath) } ?? summary.skipped.first)?.reason ?? L("Something went wrong."))
            }
            guard try await lookOnDisk({ try isKind(request.kind, source) }) else { throw JobFailure(text: anotherKindText) }

            var moves: [Move] = [], open = [(source, request.destination)]
            while let (from, to) = open.popLast() {
                switch try await lookOnDisk({ try meeting(of: from, with: to) }) {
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
                    let refusal = try await lookOnDisk { [needed] in needed.refusal(of: to) }
                    switch await choice(for: to, refusal, running) {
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
            // The same question as before a replacement by the engine.
            let replacements = Replacements(needed)
            let placed = try await writing(running) {
                try await onDisk { [moves] in
                    defer { replacements.end() }
                    return try carryOut(moves, mayReplace: replacements.mayAlsoReplace)
                }
            }
            for kept in replacements.kept { keep(kept, running) }
            summary.skipped += running.kept.map { SkippedEntry(path: $0.file.lastPathComponent, reason: $0.reason.text) }
            summary.outputPath = placed.count == 1 && moves[0].from == source ? placed[0] : request.destination
            try await writing(running) { try await onDisk { staging.remove() } }
            return summary
        } catch {
            // A file of the user can be in it.
            if !(error is NotPutBack) { try await writing(running) { try await onDisk { staging.remove() } } }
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
        while let reason = try await lookOnDisk({ [folder] in problem(withFolder: folder) }) {
            guard let chosen = try await ask(running, { [folder] in await $0.destination(insteadOf: folder, reason: reason) })
            else { throw CancellationError() }
            folder = resolve(chosen)
        }
        try stopIfCancelled(running)
        return folder
    }

    /// Asks first if there is a reason to.
    private func confirm(_ need: SpaceNeed, in folder: URL, _ running: Running) async throws {
        let free = try await lookOnDisk { [freeSpace] in freeSpace(folder) }
        try stopIfCancelled(running)
        guard let warning = need.warning(free: free) else { return }
        guard try await ask(running, { await $0.confirmLarge(warning) }) else { throw CancellationError() }
    }

    /// The first item of a drag asks for all of them.
    private func confirm(_ request: DeliverRequest, in folder: URL, _ running: Running) async throws {
        guard let drag = request.drag else {
            return try await confirm(SpaceNeed(request.size, zipBombRatio: request.zipBombRatio), in: folder, running)
        }
        let free = try await lookOnDisk { [freeSpace] in freeSpace(folder) }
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
    /// - Parameter proves: whether the password must be right with this result. Without it, only one that the user was
    ///   asked for is: most archives can be listed with any.
    private func withPassword<Value>(_ password: inout String?, _ archive: URL, _ running: Running, proves: ((Value) -> Bool)? = nil,
                                     _ work: (String?) async throws -> Value) async throws -> Value {
        var tried: Set<String> = []
        // Entered together with the request, or for an earlier step.
        var isAnswer = password.map { !(running.known?.all.contains($0) ?? false) } ?? false
        var isAsked = false
        if password == nil { password = running.known?.all.first }
        while true {
            do {
                let value = try await work(password)
                if isAnswer, proves?(value) ?? isAsked, let password { running.known?.remember(password) }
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
                isAsked = true
            }
        }
    }

    /// - Parameter refusal: why the file can't be replaced, if that is so.
    private func choice(for file: URL, _ refusal: NeededArchives.Refusal?, _ running: Running) async -> ConflictChoice {
        if let choice = running.choiceForAll { return keeping(file, refusal, choice, running) }
        guard let (choice, applyToAll) = try? await ask(running, { await $0.conflict(file, refusal: refusal) }) else {
            // Nobody answered, so nothing may be left out silently.
            cancel(running)
            return .skip
        }
        if applyToAll { running.choiceForAll = choice }
        // Another job may need it since the question.
        guard choice == .replace, refusal == nil else { return keeping(file, refusal, choice, running) }
        do {
            return keeping(file, try await lookOnDisk { [needed] in needed.refusal(of: file) }, choice, running)
        } catch {
            // The job was cancelled.
            return .skip
        }
    }

    private func keeping(_ file: URL, _ refusal: NeededArchives.Refusal?, _ choice: ConflictChoice, _ running: Running) -> ConflictChoice {
        guard choice == .replace, let refusal else { return choice }
        keep((file, refusal), running)
        return .keepBoth
    }

    private func keep(_ kept: Replacements.Kept, _ running: Running) {
        if !running.kept.contains(where: { $0.file == kept.file }) { running.kept.append(kept) }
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
            for entry in listing.entries where !entry.isDir && (chosen.isEmpty || isSelected(entry.path, chosen)) {
                total.add(TotalSize(known: entry.knownSize ?? 0, isComplete: entry.knownSize != nil))
            }
        }
        self.init(total, zipBombRatio: listing.zipBombRatio)
        if chosen.isEmpty { zipBombRatio = listing.zipBombRatio }
    }

    func warning(free: UInt64?) -> ExtractWarning? {
        if let zipBombRatio { return .zipBomb(ratio: zipBombRatio) }
        if let free, bytes > free { return .lowSpace(needed: bytes, free: free) }
        return bytes > Self.large ? .large(bytes: bytes) : nil
    }
}

/// Whether the entry or a folder that it is in was selected.
private func isSelected(_ path: String, _ selected: Set<String>) -> Bool {
    var path = Substring(path)
    while !selected.contains(String(path)) {
        guard let slash = path.lastIndex(of: "/") else { return false }
        path = path[..<slash]
    }
    return true
}

private extension NeededArchives.Refusal {
    var text: String {
        switch self {
        case .needed: return L("saved with a number, because the archive with this name is still needed")
        case .unclear: return L("saved with a number, because it could not be checked whether the file with this name is still needed")
        }
    }
}

/// Carries an answer from the main actor to a thread that waits for it.
private final class Answer: @unchecked Sendable {
    let given = DispatchSemaphore(value: 0)
    /// Written before `given` is signalled, and read after.
    var choice = ConflictChoice.skip
}

/// The file is not the one that the job was added for.
private struct ArchiveChanged: LocalizedError {
    let change: Arrival.Change
    var errorDescription: String? {
        let file = singleLine(change.file.lastPathComponent), archive = singleLine(change.archive.lastPathComponent)
        if file == archive { return fill(L("\"%@\" was replaced by another file in the meantime, so nothing was done. Try again to use the new file."), file) }
        return fill(L("\"%@\" can be a part of \"%@\", and was replaced by another file in the meantime. So nothing was done. Try again to use the new file."), file, archive)
    }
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

    /// What was left out or altered.
    var skipped: [SkippedEntry] {
        if case .tested(let summary) = self { return summary.skipped ?? [] }
        return summary?.skipped ?? []
    }

    var userText: String {
        let text: String
        switch self {
        case .extracted(let summary): text = fill(L("Extracted to \"%@\"."), summary.outputPath.lastPathComponent)
        case .created(let summary):
            text = summary.volumeCount > 1 ? fill(L("Created \"%@\" and the other files of this archive, %@ in all."),
                                                  summary.outputPath.lastPathComponent, summary.volumeCount.formatted())
                : fill(L("Created \"%@\"."), summary.outputPath.lastPathComponent)
        // The notes come below it.
        case .tested: text = skipped.isEmpty ? L("No problems were found.") : L("No damage was found. There is something else to know:")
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
