import Foundation

/// The passwords that have worked for one archive window. Its jobs use them too, and tell it new ones. They are
/// only here, never in a `Job`, and gone when the window closes.
@MainActor public final class KnownPasswords {
    /// The first one is that of the archive. Then the others, the last one that worked first.
    private(set) var all: [String] = []
    private var isClosed = false

    nonisolated init() {}

    func remember(_ working: String) {
        guard !isClosed, working != all.first else { return }
        guard !all.isEmpty else { return all = [working] }
        all.removeAll { $0 == working }
        all.insert(working, at: 1)
        // Each one that is tried costs time.
        if all.count > 6 { all.removeLast() }
    }

    /// The names were read with it.
    func rememberFirst(_ working: String) {
        guard !isClosed else { return }
        all.removeAll { $0 == working }
        all.insert(working, at: 0)
    }

    func close() {
        isClosed = true
        all = []
    }
}

/// Not even a dump shows them.
extension KnownPasswords: CustomReflectable {
    nonisolated public var customMirror: Mirror { Mirror(self, children: []) }
}
