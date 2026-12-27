/// Whether the app ends on its own.
public struct AppLife {
    /// Started by the Finder menu, and not by the user.
    public var startedByRequest: Bool
    /// Jobs, requests, or parts of a request that are still on their way.
    public var hasWork: Bool
    /// Also one that is minimized or hidden. A failed job keeps its window.
    public var hasWindow: Bool
    /// The user was asked, or has decided.
    public var isQuitting: Bool

    public init(startedByRequest: Bool, hasWork: Bool, hasWindow: Bool, isQuitting: Bool) {
        self.startedByRequest = startedByRequest
        self.hasWork = hasWork
        self.hasWindow = hasWindow
        self.isQuitting = isQuitting
    }

    public var quitsByItself: Bool { startedByRequest && !hasWork && !hasWindow && !isQuitting }
}

/// Lets one after the other do something, in the order in which they came.
@MainActor public final class Turns {
    private var isTaken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// Call `give` afterwards.
    public func take() async {
        if !isTaken {
            isTaken = true
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    public func give() {
        if waiting.isEmpty {
            isTaken = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}
