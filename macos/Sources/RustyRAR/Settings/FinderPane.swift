import FinderShared
import RustyRARKit
import SwiftUI

/// Which items the Finder menu has, like the options window of 7-Zip.
struct FinderPane: View {
    @ObservedObject var model: SettingsModel
    let openSystemSettings: () -> Void

    /// In the order of the menu: the group for archives, and all others.
    private let items = menuItems(named: L("name"))
    private static let forArchives: Set<FinderCommand> = [.open, .extractFiles, .extractHere, .extractToFolder, .test]

    var body: some View {
        SettingsPane {
            status
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Checkbox(title: L("Show items in a RustyRAR submenu"), isOn: $model.menu.useSubmenu)
                Checkbox(title: L("Show icons in the menu"), isOn: $model.menu.showIcons)
            }
            Divider()
            TitleAndButtons {
                SectionTitle(text: L("Items in the Menu"))
            } buttons: {
                Button(L("Select All")) { model.selectAll() }.disabled(model.menu.enabled.count == items.count)
                Button(L("Restore Defaults")) { model.restoreMenuDefaults() }.disabled(model.menu == FinderMenuSettings())
                    .help(L("Turn on all items, the submenu and the icons"))
            }
            HStack(alignment: .top, spacing: 20) {
                column(L("For Archives"), items.filter { Self.forArchives.contains($0.command) })
                column(L("For All Files and Folders"), items.filter { !Self.forArchives.contains($0.command) })
            }
            if model.isMenuEmpty {
                Caption(text: L("Without any items, RustyRAR shows nothing in Finder's menu."), symbol: "info.circle", lines: nil, isImportant: true)
            }
            Caption(text: L("Changes apply the next time the menu opens."), lines: nil)
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 6) {
            TitleAndButtons {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(L("Finder menu:"))
                    Image(systemName: model.isExtensionOn ? "checkmark.circle.fill" : "exclamationmark.triangle")
                        .foregroundColor(model.isExtensionOn ? .green : .orange).accessibilityHidden(true)
                    Text(model.isExtensionOn ? L("On") : L("Off")).fontWeight(.medium)
                }
                .accessibilityElement(children: .combine)
            } buttons: {
                Button(L("Open System Settings…"), action: openSystemSettings)
            }
            if !model.isExtensionOn { Caption(text: L("Turn on RustyRAR in the list of Finder extensions in System Settings. Only macOS can do this. If RustyRAR is not in the list, open it once from the Applications folder, or install it again."), lines: nil, isImportant: true) }
        }
    }

    private func column(_ title: String, _ items: [(command: FinderCommand, title: String)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title).font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            ForEach(items, id: \.command) { item in
                Checkbox(title: item.title, isOn: isOn(item.command))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    private func isOn(_ command: FinderCommand) -> Binding<Bool> {
        Binding { model.menu.enabled.contains(command) } set: { isOn in
            if isOn { model.menu.enabled.insert(command) } else { model.menu.enabled.remove(command) }
        }
    }
}
