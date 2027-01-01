import AppKit

final class EditorView: NSView {
    private static let sizeKey = "EditorFontSize"
    static let defaultFontSize = 12
    static let fontSizeRange = 9...32
    static let horizontalPadding: CGFloat = 8
    static let verticalPadding: CGFloat = 6
    private static let lineSpacingMultiplier: CGFloat = 0.18

    private static let specialKeys: [UInt16: String] = [
        36: "CR", 76: "CR", 48: "Tab", 51: "BS", 53: "Esc", 117: "Del",
        115: "Home", 119: "End", 116: "PageUp", 121: "PageDown",
        123: "Left", 124: "Right", 125: "Down", 126: "Up",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"
    ]

    let nvim = Neovim()
    var onDrop: ([URL]) -> Void = { _ in }
    private var grid = Grid()
    var foregroundColor: NSColor { NSColor(rgb: grid.foreground) }
    var backgroundColor: NSColor { NSColor(rgb: grid.background) }
    private let preferences: UserDefaults
    private(set) var font: NSFont
    private var fontFamilyName: String?
    private var baseFontSize = EditorView.defaultFontSize
    private var usingGUIFont = false
    private var appliedGUIFont: String?
    private var linespace = 0
    private var width: CGFloat
    private var height: CGFloat
    private var cachedStyles: [Int: Style] = [:]
    private var cachedStyleRevision = -1
    private var scrollRemainderY: CGFloat = 0
    private var scrollRemainderX: CGFloat = 0
    private var magnifyAccumulator: CGFloat = 0
    private var cursorBlinkTimer: Timer?
    private var cursorVisible = true
    private var lastBlinkSignature = (-1, -1, "", 0, 0, 0)
    private var composition = ""
    private var compositionSelection = NSRange(location: 0, length: 0)
    private var acceptingDrop = false {
        didSet { needsDisplay = true }
    }

    private var inset: NSPoint {
        // Split leftover space evenly instead of leaving a gap along one edge.
        let padX = Self.horizontalPadding
        let padY = Self.verticalPadding
        return NSPoint(
            x: padX + floor(max(0, bounds.width - padX * 2).truncatingRemainder(dividingBy: width) / 2),
            y: padY + floor(max(0, bounds.height - padY * 2).truncatingRemainder(dividingBy: height) / 2)
        )
    }

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        let saved = preferences.integer(forKey: Self.sizeKey)
        let size = Self.fontSizeRange.contains(saved) ? saved : Self.defaultFontSize
        let face = Self.resolveFont(named: nil, size: size)
        font = face
        (width, height) = Self.metrics(face)
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("EditorView is created programmatically") }

    private static func metrics(_ face: NSFont, linespace: Int = 0) -> (CGFloat, CGFloat) {
        let advance = ("M" as NSString).size(withAttributes: [.font: face]).width
        let natural = ceil(face.ascender - face.descender)
        let baseHeight = ceil(face.ascender - face.descender + face.leading + face.pointSize * Self.lineSpacingMultiplier)
        return (advance, max(natural, baseHeight + CGFloat(linespace)))
    }

    private static func installedFont(named name: String, size: Int) -> NSFont? {
        let pt = CGFloat(size)
        if let direct = NSFont(name: name, size: pt) { return direct }
        return NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: pt)
    }

    private static func resolveFont(named name: String?, size: Int) -> NSFont {
        if let name, let custom = installedFont(named: name, size: size) {
            return custom
        }
        return .monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)
    }

    static func parseGUIFont(_ spec: String) -> (name: String?, size: Int?)? {
        let trimmedSpec = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSpec.isEmpty else { return nil }
        var fallbackSize: Int?
        for rawEntry in trimmedSpec.split(separator: ",") {
            let parts = rawEntry.split(separator: ":", omittingEmptySubsequences: false)
            let rawName = String(parts[0]).replacingOccurrences(of: "\\_", with: " ")
                .trimmingCharacters(in: .whitespaces)
            var parsedSize: Int?
            for option in parts.dropFirst() where option.hasPrefix("h") {
                if let value = Double(option.dropFirst()), value.isFinite {
                    let clamped = min(max(Int(value.rounded()), fontSizeRange.lowerBound), fontSizeRange.upperBound)
                    parsedSize = clamped
                }
            }
            if fallbackSize == nil { fallbackSize = parsedSize }
            if rawName.isEmpty || rawName == "*" || rawName == "SF Mono" {
                return (nil, parsedSize)
            }
            if installedFont(named: rawName, size: parsedSize ?? defaultFontSize) != nil {
                return (rawName, parsedSize)
            }
        }
        return fallbackSize.map { (nil, $0) }
    }

    private func applyFont(named name: String?, size: Int, persist: Bool) {
        let clamped = min(max(size, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        let newFont = Self.resolveFont(named: name, size: clamped)
        if persist { preferences.set(clamped, forKey: Self.sizeKey) }
        guard newFont != font || name != fontFamilyName else { return }
        fontFamilyName = name
        font = newFont
        cachedStyles.removeAll(keepingCapacity: true)
        (width, height) = Self.metrics(font, linespace: linespace)
        scrollRemainderY = 0
        scrollRemainderX = 0
        nvim.resize(gridSize)
        needsDisplay = true
    }

    private func setFontSize(_ size: Int) {
        guard Self.fontSizeRange.contains(size), size != Int(font.pointSize) else { return }
        applyFont(named: fontFamilyName, size: size, persist: !usingGUIFont)
    }

    @objc func larger(_ sender: Any?) { setFontSize(Int(font.pointSize) + 1) }
    @objc func smaller(_ sender: Any?) { setFontSize(Int(font.pointSize) - 1) }
    @objc func actualSize(_ sender: Any?) { setFontSize(baseFontSize) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers == "=" {
            larger(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter {
            guard let values = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]) else {
                return false
            }
            return values.isRegularFile == true || values.isDirectory == true
        }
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
        GridSize(columns: max(12, Int((bounds.width - Self.horizontalPadding * 2) / width)),
                 rows: max(4, Int((bounds.height - Self.verticalPadding * 2) / height)))
    }

    override func layout() {
        super.layout()
        nvim.resize(gridSize)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            cursorBlinkTimer?.invalidate()
            cursorBlinkTimer = nil
        }
    }

    func updateFocus(_ gained: Bool) {
        if gained {
            lastBlinkSignature = (-1, -1, "", 0, 0, 0)
            updateCursorBlink(focused: true)
        } else {
            cursorBlinkTimer?.invalidate()
            cursorBlinkTimer = nil
            cursorVisible = true
        }
        needsDisplay = true
    }

    private func updateCursorBlink(focused: Bool? = nil) {
        let isFocused = focused ?? (window?.isKeyWindow == true)
        let signature = (grid.cursor.row, grid.cursor.column, grid.cursorShape,
                         grid.cursorBlinkWait, grid.cursorBlinkOn, grid.cursorBlinkOff)
        if !isFocused || grid.busy || grid.cursorBlinkOn <= 0 || grid.cursorBlinkOff <= 0 {
            cursorBlinkTimer?.invalidate()
            cursorBlinkTimer = nil
            cursorVisible = true
            lastBlinkSignature = signature
            return
        }
        guard signature != lastBlinkSignature || cursorBlinkTimer == nil else { return }
        lastBlinkSignature = signature
        cursorVisible = true
        let initialDelay = grid.cursorBlinkWait > 0 ? grid.cursorBlinkWait : grid.cursorBlinkOn
        scheduleCursorBlink(afterMilliseconds: initialDelay)
    }

    private func scheduleCursorBlink(afterMilliseconds ms: Int) {
        cursorBlinkTimer?.invalidate()
        cursorBlinkTimer = Timer.scheduledTimer(withTimeInterval: Double(ms) / 1000, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window?.isKeyWindow == true,
                      self.grid.cursorBlinkOn > 0, self.grid.cursorBlinkOff > 0 else { return }
                self.cursorVisible.toggle()
                self.needsDisplay = true
                let nextDelay = self.cursorVisible ? self.grid.cursorBlinkOn : self.grid.cursorBlinkOff
                self.scheduleCursorBlink(afterMilliseconds: nextDelay)
            }
        }
    }

    func displayFrame(_ frame: Grid) {
        let backgroundChanged = grid.background != frame.background || grid.size.rows == 0
        grid = frame
        if frame.linespace != linespace {
            linespace = frame.linespace
            (width, height) = Self.metrics(font, linespace: linespace)
            scrollRemainderY = 0
            scrollRemainderX = 0
            nvim.resize(gridSize)
        }
        if frame.guifont != appliedGUIFont {
            appliedGUIFont = frame.guifont
            if let spec = frame.guifont, let parsed = Self.parseGUIFont(spec) {
                usingGUIFont = true
                baseFontSize = parsed.size ?? Self.defaultFontSize
                applyFont(named: parsed.name, size: baseFontSize, persist: false)
            } else if usingGUIFont {
                usingGUIFont = false
                baseFontSize = Self.defaultFontSize
                let saved = preferences.integer(forKey: Self.sizeKey)
                let size = Self.fontSizeRange.contains(saved) ? saved : Self.defaultFontSize
                applyFont(named: nil, size: size, persist: false)
            }
        }
        if backgroundChanged {
            let color = NSColor(rgb: grid.background)
            window?.backgroundColor = color
            window?.appearance = NSAppearance(named: color.relativeLuminance < 0.5 ? .darkAqua : .aqua)
        }
        updateCursorBlink()
        needsDisplay = true
    }

    private struct Style {
        let background: NSColor
        let foreground: NSColor
        let undercurlColor: NSColor?
        let hasTextDecoration: Bool
        var attributes: [NSAttributedString.Key: Any]
    }

    static func underlineStyle(for attributes: [String: Value]) -> (style: NSUnderlineStyle?, isCurl: Bool) {
        if attributes["undercurl"] == .bool(true) { return (nil, true) }
        if attributes["underdouble"] == .bool(true) { return (.double, false) }
        if attributes["underdotted"] == .bool(true) { return ([.single, .patternDot], false) }
        if attributes["underdashed"] == .bool(true) { return ([.single, .patternDash], false) }
        if attributes["underline"] == .bool(true) { return (.single, false) }
        return (nil, false)
    }

    private func style(_ id: Int) -> Style {
        if cachedStyleRevision != grid.styleRevision {
            cachedStyles.removeAll(keepingCapacity: true)
            cachedStyleRevision = grid.styleRevision
        }
        if let cached = cachedStyles[id] { return cached }
        let h = grid.highlights[id] ?? [:]
        var fg = NSColor(rgb: h["foreground"]?.number ?? grid.foreground)
        var bg = NSColor(rgb: h["background"]?.number ?? grid.background)
        if h["reverse"] == .bool(true) { swap(&fg, &bg) }
        var face = font
        if h["bold"] == .bool(true) { face = NSFontManager.shared.convert(face, toHaveTrait: .boldFontMask) }
        if h["italic"] == .bool(true) { face = NSFontManager.shared.convert(face, toHaveTrait: .italicFontMask) }
        var attrs: [NSAttributedString.Key: Any] = [.font: face, .foregroundColor: fg, .ligature: 0, .kern: 0]
        var decorated = false
        var undercurlColor: NSColor?
        if h["strikethrough"] == .bool(true) {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            decorated = true
        }
        let underline = Self.underlineStyle(for: h)
        if underline.isCurl || underline.style != nil {
            let specialRGB = h["special"]?.number ?? grid.special
            let color = specialRGB.map { NSColor(rgb: $0) } ?? fg
            if underline.isCurl {
                undercurlColor = color
            } else if let ul = underline.style {
                attrs[.underlineStyle] = ul.rawValue
                attrs[.underlineColor] = color
            }
            decorated = true
        }
        let resolved = Style(background: bg, foreground: fg, undercurlColor: undercurlColor,
                             hasTextDecoration: decorated, attributes: attrs)
        cachedStyles[id] = resolved
        return resolved
    }

    private func drawUndercurl(from x0: CGFloat, to x1: CGFloat, y: CGFloat, color: NSColor) {
        guard x1 > x0 else { return }
        let path = NSBezierPath()
        let baseline = y + height - 2.5
        let step: CGFloat = 3
        let amplitude: CGFloat = 1.5
        var x = x0
        var up = true
        path.move(to: NSPoint(x: x, y: baseline))
        while x < x1 {
            let next = min(x + step, x1)
            let mid = (x + next) / 2
            let controlY = baseline + (up ? -amplitude : amplitude)
            path.curve(to: NSPoint(x: next, y: baseline),
                       controlPoint1: NSPoint(x: mid, y: controlY),
                       controlPoint2: NSPoint(x: mid, y: controlY))
            x = next
            up.toggle()
        }
        color.setStroke()
        path.lineWidth = 1.1
        path.stroke()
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
        for (row, line) in grid.lines.enumerated() {
            let y = inset.y + CGFloat(row) * height
            guard y + height > dirtyRect.minY, y < dirtyRect.maxY else { continue }
            var col = 0
            while col < line.count {
                let start = col
                let id = line[start].highlight
                let paint = style(id)
                // Batch ASCII runs. Position other graphemes by cell, since a
                // fallback font may have different advances from SF Mono.
                var text = line[col].text
                var hasVisibleText = text != " "
                col += 1
                if text.utf8.count == 1 {
                    while col < line.count, line[col].highlight == id, line[col].text.utf8.count == 1 {
                        let next = line[col].text
                        if next != " " { hasVisibleText = true }
                        text += next
                        col += 1
                    }
                } else if col < line.count, line[col].text.isEmpty { col += 1 }
                let x = inset.x + CGFloat(start) * width
                let x0 = round(x)
                let x1 = round(inset.x + CGFloat(col) * width)
                if paint.background != background {
                    paint.background.setFill()
                    NSRect(x: x0, y: y, width: max(0, x1 - x0), height: height).fill()
                }
                if hasVisibleText || paint.hasTextDecoration {
                    (text as NSString).draw(at: NSPoint(x: x, y: y + offset), withAttributes: paint.attributes)
                }
                if let curlColor = paint.undercurlColor {
                    drawUndercurl(from: x0, to: x1, y: y, color: curlColor)
                }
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
        let cursorFill: NSColor
        let cursorTextColor: NSColor
        if grid.cursorAttrID > 0, let attrs = grid.highlights[grid.cursorAttrID], !attrs.isEmpty {
            let cursorStyle = style(grid.cursorAttrID)
            cursorFill = cursorStyle.background
            cursorTextColor = cursorStyle.foreground
        } else {
            cursorFill = ink
            cursorTextColor = background
        }
        if window?.isKeyWindow != true {
            cursorFill.withAlphaComponent(0.65).setStroke()
            NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
            return
        }
        guard cursorVisible else { return }
        cursorFill.setFill()
        let pct = min(max(grid.cursorCellPercentage, 0), 100)
        switch grid.cursorShape {
        case "vertical":
            rect.size.width = pct > 0 ? max(2, round(width * CGFloat(pct) / 100)) : 2
        case "horizontal":
            let barHeight = pct > 0 ? max(2, round(height * CGFloat(pct) / 100)) : 3
            rect.origin.y = rect.maxY - barHeight
            rect.size.height = barHeight
        default:
            rect.fill()
            var attributes = style(line[col].highlight).attributes
            attributes[.foregroundColor] = cursorTextColor
            (line[col].text as NSString).draw(at: NSPoint(x: rect.minX, y: rect.minY + offset),
                                              withAttributes: attributes)
            return
        }
        rect.fill()
    }

    static func specialKey(for keyCode: UInt16) -> String? {
        specialKeys[keyCode]
    }

    static func controlKey(for text: String) -> String {
        switch text {
        case " ": return "<C-Space>"
        case "<": return "<C-LT>"
        default: return "<C-\(text)>"
        }
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags
        if flags.contains(.command) { super.keyDown(with: event); return }
        // Let the active macOS input source compose accents and multikey text.
        // Keep Vim motions, control chords and navigation keys on the raw path.
        let enteringText = ["insert", "replace", "terminal", "cmdline_normal", "cmdline_insert", "cmdline_replace"].contains(grid.mode)
        if hasMarkedText() || (enteringText && !flags.contains(.control) && Self.specialKeys[event.keyCode] == nil) {
            if inputContext?.handleEvent(event) == true { return }
        }
        if let key = Self.specialKeys[event.keyCode] {
            var mods = flags.contains(.control) ? "C-" : ""
            if flags.contains(.option) { mods += "M-" }
            if flags.contains(.shift) { mods += "S-" }
            nvim.key("<\(mods)\(key)>")
        } else if flags.contains(.control), let text = event.charactersIgnoringModifiers, !text.isEmpty {
            nvim.key(Self.controlKey(for: text))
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
}

extension EditorView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)), #selector(redo(_:)),
             #selector(cut(_:)), #selector(copy(_:)),
             #selector(paste(_:)), #selector(selectAll(_:)):
            return nvim.ready && window?.attachedSheet == nil
        case #selector(larger(_:)):
            return Int(font.pointSize) < Self.fontSizeRange.upperBound
        case #selector(smaller(_:)):
            return Int(font.pointSize) > Self.fontSizeRange.lowerBound
        case #selector(actualSize(_:)):
            return Int(font.pointSize) != baseFontSize
        default:
            return true
        }
    }
}

extension EditorView {

    static func mouseModifiers(for flags: NSEvent.ModifierFlags) -> String {
        var mods = ""
        if flags.contains(.shift) { mods += "S" }
        if flags.contains(.control) { mods += "C" }
        if flags.contains(.option) { mods += "A" }
        return mods
    }

    private func mouse(_ event: NSEvent, _ button: String, _ action: String) {
        guard grid.size.rows > 0, grid.size.columns > 0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        let row = max(0, min(grid.size.rows - 1, Int((point.y - inset.y) / height)))
        let col = max(0, min(grid.size.columns - 1, Int((point.x - inset.x) / width)))
        nvim.mouse(button, action, modifiers: Self.mouseModifiers(for: event.modifierFlags), row: row, column: col)
    }

    override func mouseDown(with event: NSEvent) { mouse(event, "left", "press") }
    override func mouseDragged(with event: NSEvent) { mouse(event, "left", "drag") }
    override func mouseUp(with event: NSEvent) { mouse(event, "left", "release") }
    override func rightMouseDown(with event: NSEvent) { mouse(event, "right", "press") }
    override func rightMouseDragged(with event: NSEvent) { mouse(event, "right", "drag") }
    override func rightMouseUp(with event: NSEvent) { mouse(event, "right", "release") }
    override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { mouse(event, "middle", "press") } }
    override func otherMouseDragged(with event: NSEvent) { if event.buttonNumber == 2 { mouse(event, "middle", "drag") } }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { mouse(event, "middle", "release") } }

    override func scrollWheel(with event: NSEvent) {
        scrollRemainderY += event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? height * 3 : 1)
        let stepsY = Int(scrollRemainderY)
        scrollRemainderY -= CGFloat(stepsY)
        for _ in 0..<min(10, abs(stepsY)) { mouse(event, "wheel", stepsY > 0 ? "up" : "down") }

        scrollRemainderX += event.scrollingDeltaX / (event.hasPreciseScrollingDeltas ? width * 6 : 1)
        let stepsX = Int(scrollRemainderX)
        scrollRemainderX -= CGFloat(stepsX)
        for _ in 0..<min(10, abs(stepsX)) { mouse(event, "wheel", stepsX > 0 ? "left" : "right") }
    }

    override func magnify(with event: NSEvent) {
        if event.phase == .began { magnifyAccumulator = 0 }
        magnifyAccumulator += event.magnification
        let threshold: CGFloat = 0.08
        while magnifyAccumulator >= threshold {
            larger(nil)
            magnifyAccumulator -= threshold
        }
        while magnifyAccumulator <= -threshold {
            smaller(nil)
            magnifyAccumulator += threshold
        }
        if event.phase == .ended || event.phase == .cancelled { magnifyAccumulator = 0 }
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

extension NSColor {
    convenience init(rgb: Int) {
        self.init(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                  blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    var relativeLuminance: CGFloat {
        0.2126 * redComponent + 0.7152 * greenComponent + 0.0722 * blueComponent
    }
}
