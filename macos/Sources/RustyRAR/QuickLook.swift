import AppKit
import Quartz
import RustyRARKit

/// Quick Look for the row with the focus. The panel belongs to the window that was last in front.
extension ArchiveWindowController: @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    final class Item: NSObject, QLPreviewItem {
        let previewItemTitle: String!
        /// Nil shows that it is still loading.
        let previewItemURL: URL!

        init(_ title: String, _ url: URL?) {
            previewItemTitle = title
            previewItemURL = url
        }
    }

    private var panel: QLPreviewPanel? {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.dataSource === self else { return nil }
        return panel
    }

    var isPreviewOpen: Bool { panel?.isVisible ?? false }

    @objc func togglePreview(_ sender: Any?) {
        if isPreviewOpen {
            panel?.orderOut(nil)
        } else if let node = list.focused, !node.isFolder, browser.isUsable {
            QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil)
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
        browser.preview(list.focused)
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
        browser.endPreview()
    }

    /// The selection has moved.
    func updatePreview() {
        if isPreviewOpen { browser.preview(list.focused) }
    }

    func showPreview() {
        guard shownPreview != browser.preview else { return }
        shownPreview = browser.preview
        panel?.reloadData()
    }

    /// The panel does not keep the window, and would ask it after its end.
    func closePreview() {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() else { return }
        if panel.dataSource === self {
            if panel.isVisible { panel.orderOut(nil) }
            panel.dataSource = nil
        }
        if panel.delegate === self { panel.delegate = nil }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        switch browser.preview {
        case .extracting, .ready, .explained: return 1
        case .none, .failed: return 0
        }
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        switch browser.preview {
        case .extracting(let node): return Item(node.displayName, nil)
        case .ready(let node, let file), .explained(let node, let file): return Item(node.displayName, file)
        case .none, .failed: return nil
        }
    }

    /// The arrows move in the list. Space and Escape close the panel on their own.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, let key = event.specialKey, [.upArrow, .downArrow].contains(key) else { return false }
        list.view.keyDown(with: event)
        return true
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
        let row = list.view.selectedRow
        guard row >= 0, let window, let cell = list.view.view(atColumn: list.view.column(withIdentifier: .init("name")), row: row, makeIfNecessary: false) as? NSTableCellView,
              let icon = cell.imageView, !icon.visibleRect.isEmpty else { return .zero }
        return window.convertToScreen(icon.convert(icon.bounds, to: nil))
    }
}
