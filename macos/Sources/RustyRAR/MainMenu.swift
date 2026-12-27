import AppKit
import FinderShared

@MainActor func makeMainMenu() -> NSMenu {
    func item(_ title: String, _ action: Selector?, _ key: String = "",
              _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }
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
    let edit = menu(L("Edit"), [
        item(L("Undo"), Selector(("undo:")), "z"),
        item(L("Redo"), Selector(("redo:")), "z", [.command, .shift]),
        .separator(),
        item(L("Cut"), #selector(NSText.cut(_:)), "x"),
        item(L("Copy"), #selector(NSText.copy(_:)), "c"),
        item(L("Paste"), #selector(NSText.paste(_:)), "v"),
        item(L("Delete"), #selector(NSText.delete(_:))),
        item(L("Select All"), #selector(NSText.selectAll(_:)), "a"),
    ])
    let window = menu(L("Window"), [
        item(L("Close"), #selector(NSWindow.performClose(_:)), "w"),
        item(L("Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"),
        item(L("Zoom"), #selector(NSWindow.performZoom(_:))),
        .separator(),
        item(L("Bring All to Front"), #selector(NSApplication.arrangeInFront(_:))),
    ])
    NSApp.windowsMenu = window

    let main = NSMenu()
    for submenu in [app, edit, window] {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        main.addItem(item)
    }
    return main
}
