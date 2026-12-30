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
    /// Whether the Return key presses the first button. If not, it presses `cancel`, for what
    /// should not happen by accident.
    var hasDefault = true
    /// Whether something else than the user caused it. Then it does not take the keyboard.
    var isUninvited = false
}

struct Answer {
    /// The place in `buttons`.
    var button: Int
    var password: String
    var isChecked: Bool
}

/// Brings windows to the front. RustyRAR is made active only once until no window is left, so that
/// several questions do not keep taking the keyboard away from another app.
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

    /// For what the user has just asked to see, also from Finder.
    static func open(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
    }

    /// Visible, but the keyboard stays where it is, also if RustyRAR is active.
    static func showQuietly(_ window: NSWindow) {
        window.orderFrontRegardless()
        NSApp.requestUserAttention(.informationalRequest)
    }

    /// For when the last window has closed.
    static func reset() { hasActivated = false }
}

/// Shows the question as a sheet of `host`, or in a window of its own, and returns when it has been
/// answered. Nil if the user chose Cancel or the task was cancelled. No modal loop runs meanwhile.
@MainActor func ask(_ question: Question, over host: NSWindow? = nil) async -> Answer? {
    let window = QuestionWindow(LiveQuestion(question))
    return await withTaskCancellationHandler {
        await withCheckedContinuation { window.show(over: host, $0) }
    } onCancel: {
        // Runs after `show`, also if the task was cancelled before, as both are on the main actor.
        Task { @MainActor in window.finish(nil) }
    }
}

/// A window for questions and messages.
private final class PromptWindow: NSWindow {
    /// For Escape and Command-Period, if no button takes them.
    var onEscape: () -> Void = {}
    /// Only the user can bring the keyboard here: with a click, or from the Window menu. macOS would
    /// otherwise choose this window when the app becomes active, and a link can cause that.
    var waitsForUser = false

    override var canBecomeKey: Bool { !waitsForUser }
    override var canBecomeMain: Bool { !waitsForUser && super.canBecomeMain }
    override func cancelOperation(_ sender: Any?) { onEscape() }

    override func sendEvent(_ event: NSEvent) {
        if waitsForUser, event.type == .leftMouseDown {
            waitsForUser = false
            makeKey()
        }
        super.sendEvent(event)
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        // The Window menu is the sender when the user chooses this window there.
        if sender != nil { waitsForUser = false }
        super.makeKeyAndOrderFront(sender)
    }
}

/// The one window for messages about URLs that were opened. `NoticeList` decides what it shows.
@MainActor final class Notice {
    private var list = NoticeList()
    private var open: (question: LiveQuestion, window: QuestionWindow)?

    /// Returns when the window has closed, or at once if it was open already.
    func show(_ text: String, isTrusted: Bool) async {
        guard list.add(text, isTrusted: isTrusted) else { return }
        var question = Question(title: list.texts[0], buttons: [L("OK")], isUninvited: true)
        if list.texts.count > 1 {
            question.title = L("RustyRAR has several messages")
            question.details = list.texts
        }
        if let open {
            open.question.value = question
            // Others may change the text, but not push the window forward again and again.
            if isTrusted { open.window.showAgain() }
            return
        }
        let live = LiveQuestion(question)
        let window = QuestionWindow(live)
        // At once, so that the next message does not go into a window that has closed.
        window.onClose = { [weak self] in
            self?.open = nil
            self?.list = NoticeList()
        }
        open = (live, window)
        _ = await withCheckedContinuation { window.show(over: nil, $0) }
    }
}

/// Reads the text aloud with VoiceOver, for a window that does not get the keyboard.
@MainActor func announce(_ text: String, in window: NSWindow) {
    NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
        .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
    ])
}

/// A question that can change while it is open.
@MainActor final class LiveQuestion: ObservableObject {
    @Published var value: Question
    init(_ value: Question) { self.value = value }
}

@MainActor private final class QuestionWindow {
    private let window: PromptWindow
    private let question: LiveQuestion
    private var continuation: CheckedContinuation<Answer?, Never>?
    var onClose: () -> Void = {}

    init(_ question: LiveQuestion) {
        self.question = question
        window = PromptWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.title = "RustyRAR"
        window.isReleasedWhenClosed = false
        // Quit must work while a question is open. It asks on its own if jobs are running.
        window.preventsApplicationTerminationWhenModal = false
        window.contentViewController = NSHostingController(rootView: QuestionView(live: question) { [weak self] in
            self?.finish($0)
        })
        window.onEscape = { [weak self] in self?.finish(nil) }
    }

    func show(over host: NSWindow?, _ continuation: CheckedContinuation<Answer?, Never>) {
        self.continuation = continuation
        if let host {
            Front.show(host, needsAnswer: true)
            host.beginSheet(window)
        } else if question.value.isUninvited {
            window.waitsForUser = true
            window.center()
            Front.showQuietly(window)
            // It can't become the main window, so it is not there by itself.
            NSApp.addWindowsItem(window, title: question.value.title, filename: false)
            announceQuestion()
        } else {
            window.center()
            Front.show(window, needsAnswer: true)
        }
    }

    /// For a new text.
    func showAgain() {
        Front.showQuietly(window)
        announceQuestion()
    }

    private func announceQuestion() {
        let question = question.value
        let texts = [question.title, question.text] + (question.details.count > 5 ? [] : question.details)
        announce(texts.filter { !$0.isEmpty }.joined(separator: "\n"), in: window)
    }

    func finish(_ answer: Answer?) {
        guard let continuation else { return }
        self.continuation = nil
        if let host = window.sheetParent {
            host.endSheet(window)
        } else {
            NSApp.removeWindowsItem(window)
            window.close()
            // It may have made the app active. The next question, such as one for a password, can do so
            // again, also if the progress window is still open.
            if !question.value.isUninvited { Front.reset() }
        }
        onClose()
        continuation.resume(returning: answer)
    }
}

struct QuestionView: View {
    @ObservedObject var live: LiveQuestion
    let finish: (Answer?) -> Void

    private var question: Question { live.value }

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
                    // Limited, because file names and reasons can be very long.
                    Text(verbatim: question.title).font(.headline).lineLimit(4).truncationMode(.middle)
                        .accessibilityAddTraits(.isHeader)
                    if !question.text.isEmpty { Text(verbatim: question.text).lineLimit(8).truncationMode(.middle) }
                    if !question.details.isEmpty { DetailList(lines: question.details) }
                    if question.asksForPassword {
                        SecureField(L("Password"), text: $password)
                            .textFieldStyle(.roundedBorder)
                            // The text in the empty field is none for VoiceOver.
                            .accessibilityLabel(L("Password"))
                            .focused($isPasswordFocused)
                    }
                    if let checkbox = question.checkbox { Toggle(checkbox, isOn: $isChecked) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if let cancel = question.cancel {
                    // With Return here, the window itself takes Escape.
                    Button(cancel) { finish(nil) }
                        .keyboardShortcut(question.hasDefault ? .cancelAction : .defaultAction)
                }
                // The default button is at the right end.
                ForEach(question.buttons.indices.reversed(), id: \.self) { index in
                    let button = Button(question.buttons[index]) {
                        finish(Answer(button: index, password: password, isChecked: isChecked))
                    }
                    .disabled(question.asksForPassword && password.isEmpty)
                    if index == 0, question.hasDefault { button.keyboardShortcut(.defaultAction) } else { button }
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
    /// About 50 letters fit into a row.
    private var rows: Int { lines.prefix(4).reduce(0) { $0 + 1 + $1.count / 50 } }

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
        .frame(height: rows > 3 ? 120 : 64)
        .background(Color(nsColor: .textBackgroundColor))
        .border(Color(nsColor: .separatorColor))
    }
}

/// Asks where to extract to. The panel goes away when the task is cancelled.
@MainActor func chooseFolder(_ message: String, over host: NSWindow, startingAt start: URL? = nil) async -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    if let start { panel.directoryURL = start }
    panel.prompt = L("Choose")
    panel.message = message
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

/// Asks the questions of jobs in sheets of the progress window.
@MainActor final class Prompter: JobPrompter {
    private let progress: ProgressWindow

    init(progress: ProgressWindow) { self.progress = progress }

    /// Nil also if the job was cancelled before its question came up.
    private func askInSheet(_ question: Question) async -> Answer? {
        await progress.withSheet(forJob: true) { await ask(question, over: $0) }
    }

    func password(for archive: URL, _ refused: RefusedPasswords) async -> String? {
        await askInSheet(Question(
            title: fill(L("Enter the password for \"%@\"."), singleLine(archive.lastPathComponent)),
            text: refusedText(refused), asksForPassword: true, buttons: [L("OK")], cancel: L("Cancel")
        ))?.password
    }

    func conflict(_ file: URL, refusal: NeededArchives.Refusal?) async -> (ConflictChoice, applyToAll: Bool) {
        let (question, choices) = conflictQuestion(file, refusal: refusal)
        let answer = await progress.withSheet(forJob: true) { [progress] host -> Answer? in
            while !Task.isCancelled {
                if let answer = await ask(question, over: host) { return answer }
                // Some files are there already, so Escape alone must not end the work.
                if !Task.isCancelled, await progress.askWhetherToStop(over: host) { progress.cancelCurrent() }
            }
            return nil
        }
        return answer.map { (choices[$0.button], $0.isChecked) } ?? (.skip, false)
    }

    func destination(insteadOf folder: URL, reason: String) async -> URL? {
        let message = fill(L("RustyRAR can't write to \"%@\". %@ Choose another folder."),
                           singleLine(folder.lastPathComponent), reason)
        return await progress.withSheet(forJob: true) { await chooseFolder(message, over: $0) }
    }

    func confirmLarge(_ warning: ExtractWarning) async -> Bool { await askInSheet(largeQuestion(warning)) != nil }
}

func conflictQuestion(_ file: URL, refusal: NeededArchives.Refusal?) -> (Question, [ConflictChoice]) {
    let title = fill(L("\"%@\" already exists."), singleLine(file.lastPathComponent)), folder = singleLine(file.deletingLastPathComponent().lastPathComponent)
    if let refusal {
        let reason = refusal == .needed ? L("It can't be replaced now, because RustyRAR still needs this archive for a window or for other work.")
            : L("It can't be replaced now, because RustyRAR could not check whether it is still needed.")
        return (Question(title: title, text: reason,
                         checkbox: L("Apply to All"), buttons: [L("Keep Both"), L("Skip")], cancel: L("Cancel")), [.keepBoth, .skip])
    }
    return (Question(title: title, text: fill(L("Do you want to keep both files, or replace the one in \"%@\"?"), folder),
                     checkbox: L("Apply to All"), buttons: [L("Keep Both"), L("Replace"), L("Skip")], cancel: L("Cancel")), [.keepBoth, .replace, .skip])
}

func refusedText(_ refused: RefusedPasswords) -> String {
    let wrong = L("That password did not work, or the archive is damaged.")
    switch refused {
    case .none: return ""
    case .one: return wrong
    case .several: return wrong + "\n" + L("Some files may have another password. Try selecting fewer files in the window of the archive.")
    }
}

/// For a file in an archive that could run something. Return and Escape cancel.
func openQuestion(_ name: String) -> Question {
    Question(title: fill(L("Do you want to open \"%@\"?"), displayName(name)),
             text: L("Opening this file could run a program or commands, or make another app do that. They could change or delete your files. Open it only if you trust the place where the archive comes from."),
             buttons: [L("Open Anyway"), L("Show in Finder")], cancel: L("Cancel"), hasDefault: false)
}

/// For jobs, and for a copy that is to be opened.
@MainActor func largeQuestion(_ warning: ExtractWarning) -> Question {
    let title: String, text: String
    var isHarmful = false
    switch warning {
    case .zipBomb(let ratio):
        isHarmful = true
        title = L("This archive may be harmful.")
        text = fill(L("Its contents are %@ times larger than the archive. It could be made to fill your disk."), "\(ratio)")
    case .large(let bytes):
        title = L("This archive is very large.")
        text = fill(L("Extracting it takes %@ on the disk."), sizeText(bytes))
    case .lowSpace(let needed, let free):
        title = L("There may not be enough space on the disk.")
        text = fill(L("Extracting needs %@, and %@ is free."), sizeText(needed), sizeText(free))
    }
    return Question(title: title, text: text, buttons: [L("Extract Anyway")], cancel: L("Cancel"), hasDefault: !isHarmful)
}
