import AppKit
import FinderShared
import RustyRARKit
import SwiftUI

struct ExtractSheet: View {
    @ObservedObject var form: ExtractForm
    let title: String
    let chooseFolder: () async -> URL?
    let finish: (Bool) -> Void
    @State private var showsPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FittingScroll {
                VStack(alignment: .leading, spacing: 14) {
                    Text(verbatim: title).font(.headline).lineLimit(2).truncationMode(.middle).accessibilityAddTraits(.isHeader)
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 12) {
                        FormRow(label: L("Extract To")) {
                            HStack {
                                FolderText(folder: form.target)
                                Spacer(minLength: 8)
                                folders
                            }
                            if form.archives.count > 1 {
                                Toggle(L("Extract into a folder with the archive's name"), isOn: $form.usesOwnFolders)
                            } else if let name = form.ownFolderName {
                                Toggle(isOn: $form.usesOwnFolders) {
                                    Text(verbatim: fill(L("Put the files in a folder named \"%@\""), displayName(name))).lineLimit(2).truncationMode(.middle)
                                }
                            }
                        }
                        FormRow(label: L("Existing Files")) {
                            Picker(L("Existing Files"), selection: $form.existing) {
                                ForEach(ExtractForm.Existing.allCases, id: \.self) { Text($0.label).tag($0) }
                            }
                            .labelsHidden().fixedSize()
                            if form.replaces {
                                Caption(text: L("Files with the same names are replaced without a question. Press Command-Return or click Extract."),
                                        symbol: "exclamationmark.triangle", isImportant: true)
                            }
                        }
                        FormRow(label: L("Password")) {
                            PasswordField(label: L("Password"), text: $form.password, isShown: showsPassword)
                            Toggle(L("Show Password"), isOn: $showsPassword)
                            Caption(text: L("Only for encrypted archives. You are asked if one is needed."))
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if let trouble = form.trouble { Problem(text: trouble) }
                FormButtons(action: L("Extract"), isEnabled: !form.isStarting, isOnReturn: !form.replaces, finish: finish)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 500)
    }

    private var folders: some View {
        Menu(L("Change")) {
            Button(L("Choose…")) { Task { if let folder = await chooseFolder() { form.folder = folder } } }
            Divider()
            ForEach([form.usualFolder] + form.recentFolders, id: \.self) { folder in
                Button(menuPath(folder)) { form.folder = folder }
            }
        }
        .fixedSize().accessibilityLabel(L("Change the folder to extract to"))
    }

    private func menuPath(_ folder: URL) -> String {
        let path = singleLine((folder.exactPath as NSString).abbreviatingWithTildeInPath)
        return path.count > 60 ? path.prefix(28) + "…" + path.suffix(30) : path
    }
}

/// Returns whether the user agreed. If the extraction can't start, the sheet stays open and says why. `problem` finds what
/// only the caller knows.
@MainActor func runExtractSheet(_ form: ExtractForm, title: String, over host: NSWindow?, problem: @escaping @MainActor () -> String? = { nil }) async -> Bool {
    await FormWindow.make(L("Extract Files")) { window, finish in
        ExtractSheet(form: form, title: title, chooseFolder: { [weak window] in
            guard let window else { return nil }
            return await chooseFolder(L("Choose where to extract to."), over: window, startingAt: form.folder)
        }, finish: { isAgreed in
            guard isAgreed else { return finish(false) }
            Task { if await form.canStart(problem) { finish(true) } }
        })
    }.run(over: host)
}

extension ExtractForm.Existing {
    var label: String {
        switch self {
        case .ask: return L("Ask")
        case .replace: return L("Replace")
        case .keepBoth: return L("Keep Both")
        case .skip: return L("Skip")
        }
    }
}
