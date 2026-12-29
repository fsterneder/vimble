import Foundation

@MainActor
final class Neovim {
    private enum Request { case attach, quit, copy, observe, open, save, saveAs }
    private var nextID = 0
    private var pending: [Int: Request] = [:]
    private let process = Process()
    private let input = Pipe()
    private let writer = DispatchQueue(label: "vimble.rpc.write")
    private var grid = Grid()
    private var requestedSize: GridSize?
    private var closing = false
    private var copying = false
    var onCopy: (String) -> Void = { _ in }
    private(set) var ready = false
    var onReady: () -> Void = {}
    var onDocument: (URL?, Bool) -> Void = { _, _ in }
    var onSavePanel: (Int) -> Void = { _ in }
    var onFrame: (Grid) -> Void = { _ in }
    var onError: (String) -> Void = { _ in }
    var onExit: (Int32) -> Void = { _ in }
    var running: Bool { process.isRunning }

    func start(size: GridSize, files: [String] = [], clean: Bool = false) throws {
        var env = ProcessInfo.processInfo.environment
        let paths = (env["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        env["PATH"] = paths.joined(separator: ":")
        guard let executable = paths.map({ $0 + "/nvim" }).first(where: FileManager.default.isExecutableFile) else {
            throw NSError(domain: "Vimble", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Neovim was not found. Install it with brew install neovim, then reopen Vimble."
            ])
        }

        let output = Pipe()
        process.environment = env
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--embed", "--cmd", "let g:vimble = v:true"]
            + (clean ? ["--clean"] : []) + ["--"] + files
        if FileManager.default.currentDirectoryPath == "/" {
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        process.terminationHandler = { [weak self] child in
            DispatchQueue.main.async { self?.onExit(child.terminationStatus) }
        }
        try process.run()
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var decoder = MessageStream()
            do {
                while true {
                    let data = reader.availableData
                    if data.isEmpty { break }
                    let messages = try decoder.receive(data)
                    DispatchQueue.main.async { [weak self] in self?.handle(messages) }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.onError("Could not read the Neovim UI stream. \(error)")
                }
            }
        }
        requestedSize = size
        send("nvim_ui_attach", size.arguments + [.map(["rgb": .bool(true), "ext_linegrid": .bool(true)])], id: .attach)
    }

    private func send(_ method: String, _ args: [Value], id: Request? = nil) {
        guard running else { return }
        var header: [Value] = [.int(2)]
        if let id {
            nextID += 1
            pending[nextID] = id
            header = [.int(0), .int(nextID)]
        }
        let data = Value.array(header + [.string(method), .array(args)]).encoded()
        let handle = input.fileHandleForWriting
        writer.async { [weak self] in
            do { try handle.write(contentsOf: data) }
            catch {
                DispatchQueue.main.async { [weak self] in
                    if self?.running == true { self?.onError("Could not send input to Neovim.") }
                }
            }
        }
    }

    private func handle(_ messages: [Value]) {
        for message in messages {
            let frame = message.items
            if frame.count == 3, frame[0] == .int(2), frame[1] == .string("redraw") {
                grid.redraw(frame[2].items, flush: onFrame)
            } else if frame.count == 4, frame[0] == .int(1) {
                guard let id = frame[1].number, let request = pending.removeValue(forKey: id) else { continue }
                if request == .quit {
                    // A successful :qall exits without replying. A reply means
                    // the user cancelled, or an autocmd prevented the quit.
                    closing = false
                    continue
                }
                if request == .copy { copying = false }
                if frame[2] != .null {
                    onError(frame[2].items.last?.text ?? "Neovim could not complete the request.")
                } else if request == .attach {
                    observeDocument()
                } else if request == .copy, let text = frame[3].text {
                    onCopy(text)
                } else if request == .save, let buffer = frame[3].number {
                    onSavePanel(buffer)
                }
            } else if frame.count == 3, frame[1] == .string("vimble_document") {
                let args = frame[2].items
                guard args.count == 2, let path = args[0].text else { continue }
                onDocument(path.isEmpty ? nil : URL(fileURLWithPath: path), args[1] == .bool(true))
                if !ready {
                    ready = true
                    onReady()
                }
            } else if frame.count == 3, frame[1] == .string("nvim_error_event") {
                onError(frame[2].items.last?.text ?? "Neovim reported an error.")
            }
        }
    }

    func resize(_ size: GridSize) {
        guard running, size != requestedSize else { return }
        requestedSize = size
        send("nvim_ui_try_resize", size.arguments)
    }

    func key(_ keys: String) { send("nvim_input", [.string(keys)]) }
    func paste(_ text: String) { send("nvim_paste", [.string(text), .bool(true), .int(-1)]) }

    // Keep the title and edited dot in sync even for :edit, :buffer and :write.
    private func observeDocument() {
        let script = #"""
        local api = vim.api
        local channel
        for _, ui in ipairs(api.nvim_list_uis()) do
          if api.nvim_get_chan_info(ui.chan).stream == 'stdio' then channel = ui.chan end
        end
        if not channel then error('Cannot find the embedded UI channel') end
        local lastPath, lastModified
        local function update()
          local path = vim.bo.buftype == '' and api.nvim_buf_get_name(0) or ''
          if path ~= lastPath or vim.bo.modified ~= lastModified then
            lastPath, lastModified = path, vim.bo.modified
            vim.rpcnotify(channel, 'vimble_document', path, lastModified)
          end
        end
        local events = {'BufEnter', 'BufFilePost', 'BufWritePost', 'TextChanged', 'TextChangedI', 'TextChangedP'}
        local group = api.nvim_create_augroup('VimbleDocument', {})
        local function start()
          api.nvim_create_autocmd(events, {group = group, callback = update})
          update()
        end
        if vim.v.vim_did_enter == 1 then start()
        else api.nvim_create_autocmd('VimEnter', {group = group, once = true, callback = start}) end
        """#
        send("nvim_exec_lua", [.string(script), .array([])], id: .observe)
    }

    func open(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        // bufadd treats paths literally and reuses an existing edited buffer.
        // :hide protects unsaved work even when the user has set 'nohidden'.
        let script = #"""
        local first
        for _, path in ipairs(...) do
          local buffer = vim.fn.bufadd(path)
          if buffer == 0 then error('Cannot open ' .. path) end
          vim.bo[buffer].buflisted = true
          first = first or buffer
        end
        if first ~= vim.api.nvim_get_current_buf() then
          vim.api.nvim_cmd({cmd='buffer', args={tostring(first)}, mods={hide=true}}, {})
        end
        """#
        let paths = urls.map { Value.string($0.path) }
        send("nvim_exec_lua", [.string(script), .array([.array(paths)])], id: .open)
    }

    func save() {
        guard !pending.values.contains(.save) else { return }
        let script = #"""
        if vim.bo.buftype == '' and vim.api.nvim_buf_get_name(0) == '' then
          return vim.api.nvim_get_current_buf()
        end
        vim.cmd.write()
        """#
        send("nvim_exec_lua", [.string(script), .array([])], id: .save)
    }

    func saveUntitled(_ buffer: Int, to url: URL, replace: Bool) {
        // A plugin or an external open event can switch buffers during the sheet.
        let script = #"""
        local buffer, path, replace = ...
        if vim.api.nvim_get_current_buf() ~= buffer or vim.api.nvim_buf_get_name(0) ~= '' then
          error('The active document changed. Please save again.')
        end
        vim.api.nvim_cmd({cmd='saveas', args={path}, bang=replace,
                          magic={file=false, bar=false}}, {})
        """#
        send("nvim_exec_lua", [.string(script), .array([.int(buffer), .string(url.path), .bool(replace)])], id: .saveAs)
    }

    func copySelection() {
        guard !copying, running else { return }
        copying = true
        // Read the region without yanking, so Vim's registers are untouched.
        let script = #"""
        local f, mode = vim.fn, vim.fn.mode()
        if mode ~= 'v' and mode ~= 'V' and mode ~= string.char(22) then return end
        local lines = f.getregion(f.getpos('v'), f.getpos('.'), {type = mode})
        return table.concat(lines, '\n') .. (mode == 'V' and '\n' or '')
        """#
        send("nvim_exec_lua", [.string(script), .array([])], id: .copy)
    }

    func mouse(_ button: String, _ action: String, row: Int, column: Int) {
        send("nvim_input_mouse", [.string(button), .string(action), .string(""), .int(0), .int(row), .int(column)])
    }

    func requestQuit() {
        guard !closing else { return }
        closing = true
        send("nvim_command", [.string("confirm qall")], id: .quit)
    }
}
