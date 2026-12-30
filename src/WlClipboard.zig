//! UTF-8 Wayland clipboard. Pipe traffic must never block the display or PTY.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const Controls = @import("Controls.zig");
const View = @import("WlView.zig");
const Clipboard = @This();
const Data = ?*anyopaque;
const Device = ?*c.struct_wl_data_device;
const Source = ?*c.struct_wl_data_source;
const Offer = ?*c.struct_wl_data_offer;
const utf8 = "text/plain;charset=utf-8";
const plain = "text/plain";
const Session = @import("Session.zig");
const limit = 1024 * 1024; // Keyboard paste.
const ControlDevice = ?*c.struct_ext_data_control_device_v1;
const ControlSource = ?*c.struct_ext_data_control_source_v1;
const ControlOffer = ?*c.struct_ext_data_control_offer_v1;

control_manager: ?*c.struct_ext_data_control_manager_v1 = null,
control: ControlDevice = null,
control_source: ControlSource = null,
serial: u32 = 0,
osc_read: ?bool = null,
osc_copy: ?[]u8 = null,

manager: ?*c.struct_wl_data_device_manager = null,
device: Device = null,
source: Source = null,
incoming: Offer = null,
selection: Offer = null,
format: ?[*:0]const u8 = null,
incoming_format: ?[*:0]const u8 = null,
controls: *Controls = undefined,
read_fd: c_int = -1,
write_fd: c_int = -1,
received: std.ArrayList(u8) = .empty,
sent: usize = 0,

fn from(data: Data) *Clipboard {
    return @ptrCast(@alignCast(data.?));
}

pub fn init(cb: *Clipboard, view: *View, controls: *Controls) void {
    cb.controls = controls;
    controls.session.clipboard = .{ .ctx = cb, .read = oscRead, .write = oscWrite };
    cb.control_manager = view.data_control;
    if (view.data_control) |manager| {
        cb.control = c.ext_data_control_manager_v1_get_data_device(manager, view.seat);
        if (cb.control) |device| _ = c.ext_data_control_device_v1_add_listener(device, &control_listener, cb);
    }
    cb.manager = view.clipboard orelse return;
    cb.device = c.wl_data_device_manager_get_data_device(cb.manager, view.seat) orelse return;
    _ = c.wl_data_device_add_listener(cb.device, &device_listener, cb);
}

fn stop(fd: *c_int) void {
    if (fd.* >= 0) _ = c.close(fd.*);
    fd.* = -1;
}

pub fn deinit(cb: *Clipboard) void {
    stop(&cb.read_fd);
    stop(&cb.write_fd);
    cb.received.deinit(common.allocator);
    if (cb.osc_copy) |text| common.allocator.free(text);
    if (cb.control_source) |src| c.ext_data_control_source_v1_destroy(src);
    if (cb.control) |device| c.ext_data_control_device_v1_destroy(device);
    if (cb.source) |src| c.wl_data_source_destroy(src);
    if (cb.incoming) |offer| c.wl_data_offer_destroy(offer);
    if (cb.selection) |offer| c.wl_data_offer_destroy(offer);
    if (cb.device) |dev| c.wl_data_device_destroy(dev);
}

pub fn copy(cb: *Clipboard, serial: u32) void {
    if (cb.device == null or !cb.controls.copySelection()) return;
    if (cb.osc_copy) |text| common.allocator.free(text);
    cb.osc_copy = null;
    cb.publish(serial);
}

fn oscWrite(ctx: *anyopaque, text: []const u8) void {
    const cb = from(ctx);
    if (cb.device == null and cb.control == null) return;
    if (cb.osc_copy) |old| common.allocator.free(old);
    cb.osc_copy = common.allocator.dupe(u8, text) catch common.fatal("out of memory");
    cb.publish(cb.serial);
}

fn publish(cb: *Clipboard, serial: u32) void {
    stop(&cb.write_fd);
    if (cb.source) |src| c.wl_data_source_destroy(src);
    cb.source = null;
    if (cb.control_source) |src| c.ext_data_control_source_v1_destroy(src);
    cb.control_source = null;
    // An OSC write can arrive without a recent keyboard or pointer event.
    // A stale wl_data_device serial can silently leave the old owner in place.
    if (cb.control != null and cb.osc_copy != null) {
        const src = c.ext_data_control_manager_v1_create_data_source(cb.control_manager) orelse return;
        cb.control_source = src;
        _ = c.ext_data_control_source_v1_add_listener(src, &control_source_listener, cb);
        c.ext_data_control_source_v1_offer(src, utf8);
        c.ext_data_control_source_v1_offer(src, plain);
        c.ext_data_control_device_v1_set_selection(cb.control, src);
        return;
    }
    cb.source = c.wl_data_device_manager_create_data_source(cb.manager);
    if (cb.source == null) return;
    _ = c.wl_data_source_add_listener(cb.source, &source_listener, cb);
    c.wl_data_source_offer(cb.source, utf8);
    c.wl_data_source_offer(cb.source, plain);
    c.wl_data_device_set_selection(cb.device, cb.source, serial);
}

fn oscRead(ctx: *anyopaque, st: bool) void {
    const cb = from(ctx);
    if (cb.source != null or cb.control_source != null) {
        cb.controls.session.clipboardReply(cb.contents(), st);
    } else if (cb.selection == null or cb.format == null) {
        cb.controls.session.clipboardReply("", st);
    } else if (cb.read_fd < 0) {
        cb.paste();
        if (cb.read_fd >= 0) cb.osc_read = st;
    }
}

fn contents(cb: *Clipboard) []const u8 {
    return cb.osc_copy orelse cb.controls.copy;
}

pub fn paste(cb: *Clipboard) void {
    const mime = cb.format orelse return;
    if (cb.selection == null or cb.read_fd >= 0) return;
    var fds: [2]c_int = undefined;
    if (c.pipe2(&fds, c.O_CLOEXEC) != 0) return;
    defer _ = c.close(fds[1]);
    if (c.fcntl(fds[0], c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) {
        _ = c.close(fds[0]);
        return;
    }
    cb.received.clearRetainingCapacity();
    cb.read_fd = fds[0];
    c.wl_data_offer_receive(cb.selection, mime, fds[1]);
}

fn retry() bool {
    const err = std.c._errno().*;
    return err == c.EINTR or err == c.EAGAIN;
}

pub fn read(cb: *Clipboard) void {
    var buf: [16384]u8 = undefined;
    const n = c.read(cb.read_fd, &buf, buf.len);
    if (n < 0 and retry()) return;
    const max: usize = if (cb.osc_read != null) Session.clipboard_limit else limit;
    if (n > 0 and cb.received.items.len + @as(usize, @intCast(n)) <= max) {
        cb.received.appendSlice(common.allocator, buf[0..@intCast(n)]) catch common.fatal("out of memory");
        return;
    }
    stop(&cb.read_fd);
    if (n == 0) {
        if (cb.osc_read) |st| cb.controls.session.clipboardReply(cb.received.items, st) else cb.controls.paste(cb.received.items);
    }
    cb.osc_read = null;
    cb.received.clearAndFree(common.allocator);
}

pub fn write(cb: *Clipboard) void {
    const rest = cb.contents()[cb.sent..];
    const n = c.write(cb.write_fd, rest.ptr, rest.len);
    if (n < 0 and retry()) return;
    if (n > 0) cb.sent += @intCast(n);
    if (n <= 0 or cb.sent == cb.contents().len) stop(&cb.write_fd);
}

fn send(data: Data, _: Source, _: [*c]const u8, fd: i32) callconv(.c) void {
    const cb = from(data);
    if (cb.write_fd >= 0 or c.fcntl(fd, c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) {
        _ = c.close(fd);
        return;
    }
    cb.sent = 0;
    cb.write_fd = fd;
    cb.write();
}
fn cancelled(data: Data, src: Source) callconv(.c) void {
    c.wl_data_source_destroy(src);
    from(data).source = null;
}
fn target(_: Data, _: Source, _: [*c]const u8) callconv(.c) void {}
fn onOffer(data: Data, _: Offer, mime: [*c]const u8) callconv(.c) void {
    const cb = from(data);
    const name = std.mem.span(mime);
    if (std.mem.eql(u8, name, utf8)) cb.incoming_format = utf8;
    if (cb.incoming_format == null and std.mem.eql(u8, name, plain)) cb.incoming_format = plain;
}
fn dataOffer(data: Data, _: Device, offer: Offer) callconv(.c) void {
    const cb = from(data);
    if (cb.incoming) |old| c.wl_data_offer_destroy(old);
    cb.incoming = offer;
    cb.incoming_format = null;
    _ = c.wl_data_offer_add_listener(offer, &offer_listener, cb);
}
fn selected(data: Data, _: Device, offer: Offer) callconv(.c) void {
    const cb = from(data);
    if (cb.selection) |old| c.wl_data_offer_destroy(old);
    cb.selection = offer;
    cb.format = if (offer != null) cb.incoming_format else null;
    if (cb.incoming == offer) cb.incoming = null;
}
fn enter(data: Data, _: Device, _: u32, _: ?*c.struct_wl_surface, _: i32, _: i32, offer: Offer) callconv(.c) void {
    if (offer != null) c.wl_data_offer_destroy(offer);
    from(data).incoming = null;
}
fn skip(_: Data, _: Device) callconv(.c) void {}
fn motion(_: Data, _: Device, _: u32, _: i32, _: i32) callconv(.c) void {}
const offer_listener = c.struct_wl_data_offer_listener{ .offer = onOffer };
const device_listener = c.struct_wl_data_device_listener{ .data_offer = dataOffer, .selection = selected, .enter = enter, .leave = skip, .motion = motion, .drop = skip };
const source_listener = c.struct_wl_data_source_listener{ .send = send, .target = target, .cancelled = cancelled };

// Only use data control to publish. Read through the focused seat's offers.
fn controlOffer(_: Data, _: ControlDevice, _: ControlOffer) callconv(.c) void {}
fn controlSelection(_: Data, _: ControlDevice, offer: ControlOffer) callconv(.c) void {
    if (offer) |o| c.ext_data_control_offer_v1_destroy(o);
}
fn controlFinished(data: Data, device: ControlDevice) callconv(.c) void {
    c.ext_data_control_device_v1_destroy(device);
    from(data).control = null;
}
fn controlSend(data: Data, _: ControlSource, mime: [*c]const u8, fd: i32) callconv(.c) void {
    send(data, null, mime, fd);
}
fn controlCancelled(data: Data, src: ControlSource) callconv(.c) void {
    c.ext_data_control_source_v1_destroy(src);
    from(data).control_source = null;
}
const control_listener = c.struct_ext_data_control_device_v1_listener{
    .data_offer = controlOffer,
    .selection = controlSelection,
    .primary_selection = controlSelection,
    .finished = controlFinished,
};
const control_source_listener = c.struct_ext_data_control_source_v1_listener{
    .send = controlSend,
    .cancelled = controlCancelled,
};
