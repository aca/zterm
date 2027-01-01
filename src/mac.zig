//! Main-thread bridge for the single AppKit window. Swift owns the run loop.
const c = @import("c");
const std = @import("std");
const common = @import("common.zig");
const Renderer = @import("Renderer.zig");
const Session = @import("Session.zig");
const Controls = @import("Controls.zig");
const Pty = @import("Pty.zig");

var grid: Renderer = .{};
var session: Session = .{};
var controls: Controls = undefined;
var pty: Pty = undefined;
var fps: u32 = 60;

fn geometry(width: c_int, height: c_int, cw: c_int, ch: c_int) void {
    if (width > 16384 or height > 16384 or cw <= 0 or ch <= 0) common.fatal("invalid window dimensions");
    grid.font.cw = @intCast(cw);
    grid.font.ch = @intCast(ch);
    grid.resize(@intCast(@max(1, @divTrunc(width, cw))), @intCast(@max(1, @divTrunc(height, ch))));
}

export fn zterm_start(argv: [*:null]?[*:0]u8, width: c_int, height: c_int, cw: c_int, ch: c_int) c_int {
    if (common.env("ZTERM_FPS")) |value| fps = std.fmt.parseInt(u32, value, 10) catch 0;
    if (fps < 1 or fps > 240) common.fatal("ZTERM_FPS must be between 1 and 240");
    grid.init("", 0);
    geometry(width, height, cw, ch);
    session.init(&grid);
    controls = Controls.init(&session);
    pty = Pty.spawn(session.grid, argv, -1);
    return pty.fd;
}

export fn zterm_child_fd() c_int {
    return Pty.childFd();
}

export fn zterm_close() c_int {
    const status = pty.close();
    controls.deinit();
    session.deinit();
    grid.deinit();
    return status;
}

export fn zterm_read() bool {
    return pty.read(&session);
}

export fn zterm_flush() c_int {
    if (!pty.flush(&session)) return -1;
    return @intFromBool(session.pending().len > 0);
}

export fn zterm_resize(width: c_int, height: c_int, cw: c_int, ch: c_int) void {
    controls.clearSelection();
    geometry(width, height, cw, ch);
    session.resize(&grid);
    pty.resize(session.grid);
}

export fn zterm_delay() i64 {
    if (!session.needsFrame()) return -1;
    return @max(0, session.deadline() - Session.now());
}

export fn zterm_invalidate() void {
    @memset(grid.previous, .{ .width = 0 });
    grid.fresh = true;
    session.dirty = true;
    session.urgent = true;
}

export fn zterm_render(frame: *c.ZTermFrame) void {
    const old = grid.background;
    const clear = grid.fresh;
    session.beginFrame(Session.now(), fps);
    grid.render(session.vt, &.{}, 0);
    const g = &grid.font;
    frame.* = .{
        .images = if (grid.kitty.images.items.len == 0) null else grid.kitty.images.items.ptr,
        .imageCount = grid.kitty.images.items.len,
        .tiles = g.tiles.ptr,
        .marks = if (g.marks.items.len == 0) null else g.marks.items.ptr,
        .count = @intCast(g.count),
        .markCount = @intCast(g.marks.items.len),
        .background = grid.background,
        .clear = clear or old != grid.background,
        .cursorX = if (grid.cursor_x < grid.cols) @intCast(grid.cursor_x * g.cw) else -1,
        .cursorY = if (grid.cursor_y < grid.rows) @intCast(grid.cursor_y * g.ch) else -1,
    };
}

fn modifiers(flags: c_int) c.GhosttyMods {
    var result: c.GhosttyMods = 0;
    if (flags & 1 != 0) result |= c.GHOSTTY_MODS_SHIFT;
    if (flags & 2 != 0) result |= c.GHOSTTY_MODS_CTRL;
    if (flags & 4 != 0) result |= c.GHOSTTY_MODS_ALT;
    if (flags & 8 != 0) result |= c.GHOSTTY_MODS_SUPER;
    return result;
}

fn keyFor(code: u16, base: u32) c.GhosttyKey {
    // AppKit hardware codes for non-text keys. Printable keys use the layout.
    return switch (code) {
        36 => c.GHOSTTY_KEY_ENTER,
        76 => c.GHOSTTY_KEY_NUMPAD_ENTER,
        48 => c.GHOSTTY_KEY_TAB,
        49 => c.GHOSTTY_KEY_SPACE,
        51 => c.GHOSTTY_KEY_BACKSPACE,
        53 => c.GHOSTTY_KEY_ESCAPE,
        114 => c.GHOSTTY_KEY_INSERT,
        115 => c.GHOSTTY_KEY_HOME,
        116 => c.GHOSTTY_KEY_PAGE_UP,
        117 => c.GHOSTTY_KEY_DELETE,
        119 => c.GHOSTTY_KEY_END,
        121 => c.GHOSTTY_KEY_PAGE_DOWN,
        123 => c.GHOSTTY_KEY_ARROW_LEFT,
        124 => c.GHOSTTY_KEY_ARROW_RIGHT,
        125 => c.GHOSTTY_KEY_ARROW_DOWN,
        126 => c.GHOSTTY_KEY_ARROW_UP,
        122 => c.GHOSTTY_KEY_F1,
        120 => c.GHOSTTY_KEY_F2,
        99 => c.GHOSTTY_KEY_F3,
        118 => c.GHOSTTY_KEY_F4,
        96 => c.GHOSTTY_KEY_F5,
        97 => c.GHOSTTY_KEY_F6,
        98 => c.GHOSTTY_KEY_F7,
        100 => c.GHOSTTY_KEY_F8,
        101 => c.GHOSTTY_KEY_F9,
        109 => c.GHOSTTY_KEY_F10,
        103 => c.GHOSTTY_KEY_F11,
        111 => c.GHOSTTY_KEY_F12,
        else => switch (base) {
            'a'...'z' => @intCast(@as(u32, c.GHOSTTY_KEY_A) + (base - 'a')),
            '0'...'9' => @intCast(@as(u32, c.GHOSTTY_KEY_DIGIT_0) + (base - '0')),
            '[' => c.GHOSTTY_KEY_BRACKET_LEFT,
            ']' => c.GHOSTTY_KEY_BRACKET_RIGHT,
            '\\' => c.GHOSTTY_KEY_BACKSLASH,
            '/' => c.GHOSTTY_KEY_SLASH,
            '\'' => c.GHOSTTY_KEY_QUOTE,
            ';' => c.GHOSTTY_KEY_SEMICOLON,
            ',' => c.GHOSTTY_KEY_COMMA,
            '.' => c.GHOSTTY_KEY_PERIOD,
            '-' => c.GHOSTTY_KEY_MINUS,
            '=' => c.GHOSTTY_KEY_EQUAL,
            96 => c.GHOSTTY_KEY_BACKQUOTE,
            else => c.GHOSTTY_KEY_UNIDENTIFIED,
        },
    };
}

// Marked text is display-only. Only insertText sends bytes to the PTY.
export fn zterm_preedit(points: ?[*]const u32, len: usize) void {
    grid.font.setPreedit(if (points) |ptr| ptr[0..len] else &.{});
    session.dirty = true;
    session.urgent = true;
}

export fn zterm_key(code: u16, base: u32, flags: c_int, action: c_int, ptr: ?[*]const u8, len: usize) void {
    const text: []const u8 = if (ptr) |data| data[0..len] else &.{};
    if (code == 0xffff) {
        // A committed IME string can contain multiple graphemes.
        controls.clearSelection();
        if (grid.font.preedit_width != 0) {
            // Let the PTY echo replace the marked glyph in one frame. Input
            // replies bypass this fallback for applications with echo off.
            grid.font.setPreedit(&.{});
            session.dirty = true;
            session.urgent = false;
            session.next_frame = Session.now() + 8000;
        }
        session.input(text);
        return;
    }
    // The Korean input source can return a jamo even for Ctrl+B or Option+X.
    // Only translate shortcut letters. Composed text always takes the IME path.
    if (flags & 6 != 0 and ((base >= 0x3131 and base <= 0x318e) or (base >= 0x1100 and base <= 0x11ff))) {
        const letter: u8 = switch (code) {
            0...9 => "asdfhgzxcv"[code],
            11...17 => "bqweryt"[code - 11],
            31, 32 => "ou"[code - 31],
            34, 35 => "ip"[code - 34],
            37, 38 => "lj"[code - 37],
            40 => 'k',
            45, 46 => "nm"[code - 45],
            else => 0,
        };
        if (letter != 0) {
            const ascii = [_]u8{if (flags & 1 != 0) std.ascii.toUpper(letter) else letter};
            controls.sendKey(keyFor(code, letter), @intCast(action), modifiers(flags), letter, if (action != 0) &ascii else &.{});
            return;
        }
    }
    controls.sendKey(keyFor(code, base), @intCast(action), modifiers(flags), base, text);
}

const Clip = @import("Clipboard.zig");
const ReadFn = *const fn (*anyopaque, *const Clip.Read, bool, bool) callconv(.c) void;
const WriteFn = *const fn (*anyopaque, ?[*]const u8, usize, ?[*]const u8, usize) callconv(.c) bool;
var read_clipboard: ReadFn = undefined;
var write_clipboard: WriteFn = undefined;

fn oscRead(ctx: *anyopaque, request: Clip.Read) void {
    read_clipboard(ctx, &request, request.text, request.image);
}

fn oscWrite(ctx: *anyopaque, data: Clip.Content) bool {
    const text = data.text orelse "";
    const image = data.image orelse "";
    return write_clipboard(ctx, if (data.text != null) text.ptr else null, text.len, if (data.image != null) image.ptr else null, image.len);
}

export fn zterm_clipboard_init(ctx: *anyopaque, read_fn: ReadFn, write_fn: WriteFn) void {
    read_clipboard = read_fn;
    write_clipboard = write_fn;
    session.clipboard = .{ .ctx = ctx, .read = oscRead, .write = oscWrite };
}

export fn zterm_paste_event() bool {
    return session.pasteEvent();
}

export fn zterm_clipboard_reply(request: *const Clip.Read, has_text: bool, text: ?[*]const u8, text_len: usize, has_png: bool, png: ?[*]const u8, png_len: usize) void {
    var data: Clip.Content = .{};
    if (has_text) data.text = if (text) |ptr| ptr[0..text_len] else "";
    if (has_png) data.image = if (png) |ptr| ptr[0..png_len] else "";
    request.finish(&session, data);
}

export fn zterm_paste(data: [*]u8, len: usize) void {
    controls.paste(data[0..len]);
}

export fn zterm_copy(length: *usize) ?[*]const u8 {
    if (!controls.copySelection()) return null;
    length.* = controls.copy.len;
    return controls.copy.ptr;
}

export fn zterm_pointer(px: c_int, py: c_int, button: c_int, flags: c_int, motion: bool, press: bool) void {
    _ = controls.pointer(px, py, @intCast(button), modifiers(flags), motion, press);
}

export fn zterm_mouse_motion() bool {
    return session.mode(c.GHOSTTY_MODE_MOUSE_EVENT_ANY);
}

export fn zterm_focus(focused: bool) void {
    controls.focus(focused);
}
