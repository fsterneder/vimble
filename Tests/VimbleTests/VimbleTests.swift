import AppKit
import Foundation
import Testing
@testable import Vimble

@Test func fragmentedMessages() throws {
    let payload: Value = .array([
        .int(-900), .int(1_000), .bool(true), .string(String(repeating: "α", count: 40)),
        .map(["color": .int(0xffffff)]), .array(Array(repeating: .null, count: 20))
    ])
    var stream = MessageStream()
    var frames: [Value] = []
    for byte in payload.encoded() {
        frames += try stream.receive(Data([byte]))
    }
    #expect(frames == [payload])
    // Neovim may include an extension handle, binary strings and a signed int.
    let bytes = Data([0xd4, 0, 7, 0xc4, 2, 65, 66, 0xd1, 0xff, 0xfe])
    #expect(try stream.receive(bytes) == [.null, .string("AB"), .int(-2)])
}

@Test func partialGridUpdates() {
    var grid = Grid()
    var renders = 0
    grid.redraw([
        .array([.string("grid_resize"), .array([.int(1), .int(5), .int(3)])]),
        .array([.string("grid_line"), .array([.int(1), .int(0), .int(1), .array([
            .array([.string("!"), .int(3), .int(2)]), .array([.string("x")])
        ])])])
    ]) { _ in renders += 1 }
    #expect(renders == 0)
    grid.redraw([
        .array([.string("grid_scroll"), .array([1, 0, 3, 2, 4, -1, 0].map(Value.int))]),
        .array([.string("flush"), .array([])])
    ]) { frame in
        renders += 1
        #expect(frame.lines[1].map(\.text).joined() == "  !x ")
        #expect(frame.lines[1][3].highlight == 3)
    }
    #expect(renders == 1)
}

@MainActor
private func eventually(at location: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
    for _ in 0..<200 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(condition(), sourceLocation: location)
}

@Test @MainActor func realNeovim() async throws {
    let nvim = Neovim()
    var grid = Grid()
    var exitInfo: Neovim.ExitInfo?
    var copied: String?
    nvim.onCopy = { copied = $0 }
    nvim.onFrame = { grid = $0 }
    nvim.onError = { Issue.record("Neovim error: \($0)") }
    nvim.onExit = { exitInfo = $0 }
    let initial = GridSize(columns: 80, rows: 24)
    try nvim.start(size: initial, clean: true)
    defer { nvim.stop() }
    try await eventually { nvim.ready && grid.size == initial }
    nvim.key("iHello <LT>λ")
    try await eventually { grid.mode == "insert" && grid.lines[0].map(\.text).joined().hasPrefix("Hello <λ") }
    nvim.paste(" vimble\n界")
    try await eventually { grid.lines[1][0].text == "界" }
    #expect(grid.lines[1][1].text.isEmpty)
    nvim.key("<Esc>")
    let resized = GridSize(columns: 96, rows: 28)
    nvim.resize(resized)
    try await eventually { grid.mode == "normal" && grid.size == resized }
    #expect(grid.lines[0].map(\.text).joined().hasPrefix("Hello <λ vimble"))
    nvim.key("gg0ve")
    try await eventually { grid.mode.hasPrefix("visual") }
    nvim.copySelection()
    try await eventually { copied == "Hello" }
    nvim.key("<Esc>")
    try await eventually { grid.mode == "normal" }
    nvim.requestQuit()
    try await eventually { grid.lines.contains { $0.map(\.text).joined().contains("ancel") } }
    nvim.key("c")
    try await eventually { !grid.lines.contains { $0.map(\.text).joined().contains("ancel") } }
    #expect(nvim.running)
    nvim.key(":qa!<CR>")
    try await eventually { exitInfo != nil }
    #expect(exitInfo?.status == 0)
    #expect(exitInfo?.reason == .exit)
}

@Test @MainActor func fileWorkflow() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("été #1 | 25% 'test'.txt")
    let second = directory.appendingPathComponent("two words.md")
    let saved = directory.appendingPathComponent("notes % # | λ.txt")
    try "First\n".write(to: first, atomically: true, encoding: .utf8)
    try "Second\n".write(to: second, atomically: true, encoding: .utf8)

    let nvim = Neovim()
    var name: String?
    var modified = false
    var buffer: Neovim.SaveTarget?
    var errors = [String]()
    var grid = Grid()
    nvim.onDocument = { url, dirty in name = url?.lastPathComponent; modified = dirty }
    nvim.onSavePanel = { buffer = $0 }
    nvim.onFrame = { grid = $0 }
    nvim.onError = { errors.append($0) }
    try nvim.start(size: GridSize(columns: 90, rows: 26), clean: true)
    defer { nvim.stop() }
    try await eventually { nvim.ready && grid.size.rows == 26 }
    nvim.key("iDraft")
    try await eventually { modified }
    nvim.save()
    try await eventually { buffer != nil }
    let draft = try #require(buffer)
    nvim.saveAs(draft, to: saved, replace: false)
    try await eventually { name == saved.lastPathComponent && !modified }
    #expect(try String(contentsOf: saved, encoding: .utf8) == "Draft\n")
    nvim.key("<Esc>:set nohidden<CR>")
    try await eventually { grid.mode == "normal" }
    nvim.open([first, second])
    try await eventually { name == first.lastPathComponent }
    nvim.key("A edited")
    try await eventually { modified }
    nvim.open([second])
    try await eventually { name == second.lastPathComponent }
    #expect(try String(contentsOf: first, encoding: .utf8) == "First\n")
    nvim.open([first])
    try await eventually { name == first.lastPathComponent && modified }
    nvim.save()
    try await eventually { !modified }
    #expect(try String(contentsOf: first, encoding: .utf8) == "First edited\n")
    nvim.key("<Esc>:bnext<CR>")
    try await eventually { name == second.lastPathComponent }
    #expect(errors.isEmpty)
    nvim.requestQuit()
    try await eventually { !nvim.running }
}

@Test @MainActor func finderPasteboard() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let file = URL(fileURLWithPath: #filePath)
    let folder = file.deletingLastPathComponent()
    #expect(pasteboard.writeObjects([file as NSURL, folder as NSURL]))
    #expect(EditorView.fileURLs(from: pasteboard).map(\.path) == [file.path, folder.path])
    pasteboard.clearContents()
    pasteboard.setString("not a file", forType: .string)
    #expect(EditorView.fileURLs(from: pasteboard).isEmpty)
}

@Test @MainActor func fontControls() throws {
    let suite = "vimble.test.\(UUID().uuidString)"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let view = EditorView(preferences: prefs)
    view.setFrameSize(NSSize(width: 1000, height: 660))
    #expect(view.font.pointSize == CGFloat(EditorView.defaultFontSize))
    let original = view.gridSize
    let actualItem = NSMenuItem(title: "Actual Size", action: #selector(EditorView.actualSize(_:)), keyEquivalent: "0")
    let largerItem = NSMenuItem(title: "Larger", action: #selector(EditorView.larger(_:)), keyEquivalent: "+")
    let smallerItem = NSMenuItem(title: "Smaller", action: #selector(EditorView.smaller(_:)), keyEquivalent: "-")
    #expect(!view.validateMenuItem(actualItem))
    view.larger(nil)
    #expect(view.font.pointSize == 13)
    #expect(view.validateMenuItem(actualItem))
    #expect(view.gridSize.columns < original.columns)
    #expect(view.gridSize.rows < original.rows)
    let reopened = EditorView(preferences: prefs)
    #expect(reopened.font.pointSize == 13)
    for _ in 0..<40 { reopened.smaller(nil) }
    #expect(reopened.font.pointSize == 9)
    #expect(!reopened.validateMenuItem(smallerItem))
    #expect(reopened.validateMenuItem(largerItem))
    for _ in 0..<40 { reopened.larger(nil) }
    #expect(reopened.font.pointSize == 32)
    #expect(!reopened.validateMenuItem(largerItem))
    reopened.actualSize(nil)
    #expect(EditorView(preferences: prefs).font.pointSize == 12)
}

@Test @MainActor func editingShortcuts() async throws {
    let nvim = Neovim()
    var grid = Grid()
    var copied: String?
    nvim.onFrame = { grid = $0 }
    nvim.onCopy = { copied = $0 }
    nvim.onError = { Issue.record("Editing error: \($0)") }
    try nvim.start(size: GridSize(columns: 80, rows: 24), clean: true)
    defer { nvim.stop() }
    try await eventually { nvim.ready && !grid.lines.isEmpty }
    func firstLine() -> String { grid.lines[0].map(\.text).joined().trimmingCharacters(in: .whitespaces) }
    nvim.key("iGrüße")
    try await eventually { firstLine() == "Grüße" }
    nvim.edit(.undo)
    try await eventually { firstLine().isEmpty && grid.mode == "insert" }
    nvim.edit(.redo)
    try await eventually { firstLine() == "Grüße" && grid.mode == "insert" }
    nvim.key("<CR>東京")
    try await eventually { grid.lines[1][0].text == "東" }
    nvim.edit(.selectAll)
    try await eventually { grid.mode.hasPrefix("visual") }
    nvim.copySelection(cut: true)
    try await eventually { copied != nil && firstLine().isEmpty }
    #expect(copied == "Grüße\n東京\n")
    nvim.edit(.undo)
    try await eventually { firstLine() == "Grüße" && grid.lines[1][0].text == "東" }
    nvim.edit(.redo)
    try await eventually { firstLine().isEmpty }
    nvim.key("iOne Two<Esc>0ve")
    try await eventually { grid.mode.hasPrefix("visual") }
    copied = nil
    nvim.copySelection(cut: true)
    try await eventually { copied == "One" && firstLine() == "Two" }
}

@Test @MainActor func newAndSaveAs() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = root.appendingPathComponent("source.txt")
    let copy = root.appendingPathComponent("copy | #% λ.txt")
    try "Original\n".write(to: original, atomically: true, encoding: .utf8)
    let nvim = Neovim()
    var active: URL?
    var modified = false
    var target: Neovim.SaveTarget?
    var grid = Grid()
    var error: String?
    nvim.onSavePanel = { target = $0 }
    nvim.onDocument = { active = $0; modified = $1 }
    nvim.onError = { error = $0 }
    nvim.onFrame = { grid = $0 }
    try nvim.start(size: GridSize(columns: 96, rows: 24), files: [original.path], clean: true)
    defer { nvim.stop() }
    try await eventually { active?.lastPathComponent == original.lastPathComponent }
    nvim.key("A edited<Esc>")
    try await eventually { modified }
    nvim.save(as: true)
    try await eventually { target != nil }
    let source = try #require(target)
    #expect(source.path.hasSuffix("/source.txt"))
    nvim.saveAs(source, to: copy, replace: false)
    try await eventually { active?.lastPathComponent == copy.lastPathComponent && !modified }
    #expect(try String(contentsOf: original, encoding: .utf8) == "Original\n")
    #expect(try String(contentsOf: copy, encoding: .utf8) == "Original edited\n")
    nvim.key("A again<Esc>")
    try await eventually { modified }
    nvim.newDocument()
    try await eventually { active == nil && !modified }
    nvim.key("iUnsaved<Esc>")
    try await eventually { modified }
    #expect(error == nil)
    nvim.saveAs(source, to: original, replace: true)
    try await eventually { error?.contains("active document changed") == true }
    #expect(try String(contentsOf: original, encoding: .utf8) == "Original\n")
    nvim.requestQuit()
    func prompted() -> Bool { grid.lines.contains { $0.map(\.text).joined().contains("ancel") } }
    try await eventually { prompted() }
    nvim.key("c")
    try await eventually { !prompted() }
    #expect(nvim.running)
    nvim.open([copy])
    try await eventually { active?.lastPathComponent == copy.lastPathComponent && modified }
    try await eventually { grid.lines[0].map(\.text).joined().hasPrefix("Original edited again") }
}

@Test @MainActor func composedInput() async throws {
    let view = EditorView()
    let nvim = view.nvim
    var grid = Grid()
    nvim.onFrame = { grid = $0; view.displayFrame($0) }
    defer { nvim.onFrame = { _ in } }
    try nvim.start(size: GridSize(columns: 90, rows: 26), clean: true)
    defer { nvim.stop() }
    try await eventually { nvim.ready }
    nvim.key("i")
    try await eventually { grid.mode == "insert" }
    let none = NSRange(location: NSNotFound, length: 0)
    view.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
    #expect(view.hasMarkedText())
    #expect(grid.lines[0][0].text == " ")
    view.insertText(NSAttributedString(string: "é β <Esc> 日本"), replacementRange: none)
    #expect(!view.hasMarkedText())
    try await eventually { grid.lines[0].map(\.text).joined().hasPrefix("é β <Esc> 日本") }
    #expect(grid.mode == "insert")
}

@Test @MainActor func configuredLargeFile() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let config = root.appendingPathComponent("config/nvim")
    let plugins = config.appendingPathComponent("plugin")
    try fm.createDirectory(at: plugins, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    var env = ProcessInfo.processInfo.environment
    env["HOME"] = root.path
    for key in ["CONFIG", "STATE", "CACHE", "DATA"] {
        env["XDG_\(key)_HOME"] = root.appendingPathComponent(key.lowercased()).path
    }
    for key in ["NVIM_APPNAME", "VIMINIT", "EXINIT", "VIMRUNTIME", "NVIM"] { env[key] = nil }
    let initLua = """
    assert(vim.g.vimble)
    vim.o.swapfile = false
    vim.o.shadafile = 'NONE'
    vim.o.number = true
    vim.o.hidden = false
    vim.cmd.colorscheme('habamax')
    vim.cmd.packadd('cfilter')
    vim.cmd.packadd('justify')
    vim.keymap.set('n', 'u', 'G')
    """
    try initLua.write(to: config.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
    let plugin = "vim.keymap.set('n', 'Q', 'G')"
    try plugin.write(to: plugins.appendingPathComponent("fixture.lua"), atomically: true, encoding: .utf8)
    let file = root.appendingPathComponent("long.txt")
    let contents = String(repeating: "Large buffer with UTF-8 characters, Grüße and café.\n", count: 100_000) + "Last row\n"
    try contents.write(to: file, atomically: true, encoding: .utf8)
    let nvim = Neovim()
    var grid = Grid()
    nvim.onFrame = { grid = $0 }
    nvim.onError = { Issue.record("Startup error: \($0)") }
    try nvim.start(size: GridSize(columns: 100, rows: 30), files: [file.path], environment: env)
    defer { nvim.stop() }
    try await eventually { nvim.ready && !grid.lines.isEmpty }
    func line(_ row: Int) -> String { grid.lines[row].map(\.text).joined() }
    try await eventually { line(0).contains("1 Large buffer") }
    nvim.key("Q")
    try await eventually { grid.lines.indices.contains { line($0).contains("100001 Last row") } }
    nvim.key("ggA!<Esc>")
    try await eventually { line(0).contains("café.!") }
    nvim.edit(.undo)
    try await eventually { line(0).contains("café. ") }
    nvim.requestQuit()
    try await eventually { !nvim.running }
}

@Test func messageStreamHardening() throws {
    var stream = MessageStream()
    // Signed int64 (-1 and Int.min) should decode without error.
    let signedNegOne = Data([0xd3, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])
    let signedMin = Data([0xd3, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    #expect(try stream.receive(signedNegOne + signedMin) == [.int(-1), .int(Int.min)])

    // uint64 > Int.max must fail cleanly instead of wrapping negative.
    let overflowUint64 = Data([0xcf, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    #expect(throws: MessageStream.Failure.invalid) {
        _ = try stream.receive(overflowUint64)
    }
}

@Test func gridColorsModesOptionsAndScroll() {
    var grid = Grid()
    let initialFg = grid.foreground
    let initialBg = grid.background
    let initialRev = grid.styleRevision

    grid.redraw([
        .array([.string("default_colors_set"), .array([.int(-1), .int(-1), .int(-1)])])
    ]) { _ in }
    #expect(grid.foreground == initialFg)
    #expect(grid.background == initialBg)
    #expect(grid.special == nil)
    #expect(grid.styleRevision > initialRev)

    grid.redraw([
        .array([.string("default_colors_set"), .array([.int(0x112233), .int(0x445566), .int(0xff0000)])]),
        .array([.string("mode_info_set"), .array([.bool(true), .array([
            .map(["cursor_shape": .string("block"), "attr_id": .int(7)]),
            .map(["cursor_shape": .string("vertical"), "cell_percentage": .int(25), "attr_id": .int(8),
                  "blinkwait": .int(700), "blinkon": .int(400), "blinkoff": .int(250)])
        ])])]),
        .array([.string("mode_change"), .array([.string("insert"), .int(1)])]),
        .array([.string("option_set"), .array([.string("guifont"), .string("Menlo:h14")])]),
        .array([.string("option_set"), .array([.string("linespace"), .int(3)])])
    ]) { _ in }
    #expect(grid.foreground == 0x112233)
    #expect(grid.background == 0x445566)
    #expect(grid.special == 0xff0000)
    #expect(grid.cursorShape == "vertical")
    #expect(grid.cursorCellPercentage == 25)
    #expect(grid.cursorAttrID == 8)
    #expect(grid.cursorBlinkWait == 700)
    #expect(grid.cursorBlinkOn == 400)
    #expect(grid.cursorBlinkOff == 250)
    #expect(grid.guifont == "Menlo:h14")
    #expect(grid.linespace == 3)

    // Scroll up, down, and horizontally without losing cells.
    grid.redraw([
        .array([.string("grid_resize"), .array([.int(1), .int(4), .int(3)])]),
        .array([.string("grid_line"), .array([.int(1), .int(0), .int(0), .array(
            ["a", "b", "c", "d"].map { .array([.string($0)]) }
        )])]),
        .array([.string("grid_line"), .array([.int(1), .int(1), .int(0), .array(
            ["e", "f", "g", "h"].map { .array([.string($0)]) }
        )])]),
        .array([.string("grid_line"), .array([.int(1), .int(2), .int(0), .array(
            ["i", "j", "k", "l"].map { .array([.string($0)]) }
        )])]),
        // Full-width scroll up by 1 row (dy = 1)
        .array([.string("grid_scroll"), .array([1, 0, 3, 0, 4, 1, 0].map(Value.int))])
    ]) { _ in }
    #expect(grid.lines[0].map(\.text).joined() == "efgh")
    #expect(grid.lines[1].map(\.text).joined() == "ijkl")

    // Horizontal scroll right (dx = -1) on row 0
    grid.redraw([
        .array([.string("grid_scroll"), .array([1, 0, 1, 0, 4, 0, -1].map(Value.int))])
    ]) { _ in }
    #expect(grid.lines[0].map(\.text).joined() == "eefg")
}

@Test @MainActor func guiFontAndLinespaceControls() throws {
    let suite = "vimble.test.\(UUID().uuidString)"
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    prefs.set(16, forKey: "EditorFontSize")

    let view = EditorView(preferences: prefs)
    view.setFrameSize(NSSize(width: 1000, height: 660))
    #expect(view.font.pointSize == 16)

    var grid = Grid()
    grid.redraw([
        .array([.string("option_set"), .array([.string("guifont"), .string("Menlo:h14")])])
    ]) { _ in }
    view.displayFrame(grid)
    #expect(view.font.pointSize == 14)
    #expect(view.font.familyName == "Menlo")

    // Zooming while guifont is active is session-only and does not overwrite UserDefaults.
    view.larger(nil)
    #expect(view.font.pointSize == 15)
    #expect(prefs.integer(forKey: "EditorFontSize") == 16)
    view.actualSize(nil)
    #expect(view.font.pointSize == 14)

    // Positive linespace increases row height and reduces visible rows.
    let rowsBefore = view.gridSize.rows
    grid.redraw([
        .array([.string("option_set"), .array([.string("linespace"), .int(6)])])
    ]) { _ in }
    view.displayFrame(grid)
    #expect(view.gridSize.rows < rowsBefore)

    // Clearing guifont restores UserDefaults font size and SF Mono.
    grid.redraw([
        .array([.string("option_set"), .array([.string("guifont"), .string("")])])
    ]) { _ in }
    view.displayFrame(grid)
    #expect(view.font.pointSize == 16)
}

@Test @MainActor func keyMouseAndAppearanceHelpers() {
    #expect(EditorView.specialKey(for: 122) == "F1")
    #expect(EditorView.specialKey(for: 111) == "F12")
    #expect(EditorView.controlKey(for: " ") == "<C-Space>")
    #expect(EditorView.controlKey(for: "<") == "<C-LT>")
    #expect(EditorView.controlKey(for: "a") == "<C-a>")
    #expect(EditorView.mouseModifiers(for: [.shift, .control, .option]) == "SCA")
    #expect(EditorView.mouseModifiers(for: []) == "")
    #expect(NSColor(rgb: 0x0000aa).relativeLuminance < 0.5)
    #expect(NSColor(rgb: 0xf5f5f5).relativeLuminance > 0.5)

    let curl = EditorView.underlineStyle(for: ["undercurl": .bool(true)])
    #expect(curl.isCurl && curl.style == nil)
    let double = EditorView.underlineStyle(for: ["underdouble": .bool(true)])
    #expect(!double.isCurl && double.style == .double)
    let dotted = EditorView.underlineStyle(for: ["underdotted": .bool(true)])
    #expect(!dotted.isCurl && dotted.style == [.single, .patternDot])
    let dashed = EditorView.underlineStyle(for: ["underdashed": .bool(true)])
    #expect(!dashed.isCurl && dashed.style == [.single, .patternDash])
    let single = EditorView.underlineStyle(for: ["underline": .bool(true)])
    #expect(!single.isCurl && single.style == .single)
    let disabled = EditorView.underlineStyle(for: ["underline": .bool(false), "undercurl": .bool(false)])
    #expect(!disabled.isCurl && disabled.style == nil)
}

@Test @MainActor func appExitHandlingLaunchArgsAndMenus() {
    #expect(App.exitErrorMessage(for: .init(status: 0, reason: .exit, stderr: "")) == nil)
    #expect(App.exitErrorMessage(for: .init(status: 1, reason: .exit, stderr: "")) == nil)
    let exitTwo = App.exitErrorMessage(for: .init(status: 2, reason: .exit, stderr: "boom"))
    #expect(exitTwo == "Neovim exited with status 2.\n\nboom")
    let sighup = App.exitErrorMessage(for: .init(status: 1, reason: .uncaughtSignal, stderr: ""))
    #expect(sighup == "Neovim terminated with signal 1.")

    #expect(App.launchFiles(from: ["-psn_0_12345", "-NSDocumentRevisionsDebugMode", "YES", "a.txt"]) == ["a.txt"])
    #expect(App.launchFiles(from: ["-AppleLanguages", "(de)", "--", "-NSDocumentRevisionsDebugMode"]) == ["-NSDocumentRevisionsDebugMode"])

    let app = App()
    let menu = app.makeMainMenu()
    let titles = menu.items.map(\.title)
    #expect(titles == ["vimble", "File", "Edit", "View", "Window"])
    let fileMenu = menu.item(withTitle: "File")?.submenu
    let openItem = fileMenu?.item(withTitle: "Open…")
    #expect(openItem?.keyEquivalent == "o")
    #expect(openItem != nil && !app.validateMenuItem(openItem!))
    let viewMenu = menu.item(withTitle: "View")?.submenu
    #expect(viewMenu?.item(withTitle: "Actual Size")?.keyEquivalent == "0")
    #expect(fileMenu?.item(withTitle: "Close Buffer")?.keyEquivalent == "w")
    let windowMenu = menu.item(withTitle: "Window")?.submenu
    #expect(windowMenu?.item(withTitle: "Switch Buffer…")?.keyEquivalent == "b")
    let cycle = windowMenu?.item(withTitle: "Cycle Recent Buffers")
    #expect(cycle?.keyEquivalent == "\t")
    #expect(cycle?.keyEquivalentModifierMask == .control)
}

@Test @MainActor func cquitExitAndBufModifiedSet() async throws {
    let nvim = Neovim()
    var modified = false
    var exitInfo: Neovim.ExitInfo?
    nvim.onDocument = { _, dirty in modified = dirty }
    nvim.onExit = { exitInfo = $0 }
    nvim.onError = { Issue.record("Unexpected error: \($0)") }
    try nvim.start(size: GridSize(columns: 80, rows: 24), clean: true)
    defer { nvim.stop() }
    try await eventually { nvim.ready }

    // OptionSet (modified) fires on :set modified / :set nomodified without TextChanged.
    nvim.key(":set modified<CR>")
    try await eventually { modified }
    nvim.key(":set nomodified<CR>")
    try await eventually { !modified }

    // :cquit exits with status 1 and terminationReason == .exit (suppressed by App).
    nvim.key(":cquit<CR>")
    try await eventually { exitInfo != nil }
    #expect(exitInfo?.status == 1)
    #expect(exitInfo?.reason == .exit)
    #expect(exitInfo.flatMap(App.exitErrorMessage(for:)) == nil)
}

@Test @MainActor func focusEventsAndFolderOpen() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try "hello\n".write(to: directory.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

    let nvim = Neovim()
    var grid = Grid()
    var errors = [String]()
    nvim.onFrame = { grid = $0 }
    nvim.onError = { errors.append($0) }
    try nvim.start(size: GridSize(columns: 90, rows: 24), clean: true)
    defer { nvim.stop() }
    try await eventually { nvim.ready && !grid.lines.isEmpty }

    func firstLine() -> String { grid.lines[0].map(\.text).joined().trimmingCharacters(in: .whitespaces) }
    nvim.key(":autocmd FocusLost * call setline(1, 'focus-lost')<CR>")
    nvim.key(":autocmd FocusGained * call setline(1, 'focus-gained')<CR>")
    nvim.setFocus(false)
    try await eventually { firstLine() == "focus-lost" }
    nvim.setFocus(true)
    try await eventually { firstLine() == "focus-gained" }

    // Opening a directory loads it without errors.
    nvim.open([directory])
    try await eventually { grid.lines.contains { $0.map(\.text).joined().contains("note.txt") } }
    #expect(errors.isEmpty)
}

@Test @MainActor func bufferNavigationAndClose() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let files = ["one.txt", "two.txt", "three.txt"].map { dir.appendingPathComponent($0) }
    for file in files { try "original\n".write(to: file, atomically: true, encoding: .utf8) }
    let nvim = Neovim()
    var grid = Grid()
    nvim.onFrame = { grid = $0 }
    nvim.onError = { Issue.record("Unexpected error: \($0)") }
    try nvim.start(size: GridSize(columns: 90, rows: 24), files: [files[0].path], clean: true)
    defer { nvim.stop() }
    func names() -> [String] { nvim.buffers.map(\.name) }
    func prompted() -> Bool { grid.lines.contains { $0.map(\.text).joined().contains("ancel") } }
    try await eventually { names() == ["one.txt"] }
    nvim.key(":set nohidden<CR>A edited<Esc>")
    try await eventually { nvim.buffers.first?.modified == true }
    nvim.open([files[1], files[2]])
    try await eventually { names() == ["two.txt", "one.txt", "three.txt"] }
    let first = nvim.buffers[1].id
    #expect(nvim.buffers[1].modified)
    nvim.key(":b three.txt<CR>")
    try await eventually { names() == ["three.txt", "two.txt", "one.txt"] }
    nvim.switchBuffer(to: first)
    try await eventually { names() == ["one.txt", "three.txt", "two.txt"] && nvim.buffers[0].current }
    nvim.closeBuffer()
    try await eventually { prompted() }
    nvim.key("c")
    try await eventually { !prompted() }
    #expect(nvim.buffers.first?.modified == true)
    #expect(nvim.buffers.first?.id == first)
    nvim.closeBuffer()
    try await eventually { prompted() }
    nvim.key("y")
    try await eventually { nvim.buffers.count == 2 && !names().contains("one.txt") }
    #expect(try String(contentsOf: files[0], encoding: .utf8) == "original edited\n")
    nvim.closeBuffer()
    try await eventually { nvim.buffers.count == 1 }
    nvim.closeBuffer()
    try await eventually { nvim.buffers.isEmpty }
    #expect(nvim.running)
    nvim.key("iUnsaved draft<Esc>")
    try await eventually { nvim.buffers.first?.modified == true }
    nvim.closeBuffer()
    try await eventually { prompted() }
    nvim.key("c")
    try await eventually { !prompted() }
    #expect(nvim.buffers.first?.modified == true)
    nvim.closeBuffer()
    try await eventually { prompted() }
    nvim.key("n")
    try await eventually { nvim.buffers.isEmpty }
    #expect(nvim.running)
    nvim.closeBuffer()
    try await eventually { !nvim.running }
}

@Test @MainActor func placeholderLifecycle() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + " # %.txt")
    try "Document\n".write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file) }
    let nvim = Neovim()
    var receivedList = false
    var grid = Grid()
    nvim.onFrame = { grid = $0 }
    nvim.onBuffersChanged = { receivedList = true }
    nvim.onError = { Issue.record("Unexpected error: \($0)") }
    try nvim.start(size: GridSize(columns: 90, rows: 24), clean: true)
    defer { nvim.stop() }
    try await eventually { nvim.ready && receivedList }
    #expect(nvim.buffers.isEmpty)
    // Include a re-open of a path that Neovim already knows about.
    for _ in 0..<2 {
        nvim.open([file])
        try await eventually { nvim.buffers.map(\.name) == [file.lastPathComponent] }
        nvim.key(":echo 'listed=' . len(getbufinfo({'buflisted': 1}))<CR>")
        try await eventually { grid.lines.last?.map(\.text).joined().contains("listed=1") == true }
        nvim.closeBuffer()
        try await eventually { nvim.buffers.isEmpty }
        #expect(nvim.running)
    }
    nvim.newDocument()
    try await eventually { nvim.buffers.count == 1 && nvim.buffers.first?.path == "" }
    let explicit = try #require(nvim.buffers.first)
    nvim.newDocument()
    try await eventually { nvim.buffers.count == 2 }
    nvim.open([file])
    try await eventually { nvim.buffers.count == 3 && nvim.buffers.first?.name == file.lastPathComponent }
    #expect(nvim.buffers.contains { $0.id == explicit.id })
}

@Test @MainActor func placeholderRespectsPluginBuffers() async throws {
    let nvim = Neovim()
    var grid = Grid()
    nvim.onFrame = { grid = $0 }
    nvim.onError = { Issue.record("Unexpected error: \($0)") }
    try nvim.start(size: GridSize(columns: 90, rows: 24), clean: true)
    defer { nvim.stop() }
    try await eventually { nvim.ready }
    // A dashboard can claim the startup buffer without changing its text.
    nvim.key(":setlocal buftype=nofile filetype=dashboard nomodifiable<CR>")
    nvim.key(":echo 'ready-' . &filetype<CR>")
    try await eventually { grid.lines.last?.map(\.text).joined().contains("ready-dashboard") == true }
    nvim.open([URL(fileURLWithPath: #filePath)])
    try await eventually { nvim.buffers.count == 2 && nvim.buffers.first?.path == #filePath }
    let dashboard = try #require(nvim.buffers.last)
    #expect(dashboard.path.isEmpty)
    nvim.switchBuffer(to: dashboard.id)
    try await eventually { nvim.buffers.first?.id == dashboard.id }
}

@Test @MainActor func undoToEmptyRetainsDraft() async throws {
    let nvim = Neovim()
    var grid = Grid()
    nvim.onFrame = { grid = $0 }
    nvim.onError = { Issue.record("Unexpected error: \($0)") }
    try nvim.start(size: GridSize(columns: 90, rows: 24), clean: true)
    defer { nvim.stop() }
    try await eventually { nvim.ready }
    nvim.key("iMy draft<Esc>")
    try await eventually { nvim.buffers.first?.modified == true }
    let draft = try #require(nvim.buffers.first)
    nvim.key("u")
    try await eventually { nvim.buffers.first?.modified == false }
    nvim.open([URL(fileURLWithPath: #filePath)])
    try await eventually { nvim.buffers.count == 2 && nvim.buffers.first?.id != draft.id }
    nvim.switchBuffer(to: draft.id)
    try await eventually { nvim.buffers.first?.id == draft.id }
    nvim.key("<C-r>")
    try await eventually { grid.lines.first?.map(\.text).joined().hasPrefix("My draft") == true }
}

@Test @MainActor func firstBufferRowCentersFilename() throws {
    let editor = EditorView()
    editor.frame.size = NSSize(width: 720, height: 480)
    let panel = BufferSwitcher(editor: editor)
    panel.show([.init(id: 1, path: "/Demo.swift", modified: false, current: true)], cycling: false)
    let view = panel.tableView(NSTableView(), viewFor: nil, row: 0)
    let cell = try #require(view as? NSTableCellView)
    let label = try #require(cell.textField)
    cell.frame = NSRect(x: 0, y: 0, width: 466, height: 32)
    cell.layoutSubtreeIfNeeded()
    let center = label.convert(label.bounds, to: cell).midY
    #expect(abs(center - cell.bounds.midY) <= 0.5)
}

@Test @MainActor func bufferSearchAndSelection() {
    let editor = EditorView()
    editor.frame.size = NSSize(width: 720, height: 480)
    let panel = BufferSwitcher(editor: editor)
    let items = [
        Neovim.Buffer(id: 3, path: "/Sources/Editor.swift", modified: true, current: true),
        Neovim.Buffer(id: 1, path: "/Tests/Editor.swift", modified: false, current: false),
        Neovim.Buffer(id: 7, path: "", modified: true, current: false)
    ]
    var selected: Int?
    #expect(BufferSwitcher.folderLabels(for: items) == [3: "Sources", 1: "Tests"])
    panel.onFinish = { selected = $0 }
    panel.show(items, cycling: true)
    panel.move(by: 1)
    #expect(panel.selectedID == 1)
    panel.move(by: 1)
    #expect(panel.selectedID == 7)
    panel.move(by: 1)
    #expect(panel.selectedID == 3)
    panel.move(by: -1)
    #expect(panel.selectedID == 7)
    panel.filter("no match")
    panel.choose()
    #expect(selected == nil)
    panel.filter("tests/EDIT")
    panel.choose()
    #expect(selected == 1)
    panel.filter("untitled")
    #expect(panel.selectedID == 7)
    panel.update(Array(items.prefix(2)))
    #expect(panel.selectedID == 3)
}
