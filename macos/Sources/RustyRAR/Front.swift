import AppKit
import FinderSync
import Quartz

/// All that comes up on the screen goes through here, also what other apps show for this one. `FrontTests` checks it.
///
/// In tests nothing may come up, as somebody is working on the Mac. There, it ends the tests instead.
///
/// RustyRAR is made active only once until no window is left, so that several questions do not keep taking the
/// keyboard away from another app.
@MainActor enum Front {
    private static var hasActivated = false

    // ---- Tests ----

    /// XCTest is there only in tests.
    static let isInTests = NSClassFromString("XCTestCase") != nil
    /// Only the test of this switch sets it.
    static var refuse: (String) -> Void = { fatalError("A test would have shown something on the screen: \($0)") }

    /// Before anything is shown. If not, the caller goes on as if the user had cancelled.
    static func mayShow(_ what: String) -> Bool {
        if isInTests { refuse(what) }
        return !isInTests
    }

    // ---- Windows ----

    static func show(_ window: NSWindow, needsAnswer: Bool) {
        guard mayShow(window.title) else { return }
        if NSApp.isActive {
            window.makeKeyAndOrderFront(nil)
        } else if needsAnswer, !hasActivated {
            hasActivated = true
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        } else {
            window.orderFrontRegardless()
            if needsAnswer { NSApp.requestUserAttention(.informationalRequest) }
        }
    }

    /// For what the user has just asked to see, also from Finder.
    static func open(_ window: NSWindow) {
        guard mayShow(window.title) else { return }
        restore(window)
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
    }

    /// In front of the other windows of the app. The app itself stays where it is.
    static func raise(_ window: NSWindow) {
        guard mayShow(window.title) else { return }
        window.makeKeyAndOrderFront(nil)
    }

    /// Visible, but the keyboard stays where it is, also if RustyRAR is active.
    static func showQuietly(_ window: NSWindow) {
        guard mayShow(window.title) else { return }
        window.orderFrontRegardless()
        NSApp.requestUserAttention(.informationalRequest)
    }

    /// Out of the Dock, if it is there.
    static func restore(_ window: NSWindow) {
        guard window.isMiniaturized, mayShow(window.title) else { return }
        window.deminiaturize(nil)
    }

    /// For when the last window has closed.
    static func reset() { hasActivated = false }

    // ---- Sheets and panels ----

    static func sheet(_ window: NSWindow, over host: NSWindow) {
        guard mayShow(window.title) else { return }
        host.beginSheet(window)
    }

    /// For files and folders. As a sheet of `host`, or on its own.
    static func ask(_ panel: NSSavePanel, over host: NSWindow?) async -> NSApplication.ModalResponse {
        guard mayShow("a panel for files") else { return .cancel }
        return await withCheckedContinuation { continuation in
            if let host { panel.beginSheetModal(for: host) { continuation.resume(returning: $0) } } else { panel.begin { continuation.resume(returning: $0) } }
        }
    }

    static func showQuickLook() {
        guard mayShow("Quick Look") else { return }
        QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil)
    }

    static func showAbout(_ options: [NSApplication.AboutPanelOptionKey: Any]) {
        guard mayShow("About RustyRAR") else { return }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    // ---- Other apps ----

    /// False if no app can open it.
    static func openInItsApp(_ file: URL) -> Bool { mayShow(file.path) && NSWorkspace.shared.open(file) }

    static func reveal(_ files: [URL]) {
        guard !files.isEmpty, mayShow("Finder") else { return }
        NSWorkspace.shared.activateFileViewerSelecting(files)
    }

    static func revealInside(_ folder: URL) {
        guard mayShow("Finder") else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.exactPath)
    }

    static func openExtensionSettings() {
        guard mayShow("System Settings") else { return }
        FIFinderSyncController.showExtensionManagementInterface()
    }
}
