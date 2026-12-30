import AppKit
import FinderShared
import XCTest
@testable import RustyRAR
@testable import RustyRARKit

/// The menu bar. Nothing gets on the screen, and nothing is read from or written to the list of macOS.
@MainActor final class MenuTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }

    private func menu(_ archives: [URL] = []) -> NSMenu { makeMainMenu(recent: RecentMenu { archives }) }
    private func all(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(all) ?? []) } }

    private func shortcut(_ item: NSMenuItem) -> String {
        guard !item.keyEquivalent.isEmpty else { return "" }
        let modifiers: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let keys = [String(UnicodeScalar(NSUpArrowFunctionKey)!): "↑", String(UnicodeScalar(NSDownArrowFunctionKey)!): "↓"]
        return " " + modifiers.filter { item.keyEquivalentModifierMask.contains($0.0) }.map(\.1).joined() + (keys[item.keyEquivalent] ?? item.keyEquivalent.uppercased())
    }

    func testMenuBar() throws {
        let bar = menu()
        XCTAssertEqual(bar.items.map(\.title), ["RustyRAR", "File", "Edit", "View", "Go", "Window", "Help"])
        func lines(_ title: String) -> [String] {
            (bar.items.first { $0.title == title }?.submenu?.items ?? []).map { $0.isSeparatorItem ? "-" : $0.title + shortcut($0) }
        }
        XCTAssertEqual(lines("File"), [
            "New Archive… ⌘N", "Open… ⌘O", "Open Recent", "-", "Close ⌘W", "Close All ⌥⌘W", "-", "Open Selected Item ⌘↓", "Quick Look ⌘Y", "-",
            "Extract Here ⌘E", "Extract to New Folder", "Extract Files… ⇧⌘E", "-", "Test ⌘T", "Load Again ⌘R",
        ])
        XCTAssertEqual(lines("Edit"), ["Undo ⌘Z", "Redo ⇧⌘Z", "-", "Cut ⌘X", "Copy ⌘C", "Paste ⌘V", "Delete", "Select All ⌘A", "-", "Find ⌘F"])
        XCTAssertEqual(lines("View"), ["Columns", "-", "Enter Full Screen ⌃⌘F"])
        XCTAssertEqual(lines("Go"), ["Back ⌘[", "Forward ⌘]", "Enclosing Folder ⌘↑"])
        // macOS adds the open windows below.
        XCTAssertEqual(lines("Window").prefix(5), ["Minimize ⌘M", "Minimize All ⌥⌘M", "Zoom", "-", "Bring All to Front"])
        XCTAssertEqual(lines("Help"), ["Set Up the Finder Menu…"])
        XCTAssertTrue(NSApp.windowsMenu === bar.items[5].submenu)
        XCTAssertTrue(NSApp.helpMenu === bar.items[6].submenu)
    }

    func testNoKeyIsUsedTwice() {
        let keys = all(menu()).map(shortcut).filter { !$0.isEmpty }
        XCTAssertEqual(Set(keys).count, keys.count)
        // Settings uses these for its pages.
        XCTAssertTrue(Set(keys).isDisjoint(with: [" ⌘1", " ⌘2", " ⌘3"]))
    }

    /// Each command goes to something that has it.
    func testEachCommandExists() {
        for item in all(menu([URL(exactPath: "/x/a.zip")])) {
            guard let action = item.action, item.submenu == nil else { continue }
            let takers: [AnyClass] = [NSApplication.self, NSWindow.self, NSTextView.self, AppDelegate.self, ArchiveWindowController.self]
            let isKnown = takers.contains { $0.instancesRespond(to: action) } || ["undo:", "redo:"].contains(NSStringFromSelector(action))
            XCTAssertTrue(isKnown, "\(item.title): \(action)")
        }
    }

    func testOpenRecent() throws {
        var archives: [URL] = []
        let recent = RecentMenu { archives }
        recent.menuNeedsUpdate(recent)
        XCTAssertEqual(recent.items.map(\.title), ["Clear Menu"])
        XCTAssertNil(recent.items[0].action, "it is dimmed")
        archives = ["/a/one/photos.zip", "/a/two/photos.zip", "/a/100%@%n.7z"].map { URL(exactPath: $0) }
        recent.menuNeedsUpdate(recent)
        XCTAssertEqual(recent.items.map(\.title), ["photos.zip – one", "photos.zip – two", "100%@%n.7z", "", "Clear Menu"])
        XCTAssertEqual(recent.items[1].representedObject as? URL, archives[1])
        XCTAssertTrue(recent.items[..<3].allSatisfy { $0.image != nil && $0.action == #selector(AppDelegate.openRecent(_:)) })
        XCTAssertEqual(recent.items.last?.action, #selector(AppDelegate.clearRecent(_:)))
    }

    /// As if it was on the screen.
    private final class ShownWindow: NSWindow {
        var isShown = true, isSmall = false, attached: NSWindow?, isASheet = false
        override var isVisible: Bool { isShown }
        override var isMiniaturized: Bool { isSmall }
        override var attachedSheet: NSWindow? { attached }
        override var isSheet: Bool { isASheet }
    }

    func testCloseAll() throws {
        func window(_ style: NSWindow.StyleMask = [.titled, .closable], _ change: (ShownWindow) -> Void = { _ in }) -> ShownWindow {
            let window = ShownWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: style, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            change(window)
            return window
        }
        let usual = window(), small = window { $0.isShown = false; $0.isSmall = true }
        let others = [window { $0.isShown = false }, window { $0.attached = NSWindow() }, window { $0.isASheet = true }, window([.titled]),
                      window { $0.standardWindowButton(.closeButton)?.isEnabled = false }]
        XCTAssertEqual(AppDelegate.closable(others + [usual, small]), [usual, small])
        XCTAssertEqual(AppDelegate.closable(others), [])

        let app = AppDelegate(), item = try XCTUnwrap(all(menu()).first { $0.action == #selector(AppDelegate.closeAll(_:)) })
        app.windows = { others }
        XCTAssertFalse(app.validateMenuItem(item))
        app.windows = { others + [usual] }
        XCTAssertTrue(app.validateMenuItem(item))
        app.windows = { [] }
        XCTAssertFalse(app.validateMenuItem(item))
        XCTAssertTrue(app.validateMenuItem(try XCTUnwrap(all(menu()).first { $0.action == #selector(AppDelegate.chooseArchives(_:)) })))
    }

    /// It can be hidden, and then macOS does not count its window as visible.
    func testAChecksumWindowKeepsTheApp() {
        let app = AppDelegate()
        XCTAssertFalse(ChecksumWindow.isOpen)
        let checksums = ChecksumWindow.make(ChecksumReport(kinds: [.crc32]))
        XCTAssertFalse(checksums.window.isVisible)
        XCTAssertTrue(app.hasWindow)
        checksums.window.close()
        // At once, as the app looks right afterwards whether it can end.
        XCTAssertFalse(ChecksumWindow.isOpen)
        XCTAssertFalse(app.hasWindow)
    }

    /// Then the app belongs to the user, and does not end with its last window.
    func testOpeningTheAppFromTheDock() throws {
        let app = AppDelegate()
        // One that nothing is done for.
        app.application(NSApp, open: [try XCTUnwrap(URL(string: "rustyrar://run?cmd=nothing"))])
        XCTAssertTrue(app.startedByRequest)
        // With a window, so that the start window does not open here.
        XCTAssertTrue(app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true))
        XCTAssertFalse(app.startedByRequest)
    }

    func testTheNoticesInTheAboutPanel() throws {
        XCTAssertTrue(aboutOptions(notices: nil).isEmpty)
        let folder = URL(exactPath: NSTemporaryDirectory()).appending(exactName: "RustyRARTests-\(UUID().uuidString)")
        XCTAssertEqual(mkdir(folder.exactPath, 0o700), 0)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(exactName: "n.md")
        XCTAssertTrue(aboutOptions(notices: file).isEmpty, "it is not there")
        try Data("# zstd – BSD".utf8).write(to: file)
        XCTAssertEqual((aboutOptions(notices: file)[.credits] as? NSAttributedString)?.string, "# zstd – BSD")
        // The real one, which `build-app.sh` copies.
        let real = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../THIRD-PARTY-NOTICES.md").standardizedFileURL
        XCTAssertEqual((aboutOptions(notices: real)[.credits] as? NSAttributedString)?.string, try String(contentsOf: real, encoding: .utf8))
        let about = try XCTUnwrap(menu().items[0].submenu?.items.first)
        XCTAssertEqual(about.title, "About RustyRAR")
        XCTAssertEqual(about.action, #selector(AppDelegate.showAbout(_:)))
    }

    /// What a window has written into the menu bar goes away with it.
    func testTitlesWithoutAWindow() throws {
        let bar = menu(), file = try XCTUnwrap(bar.items[1].submenu), columns = try XCTUnwrap(bar.items[3].submenu?.items[0].submenu)
        let folder = try XCTUnwrap(file.items.first { $0.action == #selector(ArchiveWindowController.extractToFolder(_:)) })
        let look = try XCTUnwrap(file.items.first { $0.action == #selector(ArchiveWindowController.togglePreview(_:)) })
        folder.title = "Extract to \"secret/\""
        look.title = "Close Quick Look"
        columns.items[0].state = .on
        file.delegate?.menuNeedsUpdate?(file)
        columns.delegate?.menuNeedsUpdate?(columns)
        XCTAssertEqual(folder.title, "Extract to New Folder")
        XCTAssertEqual(look.title, "Quick Look")
        XCTAssertEqual(columns.items[0].state, .off)
    }
}
