import AppKit
import FinderShared
import RustyRARKit
import UniformTypeIdentifiers

/// One dragged entry. It is extracted only when it has been dropped somewhere.
final class PromisedEntry: NSFilePromiseProvider {
    // The provider itself holds its delegate only weakly.
    private var keeper: Keeper?

    @MainActor convenience init(_ node: EntryNode, _ promise: EntryPromise, _ queue: JobQueue) {
        self.init()
        let keeper = Keeper(name: URL(exactPath: "/" + node.name).lastPathComponent, promise, queue)
        self.keeper = keeper
        fileType = (node.isFolder ? .folder : node.fileType ?? .data).identifier
        delegate = keeper
    }

    private final class Keeper: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
        // The system must not ask for files on the main thread, where the window works.
        private static let threads: OperationQueue = {
            let threads = OperationQueue()
            threads.qualityOfService = .userInitiated
            return threads
        }()

        private let name: String
        private let promise: EntryPromise
        private let queue: JobQueue

        init(name: String, _ promise: EntryPromise, _ queue: JobQueue) {
            self.name = name
            self.promise = promise
            self.queue = queue
        }

        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { name }
        func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.threads }

        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                 completionHandler: @escaping (Error?) -> Void) {
            nonisolated(unsafe) let finish = completionHandler
            Task { @MainActor in finish(await promise.keep(at: url, in: queue)) }
        }
    }
}
