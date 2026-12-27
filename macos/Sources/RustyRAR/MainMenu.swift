import AppKit
import FinderShared

@MainActor func makeMainMenu() -> NSMenu {
    func item(_ title: String, _ action: Selector?, _ key: String = "",
              _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }
    func key(_ function: Int) -> String { String(UnicodeScalar(function)!) }
    func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.items = items
        return menu
    }

    let services = NSMenu(title: L("Services"))
    let servicesItem = item(L("Services"), nil)
    servicesItem.submenu = services
    NSApp.servicesMenu = services

    let app = menu("RustyRAR", [
        item(L("About RustyRAR"), #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
        .separator(),
        item(L("Settings…"), #selector(AppDelegate.showSettings(_:)), ","),
        .separator(),
        servicesItem,
        .separator(),
        item(L("Hide RustyRAR"), #selector(NSApplication.hide(_:)), "h"),
        item(L("Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
        item(L("Show All"), #selector(NSApplication.unhideAllApplications(_:))),
        .separator(),
        item(L("Quit RustyRAR"), #selector(NSApplication.terminate(_:)), "q"),
    ])
    let extract = item(L("Extract"), nil)
    extract.submenu = menu(L("Extract"), extractItems())
    let file = menu(L("File"), [
        item(L("Open…"), #selector(AppDelegate.chooseArchives(_:)), "o"),
        item(L("Close"), #selector(NSWindow.performClose(_:)), "w"),
        .separator(),
        item(L("Open Selected Item"), #selector(ArchiveWindowController.openSelected(_:)), key(NSDownArrowFunctionKey)),
        item(L("Quick Look"), #selector(ArchiveWindowController.togglePreview(_:)), "y"),
        .separator(),
        extract,
        // The window takes it, or the app if there is none.
        item(L("Add to Archive…"), #selector(ArchiveWindowController.addToArchive(_:)), "n"),
        item(L("Test Archive"), #selector(ArchiveWindowController.testArchive(_:)), "t"),
        item(L("Load Again"), #selector(ArchiveWindowController.loadAgain(_:)), "r"),
    ])
    let columns = item(L("Columns"), nil)
    columns.submenu = ColumnMenu(title: L("Columns"))
    let view = menu(L("View"), [columns])
    let go = menu(L("Go"), [
        item(L("Back"), #selector(ArchiveWindowController.goBack(_:)), "["),
        item(L("Forward"), #selector(ArchiveWindowController.goForward(_:)), "]"),
        item(L("Enclosing Folder"), #selector(ArchiveWindowController.goUp(_:)), key(NSUpArrowFunctionKey)),
    ])
    let edit = menu(L("Edit"), [
        item(L("Undo"), Selector(("undo:")), "z"),
        item(L("Redo"), Selector(("redo:")), "z", [.command, .shift]),
        .separator(),
        item(L("Cut"), #selector(NSText.cut(_:)), "x"),
        item(L("Copy"), #selector(NSText.copy(_:)), "c"),
        item(L("Paste"), #selector(NSText.paste(_:)), "v"),
        item(L("Delete"), #selector(NSText.delete(_:))),
        item(L("Select All"), #selector(NSText.selectAll(_:)), "a"),
        .separator(),
        item(L("Find"), #selector(ArchiveWindowController.find(_:)), "f"),
    ])
    let window = menu(L("Window"), [
        item(L("Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"),
        item(L("Zoom"), #selector(NSWindow.performZoom(_:))),
        .separator(),
        item(L("Bring All to Front"), #selector(NSApplication.arrangeInFront(_:))),
    ])
    NSApp.windowsMenu = window

    let main = NSMenu()
    for submenu in [app, file, edit, view, go, window] {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        main.addItem(item)
    }
    return main
}

/// Also in the toolbar. The window gives the second one the name of its archive.
@MainActor func extractItems() -> [NSMenuItem] {
    [NSMenuItem(title: L("Here"), action: #selector(ArchiveWindowController.extractHere(_:)), keyEquivalent: ""),
     NSMenuItem(title: L("To New Folder"), action: #selector(ArchiveWindowController.extractToFolder(_:)), keyEquivalent: ""),
     NSMenuItem(title: L("Extract Files…"), action: #selector(ArchiveWindowController.extractToOther(_:)), keyEquivalent: "")]
}
