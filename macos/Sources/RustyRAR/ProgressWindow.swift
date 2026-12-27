import AppKit
import Combine
import FinderShared
import RustyRARKit
import SwiftUI

/// The window that shows what the queue does. It opens when there is a job.
@MainActor final class ProgressWindow: NSObject, NSWindowDelegate {
    private let model: ProgressModel
    private var watching: AnyCancellable?
    private var closing: Task<Void, Never>?
    private lazy var window = makeWindow()

    init(queue: JobQueue) {
        model = ProgressModel(queue: queue)
        super.init()
        // The value comes with the call, before the queue has it.
        watching = queue.$jobs.sink { [weak self] in self?.update($0) }
    }

    /// The window for the sheets of jobs, open.
    func host() -> NSWindow {
        if !window.isVisible, !window.isMiniaturized { window.center() }
        if window.isMiniaturized { window.deminiaturize(nil) }
        return window
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "RustyRAR"
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: ProgressContent(model: model) { [weak self] in
            self?.window.performClose(nil)
        })
        window.delegate = self
        window.center()
        return window
    }

    private func update(_ jobs: [Job]) {
        let wasEmpty = model.session.isEmpty
        let before = model.session.ending
        model.session.update(jobs)
        guard !model.session.isEmpty else { return }

        let ending = model.session.ending
        window.standardWindowButton(.closeButton)?.isEnabled = ending != nil
        if wasEmpty { Front.show(window, needsAnswer: false) }
        guard ending != before || wasEmpty else { return }
        closing?.cancel()
        closing = nil
        switch ending {
        case nil, .stay: break
        case .closeNow, .closeSoon:
            closing = Task { [weak self] in
                // Also `closeNow` waits for the queue to have the new value.
                if ending == .closeSoon { try? await Task.sleep(for: .seconds(2)) }
                guard !Task.isCancelled else { return }
                self?.window.close()
            }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { model.session.ending != nil }

    func windowWillClose(_ notification: Notification) {
        closing?.cancel()
        closing = nil
        model.session.reset()
        Front.reset()
    }
}

@MainActor private final class ProgressModel: ObservableObject {
    @Published var session = ProgressSession()
    @Published private var cancelling: Set<Job.ID> = []
    private let queue: JobQueue

    init(queue: JobQueue) { self.queue = queue }

    func isCancelling(_ job: Job) -> Bool { cancelling.contains(job.id) }

    /// The job ends when the engine has cleaned up.
    func cancel(_ job: Job) {
        cancelling = [job.id]
        queue.cancel(job.id)
    }

    func cancelAll() {
        Task { await queue.cancelAll() }
    }
}

private struct ProgressContent: View {
    @ObservedObject var model: ProgressModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let job = model.session.current {
                if model.session.ending == nil { running(job) } else { finished(job) }
            }
        }
        .padding(20)
        .frame(width: 440, alignment: .leading)
    }

    @ViewBuilder private func running(_ job: Job) -> some View {
        let title = job.work.title
        Text(verbatim: title).font(.headline).lineLimit(1).truncationMode(.middle)
        bar(job).accessibilityLabel(title)
        Text(verbatim: detail(job))
            .font(.callout).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
        HStack {
            if model.session.waiting > 0 {
                Text(verbatim: fill(L("%@ more waiting"), "\(model.session.waiting)")).foregroundColor(.secondary)
            }
            Spacer()
            if model.session.waiting > 0 { Button(L("Cancel All")) { model.cancelAll() } }
            Button(L("Cancel")) { model.cancel(job) }
                .keyboardShortcut(.cancelAction)
                .disabled(model.isCancelling(job))
        }
        .monospacedDigit()
    }

    @ViewBuilder private func bar(_ job: Job) -> some View {
        // The number stands still while the password is checked, and some archives have no total.
        if let progress = job.progress, progress.phase == nil, progress.bytesTotal > 0 || progress.percent > 0 {
            ProgressView(value: min(max(progress.percent, 0), 100), total: 100)
        } else {
            ProgressView().progressViewStyle(.linear)
        }
    }

    private func detail(_ job: Job) -> String {
        if model.isCancelling(job) { return L("Cancelling…") }
        guard let progress = job.progress else { return L("Preparing…") }
        if progress.phase == .checkingPassword { return L("Checking password…") }
        return progress.currentFile.isEmpty ? " " : singleLine(progress.currentFile)
    }

    @ViewBuilder private func finished(_ job: Job) -> some View {
        let problems = model.session.problems
        if problems.isEmpty {
            Text(verbatim: job.work.title).font(.headline).lineLimit(1).truncationMode(.middle)
            Text(verbatim: job.result(cancelled: L("Cancelled.")))
        } else {
            Text(L("Some things need your attention")).font(.headline)
            DetailList(lines: problems.flatMap { problem in
                [problem.work.title, problem.result(cancelled: "")]
                    + problem.skipped.map { singleLine($0.path) + ": " + $0.reason } + [""]
            }.dropLast())
        }
        HStack {
            Spacer()
            Button(L("Close"), action: close).keyboardShortcut(.defaultAction)
        }
    }
}

private extension Job {
    func result(cancelled: String) -> String {
        switch state {
        case .done(let text), .failed(let text): return text
        case .cancelled: return cancelled
        case .waiting, .running, .paused: return ""
        }
    }
}
