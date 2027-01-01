import AppKit
import Metal

// Drive only our own responder. No global event taps or accessibility permission.
@main
final class MacTests: NSObject, NSApplicationDelegate {
    var window: TerminalWindow!
    var view: Terminal!
    var sent: Double = 0
    var completed = [Double]()
    var expecting: UInt32 = 0
    var checkedPixels = false
    var finished = false

    static func main() {
        let app = NSApplication.shared
        let test = MacTests()
        app.setActivationPolicy(.accessory)
        app.delegate = test
        withExtendedLifetime(test) { app.run() }
        exit(1)
    }

    func key(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags = [], release: Bool = false) {
        let event = NSEvent.keyEvent(
            with: release ? .keyUp : .keyDown, location: .zero, modifierFlags: mods,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: chars, charactersIgnoringModifiers: chars,
            isARepeat: false, keyCode: code)!
        if release {
            view.keyUp(with: event)
        } else if mods.contains(.command) {
            precondition(window.performKeyEquivalent(with: event))
        } else {
            view.keyDown(with: event)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let mode = CommandLine.arguments[1]
        let rect = NSRect(x: 0, y: 0, width: 720, height: 380)
        let renderer = try! MetalRenderer()
        let metrics = Metrics(scale: NSScreen.main?.backingScaleFactor ?? 1)
        let clipboard = NSPasteboard.withUniqueName()
        view = Terminal(frame: rect, metrics: metrics, renderer: renderer, pasteboard: clipboard)
        window = TerminalWindow(terminal: view)
        window.setFrameTopLeftPoint(NSPoint(x: 10, y: 540))
        window.makeFirstResponder(view)
        view.onExit = { [self] in
            clipboard.releaseGlobally()
            exit(finished ? 0 : 1)
        }
        if mode == "compose" {
            verifyWindow()
            verifyFrameReuse()
            verifyAtlasReuse()
            view.offscreen = true
            testComposition()
        } else if mode == "video" {
            view.offscreen = true
            var samples = Set<[UInt32]>()
            view.onFrame = { [self] update in
                guard !update.images.isEmpty else { return }
                let image = update.images[0]
                let pixels = read(width: update.width, height: update.height)
                let index = Int(image.dst.y + image.dst.w / 2) * update.width + Int(image.dst.x)
                samples.insert(Array(pixels[index..<(index + Int(image.dst.z))]))
                if samples.count >= 3 { finished = true }
            }
            view.onExit = {
                print("Distinct Kitty video scanlines", samples.count)
                exit(samples.count >= 3 ? 0 : 1)
            }
        } else if mode == "kitty" {
            view.offscreen = true
            testKitty()
        } else if mode == "frames" {
            view.offscreen = true
            // Leave margins that don't fit a whole cell.
            window.setContentSize(NSSize(width: 733, height: 397))
            testFrames()
        } else if mode == "echo" {
            view.onFrame = { [self] update in
                if !checkedPixels, update.tiles.contains(where: { $0.cp == 65 && $0.bg == 0x214263 }) {
                    verifyPixels(update)
                    checkedPixels = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
                        verifyInputs()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in sendEcho() }
                    }
                }
                guard !finished, expecting != 0, update.tiles.contains(where: { $0.cp == expecting }) else {
                    return
                }
                precondition(view.surface.contents as? IOSurface === renderer.image)
                completed.append((CACurrentMediaTime() - sent) * 1000)
                if completed.count >= 30 {
                    finished = true
                    report()
                    window.setContentSize(NSSize(width: 540, height: 300))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [self] in key(12, "q") }
                    return
                }
                // Sweep through refresh phases instead of typing on every vblank.
                let offset = (completed.count * 7) % 17
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(offset)) { [self] in sendEcho()
                }
            }
        } else {
            // The Python driver explicitly starts tmux with a private socket.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [self] in
                if mode == "split" {
                    key(11, "b", .control)
                    key(39, "\"", .shift)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [self] in
                    key(11, "b", .control)
                    key(2, "d")
                    finished = true
                }
            }
        }
        view.start(CommandLine.unsafeArgv.advanced(by: 2))
        if !view.offscreen {
            window.ignoresMouseEvents = true
            window.level = .floating
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [self] in
            print("timeout", checkedPixels, completed.count)
            exit(2)
        }
    }

    func verifyWindow() {
        let frame = window.frame
        let grid = view.frame
        let host = window.contentView!
        precondition(window.styleMask.contains([.titled, .fullSizeContentView, .resizable]))
        precondition(window.titleVisibility == .hidden)
        precondition(host.trackingAreas.contains { $0.rect.maxY == grid.minY })
        for visible in [false, true, false] {
            window.showTitlebar(visible)
            host.layoutSubtreeIfNeeded()
            precondition(window.titlebarAppearsTransparent == !visible)
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                precondition(window.standardWindowButton(button)?.isHidden == !visible)
            }
            precondition(window.frame == frame && view.frame == grid)
        }
        print("Title bar visibility, window controls and stable grid passed")
    }

    func verifyAtlasReuse() {
        let atlas = Glyphs(device: view.renderer.device, metrics: Metrics(scale: 2, pointSize: 64))
        var tile = ZTermTile()
        tile.width = 1
        tile.cp = 65
        let ascii = atlas.lookup(tile, marks: [])!
        tile.width = 2
        tile.cp = 0xac00
        var positions = Set<UInt32>()
        while let position = atlas.lookup(tile, marks: []) {
            precondition(positions.insert(position).inserted)
            tile.cp += 1
        }
        // Protect every Unicode mask except the last. The last lookup also
        // populated the direct cache, which must forget the reused position.
        precondition(!atlas.reclaim(protecting: positions))
        tile.cp -= 1
        let slot = atlas.lookup(tile, marks: [])!
        positions.remove(slot)
        precondition(atlas.reclaim(protecting: positions))
        tile.cp += 1
        precondition(atlas.lookup(tile, marks: []) == slot)
        tile.cp -= 1
        precondition(atlas.lookup(tile, marks: []) == nil)
        tile.width = 1
        tile.cp = 65
        precondition(atlas.lookup(tile, marks: []) == ascii)
        print("Full atlas, protected masks and slot reuse passed")
    }

    func verifyFrameReuse() {
        let snapshot = Update(width: 720, height: 380, metrics: view.metrics)
        var tile = ZTermTile()
        tile.cp = 65
        tile.width = 1
        tile.markCount = 1
        let marks: [UInt32] = [0x301]
        func load(_ value: ZTermTile) {
            withUnsafePointer(to: value) { ptr in
                marks.withUnsafeBufferPointer { buffer in
                    var frame = ZTermFrame()
                    frame.tiles = ptr
                    frame.count = 1
                    frame.marks = buffer.baseAddress
                    frame.markCount = Int32(value.markCount)
                    snapshot.load(frame, device: view.renderer.device)
                }
            }
        }
        load(tile)
        let tileStorage = snapshot.tiles.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        let markStorage = snapshot.marks.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        tile.markCount = 0
        load(tile)
        precondition(snapshot.marks.isEmpty)
        let atlas = Glyphs(device: view.renderer.device, metrics: view.metrics)
        let plain = atlas.lookup(tile, marks: [])!
        tile.style = 1
        precondition(atlas.lookup(tile, marks: [])! != plain)
        tile.style = 0
        tile.markCount = 1
        load(tile)
        precondition(snapshot.marks == marks)
        precondition(snapshot.tiles.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) } == tileStorage)
        precondition(snapshot.marks.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) } == markStorage)
        precondition(atlas.lookup(tile, marks: marks)! != plain)
        tile.markCount = 0
        precondition(atlas.lookup(tile, marks: [])! == plain)
        tile.cp = 0xd55c
        tile.width = 2
        let wide = atlas.lookup(tile, marks: [])!
        precondition(atlas.lookup(tile, marks: []) == wide)
        tile.style = 1
        precondition(atlas.lookup(tile, marks: [])! != wide)
        tile.style = 0
        tile.width = 1
        precondition(atlas.lookup(tile, marks: [])! != wide)
        tile.width = 2
        tile.cp += 512
        precondition(atlas.lookup(tile, marks: [])! != wide)
        tile.cp -= 512
        precondition(atlas.lookup(tile, marks: []) == wide)
        tile.markCount = 1
        precondition(atlas.lookup(tile, marks: marks)! != wide)
        print("Reusable snapshots, glyph styles, widths, collisions and combining marks passed")
    }

    func sendEcho() {
        expecting = expecting == 97 ? 98 : 97
        sent = CACurrentMediaTime()
        if expecting == 97 { key(0, "a") } else { key(11, "b") }
    }

    func verifyInputs() {
        key(11, "b", .control)
        key(126, "\u{f700}")
        key(36, "\r")
        key(51, "\u{7f}")
        key(7, "x", .option)
        key(49, " ", .control)
        let range = NSRange(location: 0, length: 0)
        view.setMarkedText("한", selectedRange: range, replacementRange: range)
        view.insertText("한글", replacementRange: range)
        view.pasteboard.clearContents()
        precondition(view.pasteboard.setString("한글 paste", forType: .string))
        for chars in ["v", "ㅍ"] {
            key(9, chars, .command)
            key(9, chars, release: true)
            key(9, chars.uppercased(), [.control, .shift])
            key(9, chars, release: true)
        }
        key(9, "v", .control)
        zterm_pointer(2, 2, 1, 0, false, true)
        zterm_pointer(2, 2, 1, 0, false, false)
        zterm_pointer(0, 0, 1, 1, false, true)
        zterm_pointer(Int32(view.metrics.cw + 1), 0, 1, 1, false, false)
        var n = 0
        let selection = zterm_copy(&n)!
        precondition(String(decoding: UnsafeBufferPointer(start: selection, count: n), as: UTF8.self) == "AZ")
        view.pump()
    }

    // The child starts with a committed Korean syllable and a one-cell block
    // cursor. Exercise multi-cell preedit, shrinking, cancellation and commit.
    func testComposition() {
        let range = NSRange(location: 0, length: 0)
        let points = view.metrics.pointSize
        let step = points == 8 ? 1 : -1
        func zoom(_ delta: Int) {
            let code: UInt16 = delta > 0 ? 24 : 27
            let text = delta > 0 ? "=" : "-"
            key(code, text, .control)
            key(code, text, release: true)
        }
        var stage = 0
        var initial: [UInt32] = []
        var composing: [UInt32] = []
        view.onFrame = { [self] update in
            let m = update.metrics
            let w = 6 * m.cw
            let start = 2 * m.cw
            let pixels = readRow(update, columns: 6)
            let underline = (m.ch - 2 * Int(m.scale)) * w + start
            // Default colors from src/Theme.zig.
            let fg: UInt32 = 0xffc9_c4ba
            let bg: UInt32 = 0xff00_0000
            let cursor: UInt32 = 0xffc4_cacf
            func mark(_ text: String) {
                stage += 1
                view.setMarkedText(text, selectedRange: range, replacementRange: range)
            }
            switch stage {
            case 0:
                guard update.tiles.contains(where: { $0.cp == 0xd55c }) else { return }
                initial = pixels
                precondition(pixels[start] == cursor)
                mark("글자")
            case 1:
                precondition(pixels[underline..<(underline + 4 * m.cw)].allSatisfy { $0 == fg })
                mark("글")
            case 2:
                precondition(pixels[start] == bg && pixels[start + m.cw] == bg)
                precondition(pixels[underline..<(underline + 2 * m.cw)].allSatisfy { $0 == fg })
                precondition(pixels[underline + 2 * m.cw] == bg)
                precondition(pixels[underline + w * Int(m.scale)] == bg)
                composing = pixels
                stage += 1
                zoom(step)
            case 3:
                precondition(update.clear && m.pointSize == points + step)
                precondition(pixels[underline..<(underline + 2 * m.cw)].allSatisfy { $0 == fg })
                stage += 1
                zoom(-step)
            case 4:
                precondition(update.clear && m.pointSize == points && pixels == composing)
                print("Font shortcuts and Metal redraw during composition passed")
                stage += 1
                view.unmarkText()
            case 5:
                precondition(pixels == initial, "cancellation must restore the exact previous row")
                mark("글")
            case 6:
                precondition(pixels == composing, "decomposed Hangul must use the same cell width")
                stage += 1
                view.insertText("글", replacementRange: range)
            default:
                guard update.tiles.contains(where: { $0.cp == 0xae00 }) else { return }
                precondition(pixels[underline] == bg && pixels[4 * m.cw] == cursor)
                for row in 0..<(m.ch - 2 * Int(m.scale)) {
                    let span = row * w..<(row * w + 4 * m.cw)
                    precondition(pixels[span] == composing[span], "committing moved or changed the glyph")
                }
                print("Hangul composition, full-width underline, cancellation and commit passed")
                finished = true
                view.stop()
            }
        }
    }

    // Incremental frames, including ones drawn on images that missed earlier
    // frames, must match a complete redraw of the same screen.
    func testKitty() {
        var step = 0
        view.onFrame = { [self] update in
            if step == 0 && update.images.isEmpty { return }
            let pixels = readRow(update, columns: 2)
            let right = pixels[update.metrics.cw]
            switch step {
            case 0: precondition(pixels[0] == 0xffff0000 && right == pixels[0])
            case 1: precondition(pixels[0] == 0xff7f0080 && right == 0xffff0000)
            case 2: precondition(pixels.allSatisfy { $0 == (0xff000000 | update.background) })
            case 3:
                precondition(pixels[0] == 0xff00ff00)
                print("Kitty RGB, RGBA, scaling, layering, deletion and PNG passed")
                finished = true
            default: return
            }
            step += 1
            key(49, " ")
        }
    }

    func testFrames() {
        var incremental: [UInt32]?
        var checked = 0
        var frames = 0
        var started = false
        view.onFrame = { [self] update in
            // Skip blank frames until the child has drawn its status line.
            started = started || update.tiles.contains { $0.cp == 115 }
            guard started else { return }
            let pixels = read(width: update.width, height: update.height)
            if let expected = incremental {
                precondition(update.clear)
                precondition(pixels == expected, "frame \(checked) differs from a full redraw")
                incremental = nil
                checked += 1
                key(49, " ")
                return
            }
            // A full redraw resets all images. Let them fall behind in between.
            frames += 1
            if frames % 5 != 0 {
                key(49, " ")
                return
            }
            incremental = pixels
            zterm_invalidate()
            view.pump()
        }
        view.onExit = {
            precondition(checked > 50)
            print("\(frames) incremental frames, \(checked) matched full redraws")
            exit(0)
        }
    }

    func readRow(_ update: Update, columns: Int) -> [UInt32] {
        read(width: columns * update.metrics.cw, height: update.metrics.ch)
    }

    func read(width: Int, height: Int) -> [UInt32] {
        let r = view.renderer
        let command = r.device.makeCommandQueue()!.makeCommandBuffer()!
        let blit = command.makeBlitCommandEncoder()!
        let stride = ((width * 4 + 255) / 256) * 256
        let data = r.device.makeBuffer(length: stride * height, options: .storageModeShared)!
        blit.copy(
            from: r.canvas!, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
            sourceSize: MTLSize(width: width, height: height, depth: 1), to: data, destinationOffset: 0,
            destinationBytesPerRow: stride, destinationBytesPerImage: stride * height)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        let p = data.contents().assumingMemoryBound(to: UInt32.self)
        var pixels: [UInt32] = []
        for y in 0..<height {
            pixels.append(contentsOf: UnsafeBufferPointer(start: p + y * stride / 4, count: width))
        }
        return pixels
    }

    func verifyPixels(_ update: Update) {
        let cw = update.metrics.cw
        let ch = update.metrics.ch
        // Reusing a style across widths must preserve the following narrow
        // cell. Both plain copies of the same syllable must span two cells.
        let run = update.tiles.prefix(7)
        precondition(run.map { Int($0.x) / cw } == [0, 1, 2, 4, 5, 7, 9])
        precondition(run.map { $0.width } == [1, 1, 2, 1, 2, 2, 1])
        precondition(run.prefix(4).allSatisfy { $0.bg == 0x214263 })
        precondition(run.suffix(3).allSatisfy { $0.bg == update.background })
        let p = readRow(update, columns: 4)
        precondition(p[0] == 0xff21_4263, "RGB background")
        for columns in [0..<cw, (2 * cw)..<(4 * cw)] {
            let ink = (0..<ch).contains { y in
                columns.contains { x in p[y * 4 * cw + x] != p[columns.lowerBound] }
            }
            precondition(ink, "Missing ASCII or Korean mask")
        }
        print("Metal readback passed on", view.renderer.device.name)
    }

    func report() {
        func stats(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "unavailable" }
            let samples = values.sorted()
            return String(
                format: "n=%d median %.2f ms p95 %.2f ms", samples.count,
                samples[samples.count / 2], samples[Int(Double(samples.count) * 0.95)])
        }
        print("keyDown to layer update", stats(completed))
        precondition(completed.sorted()[15] < 500, "input delayed by output FPS cap")
    }
}
