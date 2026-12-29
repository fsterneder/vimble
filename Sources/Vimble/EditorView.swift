import AppKit

final class EditorView: NSView {
    let nvim = Neovim()
    private var grid = Grid()
    private let inset = NSPoint(x: 16, y: 12)
    private let font = NSFont.monospacedSystemFont(ofSize: 15, weight: .regular)
    private lazy var width = ("M" as NSString).size(withAttributes: [.font: font]).width
    private lazy var height = ceil(font.ascender - font.descender + font.leading + 5)
    private var scrollRemainder: CGFloat = 0
    var onDrop: ([URL]) -> Void = { _ in }
    private var acceptingDrop = false {
        didSet { needsDisplay = true }
    }

    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { !$0.hasDirectoryPath && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        acceptingDrop = sender.draggingSourceOperationMask.contains(.copy)
            && !Self.fileURLs(from: sender.draggingPasteboard).isEmpty
        return acceptingDrop ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { acceptingDrop = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        acceptingDrop = false
        let urls = Self.fileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        onDrop(urls)
        return true
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var gridSize: GridSize {
        GridSize(columns: max(12, Int((bounds.width - 2 * inset.x) / width)),
                 rows: max(4, Int((bounds.height - 2 * inset.y) / height)))
    }

    override func layout() {
        super.layout()
        nvim.resize(gridSize)
    }

    func displayFrame(_ frame: Grid) {
        let changed = grid.background != frame.background || grid.size.rows == 0
        grid = frame
        if changed {
            let color = NSColor(rgb: grid.background)
            window?.backgroundColor = color
            window?.appearance = NSAppearance(named: color.brightnessComponent < 0.6 ? .darkAqua : .aqua)
        }
        needsDisplay = true
    }

    private struct Style {
        let background: NSColor
        var attributes: [NSAttributedString.Key: Any]
    }

    private func style(_ id: Int) -> Style {
        let h = grid.highlights[id] ?? [:]
        var fg = NSColor(rgb: h["foreground"]?.number ?? grid.foreground)
        var bg = NSColor(rgb: h["background"]?.number ?? grid.background)
        if h["reverse"] == .bool(true) { swap(&fg, &bg) }
        var face = font
        if h["bold"] == .bool(true) { face = NSFontManager.shared.convert(face, toHaveTrait: .boldFontMask) }
        if h["italic"] == .bool(true) { face = NSFontManager.shared.convert(face, toHaveTrait: .italicFontMask) }
        var attrs: [NSAttributedString.Key: Any] = [.font: face, .foregroundColor: fg, .ligature: 0, .kern: 0]
        if h["strikethrough"] == .bool(true) { attrs[.strikethroughStyle] = 1 }
        if h.keys.contains(where: { $0.hasPrefix("under") }) {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            attrs[.underlineColor] = h["special"]?.number.map { NSColor(rgb: $0) } ?? fg
        }
        return Style(background: bg, attributes: attrs)
    }

    override func draw(_ dirtyRect: NSRect) {
        defer {
            if acceptingDrop {
                NSColor.controlAccentColor.setStroke()
                let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), xRadius: 8, yRadius: 8)
                outline.lineWidth = 2
                outline.stroke()
            }
        }
        let background = NSColor(rgb: grid.background)
        background.setFill()
        dirtyRect.fill()
        let offset = floor((height - font.ascender + font.descender - font.leading) / 2)
        var styles: [Int: Style] = [:]
        for (row, line) in grid.lines.enumerated() {
            let y = inset.y + CGFloat(row) * height
            guard y + height > dirtyRect.minY, y < dirtyRect.maxY else { continue }
            var col = 0
            while col < line.count {
                let start = col
                let id = line[start].highlight
                if styles[id] == nil { styles[id] = style(id) }
                guard let paint = styles[id] else { break }
                // Batch ASCII runs. Position other graphemes by cell, since a
                // fallback font may have different advances from SF Mono.
                var text = line[col].text
                col += 1
                if text.utf8.count == 1 {
                    while col < line.count, line[col].highlight == id, line[col].text.utf8.count == 1 {
                        text += line[col].text
                        col += 1
                    }
                } else if col < line.count, line[col].text.isEmpty { col += 1 }
                let x = inset.x + CGFloat(start) * width
                if paint.background != background {
                    paint.background.setFill()
                    NSRect(x: x, y: y, width: CGFloat(col - start) * width, height: height).fill()
                }
                (text as NSString).draw(at: NSPoint(x: x, y: y + offset), withAttributes: paint.attributes)
            }
        }
        let (row, col) = grid.cursor
        guard !grid.busy, grid.lines.indices.contains(row), grid.lines[row].indices.contains(col) else { return }
        let line = grid.lines[row]
        let wide = col + 1 < line.count && line[col + 1].text.isEmpty
        var rect = NSRect(x: inset.x + CGFloat(col) * width, y: inset.y + CGFloat(row) * height,
                          width: wide ? 2 * width : width, height: height)
        let ink = NSColor(rgb: grid.foreground)
        ink.setFill()
        switch grid.cursorShape {
        case "vertical": rect.size.width = 2
        case "horizontal": rect.origin.y = rect.maxY - 3; rect.size.height = 3
        default:
            rect.fill()
            var attributes = style(line[col].highlight).attributes
            attributes[.foregroundColor] = background
            (line[col].text as NSString).draw(at: NSPoint(x: rect.minX, y: rect.minY + offset),
                                              withAttributes: attributes)
            return
        }
        rect.fill()
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags
        if flags.contains(.command) { super.keyDown(with: event); return }
        let special: [UInt16: String] = [
            36: "CR", 76: "CR", 48: "Tab", 51: "BS", 53: "Esc", 117: "Del",
            115: "Home", 119: "End", 116: "PageUp", 121: "PageDown",
            123: "Left", 124: "Right", 125: "Down", 126: "Up"
        ]
        if let key = special[event.keyCode] {
            var mods = flags.contains(.control) ? "C-" : ""
            if flags.contains(.option) { mods += "M-" }
            if flags.contains(.shift) { mods += "S-" }
            nvim.key("<\(mods)\(key)>")
        } else if flags.contains(.control), let text = event.charactersIgnoringModifiers, !text.isEmpty {
            nvim.key("<C-\(text)>")
        } else if let text = event.characters, !text.isEmpty {
            nvim.key(text.replacingOccurrences(of: "<", with: "<LT>"))
        }
    }

    @objc func copySelection(_ sender: Any?) {
        nvim.copySelection()
    }

    @objc func pasteClipboard(_ sender: Any?) {
        if let text = NSPasteboard.general.string(forType: .string) { nvim.paste(text) }
    }

    private func mouse(_ event: NSEvent, _ button: String, _ action: String) {
        let point = convert(event.locationInWindow, from: nil)
        let row = max(0, min(grid.size.rows - 1, Int((point.y - inset.y) / height)))
        let col = max(0, min(grid.size.columns - 1, Int((point.x - inset.x) / width)))
        nvim.mouse(button, action, row: row, column: col)
    }

    override func mouseDown(with event: NSEvent) { mouse(event, "left", "press") }
    override func mouseDragged(with event: NSEvent) { mouse(event, "left", "drag") }
    override func mouseUp(with event: NSEvent) { mouse(event, "left", "release") }
    override func scrollWheel(with event: NSEvent) {
        scrollRemainder += event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? height * 3 : 1)
        let steps = Int(scrollRemainder)
        scrollRemainder -= CGFloat(steps)
        for _ in 0..<min(10, abs(steps)) { mouse(event, "wheel", steps > 0 ? "up" : "down") }
    }
}

private extension NSColor {
    convenience init(rgb: Int) {
        self.init(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                  blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}
