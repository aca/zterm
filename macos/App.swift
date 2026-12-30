import AppKit

@main
final class App: NSObject, NSApplicationDelegate {
    private static let launchEnvironment = ProcessInfo.processInfo.environment
    private var window: NSWindow!
    private var terminal: Terminal!

    static func main() {
        if CommandLine.arguments.dropFirst().first == "--help" {
            print(
                "usage: ZTerm [--] [command [args...]]\nDefault: $SHELL, or sh if SHELL is unset or empty."
            )
            return
        }
        // Finder launches don't normally inherit an interactive shell's PATH.
        let env = launchEnvironment
        let extra = [
            "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin",
            NSHomeDirectory() + "/.nix-profile/bin", "/etc/profiles/per-user/\(NSUserName())/bin",
        ]
        setenv("PATH", ([env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"] + extra).joined(separator: ":"), 1)
        if env["LANG"] == nil { setenv("LANG", "en_US.UTF-8", 0) }
        if FileManager.default.currentDirectoryPath == "/" { _ = chdir(NSHomeDirectory()) }
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
        exit(delegate.terminal?.status ?? 0)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let renderer: MetalRenderer
        do { renderer = try MetalRenderer() } catch {
            NSAlert(error: error).runModal()
            exit(1)
        }
        let screen = NSScreen.main
        let visible = screen?.visibleFrame.size ?? NSSize(width: 1024, height: 768)
        let m = Metrics(scale: screen?.backingScaleFactor ?? 1)
        let margin = 2 * TerminalWindow.inset
        let rect = NSRect(
            x: 0, y: 0, width: min(visible.width - margin, CGFloat(m.cw * 96) / m.scale),
            height: min(visible.height - margin, CGFloat(m.ch * 28) / m.scale))
        terminal = Terminal(frame: rect, metrics: m, renderer: renderer)
        terminal.onExit = { DispatchQueue.main.async { NSApp.terminate(nil) } }
        window = TerminalWindow(terminal: terminal)
        window.center()
        makeMenus()
        let skip = CommandLine.arguments.dropFirst().first == "--" ? 2 : 1
        terminal.start(CommandLine.unsafeArgv.advanced(by: skip))
        window.makeFirstResponder(terminal)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationWillTerminate(_ notification: Notification) { terminal?.stop() }

    @objc private func newWindow(_ sender: Any?) {
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.environment = Self.launchEnvironment
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, error in
            if let error { DispatchQueue.main.async { NSApp.presentError(error) } }
        }
    }

    private func makeMenus() {
        let menu = NSMenu()
        func group(_ title: String) -> NSMenu {
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let sub = NSMenu(title: title)
            item.submenu = sub
            return sub
        }
        let app = group("ZTerm")
        app.addItem(withTitle: "Hide ZTerm", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(
            withTitle: "Quit ZTerm", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = group("File")
        file.addItem(withTitle: "New Window", action: #selector(newWindow(_:)), keyEquivalent: "n").target = self
        let edit = group("Edit")
        edit.addItem(withTitle: "Copy", action: #selector(Terminal.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(Terminal.paste(_:)), keyEquivalent: "v")
        let window = group("Window")
        window.addItem(
            withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = menu
    }
}
