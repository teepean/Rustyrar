import FinderShared
import Foundation

/// Whether the app ends on its own, and whether it asks before the user ends it.
public struct AppLife {
    /// Started by the Finder menu, and not by the user.
    public var startedByRequest: Bool
    /// Jobs, and requests that will become jobs. Quitting would lose them.
    public var isWorking: Bool
    /// Messages, questions and the like.
    public var isBusy: Bool
    /// Also one that is minimized or hidden. A failed job keeps its window.
    public var hasWindow: Bool
    /// The user was asked, or has decided.
    public var isQuitting: Bool

    public init(startedByRequest: Bool, isWorking: Bool, isBusy: Bool, hasWindow: Bool, isQuitting: Bool) {
        self.startedByRequest = startedByRequest
        self.isWorking = isWorking
        self.isBusy = isBusy
        self.hasWindow = hasWindow
        self.isQuitting = isQuitting
    }

    public var quitsByItself: Bool { startedByRequest && !isWorking && !isBusy && !hasWindow && !isQuitting }
    public var asksBeforeQuitting: Bool { isWorking }
}

/// What the app is asked to open while it cancels its jobs in order to quit.
public struct LateURLs {
    public static let limit = 200
    /// Only what the user may have asked for.
    public private(set) var urls: [URL] = []

    public init() {}

    public mutating func add(_ url: URL, isTrusted: (FinderRequest) -> Bool) {
        guard urls.count < Self.limit else { return }
        if FinderRequest.isPrepareURL(url) {
            // One is enough.
            if !urls.contains(url) { urls.append(url) }
        } else if url.isFileURL || FinderRequest(url: url).map(isTrusted) ?? false {
            urls.append(url)
        }
    }

    /// Whether to do these instead of quitting. Any app or web page can open the prepare URL, so
    /// that one alone does not count.
    public var keepsAppRunning: Bool { urls.contains { !FinderRequest.isPrepareURL($0) } }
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
