struct GridSize: Equatable, Sendable {
    let columns: Int
    let rows: Int
    var arguments: [Value] { [.int(columns), .int(rows)] }
}

/// The single composite grid supplied by Neovim with ext_linegrid enabled.
struct Grid {
    struct Cell: Equatable {
        var text = " "
        var highlight = 0
    }

    private(set) var size = GridSize(columns: 0, rows: 0)
    private(set) var lines: [[Cell]] = []
    private(set) var highlights: [Int: [String: Value]] = [:]
    private(set) var foreground = 0xe0e2ea
    private(set) var background = 0x14161b
    private(set) var special: Int?
    private(set) var styleRevision = 0
    private(set) var cursor = (row: 0, column: 0)
    private(set) var cursorShape = "block"
    private(set) var cursorCellPercentage = 0
    private(set) var cursorAttrID = 0
    private(set) var cursorBlinkWait = 0
    private(set) var cursorBlinkOn = 0
    private(set) var cursorBlinkOff = 0
    private(set) var busy = false
    private(set) var mode = "normal"
    private(set) var guifont: String?
    private(set) var linespace = 0
    private var modes: [Value] = []
    private var modeIndex = 0
    private var cursorStyleEnabled = true

    /// One notification can contain many calls grouped by event name.
    mutating func redraw(_ events: [Value], flush: (Grid) -> Void) {
        for event in events {
            let group = event.items
            guard let name = group.first?.text else { continue }
            for call in group.dropFirst() {
                let args = call.items
                switch name {
                case "grid_resize" where args.count >= 3:
                    guard let width = args[1].number, let height = args[2].number,
                          width > 0, height > 0 else { continue }
                    size = GridSize(columns: width, rows: height)
                    clear()
                case "grid_clear": clear()
                case "grid_line" where args.count >= 4:
                    guard let row = args[1].number, lines.indices.contains(row),
                          var col = args[2].number, col >= 0 else { continue }
                    var highlight = 0
                    for entry in args[3].items {
                        let tuple = entry.items
                        guard let text = tuple.first?.text else { continue }
                        if tuple.count > 1 { highlight = tuple[1].number ?? 0 }
                        let count = tuple.count > 2 ? tuple[2].number ?? 1 : 1
                        guard count > 0, count <= size.columns - col else { break }
                        for _ in 0..<count {
                            lines[row][col] = Cell(text: text, highlight: highlight)
                            col += 1
                        }
                    }
                case "grid_scroll" where args.count >= 7:
                    scroll(args.dropFirst().compactMap(\.number))
                case "grid_cursor_goto" where args.count >= 3:
                    cursor = (args[1].number ?? 0, args[2].number ?? 0)
                case "default_colors_set" where args.count >= 2:
                    if let fg = args[0].number, fg >= 0 { foreground = fg }
                    if let bg = args[1].number, bg >= 0 { background = bg }
                    if args.count >= 3, let sp = args[2].number {
                        special = sp >= 0 ? sp : nil
                    }
                    styleRevision &+= 1
                case "hl_attr_define" where args.count >= 2:
                    if let id = args[0].number {
                        highlights[id] = args[1].fields
                        styleRevision &+= 1
                    }
                case "mode_info_set" where args.count >= 2:
                    cursorStyleEnabled = args[0] != .bool(false)
                    modes = args[1].items
                    applyMode(index: modeIndex)
                case "mode_change" where args.count >= 2:
                    mode = args[0].text ?? "normal"
                    if let index = args[1].number {
                        modeIndex = index
                        applyMode(index: index)
                    }
                case "option_set" where args.count >= 2:
                    switch args[0].text {
                    case "guifont":
                        guifont = args[1].text ?? ""
                    case "linespace":
                        if let value = args[1].number { linespace = value }
                    default: break
                    }
                case "busy_start": busy = true
                case "busy_stop": busy = false
                case "flush": flush(self)
                default: break
                }
            }
        }
    }

    private mutating func applyMode(index: Int) {
        if cursorStyleEnabled, modes.indices.contains(index) {
            let info = modes[index].fields
            cursorShape = info["cursor_shape"]?.text ?? "block"
            cursorCellPercentage = info["cell_percentage"]?.number ?? 0
            cursorAttrID = info["attr_id"]?.number ?? 0
            cursorBlinkWait = info["blinkwait"]?.number ?? 0
            cursorBlinkOn = info["blinkon"]?.number ?? 0
            cursorBlinkOff = info["blinkoff"]?.number ?? 0
        } else {
            cursorShape = "block"
            cursorCellPercentage = 0
            cursorAttrID = 0
            cursorBlinkWait = 0
            cursorBlinkOn = 0
            cursorBlinkOff = 0
        }
    }

    private mutating func clear() {
        lines = Array(repeating: Array(repeating: Cell(), count: size.columns), count: size.rows)
    }

    private mutating func scroll(_ area: [Int]) {
        guard area.count == 6 else { return }
        let (top, bottom, left, right, dy, dx) = (area[0], area[1], area[2], area[3], area[4], area[5])
        guard top >= 0, top < bottom, bottom <= size.rows, left >= 0,
              left < right, right <= size.columns else { return }
        guard dy != 0 || dx != 0 else { return }
        let dstRowStart = max(top, top - dy)
        let dstRowEnd = min(bottom, bottom - dy)
        guard dstRowStart < dstRowEnd else { return }
        let dstColStart = max(left, left - dx)
        let dstColEnd = min(right, right - dx)
        guard dstColStart < dstColEnd else { return }

        let fullWidth = dx == 0 && left == 0 && right == size.columns
        func copyRow(_ row: Int) {
            if fullWidth {
                lines[row] = lines[row + dy]
            } else if dy != 0 {
                for col in dstColStart..<dstColEnd {
                    lines[row][col] = lines[row + dy][col + dx]
                }
            } else if dx > 0 {
                for col in dstColStart..<dstColEnd {
                    lines[row][col] = lines[row][col + dx]
                }
            } else {
                for col in (dstColStart..<dstColEnd).reversed() {
                    lines[row][col] = lines[row][col + dx]
                }
            }
        }
        if dy >= 0 {
            for row in dstRowStart..<dstRowEnd { copyRow(row) }
        } else {
            for row in (dstRowStart..<dstRowEnd).reversed() { copyRow(row) }
        }
        // Neovim always follows a scroll with grid_line for newly exposed cells.
    }
}
