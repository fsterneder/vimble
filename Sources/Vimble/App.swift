import AppKit

@main
@MainActor
final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let editor = EditorView()
    private var window: NSWindow!
    private var finished = false
    private var pendingFiles: [URL] = []
    private var presentingFilePanel = false

    // Finder may send its first open event before the window even exists.
    func application(_ application: NSApplication, open urls: [URL]) {
        openFiles(urls)
    }

    private func openFiles(_ urls: [URL]) {
        pendingFiles.append(contentsOf: urls.filter { $0.isFileURL && !$0.hasDirectoryPath })
        guard let window, editor.nvim.ready, !presentingFilePanel, !pendingFiles.isEmpty else { return }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
        editor.nvim.open(pendingFiles)
        pendingFiles.removeAll()
    }

    @objc private func openDocument(_ sender: Any?) {
        guard window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = window.representedURL?.deletingLastPathComponent()
        presentingFilePanel = true
        panel.beginSheetModal(for: window) { [weak self] result in
            // AppKit may still report attachedSheet during the completion handler.
            self?.presentingFilePanel = false
            self?.openFiles(result == .OK ? panel.urls : [])
        }
    }

    @objc private func saveDocument(_ sender: Any?) {
        guard window.attachedSheet == nil else { return }
        editor.nvim.save()
    }

    private func showSavePanel(for buffer: Int) {
        guard window.attachedSheet == nil else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Untitled"
        panel.canCreateDirectories = true
        presentingFilePanel = true
        panel.beginSheetModal(for: window) { [weak self] result in
            guard let self else { return }
            presentingFilePanel = false
            if result == .OK, let url = panel.url {
                // NSSavePanel has already requested confirmation for replacement.
                let replace = FileManager.default.fileExists(atPath: url.path)
                editor.nvim.saveUntitled(buffer, to: url, replace: replace)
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
        window.title = "Vimble"
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 360, height: 200)
        window.contentView = editor
        editor.registerForDraggedTypes([.fileURL])
        editor.onDrop = { [weak self] in self?.openFiles($0) }
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("VimbleEditor")
        window.makeFirstResponder(editor)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        editor.nvim.onFrame = { [weak self] in self?.editor.displayFrame($0) }
        editor.nvim.onReady = { [weak self] in self?.openFiles([]) }
        editor.nvim.onDocument = { [weak self] url, modified in
            guard let window = self?.window else { return }
            window.representedURL = url
            window.title = url?.lastPathComponent ?? "Vimble"
            window.isDocumentEdited = modified
        }
        editor.nvim.onSavePanel = { [weak self] in self?.showSavePanel(for: $0) }
        editor.nvim.onCopy = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        editor.nvim.onError = { [weak self] in self?.fail($0) }
        editor.nvim.onExit = { [weak self] status in
            guard let self, !finished else { return }
            finished = true
            if status != 0 { fail("Neovim exited with status \(status).") }
            else { NSApp.terminate(nil) }
        }
        do {
            try editor.nvim.start(size: editor.gridSize, files: Array(CommandLine.arguments.dropFirst()))
        } catch { fail(error.localizedDescription) }
    }

    private func fail(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Vimble"
        alert.informativeText = message
        alert.runModal()
        if !editor.nvim.running || finished { NSApp.terminate(nil) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if finished || !editor.nvim.running { return .terminateNow }
        window.makeKeyAndOrderFront(nil)
        editor.nvim.requestQuit()
        return .terminateCancel
    }

    private func setUpMenus() {
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = bar.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            item.submenu = submenu
            return submenu
        }
        let app = menu("Vimble")
        app.addItem(withTitle: "Hide Vimble", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit Vimble", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = menu("File")
        file.addItem(withTitle: "Open…", action: #selector(openDocument(_:)), keyEquivalent: "o").target = self
        file.addItem(withTitle: "Save", action: #selector(saveDocument(_:)), keyEquivalent: "s").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = menu("Edit")
        edit.addItem(withTitle: "Copy", action: #selector(EditorView.copySelection(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(EditorView.pasteClipboard(_:)), keyEquivalent: "v")
        let window = menu("Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = window
        NSApp.mainMenu = bar
    }
}
