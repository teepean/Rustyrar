import AppKit
import FinderShared
import RustyRARKit
import UniformTypeIdentifiers

/// The list of entries. It passes on the keys that a plain list does not know.
final class EntryOutlineView: NSOutlineView {
    var onOpen: () -> Void = {}
    var onPreview: () -> Void = {}
    /// Whether so many rows can be dragged.
    var onDrag: (Int) -> Bool = { _ in true }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.charactersIgnoringModifiers {
        case "\r" where modifiers.isEmpty, "\u{3}" where modifiers.isEmpty: onOpen()
        case " " where modifiers.isEmpty: onPreview()
        default: super.keyDown(with: event)
        }
    }

    /// Asked once for a drag, before the rows are.
    override func canDragRows(with rowIndexes: IndexSet, at mouseDownPoint: NSPoint) -> Bool {
        super.canDragRows(with: rowIndexes, at: mouseDownPoint) && onDrag(rowIndexes.count)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { return nil }
        // As in Finder, the menu is about the row under the pointer.
        if !isRowSelected(row) { selectRowIndexes([row], byExtendingSelection: false) }
        guard let menu = super.menu(for: event) else { return nil }
        menu.delegate?.menuNeedsUpdate?(menu)
        return menu.items.contains { !$0.isHidden } ? menu : nil
    }
}

/// Fills the outline view from an `ArchiveBrowser`, and keeps the columns.
@MainActor final class EntryList: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let view = EntryOutlineView()
    let scroll = NSScrollView()
    var onSelect: () -> Void = {}
    /// So many rows can be open in place. The outline view needs a noticeable time on the main thread for each
    /// one, also when sorting. A folder with more is entered instead.
    static let openLimit = 20_000

    private let browser: ArchiveBrowser
    private let queue: JobQueue
    private let defaults: UserDefaults
    private var shown = -1
    private var icons: [UTType: NSImage] = [:]
    private var isSettingUp = true
    private var entering: EntryNode?
    /// The answer for the drag that starts now.
    private var mayDrag: Bool?
    private var drag = Drag()

    init(browser: ArchiveBrowser, queue: JobQueue, defaults: UserDefaults) {
        self.browser = browser
        self.queue = queue
        self.defaults = defaults
        let settings = ArchiveWindowSettings(from: defaults)
        super.init()
        view.style = .fullWidth
        view.usesAlternatingRowBackgroundColors = true
        view.usesAutomaticRowHeights = false
        view.rowHeight = 24
        view.allowsMultipleSelection = true
        view.allowsColumnReordering = true
        view.autoresizesOutlineColumn = false
        view.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        view.setAccessibilityLabel(L("Contents of the archive"))
        for column in settings.columns { view.addTableColumn(tableColumn(column)) }
        view.outlineTableColumn = view.tableColumn(withIdentifier: .init(SortKey.name.rawValue))
        view.sortDescriptors = [NSSortDescriptor(key: settings.sortKey.rawValue, ascending: settings.ascending)]
        view.headerView?.menu = ColumnMenu(title: L("Columns"))
        view.dataSource = self
        view.delegate = self
        view.onDrag = { [weak self] in self?.mayDrag($0) ?? false }
        view.setDraggingSourceOperationMask(.copy, forLocal: false)
        view.setDraggingSourceOperationMask([], forLocal: true)
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        for name in [NSTableView.columnDidMoveNotification, NSTableView.columnDidResizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(columnsChanged), name: name, object: view)
        }
        isSettingUp = false
    }

    // ---- Rows ----

    var selectedCount: Int { view.selectedRowIndexes.count }
    var focused: EntryNode? { view.selectedRow < 0 ? nil : view.item(atRow: view.selectedRow) as? EntryNode }

    var selection: [EntryNode] {
        // Without a look at each row, as there can be very many.
        if selectedCount == view.numberOfRows { return browser.visible }
        return view.selectedRowIndexes.compactMap { view.item(atRow: $0) as? EntryNode }
    }

    func reloadIfNeeded() {
        guard shown != browser.version else { return }
        shown = browser.version
        let selected = selectedCount <= 1000 ? view.selectedRowIndexes.compactMap { view.item(atRow: $0) } : []
        view.reloadData()
        select(selected)
    }

    func select(_ items: [Any]) {
        view.selectRowIndexes(IndexSet(items.map { view.row(forItem: $0) }.filter { $0 >= 0 }), byExtendingSelection: false)
    }

    private func children(of item: Any?) -> [EntryNode] {
        guard let node = item as? EntryNode else { return browser.visible }
        return browser.rows.tree.children(of: node)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(of: item).count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(of: item)[index] }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        // What was found can also be in a folder that was found, and no row can be there twice.
        browser.rows.found == nil && (item as? EntryNode)?.isFolder == true
    }

    func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        guard let node = item as? EntryNode else { return false }
        let open = view.numberOfRows - browser.visible.count
        if open + browser.rows.tree.children(of: node).count <= Self.openLimit { return true }
        // Not while the view is at work, and not for each folder when all are opened with the Option key.
        if entering == nil, !NSEvent.modifierFlags.contains(.option) {
            entering = node
            DispatchQueue.main.async { [self] in
                entering = nil
                browser.enter(node)
            }
        }
        return false
    }

    func outlineViewSelectionDidChange(_ notification: Notification) { onSelect() }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        (item as? EntryNode)?.name
    }

    // ---- Cells ----

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? EntryNode, let id = tableColumn?.identifier, let key = SortKey(rawValue: id.rawValue) else { return nil }
        let cell = view.makeView(withIdentifier: id, owner: nil) as? EntryCell ?? EntryCell(id, isName: key == .name, isNumber: key.isNumber)
        let text = node.text(for: key)
        if key == .name {
            let tree = browser.rows.tree, note = tree.sameName(node)?.note
            let place = browser.rows.found == nil ? nil : tree.parent(of: node).map { displayName(tree.path(of: $0)) }
            cell.show(text, note: [note, place].compactMap { $0 }.joined(separator: "  –  "), isDimmed: note != nil, icon: icon(of: node),
                      spoken: [node.spokenText, note].compactMap { $0 }.joined(separator: ", "))
        } else {
            cell.textField?.stringValue = text
        }
        return cell
    }

    private func icon(of node: EntryNode) -> NSImage {
        let type = node.isFolder ? .folder : node.fileType ?? .data
        if let icon = icons[type] { return icon }
        let icon = NSWorkspace.shared.icon(for: type)
        // Names from strangers can have any number of extensions.
        if icons.count < 200 { icons[type] = icon }
        return icon
    }

    // ---- Columns ----

    private func tableColumn(_ column: ArchiveWindowSettings.Column) -> NSTableColumn {
        let new = NSTableColumn(identifier: .init(column.key.rawValue))
        new.title = column.key.title
        new.width = column.width
        new.minWidth = column.key == .name ? 120 : 40
        new.isHidden = column.isHidden
        new.headerCell.alignment = column.key.isNumber ? .right : .left
        // The largest and the newest first, as in Finder.
        new.sortDescriptorPrototype = NSSortDescriptor(key: column.key.rawValue, ascending: ![.size, .packed, .modified].contains(column.key))
        return new
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !isSettingUp, let order = view.sortDescriptors.first, let key = order.key.flatMap(SortKey.init) else { return }
        browser.sort(by: key, ascending: order.ascending)
        save { $0.sortKey = key; $0.ascending = order.ascending }
    }

    func isHidden(_ key: SortKey) -> Bool { view.tableColumn(withIdentifier: .init(key.rawValue))?.isHidden ?? true }

    func toggle(_ key: SortKey) {
        view.tableColumn(withIdentifier: .init(key.rawValue))?.isHidden.toggle()
        columnsChanged()
    }

    @objc private func columnsChanged() {
        guard !isSettingUp else { return }
        save { settings in
            settings.columns = view.tableColumns.compactMap { column in
                SortKey(rawValue: column.identifier.rawValue).map {
                    ArchiveWindowSettings.Column(key: $0, width: column.width, isHidden: column.isHidden)
                }
            }
        }
    }

    /// Other windows save too, so only what has changed here is replaced.
    func save(_ change: (inout ArchiveWindowSettings) -> Void) {
        let old = ArchiveWindowSettings(from: defaults)
        var new = old
        change(&new)
        if new != old { new.save(to: defaults) }
    }

    // ---- Dragging ----

    /// Decided once for each drag, as all rows are asked for in one go.
    private func mayDrag(_ count: Int) -> Bool {
        if let mayDrag { return mayDrag }
        let answer = browser.isUsable && count <= browser.dragLimit
        if browser.isUsable, !answer {
            browser.message = fill(L("At most %@ items of this archive can be dragged at once. Use Extract for more, or drag the folder that they are in."),
                                   "\(browser.dragLimit)")
        }
        mayDrag = answer
        drag = Drag()
        DispatchQueue.main.async { [weak self] in self?.mayDrag = nil }
        return answer
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard mayDrag ?? mayDrag(selectedCount), let node = item as? EntryNode, browser.isUsable else { return nil }
        if let refusal = browser.refusal(of: node) {
            browser.message = refusal
            return nil
        }
        if view.isRowSelected(view.row(forItem: node)) {
            // It comes with its folder.
            var parent = view.parent(forItem: node)
            while let folder = parent {
                if view.isRowSelected(view.row(forItem: folder)) { return nil }
                parent = view.parent(forItem: folder)
            }
        }
        return PromisedEntry(node, browser.promise(of: node, in: drag), queue)
    }
}

extension SortKey {
    var title: String {
        switch self {
        case .name: return L("Name")
        case .size: return L("Size")
        case .modified: return L("Modified")
        case .packed: return L("Packed")
        case .ratio: return L("Ratio")
        case .crc: return "CRC"
        case .method: return L("Method")
        }
    }

    fileprivate var isNumber: Bool { [.size, .packed, .ratio].contains(self) }
}

/// Shows and hides columns, in the header and in the menu bar.
final class ColumnMenu: NSMenu {
    override init(title: String) {
        super.init(title: title)
        for key in SortKey.allCases {
            let item = NSMenuItem(title: key.title, action: #selector(ArchiveWindowController.toggleColumn(_:)), keyEquivalent: "")
            item.representedObject = key.rawValue
            addItem(item)
        }
    }

    required init(coder: NSCoder) { fatalError("not from a file") }
}

private final class EntryCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    /// A label of its own, so that it can never push the end of the name away.
    private let note = NSTextField(labelWithString: "")
    private let icon = NSImageView()

    init(_ id: NSUserInterfaceItemIdentifier, isName: Bool, isNumber: Bool) {
        super.init(frame: .zero)
        identifier = id
        // Letters can have so many marks that they reach into other rows.
        clipsToBounds = true
        label.lineBreakMode = isName ? .byTruncatingMiddle : .byTruncatingTail
        label.usesSingleLineMode = true
        label.allowsExpansionToolTips = true
        label.alignment = isNumber ? .right : .natural
        label.font = isNumber ? .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) : .systemFont(ofSize: NSFont.systemFontSize)
        if !isName { label.textColor = .secondaryLabelColor }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        var start = leadingAnchor
        if isName {
            icon.translatesAutoresizingMaskIntoConstraints = false
            addSubview(icon)
            imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            ])
            start = icon.trailingAnchor
        }
        var end = trailingAnchor
        if isName {
            note.lineBreakMode = .byTruncatingMiddle
            note.usesSingleLineMode = true
            note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            // Of two items with the same name, only this tells which is which.
            note.textColor = .labelColor
            // It gives up its width first, and then the name is cut.
            note.setContentCompressionResistancePriority(.init(100), for: .horizontal)
            note.setContentHuggingPriority(.init(100), for: .horizontal)
            label.setContentHuggingPriority(.init(300), for: .horizontal)
            note.translatesAutoresizingMaskIntoConstraints = false
            addSubview(note)
            NSLayoutConstraint.activate([
                note.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                note.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
            ])
            end = note.leadingAnchor
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: start, constant: isName ? 6 : 2),
            label.trailingAnchor.constraint(equalTo: end, constant: isName ? -8 : -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    /// `text` is the folder of something that was found, or what is special about the entry.
    func show(_ name: String, note text: String, isDimmed: Bool, icon image: NSImage, spoken: String) {
        label.stringValue = name
        label.textColor = isDimmed ? .secondaryLabelColor : .labelColor
        note.stringValue = text
        icon.image = image
        // Name, kind and size as one thing.
        label.setAccessibilityElement(false)
        note.setAccessibilityElement(false)
        icon.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(spoken)
    }
}
