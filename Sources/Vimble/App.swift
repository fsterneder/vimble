import AppKit

@main
@MainActor
final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let editor = EditorView()
    private var window: NSWindow!
    private var finished = false
    private var pendingFiles: [URL] = []
    private var presentingFilePanel = false
    private var switcher: BufferSwitcher?

    @objc private func showBuffers(_ sender: Any?) {
        if switcher != nil { dismissSwitcher(); return }
        presentSwitcher(cycling: false)
    }

    private func presentSwitcher(cycling: Bool) {
        let panel = BufferSwitcher(editor: editor)
        panel.onFinish = { [weak self] id in
            self?.dismissSwitcher()
            if let id { self?.editor.nvim.switchBuffer(to: id) }
        }
        switcher = panel
        editor.addSubview(panel)
        panel.show(editor.nvim.buffers, cycling: cycling)
    }

    private func dismissSwitcher() {
        guard let switcher else { return }
        self.switcher = nil
        window.makeFirstResponder(editor)
        switcher.removeFromSuperview()
    }

    @objc private func cycleBuffers(_ sender: Any?) {
        if switcher == nil {
            guard let next = editor.nvim.buffers.first(where: { !$0.current }) else { return }
            guard sender == nil else {
                editor.nvim.switchBuffer(to: next.id)
                return
            }
            presentSwitcher(cycling: true)
            if !editor.nvim.buffers.contains(where: \.current) { return }
        }
        switcher?.move(by: 1)
    }

    @objc private func closeBuffer(_ sender: Any?) {
        dismissSwitcher()
        editor.nvim.closeBuffer()
    }

    // Finder may send its first open event before the window even exists.
    func application(_ application: NSApplication, open urls: [URL]) {
        openFiles(urls)
    }

    private func openFiles(_ urls: [URL]) {
        pendingFiles.append(contentsOf: urls.filter(\.isFileURL))
        guard let window, editor.nvim.ready, !presentingFilePanel, !pendingFiles.isEmpty else { return }
        dismissSwitcher()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
        editor.nvim.open(pendingFiles)
        pendingFiles.removeAll()
    }

    @objc private func openDocument(_ sender: Any?) {
        guard window.attachedSheet == nil else { return }
        dismissSwitcher()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = window.representedURL?.deletingLastPathComponent()
        presentingFilePanel = true
        panel.beginSheetModal(for: window) { [weak self] result in
            // AppKit may still report attachedSheet during the completion handler.
            self?.presentingFilePanel = false
            self?.openFiles(result == .OK ? panel.urls : [])
        }
    }

    @objc private func newDocument(_ sender: Any?) {
        guard window.attachedSheet == nil else { return }
        dismissSwitcher()
        editor.nvim.newDocument()
    }

    @objc private func saveDocument(_ sender: Any?) {
        guard window.attachedSheet == nil else { return }
        editor.nvim.save()
    }

    @objc private func saveDocumentAs(_ sender: Any?) {
        guard window.attachedSheet == nil else { return }
        editor.nvim.save(as: true)
    }

    private func showSavePanel(for target: Neovim.SaveTarget) {
        guard window.attachedSheet == nil else { return }
        dismissSwitcher()
        let panel = NSSavePanel()
        if target.path.isEmpty {
            panel.nameFieldStringValue = "Untitled"
        } else {
            let source = URL(fileURLWithPath: target.path)
            panel.directoryURL = source.deletingLastPathComponent()
            panel.nameFieldStringValue = source.lastPathComponent
        }
        panel.canCreateDirectories = true
        presentingFilePanel = true
        panel.beginSheetModal(for: window) { [weak self] result in
            guard let self else { return }
            presentingFilePanel = false
            if result == .OK, let url = panel.url {
                // NSSavePanel has already requested confirmation for replacement.
                let replace = FileManager.default.fileExists(atPath: url.path)
                editor.nvim.saveAs(target, to: url, replace: replace)
            }
            openFiles([])
        }
    }

    static func main() {
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        setUpMenus()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 660),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "vimble"
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 360, height: 240)
        window.contentView = editor
        editor.registerForDraggedTypes([.fileURL])
        editor.onDrop = { [weak self] in self?.openFiles($0) }
        window.delegate = self
        // Keep the MRU order stable while Control is held. Only the final
        // choice enters a Neovim buffer and runs its BufEnter autocmds.
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, window.isKeyWindow, window.attachedSheet == nil, editor.nvim.ready else { return event }
            if event.type == .flagsChanged, !event.modifierFlags.contains(.control), switcher?.cycling == true {
                switcher?.choose()
            } else if event.type == .keyDown, event.keyCode == 48,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]) == .control {
                cycleBuffers(nil)
                return nil
            }
            return event
        }
        window.center()
        window.setFrameAutosaveName("VimbleEditor")
        window.makeFirstResponder(editor)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        editor.nvim.onFrame = { [weak self] in self?.editor.displayFrame($0) }
        editor.nvim.onReady = { [weak self] in self?.openFiles([]) }
        editor.nvim.onBuffersChanged = { [weak self] in
            guard let self else { return }
            switcher?.update(editor.nvim.buffers)
        }
        editor.nvim.onDocument = { [weak self] url, modified in
            guard let window = self?.window else { return }
            window.representedURL = url
            window.title = url?.lastPathComponent ?? "vimble"
            window.isDocumentEdited = modified
        }
        editor.nvim.onSavePanel = { [weak self] in self?.showSavePanel(for: $0) }
        editor.nvim.onCopy = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        editor.nvim.onError = { [weak self] in self?.fail($0) }
        editor.nvim.onExit = { [weak self] info in
            guard let self, !finished else { return }
            finished = true
            if let message = Self.exitErrorMessage(for: info) {
                fail(message)
            } else {
                NSApp.terminate(nil)
            }
        }
        do {
            let files = Self.launchFiles(from: Array(CommandLine.arguments.dropFirst()))
            try editor.nvim.start(size: editor.gridSize, files: files)
        } catch { fail(error.localizedDescription) }
    }

    static func exitErrorMessage(for info: Neovim.ExitInfo) -> String? {
        if info.reason == .exit && (info.status == 0 || info.status == 1) {
            return nil
        }
        var message = info.reason == .uncaughtSignal
            ? "Neovim terminated with signal \(info.status)."
            : "Neovim exited with status \(info.status)."
        if !info.stderr.isEmpty {
            message += "\n\n\(info.stderr)"
        }
        return message
    }

    static func launchFiles(from arguments: [String]) -> [String] {
        var files: [String] = []
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--" {
                files.append(contentsOf: arguments[(index + 1)...])
                break
            }
            if arg.hasPrefix("-psn_") {
                index += 1
                continue
            }
            if arg.hasPrefix("-NS") || arg.hasPrefix("-Apple") || arg.hasPrefix("-com.apple.") {
                index += 2
                continue
            }
            files.append(arg)
            index += 1
        }
        return files
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(newDocument(_:)), #selector(openDocument(_:)),
             #selector(showBuffers(_:)), #selector(cycleBuffers(_:)), #selector(closeBuffer(_:)),
             #selector(saveDocument(_:)), #selector(saveDocumentAs(_:)):
            return !presentingFilePanel && window?.attachedSheet == nil && editor.nvim.ready
        default:
            return true
        }
    }

    private func fail(_ message: String) {
        dismissSwitcher()
        let alert = NSAlert()
        alert.messageText = "vimble"
        alert.informativeText = message
        alert.runModal()
        if !editor.nvim.running || finished { NSApp.terminate(nil) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        editor.updateFocus(true)
        editor.nvim.setFocus(true)
    }

    func windowDidResignKey(_ notification: Notification) {
        dismissSwitcher()
        editor.updateFocus(false)
        editor.nvim.setFocus(false)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if finished || !editor.nvim.running { return .terminateNow }
        dismissSwitcher()
        window.makeKeyAndOrderFront(nil)
        if editor.nvim.isClosing {
            let alert = NSAlert()
            alert.messageText = "Neovim has not quit yet."
            alert.informativeText = "Finish or cancel any prompt inside the editor, or force quit vimble and discard unsaved changes."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Force Quit")
            if alert.runModal() == .alertSecondButtonReturn {
                finished = true
                editor.nvim.stop()
                return .terminateNow
            }
            return .terminateCancel
        }
        editor.nvim.requestQuit()
        return .terminateCancel
    }

    private func setUpMenus() {
        let bar = makeMainMenu()
        if let windowMenu = bar.item(withTitle: "Window")?.submenu {
            NSApp.windowsMenu = windowMenu
        }
        NSApp.mainMenu = bar
    }

    func makeMainMenu() -> NSMenu {
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = bar.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            item.submenu = submenu
            return submenu
        }
        let app = menu("vimble")
        app.addItem(withTitle: "About vimble", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide vimble", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit vimble", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = menu("File")
        file.addItem(withTitle: "New", action: #selector(newDocument(_:)), keyEquivalent: "n").target = self
        file.addItem(withTitle: "Open…", action: #selector(openDocument(_:)), keyEquivalent: "o").target = self
        file.addItem(withTitle: "Save", action: #selector(saveDocument(_:)), keyEquivalent: "s").target = self
        file.addItem(withTitle: "Save As…", action: #selector(saveDocumentAs(_:)), keyEquivalent: "S").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "Close Buffer", action: #selector(closeBuffer(_:)), keyEquivalent: "w").target = self
        let edit = menu("Edit")
        edit.addItem(withTitle: "Undo", action: #selector(EditorView.undo(_:)), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: #selector(EditorView.redo(_:)), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        let view = menu("View")
        view.addItem(withTitle: "Increase Font Size", action: #selector(EditorView.larger(_:)), keyEquivalent: "+")
        view.addItem(withTitle: "Decrease Font Size", action: #selector(EditorView.smaller(_:)), keyEquivalent: "-")
        view.addItem(withTitle: "Actual Size", action: #selector(EditorView.actualSize(_:)), keyEquivalent: "0")
        let window = menu("Window")
        window.addItem(withTitle: "Switch Buffer…", action: #selector(showBuffers(_:)), keyEquivalent: "b").target = self
        let cycle = window.addItem(withTitle: "Cycle Recent Buffers", action: #selector(cycleBuffers(_:)), keyEquivalent: "\t")
        cycle.keyEquivalentModifierMask = .control
        cycle.target = self
        window.addItem(.separator())
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        return bar
    }
}
