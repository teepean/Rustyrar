import AppKit
import FinderShared
import SwiftUI

/// A window or a sheet with something to fill in.
final class FormWindow: NSWindow, NSWindowDelegate {
    private static var last: NSPoint?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var isClosing = false

    /// - Parameter content: gets the window, for panels above it, and what to call at the end: with true if the user agreed.
    @MainActor static func make(_ title: String, _ content: (FormWindow, @escaping (Bool) -> Void) -> some View) -> FormWindow {
        let window = FormWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = title
        window.isReleasedWhenClosed = false
        // Quit must work. It asks on its own if jobs are running.
        window.preventsApplicationTerminationWhenModal = false
        window.contentViewController = NSHostingController(rootView: content(window) { [weak window] in window?.finish($0) })
        window.delegate = window
        return window
    }

    /// As a sheet of `host`, or in front as a window of its own. Returns whether the user agreed.
    func run(over host: NSWindow?) async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            guard Front.mayShow(title) else { return finish(false) }
            // A window can have only one sheet at a time.
            if let host, host.isVisible, host.attachedSheet == nil {
                // The user may have dropped files from Finder.
                Front.open(host)
                Front.sheet(self, over: host)
            } else {
                center()
                if let last = Self.last, NSApp.windows.contains(where: { $0 is FormWindow && $0 !== self && $0.isVisible }) {
                    setFrameTopLeftPoint(cascadeTopLeft(from: last))
                }
                Self.last = NSPoint(x: frame.minX, y: frame.maxY)
                Front.open(self)
            }
        }
    }

    func finish(_ isAgreed: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        if let host = sheetParent { host.endSheet(self) } else if !isClosing { close() }
        continuation.resume(returning: isAgreed)
    }

    /// Escape and Command-Period, if no button takes them.
    override func cancelOperation(_ sender: Any?) { finish(false) }
    func windowWillClose(_ notification: Notification) {
        isClosing = true
        finish(false)
    }
}

// ---- Parts of forms ----

/// Scrolls only if the content is higher than the screen allows.
struct FittingScroll<Content: View>: View {
    var limit = (NSScreen.main?.visibleFrame.height ?? 800) - 160
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView {
            content.background(GeometryReader { place in
                Color.clear.onAppear { height = place.size.height }.onChange(of: place.size.height) { height = $0 }
            })
        }
        .frame(height: min(max(height, 40), limit))
    }
}

/// A row of a form: the label at the left, for the eye only, as each control has its own for VoiceOver.
struct FormRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(label + ":").gridColumnAlignment(.trailing).fixedSize().accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) { content }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Small text below a control.
struct Caption: View {
    let text: String
    var symbol: String?
    /// Names can be very long. Nil for a text without any.
    var lines: Int? = 4
    /// For what the user needs to know before going on. The grey of the others has less contrast.
    var isImportant = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
            Text(verbatim: text).lineLimit(lines).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout).foregroundColor(isImportant ? .primary : .secondary)
        .accessibilityElement(children: .combine)
    }
}

/// A small cross that is easy to hit.
struct CancelButton: View {
    /// For VoiceOver. It says what is cancelled if there are several.
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill").frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).help(L("Cancel")).accessibilityLabel(label)
    }
}

/// Why it can't go on.
struct Problem: View {
    let text: String

    var body: some View {
        Label { Text(verbatim: text).lineLimit(3).truncationMode(.middle).fixedSize(horizontal: false, vertical: true) } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundColor(.orange)
        }
        .font(.callout)
    }
}

struct PasswordField: View {
    let label: String
    @Binding var text: String
    let isShown: Bool
    /// In the empty field, if nothing beside it says what it is for.
    var prompt: String?

    var body: some View {
        Group {
            let prompt = prompt.map { Text(verbatim: $0) }
            if isShown { TextField(label, text: $text, prompt: prompt).autocorrectionDisabled() } else { SecureField(label, text: $text, prompt: prompt) }
        }
        .textFieldStyle(.roundedBorder).labelsHidden().accessibilityLabel(label)
    }
}

/// Cancel, and the button that does it.
struct FormButtons: View {
    let action: String
    var isEnabled = true
    /// If not, Return does nothing, and Command-Return presses the button.
    var isOnReturn = true
    let finish: (Bool) -> Void

    var body: some View {
        HStack {
            Spacer()
            Button(L("Cancel")) { finish(false) }.keyboardShortcut(.cancelAction)
            Button(action) { finish(true) }
                .keyboardShortcut(isOnReturn ? .defaultAction : KeyboardShortcut(.return, modifiers: .command))
                .disabled(!isEnabled)
        }
    }
}

/// The path in one line, and all of it in the tooltip.
struct FolderText: View {
    let folder: URL

    var body: some View {
        let path = singleLine((folder.exactPath as NSString).abbreviatingWithTildeInPath)
        HStack(spacing: 5) {
            Image(systemName: "folder").foregroundColor(.secondary).accessibilityHidden(true)
            Text(verbatim: path).lineLimit(1).truncationMode(.middle).help(singleLine(folder.exactPath))
        }
        .accessibilityElement(children: .combine)
    }
}
