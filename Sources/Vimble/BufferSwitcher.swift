import AppKit

/// A temporary child of the editor. Keeping it in the same window avoids
/// sending spurious FocusLost/FocusGained events to Neovim.
final class BufferSwitcher: NSView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let panel = NSView()
    private let search = NSTextField()
    private let magnifier = NSImageView()
    private let separator = NSBox()
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let empty = NSTextField(labelWithString: "No matching buffers")
    private let ink: NSColor
    private var buffers: [Neovim.Buffer] = []
    private var matches: [Neovim.Buffer] = []
    private var folders: [Int: String] = [:]
    var onFinish: (Int?) -> Void = { _ in }
    private(set) var cycling = false
    override var isFlipped: Bool { true }

    init(editor: EditorView) {
        ink = editor.foregroundColor
        super.init(frame: editor.bounds)
        autoresizingMask = [.width, .height]
        addSubview(panel)
        panel.wantsLayer = true
        let layer = panel.layer!
        layer.cornerRadius = 13
        layer.cornerCurve = .continuous
        layer.backgroundColor = editor.backgroundColor.blended(withFraction: 0.045, of: ink)?.cgColor
        layer.borderWidth = 1
        layer.borderColor = ink.withAlphaComponent(0.16).cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowRadius = 18
        layer.shadowOpacity = 0.36
        layer.shadowOffset = CGSize(width: 0, height: -5)
        layer.masksToBounds = false

        magnifier.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        magnifier.contentTintColor = ink.withAlphaComponent(0.6)
        search.isBordered = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.font = .systemFont(ofSize: 16)
        search.textColor = ink
        search.placeholderAttributedString = NSAttributedString(string: "Search buffers…",
            attributes: [.foregroundColor: ink.withAlphaComponent(0.55)])
        search.setAccessibilityLabel("Search buffers")
        search.delegate = self
        search.cell?.usesSingleLineMode = true
        search.cell?.isScrollable = true
        separator.boxType = .separator

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.rowHeight = 32
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.addTableColumn(NSTableColumn(identifier: .init("buffer")))
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(choose)
        table.setAccessibilityLabel("Open buffers")
        scroll.documentView = table
        empty.alignment = .center
        empty.textColor = ink.withAlphaComponent(0.65)
        for view in [magnifier, search, separator, scroll, empty] { panel.addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("BufferSwitcher is created programmatically") }

    override func layout() {
        super.layout()
        let width = min(480, bounds.width - 40)
        let rows = min(max(matches.count, 1), 9, max(1, Int((bounds.height - 100) / 32)))
        let height = CGFloat(rows * 32) + 60
        let top = min(bounds.height * 0.2, (bounds.height - height) / 2)
        panel.frame = NSRect(x: floor((bounds.width - width) / 2), y: floor(top), width: width, height: height)
        magnifier.frame = NSRect(x: 16, y: height - 33, width: 18, height: 18)
        search.frame = NSRect(x: 42, y: height - 36, width: width - 58, height: 23)
        separator.frame = NSRect(x: 1, y: height - 48, width: width - 2, height: 1)
        scroll.frame = NSRect(x: 7, y: 6, width: width - 14, height: height - 60)
        table.tableColumns[0].width = scroll.contentSize.width
        empty.frame = NSRect(x: 10, y: 12, width: width - 20, height: 19)
    }

    func show(_ items: [Neovim.Buffer], cycling: Bool) {
        self.cycling = cycling
        update(items)
        window?.makeFirstResponder(search)
    }

    func update(_ items: [Neovim.Buffer]) {
        let selection = selectedID
        buffers = items
        empty.stringValue = items.isEmpty ? "No open buffers" : "No matching buffers"
        folders = Self.folderLabels(for: items)
        filter(search.stringValue, preserving: selection)
    }

    static func folderLabels(for items: [Neovim.Buffer]) -> [Int: String] {
        var labels: [Int: String] = [:]
        for group in Dictionary(grouping: items, by: \.name).values where group.count > 1 {
            let paths = group.map { (($0.path as NSString).deletingLastPathComponent as NSString).pathComponents }
            var depth = 1
            while depth < (paths.map(\.count).max() ?? 0),
                  Set(paths.map { $0.suffix(depth) }).count < paths.count {
                depth += 1
            }
            for (item, path) in zip(group, paths) {
                labels[item.id] = NSString.path(withComponents: Array(path.suffix(depth)))
            }
        }
        return labels
    }

    var selectedID: Int? {
        matches.indices.contains(table.selectedRow) ? matches[table.selectedRow].id : nil
    }

    func filter(_ query: String, preserving id: Int? = nil) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        matches = text.isEmpty ? buffers : buffers.filter {
            $0.name.localizedStandardContains(text) || $0.path.localizedStandardContains(text)
        }
        empty.isHidden = !matches.isEmpty
        table.reloadData()
        needsLayout = true
        layoutSubtreeIfNeeded()
        select(matches.firstIndex { $0.id == id } ?? 0)
    }

    private func select(_ index: Int) {
        guard !matches.isEmpty else { return }
        let row = (index + matches.count) % matches.count
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func move(by step: Int) { select(table.selectedRow + step) }
    @objc func choose() {
        if let selectedID { onFinish(selectedID) }
    }

    override func mouseDown(with event: NSEvent) {
        if !panel.frame.contains(convert(event.locationInWindow, from: nil)) { onFinish(nil) }
    }

    func controlTextDidChange(_ notification: Notification) {
        cycling = false
        filter(search.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(moveUp(_:)), #selector(insertBacktab(_:)): move(by: -1)
        case #selector(moveDown(_:)), #selector(insertTab(_:)): move(by: 1)
        case #selector(insertNewline(_:)): choose()
        case #selector(cancelOperation(_:)): onFinish(nil)
        default: return false
        }
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { matches.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = SelectionRow()
        view.tint = ink.withAlphaComponent(0.11)
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = matches[row]
        let label = NSTextField(labelWithString: "")
        let text = NSMutableAttributedString(string: item.name, attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: item.current ? .semibold : .regular),
            .foregroundColor: ink
        ])
        if let folder = folders[item.id] {
            text.append(NSAttributedString(string: "   " + folder, attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: ink.withAlphaComponent(0.62)
            ]))
        }
        label.attributedStringValue = text
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = item.path
        let check = NSImageView()
        if item.current {
            check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Current buffer")
            check.contentTintColor = ink
        }
        let dot = NSImageView()
        if item.modified {
            dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Unsaved changes")
            dot.contentTintColor = .systemMint
        }
        let stack = NSStackView(views: [check, label, dot])
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 12)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // A bare stack can shrink to its intrinsic height on the first display.
        // Let the table size the cell and keep the stack as tall as the row.
        let cell = NSTableCellView()
        cell.addSubview(stack)
        cell.textField = label
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            stack.topAnchor.constraint(equalTo: cell.topAnchor),
            stack.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
            check.widthAnchor.constraint(equalToConstant: 16),
            dot.widthAnchor.constraint(equalToConstant: 8)
        ])
        return cell
    }

    private final class SelectionRow: NSTableRowView {
        var tint: NSColor = .clear
        override func drawSelection(in dirtyRect: NSRect) {
            tint.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: 7, yRadius: 7).fill()
        }
    }
}
