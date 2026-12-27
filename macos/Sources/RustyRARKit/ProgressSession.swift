import FinderShared

/// The jobs that the progress window shows, from when it opens until it closes.
public struct ProgressSession {
    public enum Ending: Equatable, Sendable {
        /// Everything went well.
        case closeSoon
        /// The user cancelled, so there is nothing to tell.
        case closeNow
        /// Something failed or was skipped, and the user has to see it.
        case stay
    }

    /// The job that runs, or else the last one that ended.
    public private(set) var current: Job?
    public private(set) var waiting = 0
    /// Jobs that failed or skipped something. Kept here, because the queue forgets old jobs.
    public private(set) var problems: [Job] = []
    /// Nil while there is work.
    public private(set) var ending: Ending?

    private var problemIDs: Set<Job.ID> = []
    private var seen: Set<Job.ID> = []
    private var all: [Job.ID] = []

    public init() {}

    public var isEmpty: Bool { current == nil }

    /// Takes all jobs of the queue.
    public mutating func update(_ jobs: [Job]) {
        waiting = 0
        var running: Job?, last: Job?
        var anyDone = false
        for job in jobs where !seen.contains(job.id) {
            switch job.state {
            case .waiting: waiting += 1
            case .running, .paused: running = job
            case .cancelled: last = job
            case .done, .failed:
                last = job
                if case .done = job.state { anyDone = true }
                if job.isProblem, problemIDs.insert(job.id).inserted { problems.append(job) }
            }
        }
        // With only waiting jobs, the next one starts at once.
        current = running ?? last ?? current
        if running != nil || waiting > 0 {
            ending = nil
        } else if current != nil {
            ending = !problems.isEmpty ? .stay : anyDone ? .closeSoon : .closeNow
        }
        all = jobs.map(\.id)
    }

    /// For when the window closes: what has been shown is not shown again.
    public mutating func reset() {
        let seen = Set(all)
        self = ProgressSession()
        self.seen = seen
    }
}

extension Job {
    var isProblem: Bool {
        if case .failed = state { return true }
        return !skipped.isEmpty
    }
}

extension JobWork {
    /// What the job does, for the progress window.
    public var title: String {
        switch self {
        case .extract(let request): return fill(L("Extracting \"%@\""), singleLine(request.archivePath.lastPathComponent))
        case .create(let request, _): return fill(L("Creating \"%@\""), singleLine(request.outputPath.lastPathComponent))
        case .test(let archive): return fill(L("Testing \"%@\""), singleLine(archive.lastPathComponent))
        case .checksum: return L("Calculating checksums")
        }
    }
}
