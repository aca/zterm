//! Single-threaded Wayland client. No worker thread, idle timer or redraw loop.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const Input = @import("WlInput.zig");
const View = @import("WlView.zig");
const Session = @import("Session.zig");
const Renderer = @import("Renderer.zig");
const Pty = @import("Pty.zig");

fn run(v: *View, r: *Renderer, s: *Session, in: *Input, pty: *Pty, fps: u32) void {
    const display_fd = c.wl_display_get_fd(v.display);
    const clip = &in.clip;
    while (true) {
        if (c.wl_display_dispatch_pending(v.display) < 0 or v.quit) return;
        const now = Session.now();
        var wake = in.repeat(now);
        if (v.resize(r)) {
            in.controls.cancelPointer();
            s.resize(r);
            pty.resize(s.grid);
        }
        if (!pty.flush(s)) return;
        // Pace bulk output with compositor frame callbacks. An input echo
        // can be submitted before the callback if a free buffer is available.
        if (s.needsFrame() and (s.urgent or v.frame == null) and v.available()) {
            const deadline = s.deadline();
            if (now >= deadline) {
                s.beginFrame(now, fps);
                v.present(r, s.vt);
                in.text.update();
                if (s.animation != null and v.frame == null) wake = @min(wake, s.deadline());
            } else wake = @min(wake, deadline);
        }
        var fds = [_]c.struct_pollfd{
            .{ .fd = display_fd, .events = c.POLLIN },
            .{ .fd = pty.fd, .events = if (s.pending().len == 0) c.POLLIN else c.POLLIN | c.POLLOUT },
            .{ .fd = Pty.childFd(), .events = c.POLLIN },
            .{ .fd = clip.read_fd, .events = c.POLLIN },
            .{ .fd = clip.write_fd, .events = c.POLLOUT },
        };
        // This thread owns the only event queue. Pair every successful
        // prepare_read with either read_events or cancel_read.
        if (c.wl_display_prepare_read(v.display) != 0) continue;
        if (c.wl_display_flush(v.display) < 0) {
            if (std.c._errno().* != c.EAGAIN) {
                c.wl_display_cancel_read(v.display);
                return;
            }
            fds[0].events |= c.POLLOUT;
        }
        const timeout: c_int = if (wake == std.math.maxInt(i64)) -1 else @intCast(@divTrunc(@max(0, wake - Session.now()) + 999, 1000));
        const result = c.poll(&fds, fds.len, timeout);
        if (result > 0 and fds[0].revents & c.POLLIN != 0) {
            if (c.wl_display_read_events(v.display) < 0) return;
        } else {
            const err = std.c._errno().*;
            c.wl_display_cancel_read(v.display);
            if (result < 0 and err != c.EINTR) common.fatal("poll failed");
            if (result <= 0) continue;
        }
        if (fds[0].revents & (c.POLLHUP | c.POLLERR | c.POLLNVAL) != 0) return;
        if (fds[2].revents != 0 and pty.childExited()) return;
        if (fds[3].revents != 0) clip.read();
        if (fds[4].revents != 0) clip.write();
        if (fds[0].revents & c.POLLIN != 0) {
            if (c.wl_display_dispatch_pending(v.display) < 0 or v.quit or !pty.flush(s)) return;
        }
        if (fds[1].revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0 and !pty.read(s)) return;
    }
}

export fn main(argc: c_int, argv: [*:null]?[*:0]u8) c_int {
    var r: Renderer = .{};
    const opts = @import("options.zig").parse(argc, argv, &r) orelse return 0;
    defer r.deinit();
    var v: View = .{};
    v.open(&r);
    defer v.close();
    var s: Session = .{};
    s.init(&r);
    defer s.deinit();
    var pty = Pty.spawn(s.grid, opts.command, c.wl_display_get_fd(v.display));
    _ = c.signal(c.SIGPIPE, c.SIG_IGN);
    var in: Input = .{};
    in.init(&v, &r, &s);
    defer in.deinit();
    run(&v, &r, &s, &in, &pty, opts.fps);
    return pty.close();
}
