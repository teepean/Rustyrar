import AppKit
import FinderShared
import RustyRARKit

private func command(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
    item.keyEquivalentModifierMask = modifiers
    return item
}

/// Commands without a target go to the window in front, and then to the app. Those that nobody takes are dimmed.
@MainActor func makeMainMenu(recent: RecentMenu) -> NSMenu {
    func key(_ function: Int) -> String { String(UnicodeScalar(function)!) }
    func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.items = items
        return menu
    }
    /// Takes the place of the item before it while Option is held.
    func alternate(_ item: NSMenuItem) -> NSMenuItem {
        item.isAlternate = true
        return item
    }

    let services = NSMenu(title: L("Services"))
    let servicesItem = command(L("Services"), nil)
    servicesItem.submenu = services
    NSApp.servicesMenu = services

    let app = menu("RustyRAR", [
        command(L("About RustyRAR"), #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
        .separator(),
        command(L("Settings…"), #selector(AppDelegate.showSettings(_:)), ","),
        .separator(),
        servicesItem,
        .separator(),
        command(L("Hide RustyRAR"), #selector(NSApplication.hide(_:)), "h"),
        command(L("Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
        command(L("Show All"), #selector(NSApplication.unhideAllApplications(_:))),
        .separator(),
        command(L("Quit RustyRAR"), #selector(NSApplication.terminate(_:)), "q"),
    ])
    let recentItem = command(L("Open Recent"), nil)
    recentItem.submenu = recent
    let extract = extractItems()
    extract[0].keyEquivalent = "e"
    extract[2].keyEquivalent = "e"
    extract[2].keyEquivalentModifierMask = [.command, .shift]
    let file = menu(L("File"), [
        // The window takes it, or the app if there is none.
        command(L("New Archive…"), #selector(ArchiveWindowController.addToArchive(_:)), "n"),
        command(L("Open…"), #selector(AppDelegate.chooseArchives(_:)), "o"),
        recentItem,
        .separator(),
        command(L("Close"), #selector(NSWindow.performClose(_:)), "w"),
        alternate(command(L("Close All"), #selector(AppDelegate.closeAll(_:)), "w", [.command, .option])),
        .separator(),
        command(L("Open Selected Item"), #selector(ArchiveWindowController.openSelected(_:)), key(NSDownArrowFunctionKey)),
        command(L("Quick Look"), #selector(ArchiveWindowController.togglePreview(_:)), "y"),
        .separator(),
    ] + extract + [
        .separator(),
        command(L("Test"), #selector(ArchiveWindowController.testArchive(_:)), "t"),
        command(L("Load Again"), #selector(ArchiveWindowController.loadAgain(_:)), "r"),
    ])
    let edit = menu(L("Edit"), [
        command(L("Undo"), Selector(("undo:")), "z"),
        command(L("Redo"), Selector(("redo:")), "z", [.command, .shift]),
        .separator(),
        command(L("Cut"), #selector(NSText.cut(_:)), "x"),
        command(L("Copy"), #selector(NSText.copy(_:)), "c"),
        command(L("Paste"), #selector(NSText.paste(_:)), "v"),
        command(L("Delete"), #selector(NSText.delete(_:))),
        command(L("Select All"), #selector(NSText.selectAll(_:)), "a"),
        .separator(),
        command(L("Find"), #selector(ArchiveWindowController.find(_:)), "f"),
    ])
    let columnsMenu = ColumnMenu(title: L("Columns"))
    let columns = command(L("Columns"), nil)
    columns.submenu = columnsMenu
    let view = menu(L("View"), [
        columns,
        .separator(),
        // The window changes it to Exit Full Screen.
        command(L("Enter Full Screen"), #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
    ])
    let go = menu(L("Go"), [
        command(L("Back"), #selector(ArchiveWindowController.goBack(_:)), "["),
        command(L("Forward"), #selector(ArchiveWindowController.goForward(_:)), "]"),
        command(L("Enclosing Folder"), #selector(ArchiveWindowController.goUp(_:)), key(NSUpArrowFunctionKey)),
    ])
    let window = menu(L("Window"), [
        command(L("Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"),
        alternate(command(L("Minimize All"), #selector(NSApplication.miniaturizeAll(_:)), "m", [.command, .option])),
        command(L("Zoom"), #selector(NSWindow.performZoom(_:))),
        .separator(),
        command(L("Bring All to Front"), #selector(NSApplication.arrangeInFront(_:))),
    ])
    NSApp.windowsMenu = window
    // macOS puts its search field for all commands on top.
    let help = menu(L("Help"), [command(L("Set Up the Finder Menu…"), #selector(AppDelegate.showFinderSettings(_:)))])
    NSApp.helpMenu = help

    for menu in [file, columnsMenu] { menu.delegate = WithoutWindow.shared }
    let main = NSMenu()
    for submenu in [app, file, edit, view, go, window, help] {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        main.addItem(item)
    }
    return main
}

/// Also in the toolbar and the context menu. The window gives the second one the name of its archive.
@MainActor func extractItems() -> [NSMenuItem] {
    [command(L("Extract Here"), #selector(ArchiveWindowController.extractHere(_:))),
     command(L("Extract to New Folder"), #selector(ArchiveWindowController.extractToFolder(_:))),
     command(L("Extract Files…"), #selector(ArchiveWindowController.extractToOther(_:)))]
}

/// Takes back what an archive window has written into the menu bar, before the window that is in front now is asked.
/// Without one, the name of an archive that was closed long ago would stay there.
@MainActor private final class WithoutWindow: NSObject, NSMenuDelegate {
    static let shared = WithoutWindow()

    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items {
            switch item.action {
            case #selector(ArchiveWindowController.extractToFolder(_:)): item.title = L("Extract to New Folder")
            case #selector(ArchiveWindowController.togglePreview(_:)): item.title = L("Quick Look")
            case #selector(ArchiveWindowController.toggleColumn(_:)): item.state = .off
            default: break
            }
        }
    }
}

/// Open Recent. It is filled when it opens, with what macOS has kept.
final class RecentMenu: NSMenu, NSMenuDelegate {
    private let archives: () -> [URL]

    init(_ archives: @escaping () -> [URL]) {
        self.archives = archives
        super.init(title: L("Open Recent"))
        delegate = self
    }

    required init(coder: NSCoder) { fatalError("not from a file") }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let archives = archives()
        items = zip(archives, RecentArchives.titles(of: archives)).map { archive, title in
            let item = command(title, #selector(AppDelegate.openRecent(_:)))
            item.representedObject = archive
            // By the name alone, as the disk can be slow or gone.
            let icon = NSWorkspace.shared.icon(for: .init(filenameExtension: archive.pathExtension) ?? .data)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            return item
        }
        if !archives.isEmpty { addItem(.separator()) }
        // Without an action it is dimmed.
        addItem(command(L("Clear Menu"), archives.isEmpty ? nil : #selector(AppDelegate.clearRecent(_:))))
    }

    /// It has none. So the list is not read for each key that is pressed.
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool { false }
}
