//! Native xdg-shell window. Keep the most recent image until wl_buffer.release.
//! Allocate a second buffer only if a new frame arrives while it is in use.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const fatal = common.fatal;
const Renderer = @import("Renderer.zig");
const View = @This();
const Data = ?*anyopaque;
const Surface = ?*c.struct_wl_surface;

const Buffer = struct {
    handle: ?*c.struct_wl_buffer = null,
    pixels: []u32 = &.{},
    busy: bool = false,

    fn init(b: *Buffer, shm: ?*c.struct_wl_shm, width: usize, height: usize) void {
        const bytes: i32 = @intCast(width * height * 4);
        const fd = c.memfd_create("zterm", c.MFD_CLOEXEC);
        if (fd < 0) fatal("memfd_create failed");
        defer _ = c.close(fd);
        if (c.ftruncate(fd, bytes) < 0) fatal("ftruncate failed");
        const ptr = c.mmap(null, @intCast(bytes), c.PROT_WRITE | c.PROT_READ, c.MAP_SHARED, fd, 0);
        if (ptr == c.MAP_FAILED or ptr == null) fatal("mmap failed");
        b.pixels = @as([*]u32, @ptrCast(@alignCast(ptr.?)))[0 .. width * height];
        const pool = c.wl_shm_create_pool(shm, fd, bytes) orelse fatal("wl_shm_create_pool failed");
        defer c.wl_shm_pool_destroy(pool);
        b.handle = c.wl_shm_pool_create_buffer(pool, 0, @intCast(width), @intCast(height), @intCast(width * 4), c.WL_SHM_FORMAT_XRGB8888) orelse fatal("wl_shm_pool_create_buffer failed");
        _ = c.wl_buffer_add_listener(b.handle, &buffer_listener, b);
    }

    fn deinit(b: *Buffer) void {
        if (b.handle) |handle| {
            c.wl_buffer_destroy(handle);
            _ = c.munmap(b.pixels.ptr, b.pixels.len * 4);
        }
        b.* = .{};
    }

    fn release(data: Data, _: ?*c.struct_wl_buffer) callconv(.c) void {
        const b: *Buffer = @ptrCast(@alignCast(data.?));
        b.busy = false;
    }

    const buffer_listener = c.struct_wl_buffer_listener{ .release = release };
};

display: ?*c.struct_wl_display = null,
registry: ?*c.struct_wl_registry = null,
compositor: ?*c.struct_wl_compositor = null,
shm: ?*c.struct_wl_shm = null,
seat: ?*c.struct_wl_seat = null,
seat_id: ?u32 = null,
clipboard: ?*c.struct_wl_data_device_manager = null,
data_control: ?*c.struct_ext_data_control_manager_v1 = null,
ime: ?*c.struct_zwp_text_input_manager_v3 = null,
wm: ?*c.struct_xdg_wm_base = null,
surface: Surface = null,
xdg: ?*c.struct_xdg_surface = null,
top: ?*c.struct_xdg_toplevel = null,
frame: ?*c.struct_wl_callback = null,
configured: bool = false,
quit: bool = false,
requested_w: usize = 0,
requested_h: usize = 0,
requested_scale: usize = 1,
width: usize = 0,
height: usize = 0,
scale: usize = 1,
px: u32 = 0,
buffers: [2]Buffer = .{ .{}, .{} },
front: u1 = 0,
changes: [256]common.Rect = undefined,
count: usize = 0,

fn from(data: Data) *View {
    return @ptrCast(@alignCast(data.?));
}

fn global(data: Data, registry: ?*c.struct_wl_registry, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
    const v = from(data);
    // Bind the seat only once the input listeners can consume its initial capabilities.
    if (v.seat_id == null and version >= 4 and std.mem.eql(u8, std.mem.span(interface), "wl_seat"))
        v.seat_id = name;
    inline for (.{
        .{ &v.compositor, &c.wl_compositor_interface, 4, 6 },
        .{ &v.shm, &c.wl_shm_interface, 1, 1 },
        .{ &v.wm, &c.xdg_wm_base_interface, 1, 1 },
        .{ &v.data_control, &c.ext_data_control_manager_v1_interface, 1, 1 },
        .{ &v.clipboard, &c.wl_data_device_manager_interface, 1, 1 },
        .{ &v.ime, &c.zwp_text_input_manager_v3_interface, 1, 1 },
    }) |binding| {
        const dest, const desc, const min, const max = binding;
        if (dest.* == null and version >= min and std.mem.eql(u8, std.mem.span(interface), std.mem.span(desc.name))) {
            dest.* = @ptrCast(c.wl_registry_bind(registry, name, desc, @min(version, max)));
            return;
        }
    }
}

fn removed(_: Data, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}
fn ping(_: Data, wm: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(wm, serial);
}
fn preferredScale(data: Data, _: Surface, factor: i32) callconv(.c) void {
    from(data).requested_scale = @intCast(std.math.clamp(factor, 1, 4));
}
fn output(_: Data, _: Surface, _: ?*c.struct_wl_output) callconv(.c) void {}
fn transform(_: Data, _: Surface, _: u32) callconv(.c) void {}
fn configure(data: Data, _: ?*c.struct_xdg_toplevel, w: i32, h: i32, _: [*c]c.struct_wl_array) callconv(.c) void {
    const v = from(data);
    if (w > 0) v.requested_w = @intCast(w);
    if (h > 0) v.requested_h = @intCast(h);
}
fn ack(data: Data, xdg: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
    c.xdg_surface_ack_configure(xdg, serial);
    from(data).configured = true;
}
fn closeWindow(data: Data, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
    from(data).quit = true;
}
fn done(data: Data, cb: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
    c.wl_callback_destroy(cb);
    from(data).frame = null;
}
const registry_listener = c.struct_wl_registry_listener{ .global = global, .global_remove = removed };
const wm_listener = c.struct_xdg_wm_base_listener{ .ping = ping };
const xdg_listener = c.struct_xdg_surface_listener{ .configure = ack };
const top_listener = c.struct_xdg_toplevel_listener{ .configure = configure, .close = closeWindow };
const frame_listener = c.struct_wl_callback_listener{ .done = done };
const surface_listener = c.struct_wl_surface_listener{ .enter = output, .leave = output, .preferred_buffer_scale = preferredScale, .preferred_buffer_transform = transform };

pub fn open(v: *View, r: *Renderer) void {
    v.display = c.wl_display_connect(null) orelse fatal("cannot connect to Wayland");
    v.registry = c.wl_display_get_registry(v.display) orelse fatal("no Wayland registry");
    _ = c.wl_registry_add_listener(v.registry, &registry_listener, v);
    if (c.wl_display_roundtrip(v.display) < 0 or v.compositor == null or v.wm == null or v.shm == null or v.seat_id == null)
        fatal("requires wl_compositor v4, wl_seat v4, wl_shm and xdg-shell");
    _ = c.xdg_wm_base_add_listener(v.wm, &wm_listener, v);
    v.surface = c.wl_compositor_create_surface(v.compositor) orelse fatal("cannot create surface");
    _ = c.wl_surface_add_listener(v.surface, &surface_listener, v);
    v.xdg = c.xdg_wm_base_get_xdg_surface(v.wm, v.surface) orelse fatal("cannot create xdg surface");
    _ = c.xdg_surface_add_listener(v.xdg, &xdg_listener, v);
    v.top = c.xdg_surface_get_toplevel(v.xdg) orelse fatal("cannot create toplevel");
    _ = c.xdg_toplevel_add_listener(v.top, &top_listener, v);
    c.xdg_toplevel_set_app_id(v.top, "zterm");
    c.xdg_toplevel_set_title(v.top, "zterm");
    c.xdg_toplevel_set_min_size(v.top, @intCast(r.font.cw), @intCast(r.font.ch));
    v.px = r.font.px;
    v.requested_w = r.font.cw * 96;
    v.requested_h = r.font.ch * 28;
    c.wl_surface_commit(v.surface);
    while (!v.configured and !v.quit) {
        if (c.wl_display_dispatch(v.display) < 0) fatal("Wayland configure failed");
    }
    _ = v.resize(r);
    v.seat = @ptrCast(c.wl_registry_bind(v.registry, v.seat_id.?, &c.wl_seat_interface, 4) orelse fatal("cannot bind Wayland seat"));
}

pub fn close(v: *View) void {
    for (&v.buffers) |*b| b.deinit();
    if (v.frame) |cb| c.wl_callback_destroy(cb);
    c.xdg_toplevel_destroy(v.top);
    c.xdg_surface_destroy(v.xdg);
    c.wl_surface_destroy(v.surface);
    c.xdg_wm_base_destroy(v.wm);
    if (v.ime) |ime| c.zwp_text_input_manager_v3_destroy(ime);
    if (v.data_control) |manager| c.ext_data_control_manager_v1_destroy(manager);
    if (v.clipboard) |clip| c.wl_data_device_manager_destroy(clip);
    c.wl_seat_destroy(v.seat);
    c.wl_shm_destroy(v.shm);
    c.wl_compositor_destroy(v.compositor);
    c.wl_registry_destroy(v.registry);
    c.wl_display_disconnect(v.display);
}

pub fn resize(v: *View, r: *Renderer) bool {
    const scale = v.requested_scale;
    const scale_changed = v.scale != scale;
    if (scale_changed) {
        v.scale = scale;
        c.wl_surface_set_buffer_scale(v.surface, @intCast(scale));
    }
    const metrics_changed = r.font.setSize(v.px * @as(u32, @intCast(scale))) or scale_changed;
    const min_w = (r.font.cw + scale - 1) / scale;
    const min_h = (r.font.ch + scale - 1) / scale;
    if (metrics_changed) c.xdg_toplevel_set_min_size(v.top, @intCast(min_w), @intCast(min_h));
    const w = @max(v.requested_w, min_w) * scale;
    const h = @max(v.requested_h, min_h) * scale;
    if (v.width != w or v.height != h) {
        if (w > 65535 or h > 65535 or w * h > 0x1fffffff) fatal("Wayland surface too large");
        for (&v.buffers) |*b| b.deinit();
        v.width = w;
        v.height = h;
    } else if (!metrics_changed) return false;
    v.count = 0;
    r.resize(w / r.font.cw, h / r.font.ch);
    return true;
}

pub fn available(v: *const View) bool {
    return !v.buffers[0].busy or !v.buffers[1].busy;
}

pub fn present(v: *View, r: *Renderer, vt: c.GhosttyTerminal) void {
    const old = &v.buffers[v.front];
    if (old.busy) v.front ^= 1;
    const b = &v.buffers[v.front];
    if (b.handle == null) b.init(v.shm, v.width, v.height);
    if (b != old) {
        // The compositor can still read the front image. Copy only the parts
        // that have changed since the back buffer was last used.
        for (v.changes[0..v.count]) |rect| {
            for (rect.y..rect.y + rect.h) |y| {
                const start = y * v.width + rect.x;
                @memcpy(b.pixels[start..][0..rect.w], old.pixels[start..][0..rect.w]);
            }
        }
        v.count = 0;
    }
    r.render(vt, b.pixels, v.width);
    if (r.count == 0) return;
    c.wl_surface_attach(v.surface, b.handle, 0, 0);
    for (r.damage[0..r.count]) |rect| {
        c.wl_surface_damage_buffer(v.surface, @intCast(rect.x), @intCast(rect.y), @intCast(rect.w), @intCast(rect.h));
        if (v.count != 0 and v.changes[0].w == v.width and v.changes[0].h == v.height) continue;
        if (v.count == v.changes.len) {
            v.changes[0] = .{ .x = 0, .y = 0, .w = v.width, .h = v.height };
            v.count = 1;
        } else {
            v.changes[v.count] = rect;
            v.count += 1;
        }
    }
    if (v.frame == null) {
        v.frame = c.wl_surface_frame(v.surface) orelse fatal("frame request failed");
        _ = c.wl_callback_add_listener(v.frame, &frame_listener, v);
    }
    b.busy = true;
    c.wl_surface_commit(v.surface);
}
