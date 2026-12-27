import AppKit
import FinderShared
import RustyRARKit
import SwiftUI

enum SettingsPage: String, CaseIterable {
    case general, finder, fileTypes

    var title: String {
        switch self {
        case .general: return L("General")
        case .finder: return L("Finder Menu")
        case .fileTypes: return L("File Types")
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .finder: return "contextualmenu.and.cursorarrow"
        case .fileTypes: return "doc.zipper"
        }
    }

    fileprivate var item: NSToolbarItem.Identifier { .init(rawValue) }
}

/// The settings, with a page for each button of its toolbar.
@MainActor final class SettingsWindow: NSObject, NSWindowDelegate, NSToolbarDelegate {
    private static let pageKey = "settingsPage"
    let model: SettingsModel
    let apps: DefaultApps
    private let defaults: UserDefaults
    private let openExtensionSettings: () -> Void
    private var controllers: [SettingsPage: NSViewController] = [:]
    /// For ticks and Select All, as long as they wait or macOS asks.
    private var changes: [UUID: Task<Void, Never>] = [:]
    /// With VoiceOver.
    private let speak: @MainActor (String, NSWindow) -> Void
    private(set) var page: SettingsPage
    /// Also when the app is hidden.
    private(set) var isOpen = false
    private(set) lazy var window = makeWindow()

    init(model: SettingsModel, apps: DefaultApps, defaults: UserDefaults, openExtensionSettings: @escaping () -> Void,
         speak: @escaping @MainActor (String, NSWindow) -> Void = { announce($0, in: $1) }) {
        self.model = model
        self.apps = apps
        self.defaults = defaults
        self.openExtensionSettings = openExtensionSettings
        self.speak = speak
        page = (defaults.object(forKey: Self.pageKey) as? String).flatMap(SettingsPage.init) ?? .general
    }

    func show() {
        let isNew = !isOpen
        isOpen = true
        refresh()
        if isNew { window.center() }
        Front.open(window)
    }

    /// The user can have changed these in System Settings or in Finder.
    func refresh() {
        model.refresh()
        if page == .fileTypes { apps.refresh() }
    }

    func windowDidBecomeKey(_ notification: Notification) { refresh() }

    func windowWillClose(_ notification: Notification) {
        isOpen = false
        // No more questions of macOS after the one that is open.
        changes.values.forEach { $0.cancel() }
    }

    // ---- Pages ----

    private func makeWindow() -> NSWindow {
        let window = PageWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.onPage = { [weak self] in self?.select($0) }
        window.onNext = { [weak self] in self?.goOn(by: $0) }
        let toolbar = NSToolbar(identifier: "settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbarStyle = .preference
        window.toolbar = toolbar
        fill(window)
        return window
    }

    func select(_ page: SettingsPage) {
        guard page != self.page else { return }
        self.page = page
        defaults.set(page.rawValue, forKey: Self.pageKey)
        refresh()
        fill(window)
    }

    private func goOn(by step: Int) {
        let all = SettingsPage.allCases, index = all.firstIndex(of: page) ?? 0
        select(all[(index + step + all.count) % all.count])
    }

    private func fill(_ window: NSWindow) {
        let top = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        let controller = controllers[page] ?? NSHostingController(rootView: content(page))
        controllers[page] = controller
        window.contentViewController = controller
        window.setContentSize(controller.view.fittingSize)
        // The toolbar stays where it is, whatever the height of the page.
        window.setFrameTopLeftPoint(top)
        window.title = page.title
        window.toolbar?.selectedItemIdentifier = page.item
    }

    @ViewBuilder private func content(_ page: SettingsPage) -> some View {
        switch page {
        case .general: GeneralPane(model: model)
        case .finder: FinderPane(model: model, openSystemSettings: openExtensionSettings)
        case .fileTypes:
            FileTypesPane(apps: apps, tick: { [weak self] row, isOn in self?.tick(row, isOn) }, useAll: { [weak self] in self?.useAll() })
        }
    }

    // ---- File types ----

    func tick(_ row: DefaultApps.Row, _ isOn: Bool) {
        guard isOn else {
            apps.explain(row)
            return tellNote(of: row)
        }
        change { [self] in
            await apps.use(row)
            if !Task.isCancelled { tellNote(of: row) }
        }
    }

    func useAll() {
        change { [self] in
            let result = await apps.useAll()
            if !Task.isCancelled { speak(result.text, window) }
        }
    }

    private func change(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        changes[id] = Task {
            await work()
            changes[id] = nil
        }
    }

    /// VoiceOver does not see that a line has appeared.
    private func tellNote(of row: DefaultApps.Row) {
        if let note = apps.rows.first(where: { $0.id == row.id })?.note { speak(note.text, window) }
    }

    // ---- The toolbar ----

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { SettingsPage.allCases.map(\.item) }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { SettingsPage.allCases.map(\.item) }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { SettingsPage.allCases.map(\.item) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let page = SettingsPage(rawValue: identifier.rawValue), let index = SettingsPage.allCases.firstIndex(of: page) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = page.title
        item.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: nil)
        item.toolTip = page.title + " (⌘\(index + 1))"
        item.target = self
        item.action = #selector(choose(_:))
        return item
    }

    @objc private func choose(_ sender: NSToolbarItem) {
        if let page = SettingsPage(rawValue: sender.itemIdentifier.rawValue) { select(page) }
    }
}

/// Command-1 and so on choose a page, and Control-Tab the next one. Escape closes it.
private final class PageWindow: NSWindow {
    var onPage: (SettingsPage) -> Void = { _ in }
    var onNext: (Int) -> Void = { _ in }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .command, let number = Int(event.charactersIgnoringModifiers ?? ""), SettingsPage.allCases.indices.contains(number - 1) {
            onPage(SettingsPage.allCases[number - 1])
            return true
        }
        // The key with the number 48 is Tab.
        guard event.keyCode == 48, modifiers == .control || modifiers == [.control, .shift] else { return false }
        onNext(modifiers == .control ? 1 : -1)
        return true
    }
}

/// The frame of each page. All have the same width.
struct SettingsPane<Content: View>: View {
    static var width: CGFloat { 580 }
    /// Without the title bar and the toolbar. It scrolls if it needs more.
    var limit = (NSScreen.main?.visibleFrame.height ?? 800) - 120
    @ViewBuilder let content: Content

    var body: some View {
        UpTo(height: limit) {
            ViewThatFits(in: .vertical) {
                page
                ScrollView { page }
            }
        }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .padding(20)
            .frame(width: Self.width, alignment: .leading)
    }
}

/// As high as the content wants to be, and no higher than the limit. Known at once, so the window does not change its
/// size after it has opened.
private struct UpTo: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: min(size.height, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A checkbox whose text can have several lines.
struct Checkbox: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) { Text(verbatim: title).fixedSize(horizontal: false, vertical: true) }.toggleStyle(.checkbox)
    }
}

/// The buttons at the right, or below if the texts are too long for one line.
struct TitleAndButtons<Title: View, Buttons: View>: View {
    @ViewBuilder let title: Title
    @ViewBuilder let buttons: Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                title
                Spacer(minLength: 12)
                buttons
            }
            VStack(alignment: .leading, spacing: 8) {
                title
                HStack { buttons }
            }
        }
    }
}

struct SectionTitle: View {
    let text: String
    var body: some View { Text(verbatim: text).font(.headline).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader) }
}
