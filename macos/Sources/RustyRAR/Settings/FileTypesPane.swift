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
                Text(L("RustyRAR opens the selected types when you double-click them. macOS may ask you to confirm. Select All leaves disk images out."))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button(L("Select All"), action: useAll).disabled(!apps.canUseAll).fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(apps.rows) { line($0) }
            }
            Divider()
            Caption(text: L("To deselect a type, choose another app in Finder: select such a file, choose File > Get Info, choose the app under \"Open with\", and click Change All."), lines: nil, isImportant: true)
        }
    }

    private func line(_ row: DefaultApps.Row) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Checkbox(title: row.title, isOn: Binding { row.isTicked } set: { tick(row, $0) })
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(row.title + ", " + row.appText)
                Text(verbatim: row.appText).lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityHidden(true)
            }
            if let note = row.note { Caption(text: note.text, symbol: "info.circle", lines: nil, isImportant: true).padding(.leading, 20) }
        }
    }
}

extension DefaultApps.Row {
    /// ".gz", ".tar.gz". The app for `.gz` also opens `.tar.gz`, as only the last part counts.
    var names: [String] { names(known: knownNames) }

    /// The app is changed for the type, so also for the names that only macOS knows.
    private var knownNames: [String] { type.tags[.filenameExtension] ?? [] }

    func names(known: [String]) -> [String] {
        let others = known.filter { !suffixes.contains($0.lowercased()) }
        return (suffixes + others).flatMap { ["gz", "zst", "bz2", "xz"].contains($0) ? [".\($0)", ".tar.\($0)"] : [".\($0)"] }
    }

    fileprivate var nameList: String { names.joined(separator: ", ") }

    var title: String { title(known: knownNames) }

    /// - Parameter known: the names that macOS has for the type.
    func title(known: [String]) -> String {
        let nameList = names(known: known).joined(separator: ", ")
        if isDiskImage { return nameList + " – " + L("disk image") }
        if suffixes.contains("001") { return nameList + " – " + L("first part of a split archive") }
        if suffixes.contains("r00") { return nameList + " – " + L("part of a split RAR") }
        return nameList
    }

    var appText: String {
        isAsking ? L("Asking macOS…") : appName.map { fill(L("Opens with %@"), $0) } ?? L("No app opens it")
    }
}

extension DefaultApps.AllResult {
    /// For VoiceOver. The rows show the same with their notes.
    var text: String {
        guard !failed.isEmpty else { return L("RustyRAR now opens all of these types, except disk images.") }
        let text = fill(L("RustyRAR did not become the app for: %@."), failed.map(\.nameList).joined(separator: "; "))
        return isStopped ? text + " " + L("The other types were not tried.") : text
    }
}

extension DefaultApps.Note {
    var text: String {
        switch self {
        case .notChanged: return L("macOS did not change the app for this type.")
        case .failed(let error): return fill(L("macOS could not change the app for this type (%@)."), error)
        case .chooseInFinder: return L("RustyRAR can't give a type back to another app. Do it in Finder, as described below.")
        }
    }
}
