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
const limit = 1024 * 1024;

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
    if (cb.source) |src| c.wl_data_source_destroy(src);
    if (cb.incoming) |offer| c.wl_data_offer_destroy(offer);
    if (cb.selection) |offer| c.wl_data_offer_destroy(offer);
    if (cb.device) |dev| c.wl_data_device_destroy(dev);
}

pub fn copy(cb: *Clipboard, serial: u32) void {
    if (cb.device == null or !cb.controls.copySelection()) return;
    stop(&cb.write_fd);
    if (cb.source) |src| c.wl_data_source_destroy(src);
    cb.source = c.wl_data_device_manager_create_data_source(cb.manager);
    if (cb.source == null) return;
    _ = c.wl_data_source_add_listener(cb.source, &source_listener, cb);
    c.wl_data_source_offer(cb.source, utf8);
    c.wl_data_source_offer(cb.source, plain);
    c.wl_data_device_set_selection(cb.device, cb.source, serial);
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
    if (n > 0 and cb.received.items.len + @as(usize, @intCast(n)) <= limit) {
        cb.received.appendSlice(common.allocator, buf[0..@intCast(n)]) catch common.fatal("out of memory");
        return;
    }
    stop(&cb.read_fd);
    if (n == 0) cb.controls.paste(cb.received.items);
    cb.received.clearAndFree(common.allocator);
}

pub fn write(cb: *Clipboard) void {
    const rest = cb.controls.copy[cb.sent..];
    const n = c.write(cb.write_fd, rest.ptr, rest.len);
    if (n < 0 and retry()) return;
    if (n > 0) cb.sent += @intCast(n);
    if (n <= 0 or cb.sent == cb.controls.copy.len) stop(&cb.write_fd);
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
