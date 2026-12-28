import FinderShared
import Foundation

/// The jobs that the progress window shows, from when it opens until it closes.
public struct ProgressSession {
    public enum Ending: Equatable, Sendable {
        /// Everything went well.
        case closeSoon
        /// The user cancelled, and there is nothing to tell.
        case closeNow
        /// Something failed or was skipped, or an archive was tested, and the user has to see it.
        case stay

        /// For a user with VoiceOver or Switch Control, who could not find and read the message in a short time.
        public func slowly(_ needsTime: Bool) -> Ending { self == .closeSoon && needsTime ? .stay : self }
    }

    /// The job that runs, or else the last one that ended.
    public private(set) var current: Job?
    public private(set) var waiting: [Job] = []
    /// Jobs that failed or skipped something. Kept here, because the queue forgets old jobs.
    public private(set) var problems: [Job] = []
    /// Tests without problems. Their message is their only result.
    public private(set) var tested: [Job] = []
    /// Nil while there is work.
    public private(set) var ending: Ending?

    private var keptIDs: Set<Job.ID> = []
    private var seen: Set<Job.ID> = []
    private var all: [Job.ID] = []

    public init() {}

    public var isEmpty: Bool { current == nil }

    /// Takes all jobs of the queue.
    public mutating func update(_ jobs: [Job]) {
        waiting = []
        var running: Job?, last: Job?
        var anyDone = false
        for job in jobs where !seen.contains(job.id) {
            switch job.state {
            case .waiting: waiting.append(job)
            case .running, .paused: running = job
            case .cancelled, .done, .failed:
                last = job
                if case .done = job.state { anyDone = true }
                guard !keptIDs.contains(job.id) else { continue }
                if job.isProblem {
                    problems.append(job)
                } else if case .tested = job.result {
                    tested.append(job)
                } else {
                    continue
                }
                keptIDs.insert(job.id)
            }
        }
        // With only waiting jobs, the next one starts at once.
        current = running ?? last ?? current
        if running != nil || !waiting.isEmpty {
            ending = nil
        } else if current != nil {
            ending = !keptIDs.isEmpty ? .stay : anyDone ? .closeSoon : .closeNow
        }
        all = jobs.map(\.id)
    }

    /// These are tried again, as other jobs.
    public mutating func forget(_ ids: [Job.ID]) {
        problems.removeAll { ids.contains($0.id) }
        keptIDs.subtract(ids)
    }

    /// Files of the user that have another name or place now, as far as one window of Finder can show them.
    public var leftPlaces: [Job.Place] { inOneWindow(problems.flatMap(\.leftFiles).map { .item($0.place) }) }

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
        return !skipped.isEmpty || !leftFiles.isEmpty
    }

    /// The window stays open for it.
    var mustBeRead: Bool {
        if isProblem { return true }
        if case .tested = result { return true }
        return false
    }
}

extension Job {
    /// What was left out or altered, and what could not be put back, one line for each.
    public var details: [String] { skipped.map { singleLine($0.path) + ": " + $0.reason } + leftFiles.map(\.userText) }

    public enum Place: Equatable, Sendable {
        /// The file or folder itself, selected in the folder that it is in.
        case item(URL)
        /// What is in the folder.
        case inside(URL)
    }

    /// What "Show in Finder" shows. Nil if the job made nothing.
    public var place: Place? {
        switch result {
        case .created(let summary): return .item(summary.outputPath)
        case .extracted(let summary):
            if case .extract(let request) = work, request.target == .here { return .inside(summary.outputPath) }
            return .item(summary.outputPath)
        case .tested, .checksums, nil: return nil
        }
    }
}

/// Those that one window of Finder can show, together with the first one. The archives can come from very many folders.
func inOneWindow(_ places: [Job.Place]) -> [Job.Place] {
    guard case .item(let first)? = places.first else { return Array(places.prefix(1)) }
    var seen: Set<String> = []
    return places.filter {
        guard case .item(let file) = $0, file.folder == first.folder else { return false }
        return seen.insert(file.exactPath).inserted
    }
}

extension JobWork {
    /// The archive that the job is about.
    public var name: String {
        switch self {
        case .extract(let request): return singleLine(request.archivePath.lastPathComponent)
        case .create(let request, _): return singleLine(request.outputPath.lastPathComponent)
        case .test(let archive): return singleLine(archive.lastPathComponent)
        case .deliver(let request): return singleLine(request.destination.lastPathComponent)
        case .checksum: return L("Checksums")
        }
    }

    /// What the job does, for the progress window.
    public var title: String {
        switch self {
        case .extract, .deliver: return fill(L("Extracting \"%@\""), name)
        case .create: return fill(L("Creating \"%@\""), name)
        case .test: return fill(L("Testing \"%@\""), name)
        case .checksum: return L("Calculating checksums")
        }
    }
}
