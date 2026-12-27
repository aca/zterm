//! Compositor IME commits belong in the PTY. Preedit belongs only on screen.
const std = @import("std");
const c = @import("c");
const View = @import("WlView.zig");
const Renderer = @import("Renderer.zig");
const Controls = @import("Controls.zig");
const Text = @This();
const Data = ?*anyopaque;
const Handle = ?*c.struct_zwp_text_input_v3;

handle: Handle = null,
view: *View = undefined,
renderer: *Renderer = undefined,
controls: *Controls = undefined,
focused: bool = false,
position: ?[4]i32 = null,
pending: [4096]u8 = undefined,
length: usize = 0,
committed: [4096]u8 = undefined,
committed_len: usize = 0,
points: [4096]u32 = undefined,

pub fn init(t: *Text, v: *View, r: *Renderer, controls: *Controls) void {
    t.view = v;
    t.renderer = r;
    t.controls = controls;
    const manager = v.ime orelse return;
    t.handle = c.zwp_text_input_manager_v3_get_text_input(manager, v.seat) orelse return;
    _ = c.zwp_text_input_v3_add_listener(t.handle, &listener, t);
}
pub fn deinit(t: *Text) void {
    if (t.handle) |handle| c.zwp_text_input_v3_destroy(handle);
}

fn from(data: Data) *Text {
    return @ptrCast(@alignCast(data.?));
}
fn enter(data: Data, handle: Handle, _: ?*c.struct_wl_surface) callconv(.c) void {
    const t = from(data);
    t.focused = true;
    t.position = null;
    c.zwp_text_input_v3_enable(handle);
    c.zwp_text_input_v3_set_content_type(handle, 0, c.ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_TERMINAL);
    t.update();
}
pub fn update(t: *Text) void {
    if (!t.focused) return;
    const r = t.renderer;
    const scale = t.view.scale;
    const x = if (r.cursor_x < r.cols) r.cursor_x else 0;
    const y = if (r.cursor_y < r.rows) r.cursor_y else 0;
    const rect = [4]i32{ @intCast(x * r.font.cw / scale), @intCast(y * r.font.ch / scale), @intCast(r.font.cw / scale), @intCast(r.font.ch / scale) };
    if (t.position) |prev| {
        if (std.mem.eql(i32, &prev, &rect)) return;
    }
    t.position = rect;
    c.zwp_text_input_v3_set_cursor_rectangle(t.handle, rect[0], rect[1], rect[2], rect[3]);
    c.zwp_text_input_v3_commit(t.handle);
}
fn leave(data: Data, _: Handle, _: ?*c.struct_wl_surface) callconv(.c) void {
    const t = from(data);
    t.focused = false;
    t.committed_len = 0;
    t.length = 0;
    t.apply();
}
fn preedit(data: Data, _: Handle, str: [*c]const u8, _: i32, _: i32) callconv(.c) void {
    const t = from(data);
    const bytes = if (str != null) std.mem.span(str) else "";
    t.length = @min(bytes.len, t.pending.len);
    @memcpy(t.pending[0..t.length], bytes[0..t.length]);
}
fn commit(data: Data, _: Handle, str: [*c]const u8) callconv(.c) void {
    const t = from(data);
    const bytes = if (str != null) std.mem.span(str) else "";
    t.committed_len = @min(bytes.len, t.committed.len);
    @memcpy(t.committed[0..t.committed_len], bytes[0..t.committed_len]);
}
fn delete(_: Data, _: Handle, _: u32, _: u32) callconv(.c) void {}
fn done(data: Data, _: Handle, _: u32) callconv(.c) void {
    const t = from(data);
    if (t.focused) t.apply();
    t.length = 0;
    t.committed_len = 0;
}
fn apply(t: *Text) void {
    const s = t.controls.session;
    if (t.committed_len > 0) {
        t.controls.clearSelection();
        s.input(t.committed[0..t.committed_len]);
    }
    if (t.length == 0 and t.renderer.preedit.len == 0) return;
    var n: usize = 0;
    if (std.unicode.Utf8View.init(t.pending[0..t.length])) |utf8| {
        var it = utf8.iterator();
        while (it.nextCodepoint()) |cp| {
            t.points[n] = cp;
            n += 1;
        }
    } else |_| {}
    t.renderer.setPreedit(t.points[0..n]);
    s.dirty = true;
    s.urgent = true;
}
const listener = c.struct_zwp_text_input_v3_listener{ .enter = enter, .leave = leave, .preedit_string = preedit, .commit_string = commit, .delete_surrounding_text = delete, .done = done };
