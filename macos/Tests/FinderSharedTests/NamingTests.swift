import FinderShared
import XCTest

private func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: false) }

private func baseName(_ paths: [String], folders: [String] = []) -> String {
    archiveBaseName(for: paths.map(url), isDirectory: { folders.contains($0.path) })
}

final class NamingTests: XCTestCase {
    func testNaming() {
        XCTAssertEqual(baseName(["/x/a.txt"]), "a")
        XCTAssertEqual(baseName(["/x/my.app"], folders: ["/x/my.app"]), "my.app")
        XCTAssertEqual(baseName(["/x/Stuff/a.txt", "/x/Stuff/b.txt"]), "Stuff")
        XCTAssertEqual(baseName(["/x/Stuff.d/a", "/x/Stuff.d/b"]), "Stuff.d")
        XCTAssertEqual(baseName(["/x/one.two.three.txt"]), "one.two.three")
        XCTAssertEqual(baseName(["/x/a.tar.gz"]), "a.tar")
        XCTAssertEqual(baseName(["/x/noextension"]), "noextension")
        // The first item's folder, when the items come from different ones.
        XCTAssertEqual(baseName(["/x/First/a", "/x/Second/b"]), "First")
    }

    /// An archive beside the originals must not be invisible.
    func testHiddenNamesAreNotKeptHidden() {
        XCTAssertEqual(baseName(["/x/.env"]), "env")
        XCTAssertEqual(baseName(["/x/.env.local"]), "env")
        XCTAssertEqual(baseName(["/x/.config"], folders: ["/x/.config"]), "config")
        XCTAssertEqual(baseName(["/x/.hidden/a", "/x/.hidden/b"]), "hidden")
    }

    func testDisksTopFolder() {
        XCTAssertEqual(baseName(["/a.txt"]), "a")
        XCTAssertEqual(baseName(["/a.txt", "/b.txt"]), "Archive")
        XCTAssertEqual(baseName(["/"], folders: ["/"]), "Archive")
        XCTAssertEqual(baseName(["/Volumes/Disk/a", "/Volumes/Disk/b"]), "Disk")
    }

    func testNeverEmptyOrWithSeparators() {
        XCTAssertEqual(baseName([]), "Archive")
        XCTAssertEqual(baseName(["/x/..."]), "Archive")
        XCTAssertEqual(baseName(["/x/12:30.txt"]), "12-30")
        XCTAssertEqual(baseName(["/x/a:b/c", "/x/a:b/d"]), "a-b")
        XCTAssertEqual(baseName(["/x/: "], folders: ["/x/: "]), "- ")
    }

    /// A `:` or a dot followed by a combining mark or joiner is one `Character` with it.
    func testSeparatorsAndLeadingDotsAreFoundInsideCharacters() {
        func scalars(_ string: String) -> [Unicode.Scalar] { Array(string.unicodeScalars) }
        XCTAssertEqual(scalars(baseName(["/x/a:\u{301}b.txt"])), scalars("a-\u{301}b"))
        XCTAssertEqual(scalars(baseName(["/x/a:\u{200D}b.txt"])), scalars("a-\u{200D}b"))
        XCTAssertEqual(scalars(baseName(["/x/.\u{301}env"])), scalars("\u{301}env"))
        XCTAssertEqual(scalars(baseName(["/x/.\u{200D}env"])), scalars("\u{200D}env"))
    }

    func testVeryLongNamesLeaveRoomForASuffix() {
        let long = baseName(["/x/" + String(repeating: "ä", count: 127)])
        XCTAssertLessThanOrEqual(long.utf8.count, 240)
        XCTAssertTrue(long.hasPrefix("äää"))
    }

    func testUniqueURL() {
        let directory = URL(fileURLWithPath: "/x", isDirectory: true)
        func unique(_ name: String, taken: Set<String>) -> String {
            uniqueURL(in: directory, name: name, exists: { taken.contains($0.lastPathComponent) }).path
        }
        XCTAssertEqual(unique("a.7z", taken: []), "/x/a.7z")
        XCTAssertEqual(unique("a.7z", taken: ["a.7z"]), "/x/a 2.7z")
        XCTAssertEqual(unique("a.7z", taken: ["a.7z", "a 2.7z"]), "/x/a 3.7z")
        XCTAssertEqual(unique("v1.2.zip", taken: ["v1.2.zip"]), "/x/v1.2 2.zip")
        XCTAssertEqual(unique("a.tar.gz", taken: ["a.tar.gz"]), "/x/a 2.tar.gz")
        XCTAssertEqual(unique("a.tar.gzip", taken: ["a.tar.gzip"]), "/x/a 2.tar.gzip")
        XCTAssertEqual(unique("folder", taken: ["folder"]), "/x/folder 2")
        XCTAssertEqual(unique(".env", taken: [".env"]), "/x/.env 2")
    }

    func testIsArchive() {
        let yes = [
            "a.zip", "a.7z", "a.rar", "a.tar", "a.tar.gz", "a.tgz", "a.tar.zst", "a.tzst", "a.gz", "a.zst",
            "a.zstd", "a.bz2", "a.xz", "a.tar.bz2", "a.tbz", "a.tbz2", "a.tar.xz", "a.txz", "a.iso", "a.cab",
            "a.lha", "a.lzh", "a.001", "a.7z.001", "a.part1.rar", "a.part12.rar", "a.r00", "A.ZIP", "a.Tar.Gz",
            "a.gzip", "a.bz", "a.tar.gzip", "a.tar.bz", "a.GZIP",
        ]
        let no = ["a.txt", "a", "zip", ".zip", "a.zipx", "a.sit", "a.002", "a.r01", "a.dmg", "a.zip.txt", ".001", ".gzip", "abz"]
        for file in yes { XCTAssertTrue(isArchive(url("/x/" + file)), file) }
        for file in no { XCTAssertFalse(isArchive(url("/x/" + file)), file) }
        XCTAssertFalse(isArchive(URL(fileURLWithPath: "/x/a.zip", isDirectory: true)))
    }

    /// Finder shows a folder with such a name as an app that does not work, and the files could go into an installed one.
    func testTheFolderIsNoPackage() {
        for (name, folder) in [("Foo.app.zip", "Foo"), ("Foo.APP.tar.gz", "Foo"), ("Foo.app.7z.001", "Foo"), ("a b.framework.7z", "a b"), ("x.prefPane.zip", "x"),
                               ("x.pkg.zip", "x"), ("x.bundle.app.zip", "x"), ("x.appex.zip", "x"), ("x.kext.zip", "x"), ("notes.rtfd.zip", "notes"),
                               ("a\u{301}.app.zip", "a\u{301}"), (".app.zip", "archive"),
                               // No packages.
                               ("Foo.zip", "Foo"), ("v1.2.zip", "v1.2"), ("a.txt.zip", "a.txt"), ("a.xyzzy.zip", "a.xyzzy"), ("app.zip", "app"), ("Foo.app 2.zip", "Foo.app 2")] {
            let archive = url("/x/" + name)
            XCTAssertEqual(Array(extractFolderName(archive).utf8), Array(folder.utf8), name)
            // The title in Finder says the same.
            let titles = menuModel(for: [archive], isDirectory: { _ in false }, settings: FinderMenuSettings(useSubmenu: false))
            XCTAssertTrue(titles.contains { if case .item("Extract to \"\(folder)/\"", _, _) = $0 { return true } else { return false } }, name)
        }
    }
}
