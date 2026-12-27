import FinderShared
import XCTest
@testable import RustyRARKit

/// Stands in for the system. Nothing opens.
@MainActor private final class FakeMail: MailService {
    var canTake = true
    var composed: [[URL]] = []
    var subject: String?
    var ending: MailEnding? = .handedOver

    func canCompose(_ files: [URL]) -> Bool { canTake }
    func compose(_ files: [URL], subject: String, _ end: @escaping @MainActor (MailEnding) -> Void) {
        composed.append(files)
        self.subject = subject
        if let ending { Task { end(ending) } }
    }
}

@MainActor final class MailerTests: XCTestCase {
    private var folder: TestFolder!
    private var mail: FakeMail!
    private var revealed: [URL] = []
    private var told: [String] = []

    override func setUp() async throws {
        folder = try TestFolder()
        mail = FakeMail()
        revealed = []
        told = []
    }

    /// Removes it. XCTest keeps the test itself until the end.
    override func tearDown() async throws {
        folder = nil
        mail = nil
    }

    private func mailer(_ service: MailService?) -> Mailer {
        Mailer(service: { service }, reveal: { [unowned self] in revealed.append($0) }, tell: { [unowned self] in told.append($0) }, patience: .milliseconds(50))
    }

    func testMailerFallsBackToFinder() async throws {
        let archive = try folder.file("a.7z"), text = "Your mail app can't accept attachments from other apps. The archive is ready in Finder."
        mail.canTake = false
        await mailer(mail).compose(archive)
        XCTAssertEqual(revealed, [archive])
        XCTAssertEqual(told, [text])
        XCTAssertEqual(mail.composed, [])
        // There is no mail app at all.
        await mailer(nil).compose(archive)
        XCTAssertEqual(revealed.count, 2)
        mail.canTake = true
        mail.ending = .failed
        await mailer(mail).compose(archive)
        XCTAssertEqual(revealed.count, 3)
        XCTAssertEqual(told, [text, text, text])
    }

    func testAMessageIsOnlyPrepared() async throws {
        let archive = try folder.file("a.7z")
        // The last one is a mail app that never tells.
        for ending in [MailEnding.handedOver, .cancelled, nil] {
            mail.ending = ending
            await mailer(mail).compose(archive)
        }
        XCTAssertEqual(mail.composed, [[archive], [archive], [archive]])
        XCTAssertEqual(mail.subject, "a.7z")
        XCTAssertEqual(revealed, [])
        XCTAssertEqual(told, [])
    }

    func testOldArchivesAreRemoved() throws {
        let parent = folder.folder("email"), old = UUID().uuidString, foreign = "something else"
        for name in [old, foreign] {
            mkdir(parent.exactPath + "/" + name, 0o700)
            FileManager.default.createFile(atPath: parent.exactPath + "/" + name + "/a.7z", contents: nil)
        }
        Mailer.removeOld(in: parent)
        XCTAssertEqual(folder.names(in: parent).count, 2)
        Mailer.removeOld(in: parent, now: Date().addingTimeInterval(23 * 3600))
        XCTAssertEqual(folder.names(in: parent).count, 2)
        Mailer.removeOld(in: parent, now: Date().addingTimeInterval(25 * 3600))
        XCTAssertEqual(folder.names(in: parent), [foreign])
        // Never through a link.
        let target = folder.folder("target")
        mkdir(target.exactPath + "/" + old, 0o700)
        XCTAssertEqual(symlink(target.exactPath, folder.url.exactPath + "/link"), 0)
        Mailer.removeOld(in: folder.url.appending(exactName: "link"), now: .distantFuture)
        XCTAssertEqual(folder.names(in: target), [old])
    }
}
