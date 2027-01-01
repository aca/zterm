const c = @import("c");
const Input = @import("Input.zig");
const View = @import("View.zig");
const Session = @import("Session.zig");
const Renderer = @import("Renderer.zig");
const Pty = @import("Pty.zig");

fn run(v: *View, r: *Renderer, s: *Session, in: *Input, pty: *Pty, fps: u32) void {
    const display_fd = c.XConnectionNumber(v.d);
    while (true) {
        for (0..256) |_| {
            if (c.XPending(v.d) == 0) break;
            var e: c.XEvent = undefined;
            _ = c.XNextEvent(v.d, &e);
            if (c.XFilterEvent(&e, 0) != 0) continue;
            switch (v.handle(&e)) {
                .handled => {},
                .quit => return,
                .input => {
                    in.handle(&e);
                    if (e.type == c.KeyPress and !pty.flush(s)) return;
                },
            }
        }
        if (v.resize(r)) {
            in.controls.cancelPointer();
            s.resize(r);
            pty.resize(s.grid);
        }
        if (!pty.flush(s)) return;
        // No periodic wakeups: set a deadline only for a pending visible frame.
        var timeout: c_int = -1;
        if (v.mapped and !v.obscured and !v.busy and (s.needsFrame() or v.expose != null)) {
            const now = Session.now();
            const deadline = if (v.expose != null and !s.dirty) now else s.deadline();
            if (now >= deadline) {
                const render = s.needsFrame();
                s.beginFrame(now, fps);
                v.present(r, s.vt, render);
                if (s.animation != null and !v.busy)
                    timeout = @intCast(@divTrunc(@max(0, s.deadline() - Session.now()) + 999, 1000));
            } else timeout = @intCast(@divTrunc(deadline - now + 999, 1000));
        }
        if (c.XPending(v.d) != 0) timeout = 0;
        switch (pty.wait(s, display_fd, timeout)) {
            .quit => return,
            .ready => {},
            .output => v.trackMotion(s.mode(c.GHOSTTY_MODE_MOUSE_EVENT_ANY)),
        }
    }
}

export fn main(argc: c_int, argv: [*:null]?[*:0]u8) c_int {
    var r: Renderer = .{};
    const opts = @import("options.zig").parse(argc, argv, &r) orelse return 0;
    defer r.deinit();
    var v: View = .{};
    v.open(&r);
    defer v.close();
    _ = v.resize(&r);
    var s: Session = .{};
    s.init(&r);
    defer s.deinit();
    var pty = Pty.spawn(s.grid, opts.command, c.XConnectionNumber(v.d));
    var in = Input.init(&s, &v);
    defer in.deinit();
    in.bindClipboard();
    run(&v, &r, &s, &in, &pty, opts.fps);
    return pty.close();
}
