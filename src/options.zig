const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const Renderer = @import("Renderer.zig");

pub const min_font_size = 8;
pub const max_font_size = 64;

fn setting(name: [*:0]const u8, default: u32, min: u32, max: u32) u32 {
    const text = common.env(name) orelse return default;
    const n = std.fmt.parseInt(u32, text, 10) catch 0;
    if (n < min or n > max) {
        _ = c.dprintf(2, "zterm: %s must be between %u and %u\n", name, min, max);
        c.exit(1);
    }
    return n;
}

pub const Options = struct {
    command: [*:null]?[*:0]u8,
    fps: u32,
};

pub fn parse(argc: c_int, argv: [*:null]?[*:0]u8, r: *Renderer) ?Options {
    var command = argv + 1;
    if (argc > 1) {
        const arg = std.mem.span(argv[1].?);
        if (std.mem.eql(u8, arg, "--help")) {
            _ = c.puts("usage: zterm [--] [command [args...]]\nDefault: $SHELL, or sh if SHELL is unset or empty.");
            return null;
        }
        if (std.mem.eql(u8, arg, "--")) command += 1;
    }
    _ = c.setlocale(c.LC_CTYPE, "");
    const fps = setting("ZTERM_FPS", 60, 1, 240);
    const font: [:0]const u8 = common.env("ZTERM_FONT") orelse "IosevkaTermSlab Nerd Font,DejaVu Sans Mono";
    r.init(font.ptr, setting("ZTERM_PX", 18, min_font_size, max_font_size));
    return .{ .command = command, .fps = fps };
}
