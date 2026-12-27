import AppKit
import CoreText
import Metal

// Use device pixels for all terminal geometry, including PTY size reports.
final class Metrics {
    static let pointSizes = 8...64
    // Tighten the font's natural cell, in device pixels.
    private static let spacing = (x: -2, y: -2)
    let pointSize: Int
    let fonts: [CTFont]
    let cw: Int
    let ch: Int
    let baseline: CGFloat
    let scale: CGFloat

    init(scale: CGFloat, pointSize: Int? = nil) {
        self.scale = scale
        let env = ProcessInfo.processInfo.environment
        let requested = pointSize ?? Int(env["ZTERM_PX"] ?? "") ?? 14
        self.pointSize = min(Self.pointSizes.upperBound, max(Self.pointSizes.lowerBound, requested))
        let size = CGFloat(self.pointSize) * scale
        let face = env["ZTERM_FONT"].map { CTFontCreateWithName($0 as CFString, size, nil) } ?? Self.defaultFace(size)
        let traits: [CTFontSymbolicTraits] = [[], .traitBold, .traitItalic, [.traitItalic, .traitBold]]
        fonts = traits.map { CTFontCreateCopyWithSymbolicTraits(face, 0, nil, $0, $0) ?? face }
        var char: UniChar = 77
        var glyph: CGGlyph = 0
        CTFontGetGlyphsForCharacters(face, &char, &glyph, 1)
        cw = max(2, Int(ceil(CTFontGetAdvancesForGlyphs(face, .horizontal, &glyph, nil, 1))) + Self.spacing.x)
        // Split the vertical change so glyphs stay centered in the cell.
        let descent = ceil(CTFontGetDescent(face)) + ceil(scale)
        baseline = descent + CGFloat(Self.spacing.y / 2)
        ch = Int(descent + ceil(CTFontGetAscent(face)) + ceil(scale)) + Self.spacing.y
    }

    // CoreText substitutes proportional Helvetica for a missing font.
    private static func defaultFace(_ size: CGFloat) -> CTFont {
        let family = "IosevkaTermSlab Nerd Font"
        let face = CTFontCreateWithName(family as CFString, size, nil)
        if CTFontCopyFamilyName(face) as String == family { return face }
        return CTFontCreateWithName("Menlo" as CFString, size, nil)
    }
}

// A single channel per pixel. Only one frame is in flight, so slots from
// previous frames can be reused once we know this frame does not need them.
final class Glyphs {
    private struct Key: Hashable {
        let cp: UInt32
        let style: UInt8
        let width: UInt8
        let suffix: String?
    }
    let texture: MTLTexture
    let metrics: Metrics
    private let mask: CGContext
    private let columns: Int
    private let capacity: Int
    private var cache: [Key: UInt32] = [:]
    private var free: [UInt32] = []
    // Four font styles, one slot per ASCII code. The table lives exactly
    // as long as its atlas so positions cannot survive an atlas rollover.
    private var ascii = [UInt32](repeating: .max, count: 4 * 128)

    // Avoid hashing a String? key for repeated Unicode glyphs. Collisions
    // fall back to the atlas dictionary without rasterizing the glyph again.
    private struct Recent {
        var cp: UInt32 = 0
        var position: UInt32 = 0
        var style: UInt8 = 0
        var width: UInt8 = 0
    }
    private var recent = [Recent](repeating: Recent(), count: 512)

    init(device: MTLDevice, metrics: Metrics) {
        self.metrics = metrics
        let size = 2048
        let w = metrics.cw * 2
        let h = metrics.ch
        columns = size / w
        capacity = columns * (size / h)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: size, height: size, mipmapped: false)
        desc.usage = .shaderRead
        texture = device.makeTexture(descriptor: desc)!
        mask = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        mask.setShouldSmoothFonts(false)
        mask.setShouldAntialias(true)
        mask.setFillColor(gray: 1, alpha: 1)
    }

    func lookup(_ tile: ZTermTile, marks: [UInt32]) -> UInt32? {
        if tile.cp == 0 || tile.cp == 32 { return .max }
        if tile.cp < 128, tile.width == 1, tile.markCount == 0 {
            let index = Int(tile.style) * 128 + Int(tile.cp)
            if ascii[index] != .max { return ascii[index] }
            guard let position = resolve(tile, marks: marks) else { return nil }
            ascii[index] = position
            return position
        }
        return lookupUnicode(tile, marks: marks)
    }

    private func lookupUnicode(_ tile: ZTermTile, marks: [UInt32]) -> UInt32? {
        if tile.markCount != 0 { return resolve(tile, marks: marks) }
        let index = Int(tile.cp) % recent.count
        let hit = recent[index]
        if hit.cp == tile.cp && hit.style == tile.style && hit.width == tile.width {
            return hit.position
        }
        guard let position = resolve(tile, marks: marks) else { return nil }
        recent[index] = Recent(cp: tile.cp, position: position, style: tile.style, width: tile.width)
        return position
    }

    // Reclaim at most a quarter of a full atlas. Leave single-cell ASCII
    // in place so its direct lookup table remains valid.
    func reclaim(protecting used: Set<UInt32>) -> Bool {
        let limit = max(1, capacity / 4)
        var victims: [Key] = []
        for (key, position) in cache {
            if key.cp < 128 && key.width == 1 && key.suffix == nil { continue }
            if used.contains(position) { continue }
            victims.append(key)
            if victims.count == limit { break }
        }
        for key in victims {
            let position = cache.removeValue(forKey: key)!
            let index = Int(key.cp) % recent.count
            if recent[index].position == position { recent[index] = Recent() }
            free.append(position)
        }
        return !free.isEmpty
    }

    private func resolve(_ tile: ZTermTile, marks: [UInt32]) -> UInt32? {
        let start = Int(tile.markStart)
        let suffix =
            tile.markCount == 0
            ? nil : String(decoding: marks[start..<(start + Int(tile.markCount))], as: UTF32.self)
        let key = Key(cp: tile.cp, style: tile.style, width: tile.width, suffix: suffix)
        if let position = cache[key] { return position }
        if cache.count >= capacity { return nil }

        let w = metrics.cw * Int(tile.width)
        let h = metrics.ch
        let position = free.popLast() ?? UInt32(
            (cache.count % columns * metrics.cw * 2) | ((cache.count / columns * h) << 16))
        let x = Int(position & 0xffff)
        let y = Int(position >> 16)
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        mask.clear(rect)
        if !drawBorder(tile.cp, w, h) {
            let text = String(Unicode.Scalar(tile.cp) ?? "\u{fffd}") + (suffix ?? "")
            let attrs: [NSAttributedString.Key: Any] = [
                .font: metrics.fonts[Int(tile.style)],
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
            mask.textPosition = CGPoint(x: floor((Double(w) - advance) / 2), y: metrics.baseline)
            CTLineDraw(line, mask)
        }
        texture.replace(
            region: MTLRegionMake2D(x, y, w, h), mipmapLevel: 0,
            withBytes: mask.data!, bytesPerRow: mask.bytesPerRow)
        cache[key] = position
        return position
    }

    // Extend tmux's single-line borders right to the edge of each cell.
    private func drawBorder(_ cp: UInt32, _ w: Int, _ h: Int) -> Bool {
        guard (0x2500...0x253c).contains(cp), let scalar = Unicode.Scalar(cp) else { return false }
        let n = "│└┘├┤┴┼".unicodeScalars.contains(scalar)
        let s = "│┌┐├┤┬┼".unicodeScalars.contains(scalar)
        let e = "─┌└├┬┴┼".unicodeScalars.contains(scalar)
        let west = "─┐┘┤┬┴┼".unicodeScalars.contains(scalar)
        let t = Int(metrics.scale)
        let x = (w - t) / 2
        let y = (h - t) / 2
        if n || s {
            let bottom = s ? 0 : y
            mask.fill(CGRect(x: x, y: bottom, width: t, height: (n ? h : y + t) - bottom))
        }
        if e || west {
            let left = west ? 0 : x
            mask.fill(CGRect(x: left, y: y, width: (e ? w : x + t) - left, height: t))
        }
        return n || s || e || west
    }
}
