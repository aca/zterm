//! Default colors for OLED screens: the muted accents of zenbones_dark on pure
//! black, so background pixels stay off.
//! https://github.com/zenbones-theme/zenbones.nvim
const c = @import("c");
const check = @import("common.zig").check;

pub const background = 0x000000;
pub const foreground = 0xb4bdc3;
const cursor = 0xc4cacf;

// Bright black and bright white differ from zenbones. Its bright black is
// unreadable on pure black, and its bright white is dimmer than its white.
const ansi = [16]u24{
    0x000000, 0xde6e7c, 0x819b69, 0xb77e64, 0x6099c0, 0xb279a7, 0x66a5ad, 0xb4bdc3,
    0x7e756f, 0xe8838f, 0x8bae68, 0xd68c67, 0x61abda, 0xcf86c1, 0x65b8c1, 0xdce2e6,
};

fn rgb(value: u24) c.GhosttyColorRgb {
    return .{ .r = @intCast(value >> 16), .g = @intCast(value >> 8 & 0xff), .b = @intCast(value & 0xff) };
}

pub fn apply(vt: c.GhosttyTerminal) void {
    // Keep the standard color cube and gray ramp that programs rely on.
    var palette: [256]c.GhosttyColorRgb = undefined;
    c.ghostty_color_palette_default(&palette);
    for (ansi, palette[0..ansi.len]) |value, *entry| entry.* = rgb(value);
    check(c.ghostty_terminal_set(vt, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &palette));
    check(c.ghostty_terminal_set(vt, c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &rgb(background)));
    check(c.ghostty_terminal_set(vt, c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &rgb(foreground)));
    check(c.ghostty_terminal_set(vt, c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &rgb(cursor)));
}
