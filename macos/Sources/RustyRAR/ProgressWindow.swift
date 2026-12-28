import AppKit
import Combine
import FinderShared
import RustyRARKit
import SwiftUI

/// The window that shows what the queue does. It opens when there is a job.
@MainActor final class ProgressWindow: NSObject, NSWindowDelegate {
    private let queue: JobQueue
    let model: ProgressModel
    private let turns = Turns()
    private var watching: AnyCancellable?
    private var closing: Task<Void, Never>?
    private var stopping: (job: Job.ID, task: Task<Void, Never>)?
    /// The queue has changed, and `update` comes soon.
    private var hasNews = false
    private lazy var window = makeWindow()

    init(queue: JobQueue) {
        self.queue = queue
        model = ProgressModel(queue: queue)
        super.init()
        // Many changes at once, for example thousands of new jobs, are shown together.
        watching = queue.$jobs.dropFirst().sink { [weak self] _ in
            guard let self, !hasNews else { return }
            hasNews = true
            DispatchQueue.main.async { self.update() }
        }
    }

    /// Also when it is minimized or the app is hidden.
    var isOpen: Bool { hasNews || !model.session.isEmpty }

    /// How everything ended is on the screen, and not hidden behind other windows.
    var showsProblems: Bool { !hasNews && model.session.ending != nil && window.isVisible && window.occlusionState.contains(.visible) }

    /// The user must see it now.
    func show() {
        update()
        if !model.session.isEmpty { Front.open(window) }
    }

    private func makeWindow() -> NSWindow {
        let window = EscapeWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.title = L("Progress")
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: ProgressContent(model: model) { [weak self] in
            self?.window.performClose(nil)
        })
        window.delegate = self
        window.onEscape = { [weak self] in self?.escape() }
        window.center()
        return window
    }

    private func update() {
        hasNews = false
        let wasEmpty = model.session.isEmpty
        let needsTime = NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
        let before = model.session.ending?.slowly(needsTime)
        model.update(queue.jobs)
        guard !model.session.isEmpty else { return }

        let ending = model.session.ending?.slowly(needsTime)
        window.standardWindowButton(.closeButton)?.isEnabled = ending != nil
        if let stopping, ending != nil || model.session.current?.id != stopping.job { stopping.task.cancel() }
        if wasEmpty { Front.show(window, needsAnswer: false) }
        guard ending != before || wasEmpty else { return }
        closing?.cancel()
        closing = nil
        guard let ending else { return }
        if ending != .closeNow { announce(model.message, in: window) }
        guard ending != .stay else { return }
        closing = Task { [weak self] in
            if ending == .closeSoon { try? await Task.sleep(for: .seconds(2)) }
            guard !Task.isCancelled else { return }
            self?.window.close()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { model.session.ending != nil }

    func windowWillClose(_ notification: Notification) {
        closing?.cancel()
        closing = nil
        model.reset()
    }

    // ---- Sheets ----

    /// One at a time. Nil without asking if the task has been cancelled when its turn comes.
    ///
    /// - Parameter forJob: the job waits for the answer, so its speed is not measured meanwhile.
    func withSheet<Value>(forJob: Bool, _ show: (NSWindow) async -> Value?) async -> Value? {
        await turns.take()
        defer { turns.give() }
        guard !Task.isCancelled else { return nil }
        if forJob { model.isJobWaiting = true }
        defer { if forJob { model.isJobWaiting = false } }
        if window.isMiniaturized { window.deminiaturize(nil) }
        return await show(window)
    }

    private func escape() {
        guard model.session.ending == nil else { return window.performClose(nil) }
        guard stopping == nil, let job = model.session.current else { return }
        let task = Task {
            let stop = await withSheet(forJob: false) { await askWhetherToStop(over: $0) } ?? false
            stopping = nil
            // The question goes away when its job has ended, so this is still the same one.
            if stop { cancelCurrent() }
        }
        stopping = (job.id, task)
    }

    /// Return and Escape continue.
    func askWhetherToStop(over host: NSWindow) async -> Bool {
        guard let job = model.session.current else { return false }
        return await ask(Question(
            title: fill(L("Do you want to stop working on \"%@\"?"), job.work.name),
            text: L("Files that are finished already stay. Unfinished ones are removed."),
            buttons: [L("Stop")], cancel: L("Continue"), hasDefault: false), over: host) != nil
    }

    func cancelCurrent() {
        if let job = model.session.current { model.cancel(job) }
    }
}

/// Tells when the user presses Escape or Command-Period and no button takes it.
private final class EscapeWindow: NSWindow {
    var onEscape: () -> Void = {}
    override func cancelOperation(_ sender: Any?) { onEscape() }
}

@MainActor final class ProgressModel: ObservableObject {
    @Published private(set) var session = ProgressSession()
    @Published private var cancelling: Job.ID?
    private(set) var rate = ProgressRate()
    /// A question of the job is open.
    var isJobWaiting = false
    private let queue: JobQueue

    init(queue: JobQueue) { self.queue = queue }

    func update(_ jobs: [Job]) {
        var next = session
        next.update(jobs)
        queue.wasTaken(jobs)
        if next.current?.id != session.current?.id { rate = ProgressRate() }
        if let job = next.current, let progress = job.progress {
            rate.update(progress, isWorking: job.state == .running && !progress.paused && !isJobWaiting,
                        at: ProcessInfo.processInfo.systemUptime)
        }
        session = next
    }

    func reset() {
        queue.wasSeen(session.problems.map(\.id))
        session.reset()
    }

    private var retries: [Job.ID] { session.problems.filter(\.canTryAgain).map(\.id) }
    var canTryAgain: Bool { !retries.isEmpty }

    /// All jobs whose archives have changed, with the files that are there now.
    func tryAgain() {
        let ids = retries
        var next = session
        next.forget(ids)
        queue.tryAgain(ids)
        next.update(queue.jobs)
        session = next
    }

    /// What Finder can show when all has ended. A file that has lost its place comes first.
    var places: [Job.Place] {
        let left = session.leftPlaces
        return left.isEmpty ? session.current?.place.map { [$0] } ?? [] : left
    }

    func isCancelling(_ job: Job) -> Bool { cancelling == job.id }

    /// The job ends when the engine has cleaned up.
    func cancel(_ job: Job) {
        if job.id == session.current?.id { cancelling = job.id }
        queue.cancel(job.id)
    }

    func cancelAll() {
        cancelling = session.current?.id
        Task { await queue.cancelAll() }
    }

    func setPaused(_ job: Job, _ paused: Bool) { paused ? queue.pause(job.id) : queue.resume(job.id) }

    /// How it ended, for a finished session.
    var message: String {
        guard session.problems.isEmpty else { return L("Some things need your attention.") }
        switch session.current?.state {
        case .done(let text), .failed(let text): return text
        default: return L("Cancelled.")
        }
    }

    /// What has to be read, one line for each thing.
    var details: [String] {
        let jobs = session.problems + session.tested
        // The message says it already.
        if session.problems.isEmpty, jobs.count < 2 { return [] }
        return jobs.flatMap { job -> [String] in
            var text = ""
            if case .done(let result) = job.state { text = result }
            if case .failed(let result) = job.state { text = result }
            if job.state == .cancelled { text = L("Cancelled.") }
            return [job.work.name + ": " + text] + job.details
        }
    }
}

/// Brings Finder to the front. All in one folder, or a single `.inside`.
@MainActor func showInFinder(_ places: [Job.Place]) {
    if case .inside(let folder)? = places.first {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.exactPath)
        return
    }
    let files = places.compactMap { if case .item(let file) = $0 { return file } else { return nil } }
    if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
}

struct ProgressContent: View {
    @ObservedObject var model: ProgressModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let job = model.session.current {
                if model.session.ending == nil { running(job) } else { finished(job) }
            }
        }
        .padding(20)
        .frame(width: 460, alignment: .leading)
    }

    private func title(_ text: String) -> some View {
        Text(verbatim: text).font(.headline).lineLimit(1).truncationMode(.middle).help(text)
            .accessibilityAddTraits(.isHeader)
    }

    // ---- While it runs ----

    @ViewBuilder private func running(_ job: Job) -> some View {
        title(job.work.title)
        bar(job).accessibilityLabel(job.work.title)
        // Always two lines, so that the window keeps its size.
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: status(job)).truncationMode(.middle)
            Text(verbatim: rate(job)).monospacedDigit()
        }
        .font(.callout).foregroundColor(.secondary).lineLimit(1)
        HStack {
            Spacer()
            Button(job.state == .paused ? L("Resume") : L("Pause")) { model.setPaused(job, job.state != .paused) }
            Button(L("Cancel")) { model.cancel(job) }
        }
        .disabled(model.isCancelling(job))
        if !model.session.waiting.isEmpty { waiting(model.session.waiting) }
    }

    @ViewBuilder private func bar(_ job: Job) -> some View {
        // The number stands still while the password is checked, and some archives have no total.
        if let progress = job.progress, progress.phase == nil, progress.bytesTotal > 0 || progress.percent > 0 {
            ProgressView(value: min(max(progress.percent, 0), 100), total: 100)
        } else {
            ProgressView().progressViewStyle(.linear)
        }
    }

    private func status(_ job: Job) -> String {
        if model.isCancelling(job) { return L("Cancelling…") }
        if job.state == .paused { return L("Paused") }
        guard let progress = job.progress else { return L("Preparing…") }
        if progress.phase == .checkingPassword { return L("Checking password…") }
        return progress.currentFile.isEmpty ? " " : singleLine(progress.currentFile)
    }

    private func rate(_ job: Job) -> String {
        guard job.state == .running, !model.isCancelling(job) else { return " " }
        let parts = [model.rate.secondsLeft.map(timeLeftText), model.rate.bytesPerSecond.map(speedText)].compactMap { $0 }
        return parts.isEmpty ? " " : parts.joined(separator: " – ")
    }

    @ViewBuilder private func waiting(_ jobs: [Job]) -> some View {
        Divider()
        HStack {
            Text(verbatim: fill(L("Waiting: %@"), "\(jobs.count)")).font(.callout).monospacedDigit()
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(L("Cancel All")) { model.cancelAll() }
        }
        ScrollView {
            LazyVStack(spacing: Self.rowSpacing) {
                ForEach(jobs) { job in
                    HStack {
                        Text(verbatim: job.work.title).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        CancelButton(label: fill(L("Cancel \"%@\""), job.work.name)) { model.cancel(job) }
                    }
                    .frame(height: Self.rowHeight)
                }
            }
            .font(.callout)
            .padding(.trailing, 8)
        }
        .frame(height: Self.waitingHeight(jobs.count))
    }

    /// That of `CancelButton`.
    private static let rowHeight: CGFloat = 20, rowSpacing: CGFloat = 4

    /// Not more than six rows. Then it scrolls.
    static func waitingHeight(_ count: Int) -> CGFloat {
        let rows = CGFloat(min(count, 6))
        return rows * rowHeight + (rows - 1) * rowSpacing
    }

    // ---- Afterwards ----

    @ViewBuilder private func finished(_ job: Job) -> some View {
        let details = model.details
        if details.isEmpty {
            title(job.work.name)
            Text(verbatim: model.message).lineLimit(4).truncationMode(.middle).textSelection(.enabled)
        } else {
            title(model.session.problems.isEmpty ? L("The archives were tested.") : model.message)
            DetailList(lines: details)
        }
        HStack {
            let places = model.places
            if !places.isEmpty {
                Button(L("Show in Finder")) {
                    showInFinder(places)
                    close()
                }
            }
            Spacer()
            if model.canTryAgain { Button(L("Try Again")) { model.tryAgain() } }
            Button(L("Close"), action: close).keyboardShortcut(.defaultAction)
        }
    }
}
