import AppKit
import FinderShared
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import RustyRAR
@testable import RustyRARKit

/// Stands in for macOS. The real default apps are neither read nor changed.
@MainActor private final class FakeDefaultApps: DefaultAppService {
    static let us = "dev.rustyrar.native"
    var ours: Set<UTType> = []
    var allows = true
    var asked = 0
    /// The question stays open for so long.
    var onQuestion: () async -> Void = {}

    func type(for suffix: String) -> UTType? { UTType(importedAs: "dev.rustyrar.test." + (suffix == "tbz" ? "tbz2" : suffix)) }
    func app(for type: UTType) -> DefaultApp? {
        if ours.contains(type) { return DefaultApp(identifier: Self.us, name: "RustyRAR") }
        if type == self.type(for: "iso") { return DefaultApp(identifier: "a", name: "DiskImageMounter") }
        if ["cab", "001"].contains(where: { self.type(for: $0) == type }) { return nil }
        return DefaultApp(identifier: "b", name: type == self.type(for: "rar") ? "An App With a Very Long Name for Opening Many Kinds of Archives" : "Archive Utility")
    }
    func makeDefault(for type: UTType) async throws {
        asked += 1
        await onQuestion()
        if allows { ours.insert(type) } else { throw CocoaError(.userCancelled) }
    }
}

/// The settings window, which never gets on the screen here.
@MainActor final class SettingsWindowTests: XCTestCase {
    private var defaults: MemoryDefaults!
    private var system: FakeDefaultApps!
    private var settings: SettingsWindow!
    private var isExtensionOn = true
    private var opened = 0
    private var spoken: [String] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        defaults = MemoryDefaults()
        system = FakeDefaultApps()
        isExtensionOn = true
        opened = 0
        spoken = []
        make()
    }

    override func tearDown() async throws {
        settings.window.close()
        settings = nil
    }

    private func make() {
        let suffixes = ["zip", "7z", "rar", "tar", "tgz", "gz", "tzst", "zst", "zstd", "tbz2", "tbz", "bz2", "txz", "xz", "iso", "cab", "lha", "lzh", "001", "r00"]
        settings = SettingsWindow(
            model: SettingsModel(defaults: defaults, isExtensionOn: { [unowned self] in isExtensionOn }),
            apps: DefaultApps(suffixes: suffixes, identifier: FakeDefaultApps.us, system: system),
            defaults: defaults, openExtensionSettings: { [unowned self] in opened += 1 }, speak: { [unowned self] text, _ in spoken.append(text) })
    }

    private func settle() async throws {
        for _ in 1...6 {
            try await Task.sleep(for: .milliseconds(15))
            settings.window.contentView?.layoutSubtreeIfNeeded()
            settings.window.layoutIfNeeded()
        }
    }

    private func key(_ characters: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: settings.window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    // ---- Tests ----

    func testPages() async throws {
        XCTAssertEqual(settings.page, .general)
        try await settle()
        let window = settings.window, top = window.frame.maxY
        XCTAssertEqual(window.toolbar?.items.map(\.label), ["General", "Finder Menu", "File Types"])
        XCTAssertTrue(window.performKeyEquivalent(with: try key("2", 19, .command)))
        try await settle()
        XCTAssertEqual(settings.page, .finder)
        XCTAssertEqual(window.title, "Finder Menu")
        XCTAssertEqual(window.toolbar?.selectedItemIdentifier?.rawValue, "finder")
        XCTAssertEqual(window.frame.maxY, top, accuracy: 1)
        XCTAssertEqual(window.contentLayoutRect.width, 580, accuracy: 1)
        XCTAssertGreaterThan(window.contentLayoutRect.height, 300)
        // Remembered for the next window.
        make()
        XCTAssertEqual(settings.page, .finder)
        XCTAssertEqual(settings.window.title, "Finder Menu")
        XCTAssertTrue(settings.window.performKeyEquivalent(with: try key("\t", 48, .control)))
        XCTAssertEqual(settings.page, .fileTypes)
        XCTAssertTrue(settings.window.performKeyEquivalent(with: try key("\t", 48, .control)))
        XCTAssertEqual(settings.page, .general)
        XCTAssertTrue(settings.window.performKeyEquivalent(with: try key("\t", 48, [.control, .shift])))
        XCTAssertEqual(settings.page, .fileTypes)
        XCTAssertFalse(settings.window.performKeyEquivalent(with: try key("4", 21, .command)))
    }

    func testEscapeCloses() async throws {
        for page in SettingsPage.allCases {
            make()
            settings.select(page)
            try await settle()
            var closed = 0
            let watching = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: settings.window, queue: nil) { _ in closed += 1 }
            settings.window.cancelOperation(nil)
            XCTAssertEqual(closed, 1, "\(page)")
            NotificationCenter.default.removeObserver(watching)
        }
    }

    func testTheStateOfTheExtensionIsReadAgain() {
        XCTAssertTrue(settings.model.isExtensionOn)
        isExtensionOn = false
        settings.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertFalse(settings.model.isExtensionOn)
    }

    /// A line appears. The page grows downwards.
    func testTheTopStaysWhenThePageGrows() async throws {
        settings.select(.fileTypes)
        try await settle()
        let before = settings.window.frame
        system.allows = false
        await settings.apps.use(settings.apps.rows[0])
        try await settle()
        XCTAssertGreaterThan(settings.window.frame.height, before.height + 5)
        XCTAssertEqual(settings.window.frame.maxY, before.maxY, accuracy: 1)
    }

    func testAPageThatIsHigherThanTheScreen() {
        func size(_ height: CGFloat) -> CGSize { NSHostingController(rootView: SettingsPane(limit: 300) { Color.red.frame(height: height) }).view.fittingSize }
        XCTAssertEqual(size(100), CGSize(width: 580, height: 140))
        XCTAssertEqual(size(1000), CGSize(width: 580, height: 300))
    }

    /// Only the question that is open can still be answered.
    func testClosingCancelsWaitingTicks() async throws {
        settings.select(.fileTypes)
        var isOpen = true
        system.onQuestion = { while isOpen { try? await Task.sleep(nanoseconds: 1_000_000) } }
        settings.tick(settings.apps.rows[0], true)
        settings.tick(settings.apps.rows[1], true)
        while system.asked == 0 || !settings.apps.rows[1].isAsking { await Task.yield() }
        settings.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        // A cancelled sleep ends at once, so the answer comes here.
        isOpen = false
        while settings.apps.isAsking { await Task.yield() }
        XCTAssertEqual(system.asked, 1)
        XCTAssertFalse(settings.apps.rows[1].isTicked)
        XCTAssertNil(settings.apps.rows[1].note)
        XCTAssertEqual(spoken, [])
    }

    func testVoiceOverHearsTheResultOfAll() async throws {
        settings.select(.fileTypes)
        system.allows = false
        settings.useAll()
        while spoken.isEmpty { await Task.yield() }
        XCTAssertEqual(spoken, ["RustyRAR did not become the app for: .zip. The other types were not tried."])
        system.allows = true
        settings.useAll()
        while spoken.count < 2 { await Task.yield() }
        XCTAssertEqual(spoken[1], "RustyRAR now opens all of these types, except disk images.")
        let rows = settings.apps.rows
        XCTAssertEqual(DefaultApps.AllResult(changed: 3, failed: [rows[6], rows[7]], isStopped: false).text, "RustyRAR did not become the app for: .tzst; .zst, .tar.zst.")
    }

    /// With a fixed list, as each Mac can know other names.
    func testOtherNamesOfAType() {
        XCTAssertEqual(DefaultApps.Row(type: .gzip, suffixes: ["gz"]).title(known: ["gz", "GZ", "gzip"]), ".gz, .tar.gz, .gzip")
        XCTAssertEqual(DefaultApps.Row(type: .bz2, suffixes: ["bz2"]).title(known: ["bz2", "bz"]), ".bz2, .tar.bz2, .bz")
        XCTAssertEqual(DefaultApps.Row(type: .diskImage, suffixes: ["iso"]).title(known: []), ".iso – disk image")
        // Those of this Mac are shown, whatever they are.
        let row = DefaultApps.Row(type: .gzip, suffixes: ["gz"])
        XCTAssertEqual(row.title, row.title(known: UTType.gzip.tags[.filenameExtension] ?? []))
    }

    /// A type that RustyRAR can be the app for must open as an archive, not in the window for compressing.
    func testEachNameInTheRowsIsAnArchive() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Info.plist")
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
        // What macOS 27 knows besides the declared names. Any other type has only its own.
        let known = ["gz": ["gz", "gzip"], "bz2": ["bz2", "bz"], "tbz2": ["tbz2", "tbz"]]
        let names = DefaultApps.declaredSuffixes(in: info).flatMap { DefaultApps.Row(type: .data, suffixes: [$0]).names(known: known[$0] ?? [$0]) }
        XCTAssertTrue(Set([".zip", ".gzip", ".bz", ".tar.gz", ".001"]).isSubset(of: names), "\(names)")
        for name in names { XCTAssertTrue(isArchive(URL(exactPath: "/x/a" + name)), name) }
    }

    func testTextsOfTheRows() {
        settings.select(.fileTypes)
        XCTAssertEqual(settings.apps.rows.map(\.title), [
            ".zip", ".7z", ".rar", ".tar", ".tgz", ".gz, .tar.gz", ".tzst", ".zst, .tar.zst", ".zstd", ".tbz2, .tbz", ".bz2, .tar.bz2", ".txz", ".xz, .tar.xz",
            ".iso – disk image", ".cab", ".lha", ".lzh", ".001 – first part of a split archive", ".r00 – part of a split RAR",
        ])
        XCTAssertEqual(settings.apps.rows[0].appText, "Opens with Archive Utility")
        XCTAssertEqual(settings.apps.rows[14].appText, "No app opens it")
        XCTAssertEqual(system.asked, 0)
    }

    // ---- Pictures to look at ----

    /// Only with RUSTYRAR_PICTURES, the folder for them. Nothing gets on the screen.
    func testPictures() async throws {
        guard let target = ProcessInfo.processInfo.environment["RUSTYRAR_PICTURES"] else { throw XCTSkip("no folder for pictures") }
        func save(_ name: String, dark: Bool = false) async throws {
            let window = settings.window
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await settle()
            let view = try XCTUnwrap(window.contentView?.superview)
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
                NSColor.windowBackgroundColor.setFill()
                view.bounds.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            view.cacheDisplay(in: view.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(exactPath: target).appending(exactName: name + ".png"))
        }
        func both(_ name: String) async throws {
            try await save(name + "-light")
            try await save(name + "-dark", dark: true)
        }
        try await both("general")
        settings.model.general.format = .tar
        settings.model.general.afterExtracting = .showInFinder
        try await save("general-tar")
        settings.select(.finder)
        try await both("finder")
        isExtensionOn = false
        settings.refresh()
        settings.model.menu = FinderMenuSettings(enabled: [], useSubmenu: false)
        try await save("finder-off-and-empty")
        settings.select(.fileTypes)
        try await both("file-types")
        let rows = settings.apps.rows
        await settings.apps.use(rows[0])
        settings.apps.explain(rows[0])
        system.allows = false
        await settings.apps.use(rows[1])
        try await save("file-types-notes")
    }
}
