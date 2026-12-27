import FinderShared
import RustyRARKit
import SwiftUI

/// Which archives RustyRAR opens when the user double-clicks them.
struct FileTypesPane: View {
    @ObservedObject var apps: DefaultApps
    let tick: (DefaultApps.Row, Bool) -> Void
    let useAll: () -> Void

    var body: some View {
        SettingsPane {
            HStack(alignment: .firstTextBaseline) {
                Text(L("RustyRAR opens the selected types when you double-click them. macOS may ask you to confirm."))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button(L("Select All"), action: useAll).disabled(!apps.canUseAll).fixedSize()
                    .help(L("Disk images are left out."))
                    .accessibilityHint(L("Disk images are left out."))
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(apps.rows) { line($0) }
            }
            Divider()
            Caption(text: L("To deselect a type, choose another app in Finder: select such a file, choose File > Get Info, choose the app under \"Open with\", and click Change All."), lines: nil)
        }
    }

    private func line(_ row: DefaultApps.Row) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Checkbox(title: row.title, isOn: Binding { row.isTicked } set: { tick(row, $0) })
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(row.title + ", " + row.appText)
                Text(verbatim: row.appText).foregroundColor(.secondary).lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityHidden(true)
            }
            if let note = row.note { Caption(text: note.text, symbol: "info.circle", lines: nil).padding(.leading, 20) }
        }
    }
}

extension DefaultApps.Row {
    /// ".gz, .tar.gz". The app for `.gz` also opens `.tar.gz`, as only the last part counts.
    var title: String {
        let names = suffixes.flatMap { ["gz", "zst", "bz2", "xz"].contains($0) ? [".\($0)", ".tar.\($0)"] : [".\($0)"] }.joined(separator: ", ")
        if isDiskImage { return names + " – " + L("disk image") }
        if suffixes.contains("001") { return names + " – " + L("first part of a split archive") }
        if suffixes.contains("r00") { return names + " – " + L("part of a split RAR") }
        return names
    }

    var appText: String {
        isAsking ? L("Asking macOS…") : appName.map { fill(L("Opens with %@"), $0) } ?? L("No app opens it")
    }
}

extension DefaultApps.Note {
    var text: String {
        switch self {
        case .notChanged: return L("macOS did not change the app for this type.")
        case .chooseInFinder: return L("RustyRAR can't give a type back to another app. Do it in Finder, as described below.")
        }
    }
}
