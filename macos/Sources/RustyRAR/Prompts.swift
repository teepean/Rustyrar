import AppKit
import FinderShared
import RustyRARKit
import SwiftUI

/// A question or a message, with its buttons from the default one to the least important one.
struct Question {
    var title: String
    var text = ""
    /// Shown below the text in a box that scrolls.
    var details: [String] = []
    var asksForPassword = false
    var checkbox: String?
    var buttons: [String]
    /// The button for the Escape key. It gives no answer.
    var cancel: String?
}

struct Answer {
    /// The place in `buttons`.
    var button: Int
    var password: String
    var isChecked: Bool
}

/// Brings windows to the front. RustyRAR is made active only once until its windows have closed, so
/// that several questions do not keep taking the keyboard away from another app.
@MainActor enum Front {
    private static var hasActivated = false

    static func show(_ window: NSWindow, needsAnswer: Bool) {
        if NSApp.isActive {
            window.makeKeyAndOrderFront(nil)
        } else if needsAnswer, !hasActivated {
            hasActivated = true
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        } else {
            window.orderFrontRegardless()
            if needsAnswer { NSApp.requestUserAttention(.informationalRequest) }
        }
    }

    static func reset() { hasActivated = false }
}

/// Shows the question as a sheet of `host`, or in a window of its own, and returns when it has been
/// answered. Nil if the user chose Cancel or the task was cancelled. No modal loop runs meanwhile.
@MainActor func ask(_ question: Question, over host: NSWindow? = nil) async -> Answer? {
    let window = QuestionWindow(question)
    return await withTaskCancellationHandler {
        await withCheckedContinuation { window.show(over: host, $0) }
    } onCancel: {
        // Runs after `show`, also if the task was cancelled before, as both are on the main actor.
        Task { @MainActor in window.finish(nil) }
    }
}

@MainActor private final class QuestionWindow {
    private let window: NSWindow
    private var continuation: CheckedContinuation<Answer?, Never>?

    init(_ question: Question) {
        window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.title = "RustyRAR"
        window.isReleasedWhenClosed = false
        // Quit must work while a question is open. It asks on its own if jobs are running.
        window.preventsApplicationTerminationWhenModal = false
        window.contentViewController = NSHostingController(rootView: QuestionView(question: question) { [weak self] in
            self?.finish($0)
        })
    }

    func show(over host: NSWindow?, _ continuation: CheckedContinuation<Answer?, Never>) {
        self.continuation = continuation
        if let host {
            Front.show(host, needsAnswer: true)
            host.beginSheet(window)
        } else {
            window.center()
            Front.show(window, needsAnswer: true)
        }
    }

    func finish(_ answer: Answer?) {
        guard let continuation else { return }
        self.continuation = nil
        if let host = window.sheetParent {
            host.endSheet(window)
        } else {
            window.close()
        }
        continuation.resume(returning: answer)
    }
}

private struct QuestionView: View {
    let question: Question
    let finish: (Answer?) -> Void

    @State private var password = ""
    @State private var isChecked = false
    @FocusState private var isPasswordFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 48, height: 48)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: question.title).font(.headline)
                    if !question.text.isEmpty { Text(verbatim: question.text) }
                    if !question.details.isEmpty { DetailList(lines: question.details) }
                    if question.asksForPassword {
                        SecureField(L("Password"), text: $password)
                            .textFieldStyle(.roundedBorder)
                            .focused($isPasswordFocused)
                    }
                    if let checkbox = question.checkbox { Toggle(checkbox, isOn: $isChecked) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if let cancel = question.cancel {
                    Button(cancel) { finish(nil) }.keyboardShortcut(.cancelAction)
                }
                // The default button is at the right end.
                ForEach(question.buttons.indices.reversed(), id: \.self) { index in
                    let button = Button(question.buttons[index]) {
                        finish(Answer(button: index, password: password, isChecked: isChecked))
                    }
                    .disabled(question.asksForPassword && password.isEmpty)
                    if index == 0 { button.keyboardShortcut(.defaultAction) } else { button }
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { isPasswordFocused = question.asksForPassword }
    }
}

struct DetailList: View {
    let lines: [String]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(lines.indices, id: \.self) { Text(verbatim: lines[$0]) }
            }
            .font(.callout)
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: lines.count > 3 ? 120 : 64)
        .background(Color(nsColor: .textBackgroundColor))
        .border(Color(nsColor: .separatorColor))
    }
}

/// Asks the questions of jobs in sheets of the progress window.
@MainActor final class Prompter: JobPrompter {
    private let host: () -> NSWindow
    private let cancelJob: () -> Void

    /// `cancelJob` cancels the job that runs. The sheet covers the Cancel button of the window.
    init(host: @escaping () -> NSWindow, cancelJob: @escaping () -> Void) {
        self.host = host
        self.cancelJob = cancelJob
    }

    func password(for archive: URL, wrong: Bool) async -> String? {
        await ask(Question(
            title: fill(L("Enter the password for \"%@\"."), singleLine(archive.lastPathComponent)),
            text: wrong ? L("That password did not work, or the archive is damaged.") : "",
            asksForPassword: true, buttons: [L("OK")], cancel: L("Cancel")
        ), over: host())?.password
    }

    func conflict(_ file: URL) async -> (ConflictChoice, applyToAll: Bool) {
        let choices: [ConflictChoice] = [.keepBoth, .replace, .skip]
        let answer = await ask(Question(
            title: fill(L("\"%@\" already exists."), singleLine(file.lastPathComponent)),
            text: fill(L("Do you want to keep both files, or replace the one in \"%@\"?"),
                       singleLine(file.deletingLastPathComponent().lastPathComponent)),
            checkbox: L("Apply to all"), buttons: [L("Keep Both"), L("Replace"), L("Skip")], cancel: L("Cancel")
        ), over: host())
        guard let answer else {
            // Also when the job was cancelled already, and then this does nothing.
            if !Task.isCancelled { cancelJob() }
            return (.skip, false)
        }
        return (choices[answer.button], answer.isChecked)
    }

    func destination(insteadOf folder: URL, reason: String) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = L("Choose")
        panel.message = fill(L("RustyRAR can't write to \"%@\". %@ Choose another folder."),
                             singleLine(folder.lastPathComponent), reason)
        let host = host()
        Front.show(host, needsAnswer: true)
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                panel.beginSheetModal(for: host) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
        return response == .OK ? panel.url : nil
    }

    func confirmLarge(_ warning: ExtractWarning) async -> Bool {
        func size(_ bytes: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file) }
        let title: String, text: String
        switch warning {
        case .zipBomb(let ratio):
            title = L("This archive may be harmful.")
            text = fill(L("Its contents are %@ times larger than the archive. It could be made to fill your disk."), "\(ratio)")
        case .large(let bytes):
            title = L("This archive is very large.")
            text = fill(L("Extracting it takes %@ on the disk."), size(bytes))
        case .lowSpace(let needed, let free):
            title = L("There may not be enough space on the disk.")
            text = fill(L("Extracting needs %@, and %@ is free."), size(needed), size(free))
        }
        return await ask(Question(title: title, text: text, buttons: [L("Extract Anyway")], cancel: L("Cancel")), over: host()) != nil
    }
}
