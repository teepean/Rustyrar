import FinderShared
import XCTest

final class SettingsTests: XCTestCase {
    private var folder: URL!
    private var suite = ""
    private var defaults: UserDefaults!

    // A suite named by a path is kept there, not in the user's preferences.
    override func setUpWithError() throws {
        folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("FinderSharedTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suite = folder.appendingPathComponent("settings").path
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: folder)
    }

    private var stored: [String: Any] { defaults.persistentDomain(forName: suite) ?? [:] }

    func testDefaultsAreAllOn() {
        let settings = FinderMenuSettings(defaults: defaults)
        XCTAssertEqual(settings, FinderMenuSettings())
        XCTAssertEqual(settings.enabled, Set(FinderCommand.allCases))
        XCTAssertTrue(settings.useSubmenu)
        XCTAssertTrue(settings.showIcons)
    }

    func testReadingWritesNothing() {
        _ = FinderMenuSettings(defaults: defaults)
        XCTAssertTrue(stored.isEmpty, "\(stored)")
    }

    func testRoundTrip() {
        let settings = FinderMenuSettings(enabled: [.open, .checksum], useSubmenu: false, showIcons: false)
        settings.save(to: defaults)
        XCTAssertEqual(FinderMenuSettings(defaults: UserDefaults(suiteName: suite)!), settings)
        FinderMenuSettings().save(to: defaults)
        XCTAssertEqual(FinderMenuSettings(defaults: defaults), FinderMenuSettings())
    }

    func testTurnedOffCommandsAreSaved() {
        var settings = FinderMenuSettings()
        settings.enabled.remove(.test)
        settings.save(to: defaults)
        XCTAssertEqual(stored["finderDisabledCommands"] as? [String], ["test"])
    }

    func testUnknownSavedCommandIsIgnored() {
        defaults.set(["test", "fromTheFuture"], forKey: "finderDisabledCommands")
        var expected = FinderMenuSettings()
        expected.enabled.remove(.test)
        XCTAssertEqual(FinderMenuSettings(defaults: defaults), expected)
    }

    func testDamagedValuesMeanTheDefaults() {
        for damaged: Any in ["test", 7, ["test", 7] as [Any], ["a": "b"]] {
            defaults.set(damaged, forKey: "finderDisabledCommands")
            defaults.set("damaged", forKey: "finderUseSubmenu")
            defaults.set([1], forKey: "finderShowIcons")
            XCTAssertEqual(FinderMenuSettings(defaults: defaults), FinderMenuSettings(), "\(damaged)")
        }
    }
}
