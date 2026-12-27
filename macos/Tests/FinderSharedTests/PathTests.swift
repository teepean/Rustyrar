import FinderShared
import XCTest

final class PathTests: XCTestCase {
    /// `String` calls these equal, so the bytes are compared.
    private let composed = "/x/\u{E4} \u{1F600}+&%#;?\n.txt"
    private let decomposed = "/x/a\u{308}.txt"

    func testPathsKeepTheirBytes() {
        for path in [composed, decomposed, "/", "/x"] {
            let url = URL(exactPath: path)
            XCTAssertEqual(Array(url.exactPath.utf8), Array(path.utf8))
            XCTAssertTrue(url.isFileURL)
        }
    }

    func testUniqueNamesKeepTheirBytes() {
        let folder = URL(exactPath: "/\u{E4}")
        let first = uniqueURL(in: folder, name: "\u{E4}.7z", exists: { _ in false })
        XCTAssertEqual(Array(first.exactPath.utf8), Array("/\u{E4}/\u{E4}.7z".utf8))
        let taken = [first.exactPath]
        let second = uniqueURL(in: folder, name: "\u{E4}.7z", exists: { taken.contains($0.exactPath) })
        XCTAssertEqual(Array(second.exactPath.utf8), Array("/\u{E4}/\u{E4} 2.7z".utf8))
        XCTAssertEqual(uniqueURL(in: URL(exactPath: "/"), name: "a.7z", exists: { _ in false }).exactPath, "/a.7z")
    }

    func testArchiveNamesKeepTheirBytes() {
        let name = archiveBaseName(for: [URL(exactPath: "/x/\u{E4}.txt")], isDirectory: { _ in false })
        XCTAssertEqual(Array(name.utf8), Array("\u{E4}".utf8))
        let folder = archiveBaseName(for: [URL(exactPath: "/\u{E4}/1"), URL(exactPath: "/\u{E4}/2")],
                                     isDirectory: { _ in false })
        XCTAssertEqual(Array(folder.utf8), Array("\u{E4}".utf8))
    }
}
