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
    var status: Int32?
    var copied: String?
    nvim.onCopy = { copied = $0 }
    nvim.onFrame = { grid = $0 }
    nvim.onError = { Issue.record("Neovim error: \($0)") }
    nvim.onExit = { status = $0 }
    let initial = GridSize(columns: 80, rows: 24)
    try nvim.start(size: initial, clean: true)
    defer { if nvim.running { nvim.key("<Esc>:qa!<CR>") } }
    try await eventually { nvim.ready && grid.size == initial }
    nvim.key("iHello <LT>λ")
    try await eventually { grid.mode == "insert" && grid.lines[0].map(\.text).joined().hasPrefix("Hello <λ") }
    nvim.paste(" Vimble\n界")
    try await eventually { grid.lines[1][0].text == "界" }
    #expect(grid.lines[1][1].text.isEmpty)
    nvim.key("<Esc>")
    let resized = GridSize(columns: 96, rows: 28)
    nvim.resize(resized)
    try await eventually { grid.mode == "normal" && grid.size == resized }
    #expect(grid.lines[0].map(\.text).joined().hasPrefix("Hello <λ Vimble"))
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
    try await eventually { status != nil }
    #expect(status == 0)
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
    var buffer: Int?
    var errors = [String]()
    var grid = Grid()
    nvim.onDocument = { url, dirty in name = url?.lastPathComponent; modified = dirty }
    nvim.onSavePanel = { buffer = $0 }
    nvim.onFrame = { grid = $0 }
    nvim.onError = { errors.append($0) }
    try nvim.start(size: GridSize(columns: 90, rows: 26), clean: true)
    defer { if nvim.running { nvim.key("<Esc>:qa!<CR>") } }
    try await eventually { nvim.ready && grid.size.rows == 26 }
    nvim.key("iDraft")
    try await eventually { modified }
    nvim.save()
    try await eventually { buffer != nil }
    let draft = try #require(buffer)
    nvim.saveUntitled(draft, to: saved, replace: false)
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
    #expect(EditorView.fileURLs(from: pasteboard).map(\.path) == [file.path])
    pasteboard.clearContents()
    pasteboard.setString("not a file", forType: .string)
    #expect(EditorView.fileURLs(from: pasteboard).isEmpty)
}
