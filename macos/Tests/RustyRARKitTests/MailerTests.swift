import FinderShared
import XCTest
@testable import RustyRARKit

/// Stands in for the system. Nothing opens.
@MainActor private final class FakeMail: MailService {
    var canTake = true
    var browserName: String?
    var composed: [[URL]] = []
    var subject: String?
    var ending: MailEnding? = .handedOver
    var end: (@MainActor (MailEnding) -> Void)?

    func canCompose(_ files: [URL]) -> Bool { canTake }
    func browser() -> String? { browserName }
    func compose(_ files: [URL], subject: String, _ end: @escaping @MainActor (MailEnding) -> Void) {
        composed.append(files)
        self.subject = subject
        self.end = end
        if let ending { Task { end(ending) } }
    }
}

@MainActor final class MailerTests: XCTestCase {
    private var folder: TestFolder!
    private var mail: FakeMail!
    private var revealed: [URL] = []
    private var told: [String] = []
    private var moves: [[URL]] = []

    override func setUp() async throws {
        folder = try TestFolder()
        mail = FakeMail()
        revealed = []
        told = []
        moves = []
    }

    /// Removes it. XCTest keeps the test itself until the end.
    override func tearDown() async throws {
        folder = nil
        mail = nil
    }

    private func mailer(_ service: MailService?) -> Mailer {
        Mailer(service: { service }, reveal: { [unowned self] in revealed.append($0) }, tell: { [unowned self] in told.append($0) },
               moved: { [unowned self] in moves.append([$0, $1]) }, keptFolder: folder.url.appending(exactName: "kept/Email"), patience: .milliseconds(50))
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

    /// It opens a page, takes no file, and tells nobody.
    func testABrowserAsTheMailApp() async throws {
        let id = UUID().uuidString, temporary = folder.folder("email"), place = folder.url.appending(exactName: "kept/Email/\(id)/a.7z")
        XCTAssertEqual(mkdir(temporary.exactPath + "/" + id, 0o700), 0)
        let archive = temporary.appending(exactName: id + "/a.7z")
        XCTAssertTrue(FileManager.default.createFile(atPath: archive.exactPath, contents: Data("x".utf8)))
        mail.browserName = "Microsoft Edge Beta"
        await mailer(mail).compose(archive)
        XCTAssertEqual(mail.composed, [])
        XCTAssertEqual(revealed, [place])
        XCTAssertEqual(moves, [[archive, place]])
        XCTAssertEqual(told, ["Email opens in \"Microsoft Edge Beta\" on this Mac. A browser can't take an attachment from another app. The archive is ready in Finder, so that you can drag it into your message. RustyRAR removes it after a week, so save it elsewhere to keep it."])
    }

    func testWhichMailAppIsABrowser() {
        func app(_ identifier: String?, _ name: String) -> DefaultApp { DefaultApp(identifier: identifier, name: name) }
        let web = [app("com.apple.Safari", "Safari"), app("com.microsoft.edgemac.Beta", "Microsoft Edge Beta"), app(nil, "?")]
        XCTAssertEqual(browserName(mail: app("com.microsoft.edgemac.beta", "Edge"), web: web), "Edge")
        XCTAssertNil(browserName(mail: app("com.apple.mail", "Mail"), web: web))
        XCTAssertNil(browserName(mail: app(nil, "Old"), web: web))
        XCTAssertNil(browserName(mail: nil, web: web))
        XCTAssertNil(browserName(mail: app("com.apple.Safari", "Safari"), web: []))
    }

    /// The temporary folder is emptied sooner than after a week.
    func testAnArchiveInFinderStaysForAWeek() async throws {
        let id = UUID().uuidString, temporary = folder.folder("email"), kept = folder.url.appending(exactName: "kept/Email")
        XCTAssertEqual(mkdir(temporary.exactPath + "/" + id, 0o700), 0)
        let archive = temporary.appending(exactName: id + "/a.7z"), place = kept.appending(exactName: id + "/a.7z")
        XCTAssertTrue(FileManager.default.createFile(atPath: archive.exactPath, contents: Data("x".utf8)))
        mail.canTake = false
        await mailer(mail).compose(archive)
        XCTAssertEqual(revealed, [place])
        XCTAssertEqual(moves, [[archive, place]])
        XCTAssertEqual(read(place), "x")
        XCTAssertEqual(folder.names(in: temporary), [])
        XCTAssertEqual(told, ["Your mail app can't accept attachments from other apps. The archive is ready in Finder. RustyRAR removes it after a week, so save it elsewhere to keep it."])
        var info = stat()
        XCTAssertEqual(lstat(kept.exactPath, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        Mailer.removeOld(in: kept, days: 7, now: Date().addingTimeInterval(6.9 * 24 * 3600))
        XCTAssertEqual(folder.names(in: kept), [id])
        Mailer.removeOld(in: kept, days: 7, now: Date().addingTimeInterval(7.1 * 24 * 3600))
        XCTAssertEqual(folder.names(in: kept), [])
    }

    /// The mail app fails when we have stopped waiting for it.
    func testALateFailure() async throws {
        let archive = try folder.file("a.7z")
        mail.ending = nil
        let mailer = mailer(mail)
        await mailer.compose(archive)
        XCTAssertEqual(revealed, [])
        mail.end?(.failed)
        for _ in 1...200 where told.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(revealed, [archive])
        XCTAssertEqual(told.count, 1)
        mail.end?(.cancelled)
        mail.end?(.handedOver)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(told.count, 1)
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
        Mailer.removeOld(in: parent, days: 1)
        XCTAssertEqual(folder.names(in: parent).count, 2)
        Mailer.removeOld(in: parent, days: 1, now: Date().addingTimeInterval(23 * 3600))
        XCTAssertEqual(folder.names(in: parent).count, 2)
        Mailer.removeOld(in: parent, days: 1, now: Date().addingTimeInterval(25 * 3600))
        XCTAssertEqual(folder.names(in: parent), [foreign])
        // Never through a link.
        let target = folder.folder("target")
        mkdir(target.exactPath + "/" + old, 0o700)
        XCTAssertEqual(symlink(target.exactPath, folder.url.exactPath + "/link"), 0)
        Mailer.removeOld(in: folder.url.appending(exactName: "link"), days: 1, now: .distantFuture)
        XCTAssertEqual(folder.names(in: target), [old])
    }
}
