//! Terminal state and ordered input queue shared by PTY replies and X events.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const Renderer = @import("Renderer.zig");
const Theme = @import("Theme.zig");
const check = common.check;
const Session = @This();
pub const term = "xterm-256color";

pub const clipboard_limit = 4 * 1024 * 1024;
const queue_limit = 8 * 1024 * 1024; // A full Base64 reply and room for regular input.
pub const Clipboard = struct {
    ctx: *anyopaque,
    write: *const fn (*anyopaque, []const u8) void,
    read: *const fn (*anyopaque, bool) void,
};

clipboard: ?Clipboard = null,
osc: [6]u8 = undefined,
osc_len: ?usize = null,
vt: c.GhosttyTerminal = null,
grid: c.GhosttySizeReportSize = .{},
queue: std.ArrayList(u8) = .empty,
head: usize = 0,
dirty: bool = true,
hold_until: i64 = 0,
next_frame: i64 = 0,
animation: ?i64 = null,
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
    // Clipboard reads on Wayland and X11 finish asynchronously. The VT
    // library's read callback requires a synchronous reply, so use its
    // parser boundaries to recognize only 52;c;? and 52;;? across reads.
    var rest = data;
    while (rest.len != 0) {
        var stop = c.GhosttyTerminalWriteStop{ .size = @sizeOf(c.GhosttyTerminalWriteStop) };
        const start = c.GHOSTTY_TERMINAL_BOUNDARY_OSC_START;
        const end = c.GHOSTTY_TERMINAL_BOUNDARY_OSC_END;
        const rc = c.ghostty_terminal_vt_write_until(s.vt, rest.ptr, rest.len, start | end, &stop);
        if (rc != c.GHOSTTY_NO_VALUE) check(rc);
        const part = rest[0..stop.consumed];
        rest = rest[stop.consumed..];
        if (stop.reached & start != 0) {
            s.osc_len = 0;
        } else if (s.osc_len) |n| {
            const ended = stop.reached & end != 0;
            const bytes = part[0 .. part.len - @as(usize, @intFromBool(ended))];
            s.osc_len = null;
            if (bytes.len > s.osc.len - n) continue;
            @memcpy(s.osc[n..][0..bytes.len], bytes);
            const query = s.osc[0 .. n + bytes.len];
            if (!ended) {
                s.osc_len = query.len;
            } else if (part[part.len - 1] == 7 or part[part.len - 1] == 27) {
                if (std.mem.eql(u8, query, "52;c;?") or std.mem.eql(u8, query, "52;;?")) {
                    if (s.clipboard) |cb| cb.read(cb.ctx, part[part.len - 1] == 27);
                }
            }
        }
    }
    s.dirty = true;
    if (s.replies != 0) {
        if (now() <= s.interactive_until) s.urgent = true else s.replies = 0;
    }
}

pub fn needsFrame(s: *const Session) bool {
    return s.dirty or s.animation != null;
}

pub fn deadline(s: *const Session) i64 {
    if (!s.dirty) if (s.animation) |due| return @max(due, s.next_frame, s.hold_until);
    return if (s.urgent) s.hold_until else @max(s.next_frame, s.hold_until);
}

pub fn beginFrame(s: *Session, timestamp: i64, fps: u32) void {
    var graphics: c.GhosttyKittyGraphics = null;
    var next: u64 = 0;
    s.animation = null;
    if (c.ghostty_terminal_get(s.vt, c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, @ptrCast(&graphics)) == c.GHOSTTY_SUCCESS and
        c.ghostty_kitty_graphics_animation_tick(graphics, @intCast(@divTrunc(timestamp, 1000)), &next) == c.GHOSTTY_SUCCESS)
    {
        // Bound the sleep to the range accepted by poll, including very long frame delays.
        s.animation = @intCast(@min(next *| 1000, @as(u64, @intCast(timestamp)) + 2_000_000_000_000));
    }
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
    if (data.len > queue_limit - rest.len) {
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

fn clipboardWrite(_: c.GhosttyTerminal, ctx: ?*anyopaque, request: [*c]const c.GhosttyClipboardWrite) callconv(.c) void {
    const cb = fromContext(ctx).clipboard orelse return;
    const req = request.*;
    if (req.location != c.GHOSTTY_CLIPBOARD_LOCATION_STANDARD) return;
    if (req.contents_len == 0) {
        cb.write(cb.ctx, "");
    } else {
        if (req.contents_len != 1) return;
        const content = req.contents[0];
        if (!std.mem.eql(u8, content.mime.ptr[0..content.mime.len], "text/plain")) return;
        if (content.data.len > clipboard_limit) return;
        cb.write(cb.ctx, content.data.ptr[0..content.data.len]);
    }
    req.reply.?(request, &.{ .size = @sizeOf(c.GhosttyClipboardWriteReply), .result = c.GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS });
}

pub fn clipboardReply(s: *Session, text: []const u8, st: bool) void {
    if (text.len > clipboard_limit) return;
    const prefix = "\x1b]52;c;";
    const suffix: []const u8 = if (st) "\x1b\\" else "\x07";
    const encoder = std.base64.standard.Encoder;
    const size = encoder.calcSize(text.len);
    const total = prefix.len + size + suffix.len;
    if (total > queue_limit - s.pending().len) return;
    const frame = common.alloc(u8, total);
    defer common.allocator.free(frame);
    @memcpy(frame[0..prefix.len], prefix);
    _ = encoder.encode(frame[prefix.len..][0..size], text);
    @memcpy(frame[prefix.len + size ..], suffix);
    s.enqueue(frame);
}

fn reportSize(_: c.GhosttyTerminal, ctx: ?*anyopaque, out: [*c]c.GhosttySizeReportSize) callconv(.c) bool {
    out.* = fromContext(ctx).grid;
    return true;
}

// Advertise horizontal scrolling, colour and OSC 52 to tmux.
fn deviceAttributes(_: c.GhosttyTerminal, _: ?*anyopaque, out: [*c]c.GhosttyDeviceAttributes) callconv(.c) bool {
    out.* = std.mem.zeroes(c.GhosttyDeviceAttributes);
    out.*.primary.conformance_level = 62;
    out.*.primary.features[0] = 21;
    out.*.primary.features[1] = 22;
    out.*.primary.features[2] = 52;
    out.*.primary.num_features = 3;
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
    @import("Kitty.zig").enable(s.vt);
    check(c.ghostty_terminal_set(s.vt, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @ptrCast(&reply)));
    check(c.ghostty_terminal_set(s.vt, c.GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, @ptrCast(&clipboardWrite)));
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
