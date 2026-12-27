import AppKit
import FinderShared
import RustyRARKit
import SwiftUI

struct CompressSheet: View {
    @ObservedObject var form: CompressForm
    let chooseFolder: () async -> URL?
    let finish: (Bool) -> Void
    @State var showsAdvanced = false
    @State private var showsPassword = false
    @FocusState private var isNameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FittingScroll {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 12) {
                        nameRow
                        if !form.isForEmail { folderRow }
                        formatRow
                        if !form.levels.isEmpty { levelRow }
                        if form.canEncrypt { passwordRow }
                        if form.canSplit { splitRow }
                    }
                    if form.ignoresPassword {
                        Caption(text: fill(L("%@ archives can't have a password, so this one will not be encrypted."), form.format.label), symbol: "lock.open")
                    }
                    if form.hasCompressionSettings || form.canEncryptNames { advanced }
                    if form.usesMuchMemory {
                        Caption(text: L("This can take more than half of the memory of this Mac, and other apps may become slow. A smaller dictionary or fewer threads take less."),
                                symbol: "memorychip")
                    }
                }
                .padding(20)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                ForEach(form.problems, id: \.self) { problem in
                    Label { Text(verbatim: problem).lineLimit(3).truncationMode(.middle).fixedSize(horizontal: false, vertical: true) } icon: {
                        Image(systemName: "exclamationmark.triangle").foregroundColor(.orange)
                    }
                    .font(.callout)
                }
                FormButtons(action: L("Compress"), isEnabled: form.problems.isEmpty, finish: finish)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 520)
        .onAppear { isNameFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in form.lookAgain() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: form.title).font(.headline).lineLimit(2).truncationMode(.middle).accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
                if let count = form.count {
                    Text(verbatim: count.text).monospacedDigit()
                } else {
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                    Text(L("Counting the files…"))
                }
            }
            .font(.callout).foregroundColor(.secondary)
            if let unreadable = form.count?.unreadableText { Caption(text: unreadable, symbol: "exclamationmark.triangle") }
        }
    }

    // ---- Rows ----

    private var nameRow: some View {
        FormRow(label: L("Name")) {
            TextField(L("Name"), text: $form.name).textFieldStyle(.roundedBorder).labelsHidden().focused($isNameFocused)
                .accessibilityLabel(L("Name of the archive"))
            if let note = form.nameNote { Caption(text: note, symbol: form.isNameTaken ? "info.circle" : nil) }
        }
    }

    private var folderRow: some View {
        FormRow(label: L("Where")) {
            HStack {
                FolderText(folder: form.folder)
                Spacer(minLength: 8)
                Button(L("Choose…")) {
                    Task { if let folder = await chooseFolder() { form.folder = folder } }
                }
                .accessibilityLabel(L("Choose the folder for the archive"))
            }
        }
    }

    private var formatRow: some View {
        FormRow(label: L("Format")) {
            Picker(L("Format"), selection: $form.format) {
                ForEach(form.formats, id: \.self) { Text(verbatim: $0.label).tag($0) }
            }
            .labelsHidden().fixedSize()
        }
    }

    private var levelRow: some View {
        FormRow(label: L("Level")) {
            // All of them can be seen, so that Ultra is not hidden in a menu.
            Picker(L("Level"), selection: $form.level) {
                ForEach(form.levels, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            if form.level == .ultra {
                Caption(text: L("Smallest file. Slower, and uses more memory."))
            } else if form.format != .sevenZ, form.level == .maximum {
                Caption(text: L("For the smallest file, choose 7Z and Ultra."))
            }
        }
    }

    private var passwordRow: some View {
        FormRow(label: L("Password")) {
            PasswordField(label: L("Password"), text: $form.password, isShown: showsPassword)
            PasswordField(label: L("Repeat the password"), text: $form.passwordAgain, isShown: showsPassword)
                .disabled(form.password.isEmpty && form.passwordAgain.isEmpty)
            Toggle(L("Show Password"), isOn: $showsPassword)
        }
    }

    private static let splitChoices = [("10 MB", ""), ("100 MB", ""), ("700 MB", "CD"), ("4092 MB", "FAT32"), ("4480 MB", "DVD")]

    private var splitRow: some View {
        FormRow(label: L("Split")) {
            HStack {
                TextField(L("One file"), text: $form.split).textFieldStyle(.roundedBorder).frame(width: 120)
                    .accessibilityLabel(L("Size of each file of a split archive"))
                Menu(L("Sizes")) {
                    Button(L("Don't Split")) { form.split = "" }
                    Divider()
                    ForEach(Self.splitChoices, id: \.0) { size, use in
                        Button(use.isEmpty ? size : size + " – " + use) { form.split = size }
                    }
                }
                .fixedSize().accessibilityLabel(L("Usual sizes"))
            }
            if let note = form.splitNote { Caption(text: note) }
        }
    }

    // ---- Advanced ----

    private var advanced: some View {
        DisclosureGroup(isExpanded: $showsAdvanced) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                if form.hasCompressionSettings {
                    choice(L("Dictionary"), $form.advanced.dictionarySize, form.dictionaryChoices) { memoryText(UInt64($0)) }
                    choice(L("Word Size"), $form.advanced.wordSize, form.wordChoices) { "\($0)" }
                    choice(L("Solid Block"), $form.advanced.solidBlockSize, form.solidBlockChoices) { $0 == 0 ? L("Off") : memoryText($0) }
                    choice(L("Threads"), $form.threads, form.threadChoices) { "\($0)" }
                    FormRow(label: L("Memory")) {
                        Text(verbatim: form.memoryNeeded.map { fill(L("About %@"), memoryText($0)) } ?? "…").monospacedDigit()
                            .accessibilityLabel(fill(L("Memory needed: %@"), form.memoryNeeded.map(memoryText) ?? L("not known yet")))
                    }
                }
                if form.canEncryptNames {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]).accessibilityHidden(true)
                        Toggle(L("Encrypt File Names"), isOn: $form.advanced.encryptNames)
                    }
                }
            }
            .padding(.top, 10).padding(.leading, 18)
        } label: {
            // The label opens it too, and not only the small arrow.
            Text(L("Advanced")).onTapGesture { showsAdvanced.toggle() }
        }
    }

    private func choice<Value: Hashable>(_ label: String, _ value: Binding<Value>, _ choices: [Value], _ text: @escaping (Value) -> String) -> some View {
        FormRow(label: label) {
            Picker(label, selection: value) {
                ForEach(choices, id: \.self) { Text(verbatim: text($0)).tag($0) }
            }
            .labelsHidden().frame(width: 130, alignment: .leading)
        }
    }
}

/// Returns whether the user agreed.
@MainActor func runCompressSheet(_ form: CompressForm, over host: NSWindow?) async -> Bool {
    await FormWindow.make(form.isForEmail ? L("Compress and Email") : L("Add to Archive")) { window, finish in
        CompressSheet(form: form, chooseFolder: { [weak window] in
            guard let window else { return nil }
            return await chooseFolder(L("Choose where to save the archive."), over: window, startingAt: form.folder)
        }, finish: finish)
    }.run(over: host)
}

/// The files for a new archive. Nil if the user cancels.
@MainActor func chooseFilesToCompress(over host: NSWindow?) async -> [URL]? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    // A link stays one in the archive.
    panel.resolvesAliases = false
    panel.message = L("Choose files and folders for a new archive.")
    panel.prompt = L("Choose")
    let response = await withCheckedContinuation { continuation in
        if let host { panel.beginSheetModal(for: host) { continuation.resume(returning: $0) } } else { panel.begin { continuation.resume(returning: $0) } }
    }
    return response == .OK && !panel.urls.isEmpty ? panel.urls : nil
}

extension CompressionLevel {
    var label: String {
        switch self {
        case .store: return L("Store")
        case .fast: return L("Fast")
        case .normal: return L("Normal")
        case .maximum: return L("Maximum")
        case .ultra: return L("Ultra")
        }
    }
}
