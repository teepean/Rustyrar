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
    /// The name of the default app for email, if that is a web browser.
    func browser() -> String?
    func compose(_ files: [URL], subject: String, _ end: @escaping @MainActor (MailEnding) -> Void)
}

/// Puts a finished archive into a new message, or shows it in Finder if the mail app takes no files. It never sends
/// anything.
@MainActor public final class Mailer {
    private let service: @MainActor () -> MailService?
    private let reveal: (URL) -> Void
    private let moved: (URL, URL) -> Void
    private let keptFolder: URL
    private let tell: (String) async -> Void
    private let patience: Duration

    /// - Parameters:
    ///   - service: nil if there is no mail app.
    ///   - moved: the archive has another place now. The system empties the temporary folder after three days.
    ///   - keptFolder: for archives that no message has taken.
    ///   - patience: how long to wait for a mail app that does not tell whether it has the message.
    public init(service: @escaping @MainActor () -> MailService? = { SystemMail() }, reveal: @escaping (URL) -> Void,
                tell: @escaping (String) async -> Void, moved: @escaping (URL, URL) -> Void = { _, _ in },
                keptFolder: URL = Mailer.keptFolder, patience: Duration = .seconds(60)) {
        self.service = service
        self.reveal = reveal
        self.tell = tell
        self.moved = moved
        self.keptFolder = keptFolder
        self.patience = patience
    }

    /// Returns when the mail app has the message, or the user has been told that it does not take it, or `patience` is
    /// over. Then nobody knows yet whether the mail app has it. If it refuses later, the user is still told, but only if
    /// the app has not ended by then. The app must not end before this returns.
    public func compose(_ archive: URL) async {
        let service = service()
        // A browser would open a page without the archive, and the system would still say that it has the message.
        if let browser = service?.browser() {
            return await showInFinder(archive, fill(L("Email opens in \"%@\" on this Mac. A browser can't take an attachment from another app. The archive is ready in Finder, so that you can drag it into your message."), browser))
        }
        if let service, service.canCompose([archive]), await handOver(archive, service) != .failed { return }
        await showInFinder(archive)
    }

    private func showInFinder(_ archive: URL, _ reason: String = L("Your mail app can't accept attachments from other apps. The archive is ready in Finder.")) async {
        var text = reason
        var place = archive
        if let kept = try? await onDisk({ [keptFolder] in Self.keep(archive, in: keptFolder) }) {
            place = kept
            moved(archive, kept)
            text += " " + L("RustyRAR removes it after a week, so save it elsewhere to keep it.")
        }
        reveal(place)
        await tell(text)
    }

    /// Moves it with its own folder. Nil if it stays where it is.
    private nonisolated static func keep(_ archive: URL, in kept: URL) -> URL? {
        let old = archive.folder, new = kept.appending(exactName: old.lastPathComponent)
        guard UUID(uuidString: old.lastPathComponent) != nil, (try? NewFolders(kept, isPrivate: true)) != nil,
              renamex_np(old.exactPath, new.exactPath, UInt32(RENAME_EXCL)) == 0 else { return nil }
        // The week begins now.
        utimes(new.exactPath, nil)
        return new.appending(exactName: archive.lastPathComponent)
    }

    private func handOver(_ archive: URL, _ service: MailService) async -> MailEnding {
        await withCheckedContinuation { continuation in
            var open: CheckedContinuation<MailEnding, Never>? = continuation
            func end(_ ending: MailEnding) {
                open?.resume(returning: ending)
                open = nil
            }
            service.compose([archive], subject: archive.lastPathComponent) { ending in
                // It can fail after we have stopped waiting.
                if open == nil, ending == .failed { Task { await self.showInFinder(archive) } }
                end(ending)
            }
            Task { [patience] in
                try? await Task.sleep(for: patience)
                end(.handedOver)
            }
        }
    }

    /// Not in the temporary folder, which the system empties sooner.
    public nonisolated static var keptFolder: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(exactPath: NSHomeDirectory() + "/Library/Application Support")
        return folder.appending(exactName: "dev.rustyrar.native").appending(exactName: "Email")
    }

    /// Removes the archives of earlier messages: a day after they were made, as the mail app has its own copy, and a
    /// week after they were shown in Finder.
    public nonisolated static func removeOld() {
        removeOld(in: RequestHandler.emailFolder, days: 1)
        removeOld(in: keptFolder, days: 7)
    }

    nonisolated static func removeOld(in folder: URL, days: Double, now: Date = Date()) {
        guard isFolderOfUser(folder), let names = try? FileManager.default.contentsOfDirectory(atPath: folder.exactPath) else { return }
        // Only names that are made here.
        for name in names where UUID(uuidString: name) != nil {
            let old = folder.appending(exactName: name)
            if let last = lastChange(in: old), now.timeIntervalSince(last) > days * 24 * 3600 { removeTree(old) }
        }
    }
}

/// The mail app of the user.
@MainActor public final class SystemMail: NSObject, MailService, NSSharingServiceDelegate {
    private let service = NSSharingService(named: .composeEmail)
    private var end: (@MainActor (MailEnding) -> Void)?
    /// The service holds its delegate only weakly.
    private var keep: SystemMail?

    /// Only asks which apps there are. Nothing opens.
    public func browser() -> String? {
        guard let mail = URL(string: "mailto:"), let web = URL(string: "https://example.com") else { return nil }
        return browserName(mail: NSWorkspace.shared.urlForApplication(toOpen: mail).map(DefaultApp.init(at:)),
                           web: NSWorkspace.shared.urlsForApplications(toOpen: web).map(DefaultApp.init(at:)))
    }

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

/// The name of the app for email, if it is also one for web pages. The same app can be there more than once.
func browserName(mail: DefaultApp?, web: [DefaultApp]) -> String? {
    guard let mail, let identifier = mail.identifier?.lowercased() else { return nil }
    return web.contains { $0.identifier?.lowercased() == identifier } ? mail.name : nil
}
