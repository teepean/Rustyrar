import AppKit
import FinderShared
import RustyRARKit

/// The checksums of one job. AppKit, as there can be very many rows.
@MainActor final class ChecksumWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private static var open: Set<ChecksumWindow> = []
    /// Also when it is minimized or the app is hidden.
    static var isOpen: Bool { !open.isEmpty }
    /// Tests use one of their own.
    private let pasteboard: NSPasteboard
    private let rows: ChecksumRows
    let table = ValueTable()
    private(set) var window: NSWindow!

    static func show(_ report: ChecksumReport) { Front.show(make(report).window, needsAnswer: true) }

    /// Not on the screen yet.
    static func make(_ report: ChecksumReport) -> ChecksumWindow {
        let new = ChecksumWindow(report)
        if let other = open.first?.window {
            new.window.setFrameTopLeftPoint(new.window.cascadeTopLeft(from: NSPoint(x: other.frame.minX, y: other.frame.maxY)))
        } else {
            new.window.center()
        }
        open.insert(new)
        return new
    }

    init(_ report: ChecksumReport, pasteboard: NSPasteboard = .general) {
        rows = ChecksumRows(report)
        self.pasteboard = pasteboard
        super.init()
        let window = EscapeClosesWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 360), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                        backing: .buffered, defer: true)
        window.title = L("Checksums")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 200)
        window.delegate = self
        self.window = window
        window.contentView = makeContent()
        window.layoutIfNeeded()
        // Last, because a table that is not in a window yet makes the views of all rows.
        table.delegate = self
        table.dataSource = self
        window.initialFirstResponder = table
        window.autorecalculatesKeyViewLoop = true
        table.onCopy = { [weak self] in self?.copySelected() }
    }

    func windowWillClose(_ notification: Notification) {
        // At once, as the app looks right afterwards whether a window is left. But this is still in use now.
        Self.open.remove(self)
        DispatchQueue.main.async { withExtendedLifetime(self) {} }
    }

    // ---- Views ----

    private static let valueFont = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize - 1, weight: .regular)

    private func makeContent() -> NSView {
        func column(_ id: String, _ title: String, _ width: CGFloat) {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = id == "copy" ? width : 60
            if id == "copy" { column.maxWidth = width }
            table.addTableColumn(column)
        }
        column("file", L("File"), 220)
        if rows.report.kinds.count > 1 { column("kind", L("Type"), 70) }
        column("copy", "", 30)
        // It has no title that VoiceOver could read.
        table.tableColumns.last?.headerCell.setAccessibilityLabel(L("Copy"))
        // As wide as the values, so that none is cut.
        let widest = rows.report.kinds.map(\.digits).max() ?? 0
        column("value", L("Value"), max(CGFloat(widest) * ("0" as NSString).size(withAttributes: [.font: Self.valueFont]).width + 24, 300))
        table.style = .fullWidth
        table.rowHeight = 24
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.setAccessibilityLabel(L("Checksums"))
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true

        let summary = NSTextField(wrappingLabelWithString: rows.report.summary)
        summary.textColor = .labelColor
        summary.isSelectable = false
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let copyAll = NSButton(title: L("Copy All"), target: self, action: #selector(copyAll(_:)))
        copyAll.toolTip = L("Copy all lines in the form that shasum -c reads")
        copyAll.setContentCompressionResistancePriority(.required, for: .horizontal)
        copyAll.isEnabled = rows.report.failures < rows.report.files.count
        let content = NSView()
        for view in [scroll, summary, copyAll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor), scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            copyAll.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            copyAll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            copyAll.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -12),
            summary.centerYAnchor.constraint(equalTo: copyAll.centerYAnchor),
            summary.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            summary.trailingAnchor.constraint(lessThanOrEqualTo: copyAll.leadingAnchor, constant: -12),
            summary.topAnchor.constraint(greaterThanOrEqualTo: scroll.bottomAnchor, constant: 8),
            summary.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -8),
        ])
        let low = copyAll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        low.priority = .defaultHigh
        low.isActive = true
        return content
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier else { return nil }
        let item = rows[row]
        if id.rawValue == "copy" {
            guard item.kind != nil else { return nil }
            let button = tableView.makeView(withIdentifier: id, owner: nil) as? NSButton ?? makeButton(id)
            button.setAccessibilityLabel(fill(L("Copy the %@ of \"%@\""), item.kind?.label ?? "", item.name))
            return button
        }
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? makeCell(id)
        guard let label = cell.textField else { return cell }
        switch id.rawValue {
        case "file":
            label.stringValue = item.name
            label.toolTip = singleLine(item.path)
        case "kind": label.stringValue = item.kind?.label ?? ""
        default:
            label.stringValue = item.value
            label.font = item.kind == nil ? .systemFont(ofSize: NSFont.systemFontSize) : Self.valueFont
            label.toolTip = item.kind == nil ? item.value : nil
            // The name comes with it, as VoiceOver can read a value on its own.
            label.setAccessibilityLabel(item.kind.map { fill(L("%@ of \"%@\""), $0.label, item.name) } ?? fill(L("Problem with \"%@\""), item.name))
        }
        return cell
    }

    private func makeButton(_ id: NSUserInterfaceItemIdentifier) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: L("Copy")) ?? NSImage(), target: self,
                              action: #selector(copyOne(_:)))
        button.identifier = id
        button.isBordered = false
        button.toolTip = L("Copy")
        return button
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView(), label = NSTextField(labelWithString: "")
        cell.identifier = id
        cell.clipsToBounds = true
        cell.textField = label
        label.isSelectable = id.rawValue == "value"
        label.usesSingleLineMode = true
        label.lineBreakMode = id.rawValue == "file" ? .byTruncatingMiddle : .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    // ---- Copying ----

    private func copy(_ text: String) {
        guard !text.isEmpty else { return NSSound.beep() }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @objc private func copyOne(_ sender: NSButton) {
        let row = table.row(for: sender)
        if row >= 0 { copy(rows[row].value) }
    }

    /// Command-C: only the values, one on each line.
    private func copySelected() { copy(table.selectedRowIndexes.map { rows[$0] }.filter { $0.kind != nil }.map(\.value).joined(separator: "\n")) }

    @objc func copyAll(_ sender: Any?) { copy(rows.report.text) }
}

/// Copies the selected rows.
final class ValueTable: NSTableView, NSMenuItemValidation {
    var onCopy: () -> Void = {}
    @objc func copy(_ sender: Any?) { onCopy() }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { item.action != #selector(copy(_:)) || selectedRow >= 0 }
}

private final class EscapeClosesWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { performClose(nil) }
}
