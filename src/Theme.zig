//! Default colors for OLED screens: accents halfway between zenbones_dark and
//! its Seoul256 variant, seoulbones_dark, on pure black, so background pixels
//! stay off.
//! https://github.com/zenbones-theme/zenbones.nvim
const c = @import("c");
const check = @import("common.zig").check;

pub const background = 0x000000;
pub const foreground = 0xc9c4ba;
const cursor = 0xc4cacf;

// The grays are not blended. White matches the foreground. Bright black and
// bright white are brighter than in zenbones, to stay legible on pure black.
const ansi = [16]u24{
    0x000000, 0xe17b90, 0x8dac81, 0xdbaf80, 0x7cabcf, 0xac90b6, 0x6bb1b6, 0xc9c4ba,
    0x7e756f, 0xea8ea0, 0x8dbe7d, 0xebb98d, 0x82bae2, 0xc19dce, 0x68c1c6, 0xe4e2de,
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
