//! Lazy FreeType faces, coverage masks and colorized glyph tiles.
const c = @import("c");
const common = @import("common.zig");
const Cell = common.Cell;
const fatal = common.fatal;
const alloc = common.alloc;
const Font = @This();

const Glyph = struct {
    cp: u32 = 0,
    style: u16 = 0,
    width: u8 = 0,
    mask: []u8 = &.{},
};
const Tile = struct {
    glyph: u32 = 0,
    fg: u32 = 0,
    bg: u32 = 0,
    pixels: []u32 = &.{},
};

const GlyphCache = [1024]Glyph;
const TileCache = [128]Tile;
const VariantCache = [256]Tile;

// Tighten the font's natural cell, in device pixels.
const spacing = .{ .x = -2, .y = -2 };

ft: c.FT_Library = null,
matches: *c.FcFontSet = undefined,
faces: []c.FT_Face = &.{},
family: [*:0]const u8 = undefined,
px: u32 = 0,
cw: usize = 0,
ch: usize = 0,
baseline: c_int = 0,
glyphs: *GlyphCache = undefined,
ascii: *TileCache = undefined,
variants: *VariantCache = undefined,

pub fn init(f: *Font, family: [*:0]const u8, px: u32) void {
    f.family = family;
    f.px = px;
    f.glyphs = common.allocator.create(GlyphCache) catch fatal("out of memory");
    f.ascii = common.allocator.create(TileCache) catch fatal("out of memory");
    @memset(f.glyphs, .{});
    @memset(f.ascii, .{});
    f.variants = common.allocator.create(VariantCache) catch fatal("out of memory");
    @memset(f.variants, .{});
    if (c.FT_Init_FreeType(&f.ft) != 0 or c.FcInit() == 0) fatal("font initialization failed");
    const pattern = c.FcNameParse(family) orelse fatal("invalid font pattern");
    defer c.FcPatternDestroy(pattern);
    _ = c.FcPatternAddDouble(pattern, c.FC_PIXEL_SIZE, @floatFromInt(px));
    _ = c.FcPatternAddBool(pattern, c.FC_SCALABLE, c.FcTrue);
    _ = c.FcConfigSubstitute(null, pattern, c.FcMatchPattern);
    c.FcDefaultSubstitute(pattern);
    var result: c.FcResult = undefined;
    f.matches = c.FcFontSort(null, pattern, c.FcTrue, null, &result) orelse fatal("no fonts");
    if (f.matches.nfont <= 0) fatal("install a monospace font");
    f.faces = alloc(c.FT_Face, @intCast(f.matches.nfont));
    @memset(f.faces, null);
    const face = f.faceAt(0) orelse fatal("cannot load base font");
    if (c.FT_Load_Char(face, 'M', c.FT_LOAD_DEFAULT) != 0) fatal("cannot load base glyph");
    const metrics = face.*.size.*.metrics;
    const cw = (face.*.glyph.*.advance.x + 32) >> 6;
    const base = (metrics.ascender + 63) >> 6;
    const ch = base + ((63 - metrics.descender) >> 6);
    if (cw < 2 or ch < 4 or cw > px * 3 or ch > px * 4) fatal("invalid font metrics");
    f.cw = @intCast(@max(2, cw + spacing.x));
    f.ch = @intCast(@max(4, ch + spacing.y));
    // Split the vertical change so glyphs stay centered in the cell.
    f.baseline = @intCast(base + @divTrunc(spacing.y, 2));
}

pub fn setSize(f: *Font, px: u32) bool {
    if (f.px == px) return false;
    const family = f.family;
    f.deinit();
    f.* = .{};
    f.init(family, px);
    return true;
}

pub fn deinit(f: *Font) void {
    for (f.glyphs) |*g| common.allocator.free(g.mask);
    for (f.ascii) |*tile| common.allocator.free(tile.pixels);
    common.allocator.destroy(f.glyphs);
    common.allocator.destroy(f.ascii);
    for (f.variants) |*tile| common.allocator.free(tile.pixels);
    common.allocator.destroy(f.variants);
    for (f.faces) |face| if (face != null) {
        _ = c.FT_Done_Face(face);
    };
    common.allocator.free(f.faces);
    c.FcFontSetDestroy(f.matches);
    _ = c.FT_Done_FreeType(f.ft);
}

fn faceAt(f: *Font, i: usize) ?*c.struct_FT_FaceRec_ {
    if (f.faces[i] != null) return f.faces[i];
    const p = f.matches.fonts[i];
    var path: [*c]u8 = null;
    var index: c_int = 0;
    if (c.FcPatternGetString(p, c.FC_FILE, 0, &path) != c.FcResultMatch) return null;
    _ = c.FcPatternGetInteger(p, c.FC_INDEX, 0, &index);
    var face: c.FT_Face = null;
    if (c.FT_New_Face(f.ft, path, index, &face) != 0) return null;
    if (c.FT_Set_Pixel_Sizes(face, 0, f.px) != 0) {
        _ = c.FT_Done_Face(face);
        return null;
    }
    f.faces[i] = face;
    return face;
}

fn lookup(f: *Font, cp: u32) c.FT_Face {
    if (c.FT_Get_Char_Index(f.faces[0], cp) != 0) return f.faces[0];
    for (1..f.faces.len) |i| {
        var chars: ?*c.FcCharSet = null;
        if (c.FcPatternGetCharSet(f.matches.fonts[i], c.FC_CHARSET, 0, &chars) != c.FcResultMatch or
            c.FcCharSetHasChar(chars, cp) == 0) continue;
        const face = f.faceAt(i) orelse continue;
        if (c.FT_Get_Char_Index(face, cp) != 0) return face;
    }
    return f.faces[0];
}

// Extend pane borders to the cell edges regardless of font bearings.
fn border(mask: []u8, w: usize, h: usize, cp: u32) bool {
    const n = 1;
    const e = 2;
    const s = 4;
    const west = 8;
    const edges: u8 = switch (cp) {
        '─' => west | e,
        '│' => n | s,
        '┌' => s | e,
        '┐' => s | west,
        '└' => n | e,
        '┘' => n | west,
        '├' => n | e | s,
        '┤' => n | west | s,
        '┬' => west | s | e,
        '┴' => west | n | e,
        '┼' => n | s | e | west,
        else => return false,
    };
    const x = w / 2;
    const y = h / 2;
    if (edges & west != 0) @memset(mask[y * w ..][0 .. x + 1], 255);
    if (edges & e != 0) @memset(mask[y * w + x ..][0 .. w - x], 255);
    if (edges & n != 0) for (0..y + 1) |i| {
        mask[i * w + x] = 255;
    };
    if (edges & s != 0) for (y..h) |i| {
        mask[i * w + x] = 255;
    };
    return true;
}

fn maskFor(f: *Font, cell: Cell) []const u8 {
    const style = cell.flags & (c.GHOSTTY_STYLE_FLAG_BOLD | c.GHOSTTY_STYLE_FLAG_ITALIC);
    const slot = (cell.cp *% 2654435761 +% @as(u32, style) * 131 +% @as(u32, cell.width) * 257) % f.glyphs.len;
    const g = &f.glyphs[slot];
    if (g.cp == cell.cp and g.style == style and g.width == cell.width) return g.mask;
    const w = f.cw * cell.width;
    if (g.mask.len == 0) g.mask = alloc(u8, 2 * f.cw * f.ch);
    @memset(g.mask[0 .. w * f.ch], 0);
    g.cp = cell.cp;
    g.width = cell.width;
    g.style = style;
    if (border(g.mask, w, f.ch, cell.cp)) return g.mask;
    const face = f.lookup(cell.cp);
    if (c.FT_Load_Char(face, cell.cp, c.FT_LOAD_NO_BITMAP) != 0) return g.mask;
    const glyph = face.*.glyph;
    const advance: i32 = @intCast((glyph.*.advance.x + 32) >> 6);
    if (style & c.GHOSTTY_STYLE_FLAG_ITALIC != 0) c.FT_GlyphSlot_Oblique(glyph);
    if (style & c.GHOSTTY_STYLE_FLAG_BOLD != 0) c.FT_GlyphSlot_Embolden(glyph);
    if (c.FT_Render_Glyph(glyph, c.FT_RENDER_MODE_NORMAL) != 0) return g.mask;
    const bm = glyph.*.bitmap;
    if (bm.pixel_mode != c.FT_PIXEL_MODE_GRAY or bm.pitch < 0) return g.mask;
    const width: i32 = @intCast(w);
    const dx = glyph.*.bitmap_left + (if (advance == 0) width else @divTrunc(width - advance, 2));
    const dy = f.baseline - glyph.*.bitmap_top;
    const first = @max(0, -dx);
    const end = @min(@as(i32, @intCast(bm.width)), width - dx);
    if (first >= end) return g.mask;
    const len: usize = @intCast(end - first);
    for (0..bm.rows) |row| {
        const y = @as(i32, @intCast(row)) + dy;
        if (y < 0 or y >= f.ch) continue;
        const dst = @as(usize, @intCast(y)) * w + @as(usize, @intCast(dx + first));
        const src = row * @as(usize, @intCast(bm.pitch)) + @as(usize, @intCast(first));
        @memcpy(g.mask[dst..][0..len], bm.buffer[src..][0..len]);
    }
    return g.mask;
}

// Blend red and blue in parallel; both coverage endpoints remain exact.
fn mix(fg: u32, bg: u32, alpha: u8) u32 {
    const rb = 0xff00ff;
    const green = 0x00ff00;
    const a = @as(u32, alpha) + (alpha >> 7);
    const b = 256 - a;
    return ((((fg & rb) * a + (bg & rb) * b) >> 8) & rb) | ((((fg & green) * a + (bg & green) * b) >> 8) & green);
}

fn paint(f: *Font, dst: []u32, stride: usize, cell: Cell, overlay: bool) void {
    const w = f.cw * cell.width;
    if (cell.cp == 0 or cell.cp == ' ') {
        if (!overlay) for (0..f.ch) |y| {
            @memset(dst[y * stride ..][0..w], cell.bg);
        };
        return;
    }
    const mask = f.maskFor(cell);
    if (!overlay and stride == w) {
        for (dst[0 .. w * f.ch], mask[0 .. w * f.ch]) |*p, alpha|
            p.* = mix(cell.fg, cell.bg, alpha);
        return;
    }
    for (0..f.ch) |y| {
        for (dst[y * stride ..][0..w], mask[y * w ..][0..w]) |*p, alpha|
            p.* = mix(cell.fg, if (overlay) p.* else cell.bg, alpha);
    }
}

// Preserve the first plain ASCII color in a direct lookup. Alternate colors,
// bold/italic glyphs, borders and CJK share a bounded, lazily allocated cache.
// Decorations, combining marks and the cursor are drawn on the destination.
fn tileFor(f: *Font, cell: Cell) *Tile {
    const style = cell.flags & (c.GHOSTTY_STYLE_FLAG_BOLD | c.GHOSTTY_STYLE_FLAG_ITALIC);
    if (cell.cp < f.ascii.len and cell.width == 1 and style == 0) {
        const tile = &f.ascii[cell.cp];
        if (tile.pixels.len == 0) {
            tile.pixels = alloc(u32, f.cw * f.ch);
            tile.fg = cell.fg;
            tile.bg = cell.bg;
            f.paint(tile.pixels, f.cw, cell, false);
        }
        if (tile.fg == cell.fg and tile.bg == cell.bg) return tile;
    }
    const key = cell.cp | (@as(u32, cell.width) << 21) | (@as(u32, style) << 23);
    const hash = key *% 0x9e3779b1 +% cell.fg *% 0x85ebca77 +% cell.bg *% 0xc2b2ae3d;
    const tile = &f.variants[hash >> 24];
    if (tile.glyph != key or tile.fg != cell.fg or tile.bg != cell.bg) {
        if (tile.pixels.len == 0) tile.pixels = alloc(u32, 2 * f.cw * f.ch);
        tile.glyph = key;
        tile.fg = cell.fg;
        tile.bg = cell.bg;
        f.paint(tile.pixels, cell.width * f.cw, cell, false);
    }
    return tile;
}

inline fn copyTile(f: *const Font, comptime n: usize, dst: []u32, stride: usize, pixels: []const u32, w: usize) void {
    for (0..f.ch) |y| {
        const src = pixels[y * w ..];
        const row = dst[y * stride ..];
        @memcpy(row[0..n], src[0..n]);
        @memcpy(row[w - n ..][0..n], src[w - n ..][0..n]);
    }
}

pub fn draw(f: *Font, dst: []u32, stride: usize, cell: Cell, marks: []const u32) void {
    f.drawOver(dst, stride, cell, marks, false);
}

pub fn drawOver(f: *Font, dst: []u32, stride: usize, cell: Cell, marks: []const u32, overlay: bool) void {
    if (overlay) {
        f.paint(dst, stride, cell, true);
    } else if (cell.cp > ' ') {
        const tile = f.tileFor(cell);
        const w = f.cw * cell.width;
        // Fixed-size head and tail copies avoid calling memcpy per scanline.
        if (w >= 8 and w <= 16) {
            f.copyTile(8, dst, stride, tile.pixels, w);
        } else if (w >= 4 and w < 8) {
            f.copyTile(4, dst, stride, tile.pixels, w);
        } else {
            for (0..f.ch) |y| @memcpy(dst[y * stride ..][0..w], tile.pixels[y * w ..][0..w]);
        }
    } else f.paint(dst, stride, cell, false);
    for (marks) |cp| {
        if (cp == 0xfe0f or cp == 0xfe0e or cp == 0x200d) continue;
        var mark = cell;
        mark.cp = cp;
        f.paint(dst, stride, mark, true);
    }
}
