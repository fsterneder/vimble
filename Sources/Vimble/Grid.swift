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
    private(set) var cursor = (row: 0, column: 0)
    private(set) var cursorShape = "block"
    private(set) var busy = false
    private(set) var mode = "normal"
    private var modes: [Value] = []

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
                    foreground = args[0].number ?? foreground
                    background = args[1].number ?? background
                case "hl_attr_define" where args.count >= 2:
                    if let id = args[0].number { highlights[id] = args[1].fields }
                case "mode_info_set" where args.count >= 2:
                    modes = args[1].items
                case "mode_change" where args.count >= 2:
                    mode = args[0].text ?? "normal"
                    if let index = args[1].number, modes.indices.contains(index) {
                        cursorShape = modes[index].fields["cursor_shape"]?.text ?? "block"
                    }
                case "busy_start": busy = true
                case "busy_stop": busy = false
                case "flush": flush(self)
                default: break
                }
            }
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
        let old = lines
        for row in top..<bottom where (top..<bottom).contains(row + dy) {
            for col in left..<right where (left..<right).contains(col + dx) {
                lines[row][col] = old[row + dy][col + dx]
            }
        }
        // Neovim always follows a scroll with grid_line for newly exposed cells.
    }
}
