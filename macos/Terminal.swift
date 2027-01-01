import AppKit
import IOSurface
import QuartzCore

final class Terminal: NSView, NSWindowDelegate {
    let surface = CALayer()
    let renderer: MetalRenderer
    let pasteboard: NSPasteboard
    let worker = DispatchQueue(label: "zterm.metal", qos: .userInteractive)
    var metrics: Metrics
    var cursor = NSPoint.zero
    var marked = ""
    var wheelRemainder: CGFloat = 0
    var composingKey: NSEvent?
    var shortcutKeys = Set<UInt16>()
    private var size = CGSize.zero
    private var master: Int32 = -1
    private var reader: DispatchSourceRead?
    private var child: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var timer: DispatchWorkItem?
    private var timerDeadline = DispatchTime.distantFuture
    private var snapshot: Update?
    private var drawing = false
    private var failures = 0
    private(set) var status: Int32 = 0
    var onExit: (() -> Void)?
    #if ZTERM_TEST
        var onFrame: ((Update) -> Void)?
        var offscreen = false
    #else
        private let offscreen = false
    #endif

    init(frame: NSRect, metrics: Metrics, renderer: MetalRenderer, pasteboard: NSPasteboard = .general) {
        self.metrics = metrics
        self.renderer = renderer
        self.pasteboard = pasteboard
        super.init(frame: frame)
        surface.isOpaque = true
        // Don't stretch the last image while a resized one is being drawn.
        surface.contentsGravity = .topLeft
        layer = surface
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    private func geometry() {
        let scale = window?.backingScaleFactor ?? metrics.scale
        if scale != metrics.scale { metrics = Metrics(scale: scale, pointSize: metrics.pointSize) }
        size = CGSize(
            width: max(1, (bounds.width * scale).rounded()),
            height: max(1, (bounds.height * scale).rounded()))
        surface.contentsScale = scale
    }

    func start(_ args: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) {
        geometry()
        master = zterm_start(args, Int32(size.width), Int32(size.height), Int32(metrics.cw), Int32(metrics.ch))
        // The read request is borrowed only for this synchronous main-thread callback.
        zterm_clipboard_init(Unmanaged.passUnretained(pasteboard).toOpaque(), { ctx, request, wantText, wantPNG in
            let board = Unmanaged<NSPasteboard>.fromOpaque(ctx!).takeUnretainedValue()
            let hasText = board.availableType(from: [.string]) != nil
            let hasImage = board.availableType(from: [.png, .tiff]) != nil
            let text = wantText && hasText ? Array((board.string(forType: .string) ?? "").utf8) : []
            var png = Data()
            if wantPNG && hasImage {
                if let bytes = board.data(forType: .png) {
                    png = bytes
                } else if let tiff = board.data(forType: .tiff), let image = NSBitmapImageRep(data: tiff) {
                    png = image.representation(using: .png, properties: [:]) ?? Data()
                }
            }
            text.withUnsafeBufferPointer { bytes in
                png.withUnsafeBytes { (image: UnsafeRawBufferPointer) in
                    zterm_clipboard_reply(request, hasText, bytes.baseAddress, bytes.count,
                                          hasImage, image.bindMemory(to: UInt8.self).baseAddress, image.count)
                }
            }
        }, { ctx, bytes, count, png, size in
            let board = Unmanaged<NSPasteboard>.fromOpaque(ctx!).takeUnretainedValue()
            let item = NSPasteboardItem()
            if let bytes {
                let text = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
                guard item.setString(text, forType: .string) else { return false }
            }
            if let png, !item.setData(Data(bytes: png, count: size), forType: .png) { return false }
            board.clearContents()
            return board.writeObjects([item])
        })
        let read = DispatchSource.makeReadSource(fileDescriptor: master, queue: .main)
        read.setEventHandler { [weak self] in
            guard let self, self.master >= 0 else { return }
            guard zterm_read() else {
                self.stop()
                return
            }
            let motion = zterm_mouse_motion()
            if self.window?.acceptsMouseMovedEvents != motion {
                self.window?.acceptsMouseMovedEvents = motion
            }
            self.pump()
        }
        reader = read
        read.resume()
        let exit = DispatchSource.makeReadSource(fileDescriptor: zterm_child_fd(), queue: .main)
        exit.setEventHandler { [weak self] in self?.stop() }
        child = exit
        exit.resume()
        pump()
    }

    func stop() {
        guard master >= 0 else { return }
        master = -1
        timer?.cancel()
        reader?.cancel()
        child?.cancel()
        writer?.cancel()
        window?.delegate = nil
        window?.makeFirstResponder(nil)
        status = zterm_close()
        onExit?()
    }

    // Called synchronously on input. Only subscribe to writable events if a
    // non-blocking PTY write was short. A permanent writer would spin at idle.
    func pump() {
        guard master >= 0 else { return }
        switch zterm_flush() {
        case -1:
            stop()
            return
        case 0:
            writer?.cancel()
            writer = nil
        default:
            if writer == nil {
                let write = DispatchSource.makeWriteSource(fileDescriptor: master, queue: .main)
                write.setEventHandler { [weak self] in self?.pump() }
                writer = write
                write.resume()
            }
        }
        schedule()
    }

    func updateComposition(_ text: String) {
        guard master >= 0, text != marked else { return }
        marked = text
        let points = text.precomposedStringWithCanonicalMapping.unicodeScalars.map(\.value)
        points.withUnsafeBufferPointer { zterm_preedit($0.baseAddress, $0.count) }
        schedule()
    }

    private func wake(at deadline: DispatchTime) {
        timer?.cancel()
        timerDeadline = deadline
        let work = DispatchWorkItem { [weak self] in
            self?.timer = nil
            self?.schedule()
        }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: work)
    }

    private func schedule() {
        guard master >= 0, !drawing else { return }
        guard offscreen || window?.occlusionState.contains(.visible) == true else { return }
        let delay = zterm_delay()
        guard delay >= 0 else { return }
        if delay > 0 {
            let deadline = DispatchTime.now() + .microseconds(Int(delay))
            if timer == nil || deadline + .microseconds(100) < timerDeadline {
                wake(at: deadline)
            }
            return
        }
        timer?.cancel()
        timer = nil
        // Keep collecting changes while the window server holds every image.
        guard renderer.ready(width: Int(size.width), height: Int(size.height)) else {
            wake(at: .now() + .milliseconds(1))
            return
        }
        var frame = ZTermFrame()
        zterm_render(&frame)
        if frame.cursorX >= 0 {
            cursor = NSPoint(
                x: CGFloat(frame.cursorX) / metrics.scale, y: CGFloat(frame.cursorY) / metrics.scale)
            if !marked.isEmpty { inputContext?.invalidateCharacterCoordinates() }
        }
        if frame.count == 0 && !frame.clear {
            if zterm_delay() >= 0 { wake(at: .now() + .milliseconds(1)) }
            return
        }
        let width = Int(size.width)
        let height = Int(size.height)
        if snapshot?.width != width || snapshot?.height != height || snapshot?.metrics !== metrics {
            snapshot = Update(width: width, height: height, metrics: metrics)
        }
        let update = snapshot!
        update.load(frame, device: renderer.device)
        drawing = true
        worker.async { [renderer, weak self] in
            autoreleasepool {
                renderer.submit(update) { [weak self] image in
                    DispatchQueue.main.async {
                        self?.completed(update, image)
                    }
                }
            }
        }
    }

    private func completed(_ update: Update, _ image: IOSurface?) {
        guard master >= 0 else { return }
        drawing = false
        if let image {
            failures = 0
            // A frame can finish after the window was resized again.
            if !offscreen && image.width == Int(size.width) && image.height == Int(size.height) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                surface.contents = image
                CATransaction.commit()
            }
            #if ZTERM_TEST
                onFrame?(update)
            #endif
        } else {
            failures += 1
            zterm_invalidate()
            if failures > 2 {
                fputs("zterm: unable to present Metal frame\n", stderr)
                return
            }
        }
        schedule()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if master >= 0 && window?.occlusionState.contains(.visible) == true {
            zterm_invalidate()
            schedule()
        }
    }

    func windowDidResize(_ notification: Notification) {
        guard master >= 0 else { return }
        let oldSize = size
        let oldScale = metrics.scale
        geometry()
        if oldSize == size && oldScale == metrics.scale { return }
        resizeGrid()
    }

    func changeFontSize(by step: Int) {
        let points = metrics.pointSize + step
        guard master >= 0, Metrics.pointSizes.contains(points) else { return }
        metrics = Metrics(scale: metrics.scale, pointSize: points)
        resizeGrid()
    }

    private func resizeGrid() {
        zterm_resize(Int32(size.width), Int32(size.height), Int32(metrics.cw), Int32(metrics.ch))
        schedule()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) { windowDidResize(notification) }
    func windowWillClose(_ notification: Notification) { stop() }
    func windowDidBecomeKey(_ notification: Notification) {
        if master >= 0 {
            zterm_focus(true)
            pump()
        }
    }
    func windowDidResignKey(_ notification: Notification) {
        shortcutKeys.removeAll()
        if master >= 0 {
            zterm_focus(false)
            pump()
        }
    }
}
