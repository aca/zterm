//! X11 and xkbcommon use the same keysym namespace.
const c = @import("c");
const options = @import("options.zig");

fn symFor(comptime name: []const u8) u32 {
    return @field(c, (if (@hasDecl(c, "ZTERM_WAYLAND")) "XKB_KEY_" else "XK_") ++ name);
}

// Consume the matching release even when the modifier is released first.
pub const Shortcuts = struct {
    minus: bool = false,
    equal: bool = false,
    n: bool = false,
    v: bool = false,

    const mask = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_SHIFT | c.GHOSTTY_MODS_ALT | c.GHOSTTY_MODS_SUPER;

    pub fn paste(keys: *Shortcuts, sym: c_ulong, mods: c.GhosttyMods, pressed: bool) bool {
        if (sym != symFor("v")) return false;
        if (!pressed) {
            defer keys.v = false;
            return keys.v;
        }
        const ctrl_shift = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_SHIFT;
        keys.v = mods & mask == c.GHOSTTY_MODS_SUPER or mods & ctrl_shift == ctrl_shift;
        return keys.v;
    }

    pub fn handle(keys: *Shortcuts, sym: c_ulong, mods: c.GhosttyMods, pressed: bool, px: *u32) enum { pass, consumed, new_window } {
        const held = switch (sym) {
            symFor("minus") => &keys.minus,
            symFor("equal") => &keys.equal,
            symFor("n") => &keys.n,
            else => return .pass,
        };
        if (!pressed) {
            defer held.* = false;
            return if (held.*) .consumed else .pass;
        }
        if (sym == symFor("n")) {
            if (keys.n) return .consumed;
            if (mods & mask != c.GHOSTTY_MODS_SUPER) return .pass;
            keys.n = true;
            return .new_window;
        }
        held.* = mods & mask == c.GHOSTTY_MODS_CTRL;
        if (!held.*) return .pass;
        px.* = if (sym == symFor("minus"))
            @max(options.min_font_size, px.* - 1)
        else
            @min(options.max_font_size, px.* + 1);
        return .consumed;
    }
};

pub fn keyFor(sym: c_ulong) c.GhosttyKey {
    return switch (sym) {
        symFor("a")...symFor("z") => @intCast(c.GHOSTTY_KEY_A + (sym - symFor("a"))),
        symFor("0")...symFor("9") => @intCast(c.GHOSTTY_KEY_DIGIT_0 + (sym - symFor("0"))),
        symFor("F1")...symFor("F25") => @intCast(c.GHOSTTY_KEY_F1 + (sym - symFor("F1"))),
        symFor("KP_0")...symFor("KP_9") => @intCast(c.GHOSTTY_KEY_NUMPAD_0 + (sym - symFor("KP_0"))),
        symFor("Return") => c.GHOSTTY_KEY_ENTER,
        symFor("KP_Enter") => c.GHOSTTY_KEY_NUMPAD_ENTER,
        symFor("Escape") => c.GHOSTTY_KEY_ESCAPE,
        symFor("BackSpace") => c.GHOSTTY_KEY_BACKSPACE,
        symFor("Tab"), symFor("ISO_Left_Tab") => c.GHOSTTY_KEY_TAB,
        symFor("Up"), symFor("KP_Up") => c.GHOSTTY_KEY_ARROW_UP,
        symFor("Down"), symFor("KP_Down") => c.GHOSTTY_KEY_ARROW_DOWN,
        symFor("Right"), symFor("KP_Right") => c.GHOSTTY_KEY_ARROW_RIGHT,
        symFor("Left"), symFor("KP_Left") => c.GHOSTTY_KEY_ARROW_LEFT,
        symFor("Insert"), symFor("KP_Insert") => c.GHOSTTY_KEY_INSERT,
        symFor("Delete"), symFor("KP_Delete") => c.GHOSTTY_KEY_DELETE,
        symFor("Home"), symFor("KP_Home") => c.GHOSTTY_KEY_HOME,
        symFor("End"), symFor("KP_End") => c.GHOSTTY_KEY_END,
        symFor("Page_Up"), symFor("KP_Page_Up") => c.GHOSTTY_KEY_PAGE_UP,
        symFor("Page_Down"), symFor("KP_Page_Down") => c.GHOSTTY_KEY_PAGE_DOWN,
        symFor("space") => c.GHOSTTY_KEY_SPACE,
        symFor("grave") => c.GHOSTTY_KEY_BACKQUOTE,
        symFor("backslash") => c.GHOSTTY_KEY_BACKSLASH,
        symFor("bracketleft") => c.GHOSTTY_KEY_BRACKET_LEFT,
        symFor("bracketright") => c.GHOSTTY_KEY_BRACKET_RIGHT,
        symFor("comma") => c.GHOSTTY_KEY_COMMA,
        symFor("period") => c.GHOSTTY_KEY_PERIOD,
        symFor("apostrophe") => c.GHOSTTY_KEY_QUOTE,
        symFor("semicolon") => c.GHOSTTY_KEY_SEMICOLON,
        symFor("slash") => c.GHOSTTY_KEY_SLASH,
        symFor("minus") => c.GHOSTTY_KEY_MINUS,
        symFor("equal") => c.GHOSTTY_KEY_EQUAL,
        else => c.GHOSTTY_KEY_UNIDENTIFIED,
    };
}
