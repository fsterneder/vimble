import AppKit

final class EditorView: NSView {
    let nvim = Neovim()
    private var grid = Grid()
    private let preferences: UserDefaults
    private static let sizeKey = "EditorFontSize"
    private static let defaultSize = 15
    private(set) var font: NSFont
    private var width: CGFloat
    private var height: CGFloat
    private var inset: NSPoint {
        // Split leftover space evenly instead of leaving a gap along one edge.
        NSPoint(x: 18 + floor(max(0, bounds.width - 36).truncatingRemainder(dividingBy: width) / 2),
                y: 10 + floor(max(0, bounds.height - 20).truncatingRemainder(dividingBy: height) / 2))
    }

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        let saved = preferences.integer(forKey: Self.sizeKey)
        let size = (9...32).contains(saved) ? saved : Self.defaultSize
        let face = NSFont.monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)
        font = face
        (width, height) = Self.metrics(face)
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("EditorView is created programmatically") }

    private static func metrics(_ face: NSFont) -> (CGFloat, CGFloat) {
        let advance = ("M" as NSString).size(withAttributes: [.font: face]).width
        return (advance, ceil(face.ascender - face.descender + face.leading + face.pointSize * 0.26))
    }

    private func setFontSize(_ size: Int) {
        guard (9...32).contains(size), size != Int(font.pointSize) else { return }
        preferences.set(size, forKey: Self.sizeKey)
        font = .monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)
        (width, height) = Self.metrics(font)
        scrollRemainder = 0
        nvim.resize(gridSize)
        needsDisplay = true
    }

    @objc func larger(_ sender: Any?) { setFontSize(Int(font.pointSize) + 1) }
    @objc func smaller(_ sender: Any?) { setFontSize(Int(font.pointSize) - 1) }
    @objc func actualSize(_ sender: Any?) { setFontSize(Self.defaultSize) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers == "=" {
            larger(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    private var scrollRemainder: CGFloat = 0
    private var composition = ""
    private var compositionSelection = NSRange(location: 0, length: 0)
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
        GridSize(columns: max(12, Int((bounds.width - 36) / width)),
                 rows: max(4, Int((bounds.height - 20) / height)))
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
        let inset = self.inset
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
        if hasMarkedText() {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: ink, .backgroundColor: background,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ]
            (composition as NSString).draw(at: NSPoint(x: rect.minX, y: rect.minY + offset), withAttributes: attributes)
            return
        }
        if window?.isKeyWindow != true {
            ink.withAlphaComponent(0.65).setStroke()
            NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
            return
        }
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
        // Let the active macOS input source compose accents and multikey text.
        // Keep Vim motions, control chords and navigation keys on the raw path.
        let enteringText = ["insert", "replace", "cmdline_normal", "cmdline_insert", "cmdline_replace"].contains(grid.mode)
        if hasMarkedText() || (enteringText && !flags.contains(.control) && special[event.keyCode] == nil) {
            if inputContext?.handleEvent(event) == true { return }
        }
        if let key = special[event.keyCode] {
            var mods = flags.contains(.control) ? "C-" : ""
            if flags.contains(.option) { mods += "M-" }
            if flags.contains(.shift) { mods += "S-" }
            nvim.key("<\(mods)\(key)>")
        } else if flags.contains(.control), let text = event.charactersIgnoringModifiers, !text.isEmpty {
            nvim.key("<C-\(text)>")
        } else if let text = event.characters, !text.isEmpty {
            insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    @objc func undo(_ sender: Any?) { nvim.edit(.undo) }
    @objc func redo(_ sender: Any?) { nvim.edit(.redo) }
    @objc func cut(_ sender: Any?) { nvim.copySelection(cut: true) }
    @objc func copy(_ sender: Any?) { nvim.copySelection() }
    override func selectAll(_ sender: Any?) { nvim.edit(.selectAll) }

    @objc func paste(_ sender: Any?) {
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

// Only the pending composition lives in AppKit. Neovim owns all committed text.
extension EditorView: @preconcurrency NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        unmarkText()
        let text = (string as? NSAttributedString)?.string ?? (string as? String ?? "")
        if !text.isEmpty { nvim.key(text.replacingOccurrences(of: "<", with: "<LT>")) }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composition = (string as? NSAttributedString)?.string ?? (string as? String ?? "")
        compositionSelection = selectedRange
        needsDisplay = true
    }

    func unmarkText() {
        guard hasMarkedText() else { return }
        composition = ""
        compositionSelection = NSRange(location: 0, length: 0)
        needsDisplay = true
    }

    func hasMarkedText() -> Bool { !composition.isEmpty }
    func selectedRange() -> NSRange { compositionSelection }
    func markedRange() -> NSRange {
        NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: composition.utf16.count)
    }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText(), NSMaxRange(range) <= composition.utf16.count else { return nil }
        actualRange?.pointee = range
        return NSAttributedString(string: (composition as NSString).substring(with: range))
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        let cell = NSRect(x: inset.x + CGFloat(grid.cursor.column) * width,
                          y: inset.y + CGFloat(grid.cursor.row) * height, width: width, height: height)
        return window.convertToScreen(convert(cell, to: nil))
    }
}

private extension NSColor {
    convenience init(rgb: Int) {
        self.init(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                  blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}
