import FinderShared
import XCTest
@testable import RustyRARKit

@MainActor final class ExtractFormTests: XCTestCase {
    private var folder: TestFolder!
    private var defaults: MemoryDefaults!

    override func setUp() async throws {
        folder = try TestFolder()
        defaults = MemoryDefaults()
    }

    /// Removes it. XCTest keeps the test itself until the end.
    override func tearDown() async throws {
        folder = nil
        defaults = nil
    }

    private func make(_ archives: [URL]) async -> ExtractForm {
        await ExtractForm.make(for: archives, engine: RustEngine(), defaults: defaults)
    }

    func testOneArchive() async throws {
        let form = await make([try folder.file("a.zip")])
        XCTAssertEqual(form.folder, folder.url)
        XCTAssertEqual(form.existing, .ask)
        let target = folder.folder("t")
        form.folder = target
        form.usesOwnFolders = false
        XCTAssertEqual(form.target, target)
        XCTAssertEqual(form.jobs().map(\.work), [.extract(ExtractRequest(archivePath: folder.url.appending(exactName: "a.zip"), target: .custom(target)))])
        XCTAssertNil(form.jobs()[0].existing)
        form.password = "p"
        form.existing = .skip
        guard case .extract(let request) = form.jobs()[0].work else { return XCTFail() }
        XCTAssertEqual(request.password, "p")
        // Nothing is replaced unless the user chose exactly that.
        XCTAssertFalse(request.overwrite)
        XCTAssertEqual(form.jobs()[0].existing, .skip)
        XCTAssertFalse(form.replaces)
        form.existing = .replace
        XCTAssertTrue(form.replaces)
    }

    /// As in 7-Zip.
    func testOneArchiveGetsAFolderWithItsName() async throws {
        let archive = try folder.file("my photos.tar.gz"), form = await make([archive])
        XCTAssertTrue(form.usesOwnFolders)
        XCTAssertEqual(form.ownFolderName, "my photos")
        let proposed = folder.url.appending(exactName: "my photos")
        XCTAssertEqual(form.target, proposed)
        XCTAssertEqual(form.jobs().map(\.work), [.extract(ExtractRequest(archivePath: archive, target: .custom(proposed), ownFolder: "my photos"))])
        // Remembered without the name, which is about this archive only.
        form.folder = folder.folder("t")
        XCTAssertEqual(form.target, folder.url.appending(exactName: "t").appending(exactName: "my photos"))
        form.save()
        let next = await make([archive])
        XCTAssertEqual(next.recentFolders.map(\.lastPathComponent), ["t"])
        let isNew = await next.canStart()
        XCTAssertTrue(isNew)
        // It can exist. The files go into it, and the user is asked about those with the same names.
        XCTAssertEqual(mkdir(proposed.exactPath, 0o755), 0)
        var isRight = await next.canStart()
        XCTAssertTrue(isRight)
        // But not as a file.
        rmdir(proposed.exactPath)
        try folder.file("my photos")
        isRight = await next.canStart()
        XCTAssertFalse(isRight)
        XCTAssertEqual(next.trouble, "\"my photos\" is a file, not a folder.")
        next.usesOwnFolders = false
        XCTAssertNil(next.trouble)
        isRight = await next.canStart()
        XCTAssertTrue(isRight)
    }

    func testAFolderForEachArchive() async throws {
        let other = folder.folder("other")
        let archives = [try folder.file("a.zip"), try folder.file("b.tar.gz"), URL(exactPath: other.exactPath + "/A.7z"), try folder.file("a.7z")]
        let form = await make(archives)
        XCTAssertTrue(form.usesOwnFolders)
        XCTAssertNil(form.ownFolderName)
        XCTAssertEqual(form.target, folder.url)
        func targets() -> [String] {
            form.jobs().map { job in
                guard case .extract(let request) = job.work, case .custom(let target) = request.target else { return "?" }
                return String(target.exactPath.dropFirst(folder.url.exactPath.count))
            }
        }
        // Two archives with the same name do not mix.
        XCTAssertEqual(targets(), ["/a", "/b", "/A 2", "/a 3"])
        form.usesOwnFolders = false
        XCTAssertEqual(targets(), ["", "", "", ""])
    }

    func testWhyItCannotStart() async throws {
        let archive = try folder.file("a.zip"), form = await make([archive]), locked = folder.folder("locked")
        var isRight = await form.canStart()
        XCTAssertTrue(isRight)
        isRight = await form.canStart { "changed" }
        XCTAssertFalse(isRight)
        XCTAssertEqual(form.trouble, "changed")
        chmod(locked.exactPath, 0o500)
        form.folder = locked
        XCTAssertNil(form.trouble)
        isRight = await form.canStart()
        XCTAssertFalse(isRight)
        XCTAssertEqual(form.trouble, "You don't have permission to write to this folder.")
        form.folder = folder.url
        unlink(archive.exactPath)
        isRight = await form.canStart()
        XCTAssertFalse(isRight)
        XCTAssertEqual(form.trouble, "\"a.zip\" no longer exists.")
        XCTAssertFalse(form.isStarting)
    }

    func testLastFolders() async throws {
        let archive = try folder.file("a.zip")
        for number in 1...10 {
            let form = await make([archive])
            form.folder = folder.folder("f\(number)")
            form.password = "secret"
            form.save()
        }
        var form = await make([archive])
        XCTAssertEqual(form.recentFolders.map(\.lastPathComponent), ["f10", "f9", "f8", "f7", "f6"])
        // The usual place is still the folder of the archive.
        XCTAssertEqual(form.folder, folder.url)
        form.folder = form.recentFolders[2]
        form.save()
        rmdir(folder.url.exactPath + "/f10")
        form = await make([archive])
        XCTAssertEqual(form.recentFolders.map(\.lastPathComponent), ["f8", "f9", "f7", "f6", "f5"])
        XCTAssertEqual(form.password, "")
        // The folder of the archive is offered anyway.
        form.save()
        form = await make([archive])
        XCTAssertFalse(form.recentFolders.contains(folder.url))
    }
}
