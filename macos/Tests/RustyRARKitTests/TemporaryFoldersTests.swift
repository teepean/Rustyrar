import FinderShared
import XCTest
@testable import RustyRARKit

final class TemporaryFoldersTests: XCTestCase {
    private var folder: TestFolder!
    override func setUpWithError() throws { folder = try TestFolder() }
    override func tearDown() { folder = nil }

    private func mode(_ url: URL) -> mode_t {
        var info = stat()
        return lstat(url.exactPath, &info) == 0 ? info.st_mode & 0o777 : 0
    }

    func testEachFolderIsNewAndPrivate() throws {
        let folders = TemporaryFolders(in: folder.url)
        let (a, b) = (try folders.make(), try folders.make())
        XCTAssertNotEqual(a, b)
        XCTAssertEqual([mode(a), mode(b), mode(folders.own)], [0o700, 0o700, 0o700])
        XCTAssertEqual(folder.names.count, 1)
        folders.remove(a)
        XCTAssertEqual(folder.names(in: folders.own), [b.lastPathComponent])
        folders.remove(folder.url)
        XCTAssertEqual(folder.names.count, 1)
        folders.removeAll()
        XCTAssertEqual(folder.names, [])
    }

    func testAFolderOfOthersIsNotUsed() throws {
        let folders = TemporaryFolders(in: folder.url)
        let other = folder.folder("other")
        XCTAssertEqual(symlink(other.exactPath, folders.own.exactPath), 0)
        XCTAssertThrowsError(try folders.make())
        folders.removeAll()
        XCTAssertEqual(folder.names(in: folder.url).count, 2)
    }

    func testOnlyOldFoldersOfOursAreRemoved() throws {
        let me = getpid(), start = try XCTUnwrap(startTime(of: me))
        let prefix = TemporaryFolders.prefix
        // No process has so high a number.
        let dead = "99999999.5", reused = "\(me).\(start - 1)"
        let keep = ["\(me).\(start)", "1.0", "99999999", "99999999.5.6", "099999999.5", "x.5", ".5", "-5.5", ""]
        for name in keep + [dead, reused] {
            try folderWithContents(prefix + name)
        }
        try folderWithContents("dev.rustyrar.native.email")
        try folder.file(prefix + "99999998.5")
        let outside = folder.folder("outside")
        XCTAssertTrue(FileManager.default.createFile(atPath: outside.exactPath + "/kept", contents: Data()))
        XCTAssertEqual(symlink(outside.exactPath, folder.url.exactPath + "/" + prefix + "99999997.5"), 0)

        TemporaryFolders(in: folder.url).removeOld()
        XCTAssertEqual(Set(folder.names), Set(keep.map { prefix + $0 } + ["dev.rustyrar.native.email", prefix + "99999998.5",
                                                                         prefix + "99999997.5", "outside"]))
        XCTAssertEqual(folder.names(in: outside), ["kept"])
    }

    /// With a link that leads out, and a folder that can't be written.
    private func folderWithContents(_ name: String) throws {
        let new = folder.folder(name)
        let locked = new.appending(exactName: "locked")
        XCTAssertEqual(mkdir(locked.exactPath, 0o755), 0)
        XCTAssertTrue(FileManager.default.createFile(atPath: locked.exactPath + "/a", contents: Data()))
        XCTAssertEqual(symlink(folder.url.exactPath + "/outside", locked.exactPath + "/link"), 0)
        XCTAssertEqual(chmod(locked.exactPath, 0o555), 0)
        addTeardownBlock { chmod(locked.exactPath, 0o755) }
    }

    func testAnotherRunningCopyKeepsItsFolder() throws {
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["30"]
        try other.run()
        let name = TemporaryFolders.prefix + "\(other.processIdentifier).\(try XCTUnwrap(startTime(of: other.processIdentifier)))"
        try folderWithContents(name)
        TemporaryFolders(in: folder.url).removeOld()
        XCTAssertEqual(folder.names, [name])
        other.terminate()
        other.waitUntilExit()
        TemporaryFolders(in: folder.url).removeOld()
        XCTAssertEqual(folder.names, [])
    }
}
