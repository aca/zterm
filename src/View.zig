//! A retained CPU image and a single X11 window.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const fatal = common.fatal;
const Rect = common.Rect;
const Renderer = @import("Renderer.zig");
const View = @This();

d: *c.Display = undefined,
win: c.Window = 0,
gc: c.GC = null,
image: ?*c.XImage = null,
shm: c.XShmSegmentInfo = .{},
completion: c_int = 0,
shared: bool = false,
busy: bool = false,
bare: bool = false,
mapped: bool = false,
obscured: bool = false,
motion: bool = false,
expose: ?Rect = null,
width: usize = 0,
height: usize = 0,
px: u32 = 0,
wm_delete: c.Atom = 0,

const mask = c.PropertyChangeMask | c.KeyPressMask | c.KeyReleaseMask | c.FocusChangeMask | c.ExposureMask |
    c.StructureNotifyMask | c.VisibilityChangeMask | c.ButtonPressMask |
    c.ButtonReleaseMask | c.ButtonMotionMask;

pub fn open(v: *View, r: *const Renderer) void {
    v.px = r.font.px;
    v.d = c.XOpenDisplay(null) orelse fatal("cannot open X11 display (check DISPLAY)");
    const d = v.d;
    const s = c.XDefaultScreen(d);
    const root = c.XRootWindow(d, s);
    var name: [32]u8 = undefined;
    _ = c.snprintf(&name, name.len, "WM_S%d", s);
    v.bare = c.XGetSelectionOwner(d, c.XInternAtom(d, &name, 0)) == 0;
    v.width = @intCast(c.XDisplayWidth(d, s));
    v.height = @intCast(c.XDisplayHeight(d, s));
    if (v.bare) {
        _ = c.XSelectInput(d, root, c.StructureNotifyMask);
    } else {
        v.width = @min(v.width, r.font.cw * 96);
        v.height = @min(v.height, r.font.ch * 28);
    }
    v.win = c.XCreateSimpleWindow(d, root, 0, 0, @intCast(v.width), @intCast(v.height), 0, 0, 0);
    v.gc = c.XCreateGC(d, v.win, 0, null);
    var hint = c.XClassHint{ .res_name = @constCast("zterm"), .res_class = @constCast("ZTerm") };
    _ = c.XSetClassHint(d, v.win, &hint);
    _ = c.XStoreName(d, v.win, "zterm");
    v.wm_delete = c.XInternAtom(d, "WM_DELETE_WINDOW", 0);
    _ = c.XSetWMProtocols(d, v.win, &v.wm_delete, 1);
    _ = c.XSelectInput(d, v.win, mask);
    if (!std.mem.eql(u8, common.env("ZTERM_SHM") orelse "1", "0") and c.XShmQueryExtension(d) != 0)
        v.completion = c.XShmGetEventBase(d) + c.ShmCompletion;
    _ = c.XMapWindow(d, v.win);
}

pub fn close(v: *View) void {
    v.freeImage();
    _ = c.XFreeGC(v.d, v.gc);
    if (v.win != 0) _ = c.XDestroyWindow(v.d, v.win);
    _ = c.XCloseDisplay(v.d);
}

pub fn trackMotion(v: *View, on: bool) void {
    if (v.motion == on) return;
    v.motion = on;
    _ = c.XSelectInput(v.d, v.win, if (on) mask | c.PointerMotionMask else mask);
}

var attach_failed = false;
fn attachError(_: ?*c.Display, _: [*c]c.XErrorEvent) callconv(.c) c_int {
    attach_failed = true;
    return 0;
}

// Even if advertised, MIT-SHM can be unusable across separate IPC namespaces.
// The X error handler is process-global; this client has one X11 thread.
fn sharedImage(v: *View, s: c_int, w: c_uint, h: c_uint) ?*c.XImage {
    const d = v.d;
    const img: *c.XImage = c.XShmCreateImage(
        d,
        c.XDefaultVisual(d, s),
        @intCast(c.XDefaultDepth(d, s)),
        c.ZPixmap,
        null,
        &v.shm,
        w,
        h,
    ) orelse return null;
    var attached = false;
    defer if (!attached) {
        img.data = null;
        _ = img.f.destroy_image.?(img);
    };
    v.shm.shmid = c.shmget(c.IPC_PRIVATE, @as(usize, @intCast(img.bytes_per_line)) * h, c.IPC_CREAT | 0o600);
    if (v.shm.shmid < 0) return null;
    defer _ = c.shmctl(v.shm.shmid, c.IPC_RMID, null);
    const data = c.shmat(v.shm.shmid, null, 0) orelse return null;
    if (@intFromPtr(data) == std.math.maxInt(usize)) return null;
    v.shm.shmaddr = @ptrCast(data);
    img.data = v.shm.shmaddr;
    v.shm.readOnly = 1;
    _ = c.XSync(d, 0);
    attach_failed = false;
    const old = c.XSetErrorHandler(attachError);
    const ok = c.XShmAttach(d, &v.shm) != 0;
    _ = c.XSync(d, 0);
    _ = c.XSetErrorHandler(old);
    if (!ok or attach_failed) {
        _ = c.shmdt(data);
        return null;
    }
    attached = true;
    return img;
}

fn freeImage(v: *View) void {
    const img = v.image orelse return;
    if (v.shared) {
        _ = c.XShmDetach(v.d, &v.shm);
        _ = c.XSync(v.d, 0);
        _ = c.shmdt(v.shm.shmaddr);
        img.data = null;
    }
    _ = img.f.destroy_image.?(img);
    v.image = null;
    v.busy = false;
}

pub fn resize(v: *View, r: *Renderer) bool {
    const font_changed = r.font.setSize(v.px);
    const w = @max(v.width, r.font.cw);
    const h = @max(v.height, r.font.ch);
    if (v.image == null or v.image.?.width != w or v.image.?.height != h) {
        v.resizeImage(r, w, h);
    } else if (!font_changed) return false;
    r.resize(w / r.font.cw, h / r.font.ch);
    v.expose = null;
    return true;
}

fn resizeImage(v: *View, r: *Renderer, w: usize, h: usize) void {
    if (w > 16384 or h > 16384 or w * h > 33554432) fatal("window too large");
    v.freeImage();
    const s = c.XDefaultScreen(v.d);
    if (v.completion != 0) v.image = v.sharedImage(s, @intCast(w), @intCast(h));
    v.shared = v.image != null;
    if (!v.shared) {
        v.completion = 0;
        const img: *c.XImage = c.XCreateImage(
            v.d,
            c.XDefaultVisual(v.d, s),
            @intCast(c.XDefaultDepth(v.d, s)),
            c.ZPixmap,
            0,
            null,
            @intCast(w),
            @intCast(h),
            32,
            0,
        ) orelse fatal("cannot allocate XImage");
        img.data = @ptrCast(c.calloc(h, @intCast(img.bytes_per_line)) orelse fatal("out of memory"));
        v.image = img;
    }
    const img = v.image.?;
    if (img.bits_per_pixel != 32 or img.bytes_per_line != w * 4 or img.byte_order != c.LSBFirst or
        img.green_mask != 0xff00 or !((img.red_mask == 0xff0000 and img.blue_mask == 0xff) or
        (img.red_mask == 0xff and img.blue_mask == 0xff0000)))
        fatal("requires an X11 TrueColor visual with 32-bit RGB or BGR pixels");
    r.bgr = img.red_mask == 0xff;
}

pub fn present(v: *View, r: *Renderer, vt: c.GhosttyTerminal, dirty: bool) void {
    const img = v.image.?;
    const w: usize = @intCast(img.width);
    const h: usize = @intCast(img.height);
    r.count = 0;
    if (dirty) {
        const pixels: [*]u32 = @ptrCast(@alignCast(img.data));
        r.render(vt, pixels[0 .. w * h], w);
    }
    if (v.expose) |b| {
        v.expose = null;
        if (b.x < w and b.y < h) {
            const width = @min(w - b.x, b.w);
            const height = @min(h - b.y, b.h);
            if (width == w and height == h) r.count = 0;
            r.damage[r.count] = .{ .x = b.x, .y = b.y, .w = width, .h = height };
            r.count += 1;
        }
    }
    for (r.damage[0..r.count], 0..) |b, i| {
        const x: c_int = @intCast(b.x);
        const y: c_int = @intCast(b.y);
        if (v.shared) {
            // Only the final request needs a completion event. Do not modify
            // this image again until the server has read every rectangle.
            if (c.XShmPutImage(v.d, v.win, v.gc, img, x, y, x, y, @intCast(b.w), @intCast(b.h), @intFromBool(i + 1 == r.count)) == 0)
                fatal("XShmPutImage failed");
            v.busy = true;
        } else {
            _ = c.XPutImage(v.d, v.win, v.gc, img, x, y, x, y, @intCast(b.w), @intCast(b.h));
        }
    }
    if (r.count != 0) _ = c.XFlush(v.d);
}

fn exposed(v: *View, e: c.XExposeEvent) void {
    if (e.x < 0 or e.y < 0 or e.width <= 0 or e.height <= 0) return;
    var box = Rect{ .x = @intCast(e.x), .y = @intCast(e.y), .w = @intCast(e.width), .h = @intCast(e.height) };
    if (v.expose) |old| {
        const x = @min(box.x, old.x);
        const y = @min(box.y, old.y);
        box.w = @max(box.x + box.w, old.x + old.w) - x;
        box.h = @max(box.y + box.h, old.y + old.h) - y;
        box.x = x;
        box.y = y;
    }
    v.expose = box;
}

pub fn handle(v: *View, ev: *c.XEvent) enum { handled, input, quit } {
    if (v.shared and ev.type == v.completion) {
        const done: *c.XShmCompletionEvent = @ptrCast(ev);
        if (done.shmseg == v.shm.shmseg) v.busy = false;
        return .handled;
    }
    switch (ev.type) {
        c.ConfigureNotify => {
            const cfg = ev.xconfigure;
            if (cfg.width <= 0 or cfg.height <= 0) return .handled;
            if (cfg.window == v.win) {
                v.width = @intCast(cfg.width);
                v.height = @intCast(cfg.height);
            } else if (v.bare and cfg.window == c.XDefaultRootWindow(v.d)) {
                _ = c.XResizeWindow(v.d, v.win, @intCast(cfg.width), @intCast(cfg.height));
            }
        },
        c.MapNotify => {
            v.mapped = true;
            if (v.bare) _ = c.XSetInputFocus(v.d, v.win, c.RevertToParent, c.CurrentTime);
        },
        c.UnmapNotify => v.mapped = false,
        c.VisibilityNotify => v.obscured = ev.xvisibility.state == c.VisibilityFullyObscured,
        c.Expose => v.exposed(ev.xexpose),
        c.ClientMessage => if (ev.xclient.data.l[0] == v.wm_delete) return .quit,
        c.DestroyNotify => {
            v.win = 0;
            return .quit;
        },
        c.MappingNotify => _ = c.XRefreshKeyboardMapping(&ev.xmapping),
        else => return .input,
    }
    return .handled;
}
