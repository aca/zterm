const std = @import("std");
const c = @import("c");

pub const allocator = std.heap.c_allocator;

pub fn alloc(comptime T: type, n: usize) []T {
    return allocator.alloc(T, n) catch fatal("out of memory");
}

pub fn fatal(message: [:0]const u8) noreturn {
    _ = c.write(2, "zterm: ", 6);
    _ = c.write(2, message.ptr, message.len);
    _ = c.write(2, "\n", 1);
    c.exit(1);
}

pub inline fn check(result: c.GhosttyResult) void {
    if (result != c.GHOSTTY_SUCCESS) {
        _ = c.dprintf(2, "zterm: libghostty-vt error %d\n", result);
        c.exit(1);
    }
}

pub fn env(name: [*:0]const u8) ?[:0]const u8 {
    const s = c.getenv(name);
    return if (s != null) std.mem.span(s) else null;
}

pub const Rect = struct {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
};

pub const Cell = struct {
    cp: u32 = 0,
    fg: u32 = 0,
    bg: u32 = 0,
    line: u32 = 0,
    flags: u16 = 0,
    width: u8 = 1,
    cursor: u8 = 0,
};
