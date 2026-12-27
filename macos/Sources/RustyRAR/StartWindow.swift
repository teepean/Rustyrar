import AppKit
import FinderShared
import FinderSync
import SwiftUI

/// What shows when the app is opened directly, until there is a main window.
@MainActor final class StartWindow {
    private let model = Model()
    private var window: NSWindow?

    @MainActor final class Model: ObservableObject {
        @Published var isExtensionOn = false
    }

    func show() {
        refresh()
        let window = window ?? makeWindow()
        self.window = window
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    func refresh() { model.isExtensionOn = FIFinderSyncController.isExtensionEnabled }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "RustyRAR"
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: StartView(model: model))
        return window
    }
}

private struct StartView: View {
    @ObservedObject var model: StartWindow.Model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("RustyRAR works from the Finder menu")).font(.headline)
            Text(L("Right-click an archive, a file or a folder in Finder. The main window is not available yet."))
                .fixedSize(horizontal: false, vertical: true)
            Label(model.isExtensionOn ? L("The Finder menu is on.") : L("The Finder menu is off."),
                  systemImage: model.isExtensionOn ? "checkmark.circle" : "exclamationmark.triangle")
            HStack {
                Spacer()
                Button(L("Open System Settings…")) { FIFinderSyncController.showExtensionManagementInterface() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
