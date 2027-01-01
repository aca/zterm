//! libghostty owns the pixels and resolves placements, including Unicode placeholders.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const check = common.check;
const Image = c.ZTermImage;
const Kitty = @This();
const limit = 64 * 1024 * 1024;

iter: c.GhosttyRenderStateImageIterator = null,
images: std.ArrayList(Image) = .empty,

extern fn zterm_decode_png(data: [*]const u8, len: usize, pixels: [*]u8, width: u32, height: u32) bool;

fn decodePng(_: ?*anyopaque, allocator: [*c]const c.GhosttyAllocator, data: [*c]const u8, len: usize, out: [*c]c.GhosttySysImage) callconv(.c) bool {
    if (len < 24 or !std.mem.eql(u8, data[0..16], "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR")) return false;
    const w = std.mem.readInt(u32, data[16..20], .big);
    const h = std.mem.readInt(u32, data[20..24], .big);
    if (w == 0 or h == 0 or @as(u64, w) * h > limit / 4) return false;
    const n = w * h * 4;
    const pixels = c.ghostty_alloc(allocator, n) orelse return false;
    var success = false;
    defer if (!success) c.ghostty_free(allocator, pixels, n);
    if (@hasDecl(c, "ZTermTile")) {
        if (!zterm_decode_png(data, len, pixels, w, h)) return false;
    } else {
        var png = std.mem.zeroes(c.png_image);
        png.version = c.PNG_IMAGE_VERSION;
        defer c.png_image_free(&png);
        if (c.png_image_begin_read_from_memory(&png, data, len) == 0 or png.width != w or png.height != h) return false;
        png.format = c.PNG_FORMAT_RGBA;
        if (c.png_image_finish_read(&png, null, pixels, 0, null) == 0) return false;
    }
    out.* = .{ .width = w, .height = h, .data = pixels, .data_len = n };
    success = true;
    return true;
}

pub fn enable(vt: c.GhosttyTerminal) void {
    check(c.ghostty_sys_set(c.GHOSTTY_SYS_OPT_DECODE_PNG, @ptrCast(&decodePng)));
    const result = c.ghostty_terminal_set(vt, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &@as(u64, limit));
    if (result == c.GHOSTTY_UNSUPPORTED) common.fatal("rebuild libghostty-vt with Kitty graphics enabled");
    check(result);

    // Local transfers may unlink their source. Never enable ordinary file reads.
    const local = std.mem.eql(u8, common.env("ZTERM_KITTY_LOCAL") orelse "1", "1");
    const shared = local and !@import("builtin").target.abi.isAndroid();
    check(c.ghostty_terminal_set(vt, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE, &false));
    check(c.ghostty_terminal_set(vt, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM, &shared));
    if (!local) return;

    // libghostty also accepts its built-in temporary directories. Pass only
    // a resolved, absolute, non-root path as an additional directory.
    const tmp: [:0]const u8 = common.env("TMPDIR") orelse "/tmp";
    var buf: [c.PATH_MAX]u8 = undefined;
    const resolved = if (std.mem.startsWith(u8, tmp, "/")) c.realpath(tmp.ptr, &buf) else null;
    const dir: []const u8 = if (resolved != null and buf[1] != 0) std.mem.span(resolved) else "/tmp";
    const path = c.GhosttyString{ .ptr = dir.ptr, .len = dir.len };
    check(c.ghostty_terminal_set(vt, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE, &path));
}

pub fn deinit(k: *Kitty) void {
    if (k.iter != null) c.ghostty_render_state_image_iterator_free(k.iter);
    k.images.deinit(common.allocator);
}

fn before(_: void, a: Image, b: Image) bool {
    if (a.layer != b.layer) return a.layer < b.layer;
    if (a.z != b.z) return a.z < b.z;
    return a.id < b.id;
}

fn field(k: *Kitty, comptime name: []const u8, out: anytype) void {
    check(c.ghostty_render_state_image_get(k.iter, @field(c, "GHOSTTY_RENDER_STATE_IMAGE_DATA_" ++ name), out));
}

pub fn collect(k: *Kitty, vt: c.GhosttyTerminal, state: c.GhosttyRenderState, cw: usize, ch: usize, width: usize, height: usize) void {
    k.images.clearRetainingCapacity();
    var generation: u64 = 0;
    check(c.ghostty_render_state_get(state, c.GHOSTTY_RENDER_STATE_DATA_IMAGE_PLACEMENTS_GENERATION, &generation));
    if (generation == 0) return;
    if (k.iter == null) check(c.ghostty_render_state_image_iterator_new(null, &k.iter));
    check(c.ghostty_render_state_get(state, c.GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR, @ptrCast(&k.iter)));
    var storage: c.GhosttyKittyGraphics = null;
    check(c.ghostty_terminal_get(vt, c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, @ptrCast(&storage)));
    while (c.ghostty_render_state_image_iterator_next(k.iter)) {
        var p: Image = undefined;
        var col: i32 = 0;
        var row: i32 = 0;
        var dx: u32 = 0;
        var dy: u32 = 0;
        k.field("VIEWPORT_COL", &col);
        k.field("VIEWPORT_ROW", &row);
        k.field("CELL_OFFSET_X", &dx);
        k.field("CELL_OFFSET_Y", &dy);
        k.field("PIXEL_WIDTH", &p.drawW);
        k.field("PIXEL_HEIGHT", &p.drawH);
        const x = @as(i64, col) * @as(i64, @intCast(cw)) + dx;
        const y = @as(i64, row) * @as(i64, @intCast(ch)) + dy;
        const right = @min(x + p.drawW, @as(i64, @intCast(width)));
        const bottom = @min(y + p.drawH, @as(i64, @intCast(height)));
        if (right <= @max(0, x) or bottom <= @max(0, y)) continue;
        p.x = @intCast(@max(0, x));
        p.y = @intCast(@max(0, y));
        p.w = @intCast(right - p.x);
        p.h = @intCast(bottom - p.y);
        p.skipX = @intCast(p.x - x);
        p.skipY = @intCast(p.y - y);
        k.field("IMAGE_ID", &p.id);
        k.field("IMAGE_GENERATION", &p.generation);
        k.field("LAYER", &p.layer);
        k.field("Z", &p.z);
        k.field("SOURCE_X", &p.srcX);
        k.field("SOURCE_Y", &p.srcY);
        k.field("SOURCE_WIDTH", &p.srcW);
        k.field("SOURCE_HEIGHT", &p.srcH);
        const img = c.ghostty_kitty_graphics_image(storage, p.id) orelse continue;
        var format: c.GhosttyKittyImageFormat = undefined;
        var bytes: c.GhosttyString = undefined;
        check(c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH, &p.width));
        check(c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT, &p.height));
        check(c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT, &format));
        if (c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS, &bytes) != c.GHOSTTY_SUCCESS) continue;
        p.channels = switch (format) {
            c.GHOSTTY_KITTY_IMAGE_FORMAT_RGB => 3,
            c.GHOSTTY_KITTY_IMAGE_FORMAT_RGBA => 4,
            c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY => 1,
            c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY_ALPHA => 2,
            else => continue,
        };
        if (p.srcW == 0 or p.srcH == 0 or p.srcW > p.width -| p.srcX or p.srcH > p.height -| p.srcY) continue;
        if (@as(u64, p.width) * p.height > bytes.len / p.channels) continue;
        p.pixels = bytes.ptr;
        k.images.append(common.allocator, p) catch common.fatal("out of memory");
    }
    std.mem.sort(Image, k.images.items, {}, before);
}

fn blend(rgb: u32, bg: u32, alpha: u8) u32 {
    if (alpha == 255) return rgb;
    if (alpha == 0) return bg;
    var result: u32 = 0;
    inline for (.{ 0, 8, 16 }) |shift| {
        const a = (rgb >> shift) & 255;
        const b = (bg >> shift) & 255;
        result |= ((a * alpha + b * (255 - alpha) + 127) / 255) << shift;
    }
    return result;
}

pub fn paint(p: Image, pixels: []u32, stride: usize, rect: common.Rect, bgr: bool) void {
    const left = @max(rect.x, p.x);
    const right = @min(rect.x + rect.w, p.x + p.w);
    const top = @max(rect.y, p.y);
    const bottom = @min(rect.y + rect.h, p.y + p.h);
    if (left >= right or top >= bottom) return;
    for (top..bottom) |y| {
        const sy = p.srcY + (p.skipY + y - p.y) * p.srcH / p.drawH;
        const line = p.pixels + sy * p.width * p.channels;
        for (left..right) |x| {
            const sx = p.srcX + (p.skipX + x - p.x) * p.srcW / p.drawW;
            const src = line + sx * p.channels;
            const r: u32 = src[0];
            const g: u32 = if (p.channels < 3) r else src[1];
            const b: u32 = if (p.channels < 3) r else src[2];
            const color = if (bgr) b << 16 | g << 8 | r else r << 16 | g << 8 | b;
            const dst = &pixels[(y - rect.y) * stride + x - rect.x];
            dst.* = if (p.channels % 2 == 1) color else blend(color, dst.*, src[p.channels - 1]);
        }
    }
}
