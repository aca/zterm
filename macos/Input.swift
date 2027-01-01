import AppKit

@_cdecl("zterm_open_url")
func openURL(_ uri: UnsafePointer<CChar>) {
    guard let text = String(validatingCString: uri), let url = URL(string: text) else { return }
    NSWorkspace.shared.open(url)
}

extension Terminal: NSTextInputClient {
    private func mods(_ event: NSEvent) -> Int32 {
        let f = event.modifierFlags
        var value: Int32 = 0
        if f.contains(.shift) { value |= 1 }
        if f.contains(.control) { value |= 2 }
        if f.contains(.option) { value |= 4 }
        if f.contains(.command) { value |= 8 }
        return value
    }

    // AppKit maps Ctrl combinations to control characters. Pass their
    // original text to Ghostty so terminal modes can select the encoding.
    private func send(_ event: NSEvent, release: Bool = false, text: String? = nil) {
        let base = event.characters(byApplyingModifiers: [])?.unicodeScalars.first?.value ?? 0
        let shifted = event.modifierFlags.intersection(.shift)
        var chars = text ?? event.characters(byApplyingModifiers: shifted) ?? ""
        if release
            || chars.unicodeScalars.contains(where: {
                $0.value < 32 || $0.value == 127 || (0xf700...0xf8ff).contains($0.value)
            })
        {
            chars = ""
        }
        let action: Int32 = release ? 0 : (event.isARepeat ? 2 : 1)
        chars.withUTF8 { bytes in
            zterm_key(
                event.keyCode, base < 0xf700 ? base : 0, mods(event), action, bytes.baseAddress, bytes.count)
        }
        pump()
    }

    private func pasteShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.control, .shift, .option, .command])
        guard event.type == .keyDown, flags == .command || flags == [.control, .shift] else { return false }
        // A Korean input source can report the jamo on the V key.
        let key = event.charactersIgnoringModifiers
        guard key == "v" || key == "V" || (event.keyCode == 9 && (key == "ㅍ" || key == "ᄑ"))
        else { return false }
        shortcutKeys.insert(event.keyCode)
        if !event.isARepeat { paste(nil) }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        pasteShortcut(event) || super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if pasteShortcut(event) { return }
        if event.modifierFlags.intersection([.control, .shift, .option, .command]) == .control,
            let key = event.charactersIgnoringModifiers, key == "-" || key == "="
        {
            shortcutKeys.insert(event.keyCode)
            changeFontSize(by: key == "-" ? -1 : 1)
            return
        }
        if !marked.isEmpty || event.modifierFlags.intersection([.control, .option, .command]).isEmpty {
            composingKey = event
            defer { composingKey = nil }
            interpretKeyEvents([event])
        } else {
            send(event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if shortcutKeys.remove(event.keyCode) != nil { return }
        if marked.isEmpty { send(event, release: true) }
    }

    override func doCommand(by selector: Selector) {
        if let event = composingKey { send(event) }
    }

    private func string(_ obj: Any) -> String {
        (obj as? NSAttributedString)?.string ?? (obj as? String ?? "")
    }

    func insertText(_ obj: Any, replacementRange: NSRange) {
        var text = string(obj)
        if marked.isEmpty, let event = composingKey, text == event.characters {
            send(event, text: text)
        } else if !text.isEmpty {
            // Commit and clear preedit together to avoid flashing the old cursor.
            marked = ""
            text.withUTF8 { zterm_key(0xffff, 0, 0, 1, $0.baseAddress, $0.count) }
            pump()
        } else {
            unmarkText()
        }
    }

    func setMarkedText(_ obj: Any, selectedRange: NSRange, replacementRange: NSRange) {
        updateComposition(string(obj))
    }

    func unmarkText() { updateComposition("") }
    func hasMarkedText() -> Bool { !marked.isEmpty }
    func markedRange() -> NSRange {
        NSRange(location: marked.isEmpty ? NSNotFound : 0, length: marked.utf16.count)
    }
    func selectedRange() -> NSRange { NSRange(location: marked.utf16.count, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(
        forProposedRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let size = NSSize(
            width: CGFloat(metrics.cw) / metrics.scale, height: CGFloat(metrics.ch) / metrics.scale)
        let rect = convert(NSRect(origin: cursor, size: size), to: nil)
        return window?.convertToScreen(rect) ?? .zero
    }

    @objc func copy(_ sender: Any?) {
        var length = 0
        guard let data = zterm_copy(&length) else { return }
        let text = String(decoding: UnsafeBufferPointer(start: data, count: length), as: UTF8.self)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        if zterm_paste_event() {
            pump()
            return
        }
        guard let text = pasteboard.string(forType: .string), text.utf8.count <= 1 << 20 else {
            return
        }
        var bytes = Array(text.utf8)
        if !bytes.isEmpty {
            let size = bytes.count
            zterm_paste(&bytes, size)
            pump()
        }
    }

    private func pointer(_ event: NSEvent, _ button: Int32, drag: Bool = false, press: Bool = false) {
        let p = convert(event.locationInWindow, from: nil)
        zterm_pointer(Int32(p.x * metrics.scale), Int32(p.y * metrics.scale), button, mods(event), drag, press)
        pump()
    }

    override func mouseDown(with e: NSEvent) { pointer(e, 1, press: true) }
    override func mouseUp(with e: NSEvent) { pointer(e, 1) }
    override func mouseDragged(with e: NSEvent) { pointer(e, 1, drag: true) }
    override func mouseMoved(with e: NSEvent) { pointer(e, 0, drag: true) }
    override func rightMouseDown(with e: NSEvent) { pointer(e, 3, press: true) }
    override func rightMouseUp(with e: NSEvent) { pointer(e, 3) }
    override func rightMouseDragged(with e: NSEvent) { pointer(e, 3, drag: true) }
    override func otherMouseDown(with e: NSEvent) { pointer(e, 2, press: true) }
    override func otherMouseUp(with e: NSEvent) { pointer(e, 2) }
    override func scrollWheel(with event: NSEvent) {
        if event.phase == .began { wheelRemainder = 0 }
        let divisor = event.hasPreciseScrollingDeltas ? CGFloat(metrics.ch) / metrics.scale : 1
        wheelRemainder += event.scrollingDeltaY / divisor
        let steps = Int(wheelRemainder)
        wheelRemainder -= CGFloat(steps)
        for _ in 0..<min(12, abs(steps)) { pointer(event, steps > 0 ? 4 : 5, press: true) }
    }
}
