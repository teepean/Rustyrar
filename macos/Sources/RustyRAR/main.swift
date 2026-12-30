import AppKit

// The app holds its delegate only weakly.
let delegate = MainActor.assumeIsolated { AppDelegate() }
MainActor.assumeIsolated {
    NSApplication.shared.delegate = delegate
    NSApplication.shared.run()
}
