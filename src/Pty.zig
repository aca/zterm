//! One PTY and a self-pipe that wakes poll when the child exits.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const fatal = common.fatal;
const Session = @import("Session.zig");
const Pty = @This();
const mac = @hasDecl(c, "ZTERM_MAC");

fd: c_int,
pid: c.pid_t,
status: ?c_int = null,
var wakeup: [2]c_int = undefined;

pub fn childFd() c_int {
    return wakeup[0];
}

fn onChild(_: c_int) callconv(.c) void {
    const err = std.c._errno();
    const saved = err.*;
    _ = c.write(wakeup[1], "!", 1);
    err.* = saved;
}

// Each window owns its own PTY. Launch the same binary without replaying
// the original command, even if zterm was started outside PATH.
pub fn newWindow() void {
    launch("/proc/self/exe", "zterm", null);
}

extern fn zterm_open_url(uri: [*:0]const u8) void;

pub fn openLink(uri: [:0]const u8) void {
    if (mac) return zterm_open_url(uri.ptr);
    const opener = if (@import("builtin").target.abi.isAndroid()) "termux-open-url" else "xdg-open";
    launch(opener, opener, uri.ptr);
}

fn launch(program: [*:0]const u8, name: [*:0]const u8, arg: ?[*:0]const u8) void {
    const pid = c.fork();
    if (pid < 0) return c.perror("zterm: fork");
    if (pid != 0) return;
    _ = c.signal(c.SIGPIPE, null);
    _ = c.setsid();
    _ = c.execlp(program, name, arg, @as(?[*:0]const u8, null));
    c.perror(program);
    c._exit(127);
}

// SIGCHLD also fires for other windows and URL openers. Reap all pending children
// but only end this session when its own PTY child has exited.
pub fn childExited(p: *Pty) bool {
    var buf: [128]u8 = undefined;
    while (c.read(wakeup[0], &buf, buf.len) > 0) {}
    while (true) {
        var status: c_int = 0;
        const pid = c.waitpid(-1, &status, c.WNOHANG);
        if (pid < 0 and std.c._errno().* == c.EINTR) continue;
        if (pid <= 0) return false;
        if (pid == p.pid) {
            p.status = status;
            return true;
        }
    }
}

fn nonblock(fd: c_int) void {
    const flags = c.fcntl(fd, c.F_GETFL);
    if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0 or
        c.fcntl(fd, c.F_SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) fatal("cannot configure file descriptor");
}

fn geometry(grid: c.GhosttySizeReportSize) c.struct_winsize {
    return .{
        .ws_row = grid.rows,
        .ws_col = grid.columns,
        .ws_xpixel = @intCast(grid.columns * grid.cell_width),
        .ws_ypixel = @intCast(grid.rows * grid.cell_height),
    };
}

fn exec(cmd: [*:null]?[*:0]u8, display_fd: c_int) noreturn {
    _ = c.signal(c.SIGCHLD, null);
    if (display_fd >= 0) _ = c.close(display_fd);
    _ = c.setenv("TERM", Session.term, 1);
    _ = c.setenv("COLORTERM", "truecolor", 1);
    _ = c.unsetenv("COLUMNS");
    _ = c.unsetenv("LINES");
    if (cmd[0]) |program| {
        _ = c.execvp(program, @ptrCast(cmd));
        c.perror(program);
    } else {
        const end: ?[*:0]const u8 = null;
        const env_shell: [:0]const u8 = common.env("SHELL") orelse "";
        const shell = if (env_shell.len > 0) env_shell.ptr else "sh";
        _ = c.execlp(shell, shell, end);
        c.perror(shell);
    }
    c._exit(127);
}

pub fn spawn(grid: c.GhosttySizeReportSize, cmd: [*:null]?[*:0]u8, display_fd: c_int) Pty {
    if (c.pipe(&wakeup) != 0) fatal("pipe failed");
    for (wakeup) |fd| nonblock(fd);
    var action = c.struct_sigaction{ .sa_flags = c.SA_NOCLDSTOP };
    if (@hasField(c.struct_sigaction, "__sigaction_u")) {
        action.__sigaction_u = .{ .__sa_handler = onChild };
    } else if (@hasField(c.struct_sigaction, "__sigaction_handler")) {
        action.__sigaction_handler = .{ .sa_handler = onChild };
    } else {
        action.unnamed_0 = .{ .sa_handler = onChild };
    }
    _ = c.sigemptyset(&action.sa_mask);
    if (c.sigaction(c.SIGCHLD, &action, null) != 0) fatal("sigaction failed");
    var ws = geometry(grid);
    var fd: c_int = undefined;
    const pid = c.forkpty(&fd, null, null, &ws);
    if (pid < 0) fatal("forkpty failed");
    if (pid == 0) exec(cmd, display_fd);
    nonblock(fd);
    return .{ .fd = fd, .pid = pid };
}

pub fn resize(p: Pty, grid: c.GhosttySizeReportSize) void {
    var ws = geometry(grid);
    if (c.ioctl(p.fd, c.TIOCSWINSZ, &ws) < 0) c.perror("zterm: TIOCSWINSZ");
}

pub fn close(p: Pty) c_int {
    _ = c.close(p.fd);
    var status: c_int = p.status orelse 0;
    const result = if (p.status != null) p.pid else c.waitpid(p.pid, &status, c.WNOHANG);
    if (result == 0) _ = c.kill(p.pid, c.SIGHUP);
    _ = c.signal(c.SIGCHLD, null);
    for (wakeup) |fd| _ = c.close(fd);
    return if (result == p.pid and c.WIFEXITED(status)) c.WEXITSTATUS(status) else 0;
}

fn retry() bool {
    const err = std.c._errno().*;
    return err == c.EAGAIN or err == c.EINTR;
}

pub fn flush(p: Pty, s: *Session) bool {
    const data = s.pending();
    if (data.len == 0) return true;
    const n = c.write(p.fd, data.ptr, data.len);
    if (n < 0) return retry();
    s.consumed(@intCast(n));
    return true;
}

// Darwin PTYs often drain in 1 KiB chunks. A writer refilling the queue
// can leave a short gap between chunks. Sleep through that gap instead
// of returning through AppKit for every chunk of a bulk transfer.
fn moreOutput(p: Pty, deadline: i64) bool {
    if (p.fd >= c.FD_SETSIZE) return false;
    const remaining = deadline - Session.now();
    if (remaining <= 0) return false;
    var ready: c.fd_set = .{};
    c.FD_SET(p.fd, &ready);
    const timeout: c.struct_timespec = .{ .tv_nsec = @min(remaining, 50) * 1000 };
    return c.pselect(p.fd + 1, &ready, null, null, &timeout, null) > 0;
}

// Bound each batch so sustained PTY output cannot starve input.
pub fn read(p: Pty, s: *Session) bool {
    var buf: [65536]u8 = undefined;
    var total: usize = 0;
    const start = Session.now();
    const deadline = start + 500;
    // Yield once when an urgent frame becomes drawable. If it was already
    // ready on entry, presentation is blocked and we can batch more output.
    const already_ready = s.urgent and s.hold_until <= start;
    while (true) {
        const n = c.read(p.fd, &buf, buf.len);
        if (n == 0) return false;
        if (n < 0) {
            const err = std.c._errno().*;
            if (err != c.EAGAIN) return err == c.EINTR;
            if (mac and total >= 1024 and p.moreOutput(deadline)) continue;
            return true;
        }
        s.output(buf[0..@intCast(n)]);
        total += @intCast(n);
        if (s.pending().len != 0) return true;
        const now = Session.now();
        if (!already_ready and s.urgent and s.hold_until <= now) return true;
        if (total >= 131072 or now >= deadline) return true;
    }
}

pub fn wait(p: *Pty, s: *Session, display_fd: c_int, timeout: c_int) enum { ready, output, quit } {
    var fds = [_]c.struct_pollfd{
        .{ .fd = display_fd, .events = c.POLLIN },
        .{ .fd = p.fd, .events = if (s.pending().len == 0) c.POLLIN else c.POLLIN | c.POLLOUT },
        .{ .fd = wakeup[0], .events = c.POLLIN },
    };
    if (c.poll(&fds, fds.len, timeout) < 0) {
        if (std.c._errno().* == c.EINTR) return .ready;
        fatal("poll failed");
    }
    if (fds[0].revents & (c.POLLHUP | c.POLLERR | c.POLLNVAL) != 0) return .quit;
    if (fds[2].revents != 0 and p.childExited()) return .quit;
    if (fds[1].revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0)
        return if (p.read(s)) .output else .quit;
    return .ready;
}
