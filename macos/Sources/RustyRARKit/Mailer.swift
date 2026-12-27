import AppKit
import FinderShared
import Foundation

public enum MailEnding: Sendable {
    /// The mail app has the message. Only the user can send it.
    case handedOver
    case cancelled, failed
}

/// Opens a new message with attachments. In tests, something else stands in for the system.
@MainActor public protocol MailService {
    func canCompose(_ files: [URL]) -> Bool
    func compose(_ files: [URL], subject: String, _ end: @escaping @MainActor (MailEnding) -> Void)
}

/// Puts a finished archive into a new message, or shows it in Finder if the mail app takes no files. It never sends
/// anything.
@MainActor public final class Mailer {
    private let service: @MainActor () -> MailService?
    private let reveal: (URL) -> Void
    private let tell: (String) async -> Void
    private let patience: Duration

    /// - Parameters:
    ///   - service: nil if there is no mail app.
    ///   - patience: how long to wait for a mail app that does not tell whether it has the message.
    public init(service: @escaping @MainActor () -> MailService? = { SystemMail() }, reveal: @escaping (URL) -> Void,
                tell: @escaping (String) async -> Void, patience: Duration = .seconds(60)) {
        self.service = service
        self.reveal = reveal
        self.tell = tell
        self.patience = patience
    }

    /// Returns when the mail app has the message, or the user has been told that it does not take it. The app must
    /// not end before that.
    public func compose(_ archive: URL) async {
        if let service = service(), service.canCompose([archive]), await handOver(archive, service) != .failed { return }
        reveal(archive)
        await tell(L("Your mail app can't accept attachments from other apps. The archive is ready in Finder."))
    }

    private func handOver(_ archive: URL, _ service: MailService) async -> MailEnding {
        await withCheckedContinuation { continuation in
            var open: CheckedContinuation<MailEnding, Never>? = continuation
            func end(_ ending: MailEnding) {
                open?.resume(returning: ending)
                open = nil
            }
            service.compose([archive], subject: archive.lastPathComponent) { end($0) }
            Task { [patience] in
                try? await Task.sleep(for: patience)
                end(.handedOver)
            }
        }
    }

    /// Removes the archives of earlier messages, a day after they were made. The mail app has its own copy.
    public nonisolated static func removeOld(in folder: URL = RequestHandler.emailFolder, now: Date = Date()) {
        guard isFolderOfUser(folder), let names = try? FileManager.default.contentsOfDirectory(atPath: folder.exactPath) else { return }
        // Only names that are made here.
        for name in names where UUID(uuidString: name) != nil {
            let old = folder.appending(exactName: name)
            if let last = lastChange(in: old), now.timeIntervalSince(last) > 24 * 3600 { removeTree(old) }
        }
    }
}

/// The mail app of the user.
@MainActor public final class SystemMail: NSObject, MailService, NSSharingServiceDelegate {
    private let service = NSSharingService(named: .composeEmail)
    private var end: (@MainActor (MailEnding) -> Void)?
    /// The service holds its delegate only weakly.
    private var keep: SystemMail?

    public func canCompose(_ files: [URL]) -> Bool { service?.canPerform(withItems: files) ?? false }

    public func compose(_ files: [URL], subject: String, _ end: @escaping @MainActor (MailEnding) -> Void) {
        guard let service else { return end(.failed) }
        self.end = end
        keep = self
        service.delegate = self
        service.subject = subject
        service.perform(withItems: files)
    }

    private func finish(_ ending: MailEnding) {
        end?(ending)
        end = nil
        keep = nil
    }

    public func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { finish(.handedOver) }

    public func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        finish((error as? CocoaError)?.code == .userCancelled ? .cancelled : .failed)
    }
}
