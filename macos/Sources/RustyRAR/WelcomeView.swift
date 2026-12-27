import AppKit
import FinderShared
import FinderSync
import SwiftUI

/// What shows when the app is opened directly, without an archive.
@MainActor final class WelcomeWindow: NSObject, NSWindowDelegate {
    private let model = WelcomeModel()
    private let openPanel: () -> Void
    private let drop: ([URL]) -> Void
    private var window: NSWindow?
    /// Also when it is minimized or the app is hidden.
    private(set) var isOpen = false

    init(open: @escaping () -> Void, drop: @escaping ([URL]) -> Void) {
        openPanel = open
        self.drop = drop
    }

    func show() {
        refresh()
        let window = window ?? makeWindow()
        self.window = window
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        isOpen = true
    }

    func close() { if isOpen { window?.close() } }

    func windowWillClose(_ notification: Notification) { isOpen = false }

    func refresh() { model.isExtensionOn = FIFinderSyncController.isExtensionEnabled }

    func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.title = L("Welcome to RustyRAR")
        window.isReleasedWhenClosed = false
        window.delegate = self
        let content = FileDropView(NSHostingView(rootView: WelcomeView(model: model, open: openPanel)), onDrop: drop)
        content.onTarget = { [model] in model.isTargeted = $0 }
        window.contentView = content
        return window
    }
}

@MainActor final class WelcomeModel: ObservableObject {
    @Published var isExtensionOn = false
    @Published var isTargeted = false
}

struct WelcomeView: View {
    @ObservedObject var model: WelcomeModel
    let open: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 12) {
                Image(systemName: "archivebox").font(.system(size: 44)).foregroundColor(.secondary).accessibilityHidden(true)
                Text(L("Drop an archive here to open it")).font(.title3)
                Button(L("Open…"), action: open).keyboardShortcut(.defaultAction).controlSize(.large)
            }
            .frame(maxWidth: .infinity, minHeight: 190)
            .background(RoundedRectangle(cornerRadius: 10).fill(model.isTargeted ? Color.accentColor.opacity(0.15) : .clear))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(model.isTargeted ? Color.accentColor : Color(nsColor: .separatorColor), style: StrokeStyle(lineWidth: 2, dash: [6, 4])))
            if model.isExtensionOn {
                Text(L("You can also right-click files and archives in Finder.")).font(.callout).foregroundColor(.secondary)
            } else {
                HStack {
                    Label(L("The Finder menu is off."), systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button(L("Open System Settings…")) { FIFinderSyncController.showExtensionManagementInterface() }
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

/// Takes files that are dropped anywhere in it.
final class FileDropView: NSView {
    private let onDrop: ([URL]) -> Void
    private let frameView: TargetFrame?
    /// While files are held over it.
    var onTarget: (Bool) -> Void = { _ in }

    /// - Parameter showsTarget: draws a frame around everything while files are held over it.
    init(_ content: NSView, showsTarget: Bool = false, onDrop: @escaping ([URL]) -> Void) {
        self.onDrop = onDrop
        frameView = showsTarget ? TargetFrame() : nil
        super.init(frame: .zero)
        for view in [content, frameView].compactMap({ $0 }) {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        content.topAnchor.constraint(equalTo: topAnchor).isActive = true
        // Not below the toolbar.
        frameView?.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor).isActive = true
        frameView?.isHidden = true
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else { return [] }
        setTarget(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { setTarget(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { setTarget(false) }

    private func setTarget(_ isTarget: Bool) {
        frameView?.isHidden = !isTarget
        onTarget(isTarget)
    }

    /// Lets all clicks through.
    private final class TargetFrame: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.controlAccentColor.setStroke()
            let line = NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), xRadius: 8, yRadius: 8)
            line.lineWidth = 3
            line.stroke()
        }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []
        guard !files.isEmpty else { return false }
        // Not the kind that names a file by its number.
        onDrop(files.map { $0.filePathURL ?? $0 as URL })
        return true
    }
}
