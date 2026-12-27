import AppKit
import FinderShared
import RustyRARKit

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private let queue = JobQueue(engine: RustEngine())
    private lazy var progress = ProgressWindow(queue: queue)
    private lazy var prompter = Prompter(progress: progress)
    private lazy var requests = RequestHandler(
        token: Self.token, queue: queue,
        confirm: { [unowned self] in await confirm($0, $1) },
        openWindow: { [unowned self] in openWindow(for: $0, $1) },
        showCompress: { [unowned self] in showCompress($0, thenEmail: $1) },
        showError: { [unowned self] in notify($0, isTrusted: $1) }
    )
    private static var token: String {
        finderToken(in: .standard, domain: Bundle.main.bundleIdentifier ?? "dev.rustyrar.native")
    }
    private lazy var welcome = WelcomeWindow(open: { [unowned self] in chooseArchives(nil) }, drop: { [unowned self] in take($0) })
    private lazy var archives = ArchiveWindows(queue: queue, drop: { [unowned self] in take($0) },
                                               add: { [unowned self] in showCompress([], thenEmail: false) })
    private let notice = Notice()

    private var hasLaunched = false
    /// Started by the Finder menu, and not by the user. Then it also ends on its own.
    private var startedByRequest = false
    /// Requests and messages that are being dealt with.
    private var busy = 0
    /// From the question until the app ends or goes on.
    private var isQuitting = false
    /// What came while the jobs were being cancelled in order to quit.
    private var late: LateURLs?

    // ---- Starting and ending ----

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()
        queue.prompter = prompter
        _ = progress
        // Makes the token for the Finder extension, if this is the first time.
        _ = Self.token
        archives.removeOldCopies()
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        hasLaunched = true
        // False if it was started to open something. URLs and files have come already then.
        let isPlainStart = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        if isPlainStart, !startedByRequest, busy == 0 { welcome.show() }
        // The request may have been one that nothing is done for.
        DispatchQueue.main.async { [weak self] in self?.quitIfDone() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { welcome.show() }
        return hasVisibleWindows
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // The user may come from System Settings.
        welcome.refresh()
    }

    func applicationWillTerminate(_ notification: Notification) { archives.removeCopies() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard life.asksBeforeQuitting else { return .terminateNow }
        // The answer to the first one is still to come, and only one can be given.
        guard !isQuitting else { return .terminateCancel }
        isQuitting = true
        Task {
            let answer = await ask(Question(
                title: L("RustyRAR is still working. Quit anyway?"),
                text: L("The work is cancelled, and unfinished files are removed."),
                buttons: [L("Quit")], cancel: L("Don't Quit")))
            if answer != nil {
                late = LateURLs()
                requests.cancelAll()
                await queue.cancelAll()
            }
            let newer = late ?? LateURLs()
            late = nil
            isQuitting = false
            NSApp.reply(toApplicationShouldTerminate: answer != nil && !newer.keepsAppRunning)
            guard newer.keepsAppRunning else { return quitIfDone() }
            // The user has asked for something since. Afterwards the app quits, as wanted before.
            startedByRequest = true
            application(NSApp, open: newer.urls)
        }
        return .terminateLater
    }

    @objc private func windowWillClose() {
        // The window is still visible now.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if !hasWindow { Front.reset() }
            quitIfDone()
        }
    }

    private var hasWindow: Bool {
        progress.isOpen || welcome.isOpen || archives.isOpen || NSApp.windows.contains { $0.isVisible || $0.isMiniaturized }
    }

    private var life: AppLife {
        AppLife(startedByRequest: startedByRequest,
                isWorking: requests.isWorking || !queue.jobs.allSatisfy(\.state.isFinished),
                isBusy: busy > 0, hasWindow: hasWindow, isQuitting: isQuitting)
    }

    private func quitIfDone() {
        if life.quitsByItself { NSApp.terminate(nil) }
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
        guard late == nil else {
            urls.forEach { late?.add($0, isTrusted: requests.canUse) }
            return
        }
        let files = urls.filter(\.isFileURL)
        for url in urls where !url.isFileURL {
            if !hasLaunched { startedByRequest = true }
            if FinderRequest.isPrepareURL(url) {
                _ = Self.token
                // The request itself comes in a moment.
                handle { try? await Task.sleep(for: .seconds(10)) }
            }
            guard let request = FinderRequest(url: url) else { continue }
            if request.command.isAvailable {
                handle { [self] in await requests.handle(url) }
            } else if requests.isTrusted(request), request.part?.number ?? 1 == 1 {
                // Others get no answer: nothing would be done for them anyway.
                tellNotReady()
            }
        }
        if !files.isEmpty { openArchives(files) }
    }

    /// Each in its own window. The start window has done its job then.
    func openArchives(_ files: [URL]) {
        handle { [self] in
            await archives.open(files)
            welcome.close()
        }
    }

    /// For files that were dropped.
    private func take(_ files: [URL]) {
        handle { [self] in
            let files = await IncomingFiles(files)
            if !files.archives.isEmpty { openArchives(files.archives) }
            if !files.others.isEmpty { showCompress(files.others, thenEmail: false) }
        }
    }

    @objc func chooseArchives(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.delegate = archiveFilter
        panel.begin { [weak self] in
            if $0 == .OK { self?.openArchives(panel.urls) }
        }
    }

    private let archiveFilter = ArchiveFilter()

    /// Only archives can be chosen in the panel.
    private final class ArchiveFilter: NSObject, NSOpenSavePanelDelegate {
        func panel(_ sender: Any, shouldEnable url: URL) -> Bool { url.hasDirectoryPath || isArchive(url) }
    }

    /// For requests that did not come from the Finder extension of this app.
    private func confirm(_ command: FinderCommand, _ paths: [String]) async -> Bool {
        let action: String
        switch command {
        case .extractHere: action = L("extract these archives into the folders that they are in")
        case .extractToFolder: action = L("extract these archives into new folders beside them")
        case .test: action = L("test these archives")
        case .open: action = L("show what is in these archives")
        case .add7z, .addZip: action = L("put these items into a new archive beside them")
        default: action = L("use these items")
        }
        return await ask(Question(
            title: L("Do you want to allow this?"),
            text: fill(L("Another app or a web page asks RustyRAR to %@."), action) + "\n"
                + fill(L("Number of items: %@"), "\(paths.count)"),
            details: paths.map(singleLine), buttons: [L("Allow")], cancel: L("Cancel"), hasDefault: false, isUninvited: true)) != nil
    }

    // ---- Messages ----

    /// For what a URL caused.
    private func notify(_ text: String, isTrusted: Bool) {
        handle { [self] in await notice.show(text, isTrusted: isTrusted) }
    }

    /// For what the user chose in this app.
    private func tell(_ title: String, _ text: String = "") {
        handle { _ = await ask(Question(title: title, text: text, buttons: [L("OK")])) }
    }

    func tellNotReady() {
        // Only trusted requests get here.
        notify(L("This is not available yet. It comes in a later version of RustyRAR."), isTrusted: true)
    }

    @objc func showSettings(_ sender: Any?) {
        tell(L("Settings are not available yet."), L("They come in a later version of RustyRAR."))
    }
}
