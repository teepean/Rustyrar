import XCTest
@testable import RustyRARKit

final class RecentArchivesTests: XCTestCase {
    func testTemporaryCopiesAreNotKept() async throws {
        for path in [NSTemporaryDirectory() + "dev.rustyrar.native.opened.1.2/1/inner.zip", RequestHandler.emailFolder.exactPath + "/X/mail.7z",
                     "/tmp/a.zip", "/private/tmp/a.zip", "/var/folders/xx/yy/T/com.example/a.zip"] {
            let isKept = await RecentArchives.isKept(URL(exactPath: path))
            XCTAssertFalse(isKept, path)
        }
        for path in ["/Users/x/Downloads/a.zip", "/Volumes/tmp/a.zip", "/private/tmp-not/a.zip"] {
            let isKept = await RecentArchives.isKept(URL(exactPath: path))
            XCTAssertTrue(isKept, path)
        }
    }

    /// Also one that is there, through a link to its folder.
    func testALinkToATemporaryFolder() async throws {
        let folder = URL(exactPath: NSTemporaryDirectory()).appending(exactName: "RecentTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copies = folder.appending(exactName: "copies"), link = folder.appending(exactName: "link")
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: copies)
        XCTAssertTrue(FileManager.default.createFile(atPath: copies.appending(exactName: "a.zip").exactPath, contents: nil))
        let copy = await RecentArchives.isKept(link.appending(exactName: "a.zip"), temporary: [copies])
        XCTAssertFalse(copy)
        let other = await RecentArchives.isKept(folder.appending(exactName: "b.zip"), temporary: [copies])
        XCTAssertTrue(other)
    }

    func testTitles() {
        let archives = ["/a/one/photos.zip", "/a/two/photos.zip", "/a/bad\nname\u{202E}.7z"].map { URL(exactPath: $0) }
        XCTAssertEqual(RecentArchives.titles(of: archives), ["photos.zip – one", "photos.zip – two", "bad name .7z"])
        XCTAssertEqual(RecentArchives.titles(of: []), [])
    }
}
