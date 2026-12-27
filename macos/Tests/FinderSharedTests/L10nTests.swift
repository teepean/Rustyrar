import FinderShared
import XCTest

final class L10nTests: XCTestCase {
    func testMissingTextFallsBackToTheKey() {
        XCTAssertEqual(L("Extract Here"), "Extract Here")
    }

    func testTranslationComesFromTheBundle() throws {
        // A new folder of our own, removed again by its full path.
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("L10nTests-\(UUID().uuidString).bundle")
        let lproj = folder.appendingPathComponent("en.lproj")
        try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "\"Extract Here\" = \"Pura tähän\";".write(
            to: lproj.appendingPathComponent("Localizable.strings"), atomically: true, encoding: .utf8)
        let bundle = try XCTUnwrap(Bundle(url: folder))
        XCTAssertEqual(L("Extract Here", bundle: bundle), "Pura tähän")
        XCTAssertEqual(L("Test Archive", bundle: bundle), "Test Archive")
    }
}
