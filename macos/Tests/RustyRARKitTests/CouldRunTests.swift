import FinderShared
import UniformTypeIdentifiers
import XCTest
@testable import RustyRARKit

/// Only looks at files that it has written. Nothing here is opened or run.
final class CouldRunTests: XCTestCase {
    private var folder: TestFolder!
    override func setUpWithError() throws { folder = try TestFolder() }
    override func tearDown() { folder = nil }

    private func file(_ name: String, _ mode: mode_t = 0o644, _ text: String = "hello") throws -> URL {
        let file = try folder.file(name, Data(text.utf8))
        XCTAssertEqual(chmod(file.exactPath, mode), 0)
        return file
    }

    func testDocumentsOpenAsBefore() throws {
        let names = ["a.txt", "a.jpg", "a.JPEG", "a.png", "a.heic", "a.gif", "a.pdf", "a.rtf", "a.md", "a.csv", "a.html", "a.svg", "a.xml", "a.json", "a.docx", "a.xlsx", "a.pptx",
                     "a.mp3", "a.mp4", "a.mov", "a.zip", "a.7z", "a.c", "a.swift", "a.psd", "a.ics", "a.vcf", "a.eml"]
        for name in names {
            XCTAssertFalse(try couldRun(file(name)), name)
            // An archive from Windows or a FAT disk can mark every file as executable.
            XCTAssertFalse(try couldRun(file("x" + name, 0o755)), name + ", executable")
        }
        // Without a type that macOS knows, but nothing says that it could run.
        for name in ["notes", "a.xyzzy", "a.001"] { XCTAssertFalse(try couldRun(file(name)), name) }
    }

    func testWhatCouldRun() throws {
        let names = ["command", "tool", "COMMAND", "terminal", "term", "workflow", "action", "scpt", "applescript", "sh", "zsh", "fish", "py", "rb", "pl", "js", "jar", "class", "jnlp",
                     "pkg", "mpkg", "mobileconfig", "configprofile", "webloc", "inetloc", "fileloc", "url", "vncloc", "dmg", "iso", "img", "sparseimage", "cdr", "app", "prefPane",
                     "shortcut", "exe", "msi", "bat", "cmd", "ps1", "vbs", "lnk", "safariextz", "atloc", "nslloc", "ica", "rdp"]
        for (number, name) in names.enumerated() { XCTAssertTrue(try couldRun(file("\(number).\(name)")), name) }
    }

    func testExecutablePermission() throws {
        for name in ["program", "a.xyzzy", "a.command ", "a.v1 final", "python3.11"] {
            XCTAssertTrue(try couldRun(file(name, 0o755)), name)
            XCTAssertTrue(try couldRun(file("one " + name, 0o610)), name)
        }
    }

    /// The name of a link and what it leads to can differ.
    func testLinks() throws {
        let script = try file("a.command"), text = try file("a.txt")
        for (name, target, isRisky) in [("photo.jpg", script, true), ("b.command", text, true), ("b.txt", text, false)] {
            let link = folder.url.appending(exactName: name)
            XCTAssertEqual(symlink(target.exactPath, link.exactPath), 0)
            XCTAssertEqual(try couldRun(link), isRisky, name)
        }
        // It can't be opened at all.
        let lost = folder.url.appending(exactName: "lost.txt")
        XCTAssertEqual(symlink("nowhere", lost.exactPath), 0)
        XCTAssertFalse(try couldRun(lost))
    }

    /// The list counts also where macOS does not know the type.
    func testTheListAlone() {
        XCTAssertTrue(couldRun(nil, suffix: "workflow", isExecutable: false))
        XCTAssertTrue(couldRun(.shellScript, suffix: "txt", isExecutable: false))
        XCTAssertFalse(couldRun(.jpeg, suffix: "jpg", isExecutable: true))
        XCTAssertTrue(couldRun(nil, suffix: "", isExecutable: true))
        XCTAssertFalse(couldRun(nil, suffix: "", isExecutable: false))
    }

    func testHarmlessText() throws {
        let script = try file("a.command", 0o755, "#!/bin/sh\necho hi\n"), text = try XCTUnwrap(try harmlessText(script, in: folder.url))
        XCTAssertFalse(try couldRun(text))
        XCTAssertEqual(text.pathExtension, "txt")
        XCTAssertEqual(read(text), "#!/bin/sh\necho hi\n")
        XCTAssertEqual(access(text.exactPath, X_OK), -1)
        XCTAssertEqual(folder.names, [text.lastPathComponent])
        XCTAssertNil(try harmlessText(folder.file("a.pkg", Data([0x78, 0x61, 0x72, 0x21, 0, 0x1C])), in: folder.url))
    }
}
