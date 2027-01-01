//! Shared terminal input encoders and viewport selection.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const common = @import("common.zig");
const check = common.check;
const Session = @import("Session.zig");
const Controls = @This();

session: *Session,
keys: c.GhosttyKeyEncoder = null,
key: c.GhosttyKeyEvent = null,
mouse: c.GhosttyMouseEncoder = null,
button: c.GhosttyMouseEvent = null,
anchor: ?usize = null,
link: ?struct { pos: ?usize, uri: [:0]u8 } = null,
copy: []const u8 = &.{},

pub fn init(s: *Session) Controls {
    var in = Controls{ .session = s };
    check(c.ghostty_key_encoder_new(null, &in.keys));
    check(c.ghostty_key_event_new(null, &in.key));
    check(c.ghostty_mouse_encoder_new(null, &in.mouse));
    check(c.ghostty_mouse_event_new(null, &in.button));
    check(c.ghostty_mouse_encoder_set(in.mouse, c.GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &@as(bool, true)));
    return in;
}

pub fn deinit(in: *Controls) void {
    in.clearLink();
    in.freeCopy();
    c.ghostty_mouse_event_free(in.button);
    c.ghostty_mouse_encoder_free(in.mouse);
    c.ghostty_key_event_free(in.key);
    c.ghostty_key_encoder_free(in.keys);
}

fn freeCopy(in: *Controls) void {
    if (in.copy.len != 0) c.ghostty_free(null, @constCast(in.copy.ptr), in.copy.len);
    in.copy = &.{};
}

pub fn paste(in: *Controls, text: []u8) void {
    const n = text.len;
    if (n == 0 or n > 1024 * 1024) return;
    const bytes = common.alloc(u8, n + 12);
    defer common.allocator.free(bytes);
    var len: usize = 0;
    check(c.ghostty_paste_encode(text.ptr, n, in.session.mode(c.GHOSTTY_MODE_BRACKETED_PASTE), bytes.ptr, bytes.len, &len));
    in.session.input(bytes[0..len]);
}

fn selection(in: *const Controls) ?c.GhosttySelection {
    var sel: c.GhosttySelection = undefined;
    const rc = c.ghostty_terminal_get(in.session.vt, c.GHOSTTY_TERMINAL_DATA_SELECTION, &sel);
    return if (rc == c.GHOSTTY_SUCCESS) sel else null;
}

fn setSelection(in: *Controls, sel: ?*const c.GhosttySelection) void {
    check(c.ghostty_terminal_set(in.session.vt, c.GHOSTTY_TERMINAL_OPT_SELECTION, sel));
    in.session.dirty = true;
    in.session.urgent = true;
}

pub fn copySelection(in: *Controls) bool {
    const sel = in.selection() orelse return false;
    var fmt: c.GhosttyFormatter = null;
    check(c.ghostty_formatter_terminal_new(null, &fmt, in.session.vt));
    defer c.ghostty_formatter_free(fmt);
    check(c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &@as(bool, true)));
    check(c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_SELECTION, &sel));
    var bytes: [*c]u8 = null;
    var len: usize = 0;
    check(c.ghostty_formatter_format_alloc(fmt, null, &bytes, &len));
    if (len == 0) {
        if (bytes != null) c.ghostty_free(null, bytes, len);
        return false;
    }
    in.freeCopy();
    in.copy = bytes[0..len];
    return true;
}

pub fn cancelPointer(in: *Controls) void {
    in.anchor = null;
    // Still consume the corresponding release if the pointer returns.
    if (in.link) |*link| link.pos = null;
}

pub fn clearSelection(in: *Controls) void {
    in.cancelPointer();
    if (in.selection() != null) in.setSelection(null);
}

pub fn sendKey(in: *Controls, key: c.GhosttyKey, action: c.GhosttyKeyAction, mods: c.GhosttyMods, base: u32, text: []const u8) void {
    if (key == c.GHOSTTY_KEY_UNIDENTIFIED and text.len == 0) return;
    if (action != c.GHOSTTY_KEY_ACTION_RELEASE) in.clearSelection();
    check(c.ghostty_key_encoder_set_from_terminal(in.keys, in.session.vt));
    if (builtin.os.tag == .macos)
        check(c.ghostty_key_encoder_set(
            in.keys,
            c.GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT,
            &@as(c.GhosttyOptionAsAlt, c.GHOSTTY_OPTION_AS_ALT_TRUE),
        ));
    check(c.ghostty_key_event_set_action(in.key, action));
    check(c.ghostty_key_event_set_key(in.key, key));
    check(c.ghostty_key_event_set_mods(in.key, mods));
    check(c.ghostty_key_event_set_consumed_mods(in.key, if (text.len > 0 and mods & c.GHOSTTY_MODS_SHIFT != 0) c.GHOSTTY_MODS_SHIFT else 0));
    check(c.ghostty_key_event_set_unshifted_codepoint(in.key, base));
    check(c.ghostty_key_event_set_utf8(in.key, .{ .ptr = if (text.len == 0) null else text.ptr, .len = text.len }));
    defer check(c.ghostty_key_event_set_utf8(in.key, .{}));
    var bytes: [8192]u8 = undefined;
    var len: usize = 0;
    check(c.ghostty_key_encoder_encode(in.keys, in.key, &bytes, bytes.len, &len));
    in.session.input(bytes[0..len]);
}

fn gridRef(in: *Controls, pos: usize) c.GhosttyGridRef {
    const cols = in.session.grid.columns;
    const pt = c.GhosttyPoint{
        .tag = c.GHOSTTY_POINT_TAG_VIEWPORT,
        .value = .{ .coordinate = .{ .x = @intCast(pos % cols), .y = @intCast(pos / cols) } },
    };
    var ref: c.GhosttyGridRef = undefined;
    check(c.ghostty_terminal_grid_ref(in.session.vt, pt, &ref));
    return ref;
}

pub fn tracking(in: *Controls) bool {
    var enabled: bool = false;
    check(c.ghostty_terminal_get(in.session.vt, c.GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &enabled));
    return enabled;
}

fn select(in: *Controls, pos: usize, press: bool, motion: bool) void {
    if (press) {
        in.anchor = pos;
        in.setSelection(null);
    } else if (in.anchor) |start| {
        if (pos != start) {
            const sel = c.GhosttySelection{ .start = in.gridRef(@min(start, pos)), .end = in.gridRef(@max(start, pos)) };
            in.setSelection(&sel);
        } else in.setSelection(null);
        if (!motion) {
            in.anchor = null;
        }
    }
}

fn clearLink(in: *Controls) void {
    if (in.link) |link| common.allocator.free(link.uri);
    in.link = null;
}

fn webUrl(uri: []const u8) bool {
    for (uri) |ch| if (ch <= ' ' or ch == 0x7f) return false;
    const parsed = std.Uri.parse(uri) catch return false;
    const host = parsed.host orelse return false;
    return !host.isEmpty() and (std.ascii.eqlIgnoreCase(parsed.scheme, "https") or
        std.ascii.eqlIgnoreCase(parsed.scheme, "http"));
}

fn linkAt(in: *Controls, pos: usize) ?[:0]u8 {
    var ref = in.gridRef(pos);
    // The right half of a wide character belongs to the preceding cell.
    var cell: c.GhosttyCell = undefined;
    var wide: c.GhosttyCellWide = undefined;
    check(c.ghostty_grid_ref_cell(&ref, &cell));
    check(c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_WIDE, &wide));
    if (wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL and ref.x > 0) ref = in.gridRef(pos - 1);

    var len: usize = 0;
    if (c.ghostty_grid_ref_hyperlink_uri(&ref, null, 0, &len) != c.GHOSTTY_OUT_OF_SPACE) return null;
    const uri = common.allocator.allocSentinel(u8, len, 0) catch return null;
    if (c.ghostty_grid_ref_hyperlink_uri(&ref, uri.ptr, uri.len, &len) == c.GHOSTTY_SUCCESS and webUrl(uri))
        return uri;
    common.allocator.free(uri);
    return null;
}

// Capture both halves of a link click, including when the PTY tracks mouse
// events. Never keep a grid reference across PTY output or a resize.
fn linkClick(in: *Controls, pos: ?usize, mods: c.GhosttyMods, motion: bool, press: bool) bool {
    const mask = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_SHIFT | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SUPER;
    const modifier = if (builtin.os.tag == .macos) c.GHOSTTY_MODS_SUPER else c.GHOSTTY_MODS_CTRL;
    if (press) {
        in.clearLink();
        if (mods & mask != modifier or pos == null) return false;
        const uri = in.linkAt(pos.?) orelse return false;
        in.link = .{ .pos = pos, .uri = uri };
        return true;
    }
    if (in.link == null) return false;
    const link = &in.link.?;
    if (pos != link.pos or mods & mask != modifier) link.pos = null;
    if (motion) return true;
    defer in.clearLink();
    if (link.pos) |start| {
        const uri = in.linkAt(start) orelse return true;
        defer common.allocator.free(uri);
        if (std.mem.eql(u8, uri, link.uri)) @import("Pty.zig").openLink(uri);
    }
    return true;
}

pub fn pointer(in: *Controls, px: i64, py: i64, button: c_uint, mods: c.GhosttyMods, motion: bool, press: bool) enum { none, copy, paste } {
    const grid = in.session.grid;
    const width = grid.columns * grid.cell_width;
    const height = grid.rows * grid.cell_height;
    const x: u32 = @intCast(@min(width - 1, @max(0, px)));
    const y: u32 = @intCast(@min(height - 1, @max(0, py)));
    const pos = y / grid.cell_height * grid.columns + x / grid.cell_width;
    // Clamp selection and mouse reporting to the grid, but ignore clicks in padding.
    const inside = x == px and y == py;
    if (button == 1 and in.linkClick(if (inside) pos else null, mods, motion, press)) return .none;
    if (in.anchor != null or mods & c.GHOSTTY_MODS_SHIFT != 0 or !in.tracking()) {
        if (button == 2 and press) return .paste;
        if (button != 1) return .none;
        in.select(pos, press, motion);
        return if (!press and !motion) .copy else .none;
    }
    in.sendMouse(x, y, button, mods, motion, press);
    return .none;
}

fn sendMouse(in: *Controls, x: u32, y: u32, button: c_uint, mods: c.GhosttyMods, motion: bool, press: bool) void {
    const grid = in.session.grid;
    const width = grid.columns * grid.cell_width;
    const height = grid.rows * grid.cell_height;
    if (button > 7 or (!motion and !press and button >= 4)) return;
    const size = c.GhosttyMouseEncoderSize{
        .size = @sizeOf(c.GhosttyMouseEncoderSize),
        .screen_width = width,
        .screen_height = height,
        .cell_width = grid.cell_width,
        .cell_height = grid.cell_height,
    };
    check(c.ghostty_mouse_encoder_set_from_terminal(in.mouse, in.session.vt));
    check(c.ghostty_mouse_encoder_set(in.mouse, c.GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size));
    check(c.ghostty_mouse_encoder_set(in.mouse, c.GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &@as(bool, button != 0)));
    const action: c.GhosttyMouseAction = if (motion) c.GHOSTTY_MOUSE_ACTION_MOTION else if (press) c.GHOSTTY_MOUSE_ACTION_PRESS else c.GHOSTTY_MOUSE_ACTION_RELEASE;
    check(c.ghostty_mouse_event_set_action(in.button, action));
    if (button == 0) {
        check(c.ghostty_mouse_event_clear_button(in.button));
    } else {
        check(c.ghostty_mouse_event_set_button(in.button, switch (button) {
            2 => c.GHOSTTY_MOUSE_BUTTON_MIDDLE,
            3 => c.GHOSTTY_MOUSE_BUTTON_RIGHT,
            else => button,
        }));
    }
    check(c.ghostty_mouse_event_set_mods(in.button, mods));
    check(c.ghostty_mouse_event_set_position(in.button, .{ .x = @floatFromInt(x), .y = @floatFromInt(y) }));
    var buf: [128]u8 = undefined;
    var len: usize = 0;
    check(c.ghostty_mouse_encoder_encode(in.mouse, in.button, &buf, buf.len, &len));
    in.session.enqueue(buf[0..len]);
}

pub fn focus(in: *Controls, focused: bool) void {
    if (!focused) in.cancelPointer();
    if (in.session.mode(c.GHOSTTY_MODE_FOCUS_EVENT)) {
        var buf: [8]u8 = undefined;
        var len: usize = 0;
        check(c.ghostty_focus_encode(if (focused) c.GHOSTTY_FOCUS_GAINED else c.GHOSTTY_FOCUS_LOST, &buf, buf.len, &len));
        in.session.enqueue(buf[0..len]);
    }
}
