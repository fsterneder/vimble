import Foundation

@MainActor
final class Neovim {
    private enum Request { case attach, quit, copy, observe, open, save, saveAs, edit, closeBuffer }
    struct Buffer: Equatable {
        let id: Int
        let path: String
        let modified: Bool
        let current: Bool

        var name: String {
            path.isEmpty ? "Untitled \(id)" : (path as NSString).lastPathComponent
        }
    }
    struct SaveTarget: Equatable {
        let buffer: Int
        let path: String
    }
    struct ExitInfo: Equatable, Sendable {
        let status: Int32
        let reason: Process.TerminationReason
        let stderr: String
    }

    private final class ProcessHandle: @unchecked Sendable {
        let process = Process()
        let input = Pipe()
        private let lock = NSLock()
        private var started = false

        func markStarted() {
            lock.withLock { started = true }
        }

        func stop() {
            let shouldStop = lock.withLock { () -> Bool in
                guard started else { return false }
                started = false
                return true
            }
            guard shouldStop else { return }
            try? input.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
            }
        }
    }

    private final class StderrBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private let limit = 16_384
        private var data = Data()

        func append(_ chunk: Data) {
            lock.withLock {
                if chunk.count >= limit {
                    data = Data(chunk.suffix(limit))
                } else {
                    data.append(chunk)
                    if data.count > limit {
                        data.removeFirst(data.count - limit)
                    }
                }
            }
        }

        var text: String {
            lock.withLock {
                String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private var nextID = 0
    private var pending: [Int: Request] = [:]
    private let handle = ProcessHandle()
    private let writer = DispatchQueue(label: "vimble.rpc.write")
    private var grid = Grid()
    private var requestedSize: GridSize?
    private var closing = false
    var onCopy: (String) -> Void = { _ in }
    private(set) var ready = false
    var onReady: () -> Void = {}
    var onDocument: (URL?, Bool) -> Void = { _, _ in }
    private(set) var buffers: [Buffer] = []
    var onBuffersChanged: () -> Void = {}
    var onSavePanel: (SaveTarget) -> Void = { _ in }
    var onFrame: (Grid) -> Void = { _ in }
    var onError: (String) -> Void = { _ in }
    var onExit: (ExitInfo) -> Void = { _ in }
    var running: Bool { handle.process.isRunning }
    var isClosing: Bool { closing }

    deinit {
        handle.stop()
    }

    func stop() {
        handle.stop()
    }

    func start(size: GridSize, files: [String] = [], clean: Bool = false,
               environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        var env = environment
        let paths = (env["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        env["PATH"] = paths.joined(separator: ":")
        guard let executable = paths.map({ $0 + "/nvim" }).first(where: FileManager.default.isExecutableFile) else {
            throw NSError(domain: "Vimble", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Neovim was not found. Install it with brew install neovim, then reopen vimble."
            ])
        }

        let output = Pipe()
        let errorPipe = Pipe()
        let stderrBuffer = StderrBuffer()
        let stderrGroup = DispatchGroup()
        let process = handle.process
        process.environment = env
        process.executableURL = URL(fileURLWithPath: executable)
        // Mark only Neovim's initial buffer, before a plugin can replace it.
        let startup = "let g:vimble = v:true" + (files.isEmpty ? " | let b:vimble_startup = 1" : "")
        // Parallel test instances would otherwise share the swap file for [No Name].
        process.arguments = ["--embed", "--cmd", startup]
            + (clean ? ["--clean", "-n"] : []) + ["--"] + files
        if FileManager.default.currentDirectoryPath == "/" {
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        }
        process.standardInput = handle.input
        process.standardOutput = output
        process.standardError = errorPipe
        process.terminationHandler = { [weak self] child in
            let status = child.terminationStatus
            let reason = child.terminationReason
            DispatchQueue.global(qos: .utility).async {
                _ = stderrGroup.wait(timeout: .now() + .milliseconds(100))
                let info = ExitInfo(status: status, reason: reason, stderr: stderrBuffer.text)
                DispatchQueue.main.async { self?.onExit(info) }
            }
        }
        try process.run()
        handle.markStarted()

        // Continuously drain stderr into a bounded tail buffer so the pipe can never deadlock Neovim.
        let errorReader = errorPipe.fileHandleForReading
        stderrGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { stderrGroup.leave() }
            while true {
                let data = errorReader.availableData
                if data.isEmpty { break }
                stderrBuffer.append(data)
            }
        }

        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var decoder = MessageStream()
            do {
                while self != nil {
                    let data = reader.availableData
                    if data.isEmpty { break }
                    let messages = try decoder.receive(data)
                    guard self != nil else { break }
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
        let writeHandle = handle.input.fileHandleForWriting
        writer.async { [weak self] in
            do { try writeHandle.write(contentsOf: data) }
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
                if frame[2] != .null {
                    onError(frame[2].items.last?.text ?? "Neovim could not complete the request.")
                } else if request == .attach {
                    observeDocument()
                } else if request == .copy, let text = frame[3].text {
                    onCopy(text)
                } else if request == .save, let buffer = frame[3].fields["buffer"]?.number,
                          let path = frame[3].fields["path"]?.text {
                    onSavePanel(SaveTarget(buffer: buffer, path: path))
                }
            } else if frame.count == 3, frame[0] == .int(2), frame[1] == .string("vimble_buffers") {
                buffers = frame[2].items.first?.items.compactMap { item in
                    let row = item.items
                    guard row.count == 4, let id = row[0].number, let path = row[1].text else { return nil }
                    return Buffer(id: id, path: path, modified: row[2] == .bool(true), current: row[3] == .bool(true))
                } ?? []
                onBuffersChanged()
            } else if frame.count == 3, frame[0] == .int(2), frame[1] == .string("vimble_document") {
                let args = frame[2].items
                guard args.count == 2, let path = args[0].text else { continue }
                onDocument(path.isEmpty ? nil : URL(fileURLWithPath: path), args[1] == .bool(true))
                if !ready {
                    ready = true
                    onReady()
                }
            } else if frame.count == 3, frame[0] == .int(2), frame[1] == .string("nvim_error_event") {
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

    // A changed tick survives undoing all the way back to empty. Never infer
    // that an arbitrary unnamed buffer belongs to vimble from its contents.
    private static let placeholderHelpers = #"""
        local api = vim.api
        local function blank(id)
          local opts = vim.bo[id]
          return opts.buflisted and opts.buftype == '' and opts.bufhidden == ''
            and opts.filetype == '' and opts.modifiable and not opts.readonly and not opts.modified
            and api.nvim_buf_get_name(id) == '' and api.nvim_buf_line_count(id) == 1
            and api.nvim_buf_get_lines(id, 0, 1, false)[1] == ''
        end
        local function markPlaceholder()
          if blank(0) and vim.fn.undotree().seq_last == 0 then
            vim.b.vimble_placeholder = vim.b.changedtick
          end
        end
        local function placeholder(id)
          local tick = vim.b[id].vimble_placeholder
          if not tick then return false end
          if tick == api.nvim_buf_get_changedtick(id) and blank(id) then return true end
          vim.b[id].vimble_placeholder = nil
          return false
        end

        """#

    // Keep the title and edited dot in sync even for :edit, :buffer and :write.
    private func observeDocument() {
        let script = Self.placeholderHelpers + #"""
        local channel
        for _, ui in ipairs(api.nvim_list_uis()) do
          if api.nvim_get_chan_info(ui.chan).stream == 'stdio' then channel = ui.chan end
        end
        if not channel then error('Cannot find the embedded UI channel') end
        -- BufDelete runs before removal. Coalesce each burst of events and
        -- take the snapshot once Neovim has finished changing the list.
        local recent, sequence, scheduled = {}, 0, false
        local function queueBuffers()
          if scheduled then return end
          scheduled = true
          vim.schedule(function()
            scheduled = false
            local current, rows = api.nvim_get_current_buf(), {}
            for _, b in ipairs(vim.fn.getbufinfo({buflisted=1})) do
              if not b.variables.vimble_placeholder or not placeholder(b.bufnr) then
                rows[#rows+1] = {b.bufnr, b.name, b.changed == 1, b.bufnr == current}
              elseif b.hidden == 1 and #vim.fn.win_findbuf(b.bufnr) == 0 then
                -- Switching with :hide has succeeded. Never force a deletion.
                api.nvim_buf_delete(b.bufnr, {force=false})
              end
            end
            table.sort(rows, function(a, b)
              local x, y = recent[a[1]] or 0, recent[b[1]] or 0
              if x == y then return a[1] < b[1] end
              return x > y
            end)
            vim.rpcnotify(channel, 'vimble_buffers', rows)
          end)
        end
        local function entered()
          sequence = sequence + 1
          recent[api.nvim_get_current_buf()] = sequence
          queueBuffers()
        end
        local lastPath, lastModified
        local function update()
          local path = vim.bo.buftype == '' and api.nvim_buf_get_name(0) or ''
          if vim.b.vimble_placeholder and not placeholder(0) then queueBuffers() end
          if path ~= lastPath or vim.bo.modified ~= lastModified then
            lastPath, lastModified = path, vim.bo.modified
            vim.rpcnotify(channel, 'vimble_document', path, lastModified)
            queueBuffers()
          end
        end
        local events = {'BufEnter', 'BufFilePost', 'BufReadPost', 'BufWritePost', 'TextChanged', 'TextChangedI', 'TextChangedP'}
        local group = api.nvim_create_augroup('VimbleDocument', {})
        local function start()
          if vim.b.vimble_startup then
            vim.b.vimble_startup = nil
            markPlaceholder()
          end
          api.nvim_create_autocmd(events, {group = group, callback = update})
          api.nvim_create_autocmd('BufEnter', {group = group, callback = entered})
          api.nvim_create_autocmd({'BufAdd', 'BufFilePost', 'BufWritePost', 'BufHidden'}, {group = group, callback = queueBuffers})
          api.nvim_create_autocmd('BufDelete', {group = group, callback = function(event)
            recent[event.buf] = nil
            queueBuffers()
          end})
          api.nvim_create_autocmd('OptionSet', {group = group, pattern = 'modified', callback = update})
          entered()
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

    func newDocument() {
        // :enew can reuse a previous empty document, even an intentional one.
        let script = #"""
        local id = vim.api.nvim_create_buf(true, false)
        vim.api.nvim_cmd({cmd='buffer', args={tostring(id)}, mods={hide=true}}, {})
        """#
        send("nvim_exec_lua", [.string(script), .array([])], id: .open)
    }

    func switchBuffer(to id: Int) {
        let script = #"""
        local id = ...
        if vim.fn.buflisted(id) == 1 and id ~= vim.api.nvim_get_current_buf() then
          vim.api.nvim_cmd({cmd='buffer', args={tostring(id)}, mods={hide=true}}, {})
        end
        """#
        send("nvim_exec_lua", [.string(script), .array([.int(id)])], id: .open)
    }

    func closeBuffer() {
        guard !closing, !pending.values.contains(.closeBuffer) else { return }
        let script = Self.placeholderHelpers + #"""
        local last = vim.bo.buflisted and #vim.fn.getbufinfo({buflisted=1}) == 1
        if last and placeholder(0) and #api.nvim_list_wins() == 1 then
          vim.cmd('confirm qall')
          return
        end
        vim.cmd('silent confirm bdelete')
        if last then markPlaceholder() end
        """#
        send("nvim_exec_lua", [.string(script), .array([])], id: .closeBuffer)
    }

    func save(as choosePath: Bool = false) {
        guard !pending.values.contains(.save) else { return }
        let script = #"""
        local path = vim.api.nvim_buf_get_name(0)
        if vim.bo.buftype == '' and (... or path == '') then
          return {buffer = vim.api.nvim_get_current_buf(), path = path}
        end
        if ... then error('Save As requires a file buffer.') end
        vim.cmd.write()
        """#
        send("nvim_exec_lua", [.string(script), .array([.bool(choosePath)])], id: .save)
    }

    func saveAs(_ target: SaveTarget, to url: URL, replace: Bool) {
        // A plugin or an external open event can switch buffers during the sheet.
        let script = #"""
        local buffer, original, path, replace = ...
        if vim.api.nvim_get_current_buf() ~= buffer or vim.api.nvim_buf_get_name(0) ~= original then
          error('The active document changed. Please save again.')
        end
        if path == original then return vim.cmd.write() end
        vim.api.nvim_cmd({cmd='saveas', args={path}, bang=replace,
                          magic={file=false, bar=false}}, {})
        """#
        let args: [Value] = [.int(target.buffer), .string(target.path), .string(url.path), .bool(replace)]
        send("nvim_exec_lua", [.string(script), .array(args)], id: .saveAs)
    }

    func copySelection(cut: Bool = false) {
        // Read the region without yanking. Delete into the black hole register
        // so Cut also leaves the user's unnamed and numbered registers alone.
        let script = #"""
        local f, mode = vim.fn, vim.fn.mode()
        if mode ~= 'v' and mode ~= 'V' and mode ~= string.char(22) then return end
        local lines = f.getregion(f.getpos('v'), f.getpos('.'), {type = mode})
        if ... then
          if not vim.bo.modifiable then error('This buffer cannot be edited.') end
          vim.cmd.normal({args={'"_d'}, bang=true})
        end
        return table.concat(lines, '\n') .. (mode == 'V' and '\n' or '')
        """#
        send("nvim_exec_lua", [.string(script), .array([.bool(cut)])], id: .copy)
    }

    enum Edit: String { case selectAll, undo, redo }

    func edit(_ action: Edit) {
        // Do not feed mapped commands into a terminal, prompt or pending operator.
        // For Insert mode, restore the typing position when redoing an edit.
        let script = #"""
        local action, mode = ..., vim.fn.mode()
        local inserting = mode == 'i' or mode == 'R'
        local visual = mode == 'v' or mode == 'V' or mode == string.char(22)
        if not (mode == 'n' or inserting or visual) then return end
        local keys = visual and '<Esc>' or ''
        if action == 'selectAll' then
          keys = (inserting and '<Esc>' or keys) .. 'ggVG'
        elseif inserting then
          if action == 'undo' then
            local position = vim.api.nvim_win_get_cursor(0)
            vim.cmd('silent undo')
            vim.b.vimble_redo_cursor = {vim.fn.undotree().seq_cur, position}
          else
            local saved, seq = vim.b.vimble_redo_cursor, vim.fn.undotree().seq_cur
            vim.cmd('silent redo')
            if saved and saved[1] == seq and seq ~= vim.fn.undotree().seq_cur then
              vim.api.nvim_win_set_cursor(0, saved[2])
            end
            vim.b.vimble_redo_cursor = nil
          end
          return
        else
          keys = keys .. (action == 'undo' and 'u' or '<C-R>')
        end
        vim.api.nvim_feedkeys(vim.keycode(keys), 'n', false)
        """#
        send("nvim_exec_lua", [.string(script), .array([.string(action.rawValue)])], id: .edit)
    }

    func mouse(_ button: String, _ action: String, modifiers: String = "", row: Int, column: Int) {
        send("nvim_input_mouse", [.string(button), .string(action), .string(modifiers), .int(0), .int(row), .int(column)])
    }

    func setFocus(_ gained: Bool) {
        send("nvim_ui_set_focus", [.bool(gained)])
    }

    func requestQuit() {
        guard !closing else { return }
        closing = true
        send("nvim_command", [.string("confirm qall")], id: .quit)
    }
}
