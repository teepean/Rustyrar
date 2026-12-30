import AppKit
import FinderShared
import FinderSync
import RustyRARKit

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let engine = RustEngine()
    private lazy var queue: JobQueue = JobQueue(
        engine: engine,
        email: { [unowned self] archive in handle { [self] in await mailer.compose(archive.outputPath) } },
        checksums: { ChecksumWindow.show($0) },
        extracted: { if GeneralSettings(defaults: .standard).afterExtracting == .showInFinder { showInFinder($0) } })
    private lazy var mailer: Mailer = Mailer(
        reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        tell: { _ = await ask(Question(title: L("RustyRAR can't open a message with the archive."), text: $0, buttons: [L("OK")])) },
        moved: { [unowned self] in queue.moved($0, to: $1) })
    private lazy var progress = ProgressWindow(queue: queue)
    private lazy var prompter = Prompter(progress: progress)
    private lazy var requests = RequestHandler(
        token: Self.token, queue: queue,
        confirm: { [unowned self] in await confirm($0, $1) },
        openWindow: { [unowned self] command, files in command == .open ? openArchives(files) : extract(files) },
        showCompress: { [unowned self] in showCompress($0, thenEmail: $1) },
        showError: { [unowned self] in notify($0, isTrusted: $1) }
    )
    private static var token: String {
        finderToken(in: .standard, domain: Bundle.main.bundleIdentifier ?? "dev.rustyrar.native")
    }
    private lazy var welcome = WelcomeWindow(open: { [unowned self] in chooseArchives(nil) }, drop: { [unowned self] in take($0) })
    private lazy var archives = ArchiveWindows(queue: queue, drop: { [unowned self] in take($0, over: $1) },
                                               add: { [unowned self] in showCompress([], thenEmail: false, over: $0) },
                                               remember: { NSDocumentController.shared.noteNewRecentDocumentURL($0) })
    /// Nil until it is opened.
    private var settings: SettingsWindow?
    private let notice = Notice()

    private var hasLaunched = false
    /// Started by the Finder menu, and not by the user. Then it also ends on its own.
    private(set) var startedByRequest = false
    /// Requests and messages that are being dealt with.
    private var busy = 0
    /// From the question until the app ends or goes on.
    private var isQuitting = false
    /// What came while the jobs were being cancelled in order to quit.
    private var late: LateURLs?

    // ---- Starting and ending ----

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu(recent: RecentMenu { NSDocumentController.shared.recentDocumentURLs })
        queue.prompter = prompter
        _ = progress
        // Makes the token for the Finder extension, if this is the first time.
        _ = Self.token
        archives.removeOldCopies()
        DispatchQueue.global(qos: .utility).async { Mailer.removeOld() }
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
        // The user wants the app now, for example from the Dock. So it stays when its last window closes.
        startedByRequest = false
        if !hasVisibleWindows { welcome.show() }
        return hasVisibleWindows
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // The user may come from System Settings.
        welcome.refresh()
        if let settings, settings.isOpen { settings.refresh() }
    }

    func applicationWillTerminate(_ notification: Notification) { archives.removeCopies() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch life.quitting {
        case .now: return .terminateNow
        case .isAsking: return .terminateCancel
        case .tell:
            // Once. The user can quit after that.
            queue.tell()
            progress.show()
            return .terminateCancel
        case .ask: break
        }
        isQuitting = true
        Task {
            let (ends, newer) = await quit(queue, ask: {
                await ask(Question(
                    title: L("RustyRAR is still working. Quit anyway?"),
                    text: L("The work is cancelled, and unfinished files are removed."),
                    buttons: [L("Quit")], cancel: L("Don't Quit"))) != nil
            }, begin: {
                late = LateURLs()
                requests.cancelAll()
            }, end: {
                defer { late = nil }
                return late ?? LateURLs()
            }, tell: { progress.show() })
            isQuitting = false
            NSApp.reply(toApplicationShouldTerminate: ends)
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

    var hasWindow: Bool {
        progress.isOpen || welcome.isOpen || archives.isOpen || settings?.isOpen ?? false || ChecksumWindow.isOpen || NSApp.windows.contains { $0.isVisible || $0.isMiniaturized }
    }

    private var life: AppLife {
        AppLife(startedByRequest: startedByRequest,
                isWorking: requests.isWorking || !queue.jobs.allSatisfy(\.state.isFinished),
                isBusy: busy > 0, hasWindow: hasWindow, isQuitting: isQuitting,
                hasUntold: !queue.isAllTold && !progress.showsProblems)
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
            guard FinderRequest(url: url) != nil else { continue }
            handle { [self] in await requests.handle(url) }
        }
        // Archives that were opened, and whatever was dropped on the icon in the Dock.
        if !files.isEmpty { take(files) }
    }

    /// Each in its own window. The start window has done its job then.
    func openArchives(_ files: [URL]) {
        handle { [self] in
            await archives.open(files)
            welcome.close()
        }
    }

    /// For files that were dropped.
    private func take(_ files: [URL], over window: NSWindow? = nil) {
        handle { [self] in
            let files = await IncomingFiles(files)
            if !files.archives.isEmpty { openArchives(files.archives) }
            if !files.others.isEmpty { showCompress(files.others, thenEmail: false, over: window) }
        }
    }

    /// Without files, the user chooses them first. In a window of its own if there is no `window` for it.
    private func showCompress(_ files: [URL], thenEmail: Bool, over window: NSWindow? = nil) {
        handle { [self] in
            var files = files
            if files.isEmpty {
                guard let chosen = await chooseFilesToCompress(over: window) else { return }
                files = chosen
            }
            let form = await CompressForm.make(for: files, emailFolder: thenEmail ? RequestHandler.emailFolder : nil, engine: engine,
                                               defaults: .standard, taken: { [queue] in queue.plannedArchives })
            let isAgreed = await runCompressSheet(form, over: window)
            form.close()
            guard isAgreed else { return }
            form.save()
            queue.add(form.work)
        }
    }

    /// If no archive window takes the command.
    @objc func addToArchive(_ sender: Any?) { showCompress([], thenEmail: false) }

    /// For Extract Files… in Finder.
    private func extract(_ files: [URL]) {
        handle { [self] in
            let form = await ExtractForm.make(for: files, engine: engine, defaults: .standard)
            let title = files.count == 1 ? fill(L("Extract \"%@\""), displayName(files[0].lastPathComponent)) : fill(L("Extract %@ Archives"), files.count.formatted())
            guard await runExtractSheet(form, title: title, over: nil) else { return }
            form.save()
            queue.add(form.jobs().map(\.work), existing: form.existing.choice)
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

    @objc func openRecent(_ sender: NSMenuItem) {
        if let archive = sender.representedObject as? URL { openArchives([archive]) }
    }

    @objc func clearRecent(_ sender: Any?) { NSDocumentController.shared.clearRecentDocuments(sender) }

    /// Only tests set it.
    var windows: () -> [NSWindow] = { NSApp.windows }

    /// All that have a close button that works, and no question to answer first. The progress window has none while a job runs.
    static func closable(_ windows: [NSWindow]) -> [NSWindow] {
        windows.filter {
            ($0.isVisible || $0.isMiniaturized) && !$0.isSheet && $0.attachedSheet == nil && $0.standardWindowButton(.closeButton)?.isEnabled ?? false
        }
    }

    @objc func closeAll(_ sender: Any?) { Self.closable(windows()).forEach { $0.performClose(sender) } }

    func validateMenuItem(_ item: NSMenuItem) -> Bool { item.action != #selector(closeAll(_:)) || !Self.closable(windows()).isEmpty }

    private let archiveFilter = ArchiveFilter()

    /// Only archives can be chosen in the panel.
    private final class ArchiveFilter: NSObject, NSOpenSavePanelDelegate {
        func panel(_ sender: Any, shouldEnable url: URL) -> Bool { url.hasDirectoryPath || isArchive(url) }
    }

    /// For requests that did not come from the Finder extension of this app.
    private func confirm(_ command: FinderCommand, _ paths: [String]) async -> Bool {
        return await ask(Question(
            title: L("Do you want to allow this?"),
            text: fill(L("Another app or a web page asks RustyRAR to %@."), requestText(command)) + "\n"
                + fill(L("Number of items: %@"), "\(paths.count)"),
            details: paths.map(singleLine), buttons: [L("Allow")], cancel: L("Cancel"), hasDefault: false, isUninvited: true)) != nil
    }

    // ---- Messages ----

    /// For what a URL caused.
    private func notify(_ text: String, isTrusted: Bool) {
        handle { [self] in await notice.show(text, isTrusted: isTrusted) }
    }

    @objc func showAbout(_ sender: Any?) {
        NSApp.orderFrontStandardAboutPanel(options: aboutOptions(notices: Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "md")))
    }

    @objc func showSettings(_ sender: Any?) { showSettings(page: nil) }
    @objc func showFinderSettings(_ sender: Any?) { showSettings(page: .finder) }

    /// The page that was open last if there is no `page`.
    private func showSettings(page: SettingsPage?) {
        let settings = settings ?? SettingsWindow(
            model: SettingsModel(defaults: .standard, isExtensionOn: { FIFinderSyncController.isExtensionEnabled }),
            apps: DefaultApps(suffixes: DefaultApps.declaredSuffixes(in: Bundle.main.infoDictionary),
                              identifier: Bundle.main.bundleIdentifier ?? "dev.rustyrar.native", system: SystemDefaultApps()),
            defaults: .standard, openExtensionSettings: { FIFinderSyncController.showExtensionManagementInterface() })
        self.settings = settings
        if let page { settings.select(page) }
        settings.show()
    }
}

/// For the panel About RustyRAR: the licences of the libraries in the app, if they are there.
@MainActor func aboutOptions(notices: URL?) -> [NSApplication.AboutPanelOptionKey: Any] {
    guard let notices, let text = try? String(contentsOf: notices, encoding: .utf8), !text.isEmpty else { return [:] }
    return [.credits: NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor])]
}
