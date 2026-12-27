//! Terminal state and ordered input queue shared by PTY replies and X events.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const Renderer = @import("Renderer.zig");
const Theme = @import("Theme.zig");
const check = common.check;
const Session = @This();
pub const term = "xterm-256color";

vt: c.GhosttyTerminal = null,
grid: c.GhosttySizeReportSize = .{},
queue: std.ArrayList(u8) = .empty,
head: usize = 0,
dirty: bool = true,
hold_until: i64 = 0,
next_frame: i64 = 0,
interactive_until: i64 = 0,
replies: u8 = 0,
urgent: bool = false,

// An echo is indistinguishable from other PTY output, such as another tmux
// pane that updates first. Give the first few frames after input priority,
// but never bypass synchronized output.
pub fn input(s: *Session, data: []const u8) void {
    if (data.len == 0) return;
    s.enqueue(data);
    s.interactive_until = now() + 50000;
    s.replies = 3;
}

pub fn output(s: *Session, data: []const u8) void {
    c.ghostty_terminal_vt_write(s.vt, data.ptr, data.len);
    s.dirty = true;
    if (s.replies != 0) {
        if (now() <= s.interactive_until) s.urgent = true else s.replies = 0;
    }
}

pub fn deadline(s: *const Session) i64 {
    return if (s.urgent) s.hold_until else @max(s.next_frame, s.hold_until);
}

pub fn presented(s: *Session, timestamp: i64, fps: u32) void {
    if (s.urgent) s.replies -|= 1;
    s.urgent = false;
    s.dirty = false;
    s.next_frame = timestamp + 1000000 / fps;
}

pub fn now() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000000 + @divTrunc(ts.tv_nsec, 1000);
}

pub fn pending(s: *const Session) []const u8 {
    return s.queue.items[s.head..];
}

pub fn consumed(s: *Session, n: usize) void {
    s.head += n;
    if (s.head == s.queue.items.len) {
        s.queue.clearRetainingCapacity();
        s.head = 0;
    }
}

pub fn enqueue(s: *Session, data: []const u8) void {
    if (data.len == 0) return;
    const rest = s.pending();
    if (data.len > 2 * 1024 * 1024 - rest.len) {
        _ = c.dprintf(2, "zterm: PTY input queue full\n");
        return;
    }
    if (s.head != 0 and s.queue.items.len + data.len > s.queue.capacity) {
        std.mem.copyForwards(u8, s.queue.items[0..rest.len], rest);
        s.queue.shrinkRetainingCapacity(rest.len);
        s.head = 0;
    }
    s.queue.appendSlice(common.allocator, data) catch common.fatal("out of memory");
}

fn fromContext(ctx: ?*anyopaque) *Session {
    return @ptrCast(@alignCast(ctx.?));
}

fn reply(_: c.GhosttyTerminal, ctx: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) void {
    if (len != 0) fromContext(ctx).enqueue(data[0..len]);
}

fn reportSize(_: c.GhosttyTerminal, ctx: ?*anyopaque, out: [*c]c.GhosttySizeReportSize) callconv(.c) bool {
    out.* = fromContext(ctx).grid;
    return true;
}

// The library defaults plus 21, horizontal scrolling. tmux then scrolls
// side-by-side panes with DECSLRM instead of resending every line.
fn deviceAttributes(_: c.GhosttyTerminal, _: ?*anyopaque, out: [*c]c.GhosttyDeviceAttributes) callconv(.c) bool {
    out.* = std.mem.zeroes(c.GhosttyDeviceAttributes);
    out.*.primary.conformance_level = 62;
    out.*.primary.features[0] = 21;
    out.*.primary.features[1] = 22;
    out.*.primary.num_features = 2;
    out.*.secondary.device_type = 1;
    return true;
}

fn hold(_: c.GhosttyTerminal, ctx: ?*anyopaque, held: bool) callconv(.c) void {
    // Recover if an application forgets to end synchronized output.
    fromContext(ctx).hold_until = if (held) now() + 150000 else 0;
}

pub fn init(s: *Session, r: *const Renderer) void {
    check(c.ghostty_terminal_new(null, &s.vt, @intCast(r.cols), @intCast(r.rows)));
    check(c.ghostty_terminal_set(s.vt, c.GHOSTTY_TERMINAL_OPT_USERDATA, s));
    check(c.ghostty_terminal_set(s.vt, c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &@as(usize, 0)));
    const images = c.ghostty_terminal_set(s.vt, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &@as(u64, 0));
    if (images != c.GHOSTTY_UNSUPPORTED) check(images);
    check(c.ghostty_terminal_set(s.vt, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @ptrCast(&reply)));
    check(c.ghostty_terminal_set(s.vt, c.GHOSTTY_TERMINAL_OPT_SIZE, @ptrCast(&reportSize)));
    check(c.ghostty_terminal_set(s.vt, c.GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES, @ptrCast(&deviceAttributes)));
    check(c.ghostty_terminal_set(s.vt, c.GHOSTTY_TERMINAL_OPT_RENDER_HOLD, @ptrCast(&hold)));
    check(c.ghostty_terminal_set(s.vt, c.GHOSTTY_TERMINAL_OPT_TERMINFO_NAME, &c.GhosttyString{ .ptr = term, .len = term.len }));
    Theme.apply(s.vt);
    s.resize(r);
}

pub fn resize(s: *Session, r: *const Renderer) void {
    s.grid = .{
        .columns = @intCast(r.cols),
        .rows = @intCast(r.rows),
        .cell_width = @intCast(r.font.cw),
        .cell_height = @intCast(r.font.ch),
    };
    check(c.ghostty_terminal_resize(s.vt, s.grid.columns, s.grid.rows, s.grid.cell_width, s.grid.cell_height));
    s.dirty = true;
    s.urgent = true;
}

pub fn mode(s: *const Session, which: c.GhosttyMode) bool {
    var config = c.GhosttyTerminalModeConfig{ .mode = which };
    check(c.ghostty_terminal_get(s.vt, c.GHOSTTY_TERMINAL_DATA_MODE, &config));
    return config.value;
}

pub fn deinit(s: *Session) void {
    c.ghostty_terminal_free(s.vt);
    s.queue.deinit(common.allocator);
}
