import FinderShared
import XCTest
@testable import RustyRARKit

/// Nothing here reads or changes the preferences of the user, or whether the Finder extension is on.
@MainActor final class SettingsTests: XCTestCase {
    private var defaults: MemoryDefaults!
    private var isOn = false
    private var model: SettingsModel!

    override func setUp() async throws {
        defaults = MemoryDefaults()
        isOn = false
        model = SettingsModel(defaults: defaults, isExtensionOn: { [unowned self] in isOn })
    }

    private var savedMenu: FinderMenuSettings { FinderMenuSettings(defaults: defaults) }
    private var savedGeneral: GeneralSettings { GeneralSettings(defaults: defaults) }

    // ---- The Finder menu ----

    func testChangesOfTheMenuAreSavedAtOnce() {
        model.menu.enabled.remove(.test)
        XCTAssertEqual(savedMenu.enabled, Set(FinderCommand.allCases).subtracting([.test]))
        model.menu.useSubmenu = false
        XCTAssertFalse(savedMenu.useSubmenu)
        model.menu.showIcons = false
        XCTAssertFalse(savedMenu.showIcons)
        XCTAssertEqual(SettingsModel(defaults: defaults, isExtensionOn: { false }).menu, model.menu)
    }

    func testSelectAll() {
        model.menu = FinderMenuSettings(enabled: [.open], useSubmenu: false, showIcons: false)
        XCTAssertFalse(model.isMenuEmpty)
        model.selectAll()
        XCTAssertEqual(savedMenu, FinderMenuSettings(useSubmenu: false, showIcons: false))
    }

    func testRestoreDefaults() {
        model.menu = FinderMenuSettings(enabled: [.open], useSubmenu: false, showIcons: false)
        model.general = GeneralSettings(format: .zip, level: .store, afterExtracting: .showInFinder)
        model.restoreMenuDefaults()
        XCTAssertEqual(model.menu, FinderMenuSettings())
        XCTAssertEqual(savedMenu, FinderMenuSettings())
        // It is a button of the Finder page only.
        XCTAssertEqual(savedGeneral.format, .zip)
    }

    func testAMenuWithoutItems() {
        FinderCommand.allCases.forEach { model.menu.enabled.remove($0) }
        XCTAssertTrue(model.isMenuEmpty)
        XCTAssertEqual(savedMenu.enabled, [])
    }

    func testTheStateOfTheExtension() {
        XCTAssertFalse(model.isExtensionOn)
        isOn = true
        model.refresh()
        XCTAssertTrue(model.isExtensionOn)
    }

    // ---- General ----

    func testGeneralIsSavedAtOnce() {
        XCTAssertEqual(model.general, GeneralSettings(format: .sevenZ, level: .normal, afterExtracting: .nothing))
        model.general.format = .tarZst
        model.general.level = .fast
        model.general.afterExtracting = .showInFinder
        XCTAssertEqual(savedGeneral, GeneralSettings(format: .tarZst, level: .fast, afterExtracting: .showInFinder))
        XCTAssertEqual(model.menu, FinderMenuSettings())
    }

    func testUltraOnlyFor7z() {
        XCTAssertEqual(model.formats, [.zip, .sevenZ, .tar, .tarGz, .tarZst])
        model.general.level = .ultra
        XCTAssertEqual(savedGeneral.level, .ultra)
        model.general.format = .zip
        XCTAssertEqual(savedGeneral, GeneralSettings(format: .zip, level: .maximum))
        XCTAssertEqual(model.general, savedGeneral)
        XCTAssertFalse(model.levels.contains(.ultra))
        model.general.format = .tar
        XCTAssertEqual(model.levels, [])
    }

    func testDamagedValuesMeanTheDefaults() {
        for damaged: Any in ["nonsense", 7, ["a"], "rar", "gz"] {
            for key in ["defaultFormat", "defaultLevel", "afterExtracting"] { defaults.set(damaged, forKey: key) }
            XCTAssertEqual(savedGeneral, GeneralSettings(), "\(damaged)")
        }
        defaults.set("zip", forKey: "defaultFormat")
        defaults.set("ultra", forKey: "defaultLevel")
        XCTAssertEqual(savedGeneral.level, .maximum)
    }

    func testReadingWritesNothing() {
        XCTAssertNil(defaults.object(forKey: "defaultFormat"))
        XCTAssertNil(defaults.object(forKey: "finderDisabledCommands"))
    }
}
