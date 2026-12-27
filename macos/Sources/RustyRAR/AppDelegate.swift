import AppKit
import FinderShared
import RustyRARKit

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private let queue = JobQueue(engine: RustEngine())
    private lazy var progress = ProgressWindow(queue: queue)
    private lazy var prompter = Prompter(host: { [unowned self] in progress.host() }, cancelJob: { [unowned self] in
        for job in queue.jobs where job.state == .running || job.state == .paused { queue.cancel(job.id) }
    })
    private lazy var requests = RequestHandler(
        token: finderToken(in: .standard), queue: queue,
        confirm: { [unowned self] in await confirm($0, $1) },
        // Only for commands that `isReady` holds back.
        openWindow: { [unowned self] _, _ in tellNotReady() },
        showCompress: { [unowned self] _, _ in tellNotReady() },
        showError: { [unowned self] in tell($0) }
    )
    private lazy var startWindow = StartWindow()

    private var hasLaunched = false
    /// Started by the Finder menu, and not by the user. Then it also ends on its own.
    private var startedByRequest = false
    /// Requests and messages that are being dealt with.
    private var busy = 0
    private var isAskingToQuit = false

    // ---- Starting and ending ----

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()
        queue.prompter = prompter
        _ = progress
        // Makes the token of the Finder extension, if this is the first time.
        _ = requests
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        hasLaunched = true
        // False if it was started to open something. URLs and files have come already then.
        let isPlainStart = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        if isPlainStart, !startedByRequest, busy == 0 { startWindow.show() }
        // The request may have been one that nothing is done for.
        DispatchQueue.main.async { [weak self] in self?.quitIfDone() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { startWindow.show() }
        return hasVisibleWindows
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // The user may come from System Settings.
        startWindow.refresh()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard queue.jobs.contains(where: { !$0.state.isFinished }) else { return .terminateNow }
        guard !isAskingToQuit else { return .terminateLater }
        isAskingToQuit = true
        Task {
            let answer = await ask(Question(
                title: L("RustyRAR is still working. Quit anyway?"),
                text: L("The work is cancelled, and unfinished files are removed."),
                buttons: [L("Quit")], cancel: L("Don't Quit")))
            if answer != nil { await queue.cancelAll() }
            isAskingToQuit = false
            NSApp.reply(toApplicationShouldTerminate: answer != nil)
        }
        return .terminateLater
    }

    @objc private func windowWillClose() {
        // The window is still visible now.
        DispatchQueue.main.async { [weak self] in self?.quitIfDone() }
    }

    private func quitIfDone() {
        guard startedByRequest, busy == 0, !isAskingToQuit, !requests.isWaitingForParts,
              queue.jobs.allSatisfy(\.state.isFinished),
              !NSApp.windows.contains(where: { $0.isVisible || $0.isMiniaturized })
        else { return }
        NSApp.terminate(nil)
    }

    /// Does the work in order with all else on the main actor, and then ends the app if it is no longer needed.
    private func handle(_ work: @escaping @MainActor () async -> Void) {
        busy += 1
        Task {
            await work()
            busy -= 1
            quitIfDone()
        }
    }

    // ---- What the app is asked to do ----

    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        for url in urls where !url.isFileURL {
            if !hasLaunched { startedByRequest = true }
            guard let request = FinderRequest(url: url) else { continue }
            if isReady(request.command) {
                handle { [self] in await requests.handle(url) }
            } else if request.part?.number ?? 1 == 1 {
                tellNotReady()
            }
        }
        if !files.isEmpty { handle { [self] in await askWhatToDo(with: files) } }
    }

    /// The commands that work already.
    private func isReady(_ command: FinderCommand) -> Bool {
        switch command {
        case .extractHere, .extractToFolder, .test, .add7z, .addZip: return true
        case .open, .extractFiles, .add, .email, .email7z, .emailZip, .checksum: return false
        }
    }

    /// Until there is a window for archives.
    private func askWhatToDo(with archives: [URL]) async {
        let answer = await ask(Question(
            title: archives.count == 1
                ? fill(L("What do you want to do with \"%@\"?"), singleLine(archives[0].lastPathComponent))
                : fill(L("What do you want to do with these %@ archives?"), "\(archives.count)"),
            text: L("The window that shows what is in an archive is not available yet."),
            buttons: [L("Extract Here"), L("Test")], cancel: L("Cancel")))
        guard let answer else { return }
        for archive in archives {
            queue.add(answer.button == 0 ? .extract(ExtractRequest(archivePath: archive, target: .here)) : .test(archive))
        }
    }

    /// For requests that did not come from the Finder extension of this app.
    private func confirm(_ command: FinderCommand, _ paths: [String]) async -> Bool {
        let action: String
        switch command {
        case .extractHere: action = L("extract these archives into the folders that they are in")
        case .extractToFolder: action = L("extract these archives into new folders beside them")
        case .test: action = L("test these archives")
        case .add7z, .addZip: action = L("put these items into a new archive beside them")
        default: action = L("use these items")
        }
        return await ask(Question(
            title: L("Do you want to allow this?"),
            text: fill(L("Another app or a web page asks RustyRAR to %@. This is also shown the first time that you use the Finder menu."), action),
            details: paths.map(singleLine), buttons: [L("Allow")], cancel: L("Cancel"))) != nil
    }

    // ---- Messages ----

    private func tell(_ title: String, _ text: String = "") {
        handle { _ = await ask(Question(title: title, text: text, buttons: [L("OK")])) }
    }

    private func tellNotReady() {
        tell(L("This is not available yet."), L("It comes in a later version of RustyRAR."))
    }

    @objc func showSettings(_ sender: Any?) {
        tell(L("Settings are not available yet."), L("They come in a later version of RustyRAR."))
    }
}
