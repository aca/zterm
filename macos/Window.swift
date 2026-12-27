import AppKit

// Keep a normal resizable window. The title bar overlays the grid, so
// revealing it never changes the PTY size or causes a tmux redraw.
final class TerminalWindow: NSWindow {
    // Clear the rounded window corners without clipping the first cell.
    static let inset: CGFloat = 5

    init(terminal: Terminal) {
        let size = terminal.frame.insetBy(dx: -Self.inset, dy: -Self.inset).size
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        title = "ZTerm"
        tabbingMode = .disallowed
        titlebarSeparatorStyle = .none
        contentMinSize = NSSize(width: 120, height: 80)
        backgroundColor = NSColor(srgbRed: 18 / 255, green: 20 / 255, blue: 24 / 255, alpha: 1)
        let host = WindowContent(frame: NSRect(origin: .zero, size: size))
        terminal.setFrameOrigin(NSPoint(x: Self.inset, y: Self.inset))
        terminal.autoresizingMask = [.width, .height]
        host.addSubview(terminal)
        contentView = host
        delegate = terminal
        showTitlebar(false)
        host.updateTrackingAreas()
    }

    func showTitlebar(_ visible: Bool) {
        titleVisibility = visible ? .visible : .hidden
        titlebarAppearsTransparent = !visible
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = !visible
        }
    }
}

private final class WindowContent: NSView {
    private var revealEdge: NSTrackingArea?
    private var titlebarArea: NSTrackingArea?
    override var isFlipped: Bool { true }

    // Enter through a thin strip, then keep the buttons accessible while
    // the pointer is anywhere over the title bar. No mouse-move polling.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard let window = window as? TerminalWindow else { return }
        func track(_ height: CGFloat, replacing old: NSTrackingArea?) -> NSTrackingArea {
            let rect = NSRect(x: 0, y: 0, width: bounds.width, height: height)
            if let old, old.rect == rect { return old }
            if let old { removeTrackingArea(old) }
            let area = NSTrackingArea(
                rect: rect, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
            addTrackingArea(area)
            return area
        }
        revealEdge = track(TerminalWindow.inset, replacing: revealEdge)
        let height = max(28, window.frame.height - window.contentLayoutRect.height)
        titlebarArea = track(height, replacing: titlebarArea)
    }

    override func mouseEntered(with event: NSEvent) {
        guard event.trackingArea === revealEdge, NSEvent.pressedMouseButtons == 0,
            let window = window as? TerminalWindow, !window.styleMask.contains(.fullScreen)
        else { return }
        window.showTitlebar(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea === titlebarArea, let window = window as? TerminalWindow,
            window.titleVisibility == .visible, !window.styleMask.contains(.fullScreen)
        else { return }
        window.showTitlebar(false)
    }
}

extension Terminal {
    // Let AppKit manage its own menu bar and controls in native full screen.
    func windowWillEnterFullScreen(_ notification: Notification) {
        (window as? TerminalWindow)?.showTitlebar(true)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        (window as? TerminalWindow)?.showTitlebar(false)
    }
}
