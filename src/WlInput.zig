//! Native seat events, xkbcommon layout/compose state and compositor key repeat.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const View = @import("WlView.zig");
const Session = @import("Session.zig");
const Controls = @import("Controls.zig");
const Keys = @import("Keys.zig");
const Input = @This();
const Data = ?*anyopaque;
const Keyboard = ?*c.struct_wl_keyboard;
const Pointer = ?*c.struct_wl_pointer;
const Seat = ?*c.struct_wl_seat;
const disabled = std.math.maxInt(i64);

view: *View = undefined,
controls: Controls = undefined,
shortcuts: Keys.Shortcuts = .{},
clip: @import("WlClipboard.zig") = .{},
text: @import("WlText.zig") = .{},
keyboard: Keyboard = null,
pointer: Pointer = null,
context: ?*c.struct_xkb_context = null,
state: ?*c.struct_xkb_state = null,
compose: ?*c.struct_xkb_compose_state = null,
theme: ?*c.struct_wl_cursor_theme = null,
cursor: ?*c.struct_wl_surface = null,
mods: c.GhosttyMods = 0,
rate: i64 = 0,
delay: i64 = 0,
next: i64 = disabled,
held: u32 = 0,
x: i32 = 0,
y: i32 = 0,
button: u32 = 0,
scroll: [2]i32 = .{ 0, 0 },

pub fn init(in: *Input, v: *View, r: *@import("Renderer.zig"), s: *Session) void {
    in.view = v;
    in.controls = Controls.init(s);
    in.context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse common.fatal("xkb initialization failed");
    if (c.xkb_compose_table_new_from_locale(in.context, c.setlocale(c.LC_CTYPE, null), 0)) |table| {
        in.compose = c.xkb_compose_state_new(table, 0);
        c.xkb_compose_table_unref(table);
    }
    _ = c.wl_seat_add_listener(v.seat, &seat_listener, in);
    in.clip.init(v, &in.controls);
    in.text.init(v, r, &in.controls);
}

pub fn deinit(in: *Input) void {
    in.text.deinit();
    in.clip.deinit();
    if (in.keyboard) |kb| c.wl_keyboard_release(kb);
    if (in.pointer) |ptr| c.wl_pointer_release(ptr);
    if (in.theme) |theme| c.wl_cursor_theme_destroy(theme);
    if (in.cursor) |cursor| c.wl_surface_destroy(cursor);
    c.xkb_compose_state_unref(in.compose);
    c.xkb_state_unref(in.state);
    c.xkb_context_unref(in.context);
    in.controls.deinit();
}

fn from(data: Data) *Input {
    return @ptrCast(@alignCast(data.?));
}
fn seatName(_: Data, _: Seat, _: [*c]const u8) callconv(.c) void {}
fn capabilities(data: Data, seat: Seat, caps: u32) callconv(.c) void {
    const in = from(data);
    if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0) {
        if (in.keyboard == null) {
            in.keyboard = c.wl_seat_get_keyboard(seat);
            _ = c.wl_keyboard_add_listener(in.keyboard, &keyboard_listener, in);
        }
    } else if (in.keyboard) |kb| {
        c.wl_keyboard_release(kb);
        in.keyboard = null;
        in.next = disabled;
        in.mods = 0;
    }
    if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0) {
        if (in.pointer == null) {
            in.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(in.pointer, &pointer_listener, in);
        }
    } else if (in.pointer) |ptr| {
        c.wl_pointer_release(ptr);
        in.pointer = null;
        in.button = 0;
    }
}

fn keymap(data: Data, _: Keyboard, format: u32, fd: i32, len: u32) callconv(.c) void {
    defer _ = c.close(fd);
    const in = from(data);
    in.next = disabled;
    if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 or len < 2) return;
    const ptr = c.mmap(null, len, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
    if (ptr == c.MAP_FAILED or ptr == null) return;
    defer _ = c.munmap(ptr, len);
    const map = c.xkb_keymap_new_from_buffer(in.context, @ptrCast(ptr.?), len - 1, c.XKB_KEYMAP_FORMAT_TEXT_V1, 0) orelse return;
    defer c.xkb_keymap_unref(map);
    const state = c.xkb_state_new(map) orelse return;
    c.xkb_state_unref(in.state);
    in.state = state;
}
fn enter(data: Data, _: Keyboard, serial: u32, _: ?*c.struct_wl_surface, _: [*c]c.struct_wl_array) callconv(.c) void {
    from(data).clip.serial = serial;
    from(data).controls.focus(true);
}
fn leave(data: Data, _: Keyboard, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
    const in = from(data);
    in.shortcuts = .{};
    in.next = disabled;
    in.mods = 0;
    if (in.compose) |compose| c.xkb_compose_state_reset(compose);
    in.controls.focus(false);
}
fn modifiers(data: Data, _: Keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    const in = from(data);
    const state = in.state orelse return;
    _ = c.xkb_state_update_mask(state, depressed, latched, locked, 0, 0, group);
    in.mods = 0;
    inline for (.{
        .{ c.XKB_MOD_NAME_CTRL, c.GHOSTTY_MODS_CTRL },
        .{ c.XKB_MOD_NAME_SHIFT, c.GHOSTTY_MODS_SHIFT },
        .{ c.XKB_MOD_NAME_ALT, c.GHOSTTY_MODS_ALT },
        .{ c.XKB_MOD_NAME_LOGO, c.GHOSTTY_MODS_SUPER },
        .{ c.XKB_MOD_NAME_CAPS, c.GHOSTTY_MODS_CAPS_LOCK },
        .{ c.XKB_MOD_NAME_NUM, c.GHOSTTY_MODS_NUM_LOCK },
    }) |mod| {
        if (c.xkb_state_mod_name_is_active(state, mod[0], c.XKB_STATE_MODS_EFFECTIVE) > 0) in.mods |= mod[1];
    }
}

fn repeatInfo(data: Data, _: Keyboard, rate: i32, delay: i32) callconv(.c) void {
    const in = from(data);
    in.rate = std.math.clamp(rate, 0, 1000);
    in.delay = @as(i64, @max(0, delay)) * 1000;
    if (in.rate == 0) in.next = disabled;
}
pub fn repeat(in: *Input, now: i64) i64 {
    if (in.next <= now) {
        in.send(in.held, c.GHOSTTY_KEY_ACTION_REPEAT, 0);
        in.next = now + @divTrunc(1000000, in.rate);
    }
    return in.next;
}
fn key(data: Data, _: Keyboard, serial: u32, _: u32, code: u32, state: u32) callconv(.c) void {
    const in = from(data);
    in.clip.serial = serial;
    const kb = in.state orelse return;
    const down = state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
    const scancode = code + 8;
    if (down and in.rate > 0 and c.xkb_keymap_key_repeats(c.xkb_state_get_keymap(kb), scancode) != 0) {
        in.held = scancode;
        in.next = Session.now() + in.delay;
    } else if (!down and scancode == in.held) in.next = disabled;
    in.send(scancode, if (down) c.GHOSTTY_KEY_ACTION_PRESS else c.GHOSTTY_KEY_ACTION_RELEASE, serial);
}

fn send(in: *Input, code: u32, action: c.GhosttyKeyAction, serial: u32) void {
    const state = in.state orelse return;
    const sym = c.xkb_state_key_get_one_sym(state, code);
    var syms: [*c]const u32 = null;
    const count = c.xkb_keymap_key_get_syms_by_level(c.xkb_state_get_keymap(state), code, c.xkb_state_key_get_layout(state, code), 0, &syms);
    var base = if (count > 0) syms[0] else sym;
    if (sym >= c.XKB_KEY_KP_0 and sym <= c.XKB_KEY_KP_9) base = sym;
    const pressed = action != c.GHOSTTY_KEY_ACTION_RELEASE;
    switch (in.shortcuts.handle(base, in.mods, pressed, &in.view.px)) {
        .new_window => {
            in.next = disabled;
            if (action == c.GHOSTTY_KEY_ACTION_PRESS) @import("Pty.zig").newWindow();
            return;
        },
        .consumed => return,
        .pass => {},
    }
    const shortcut = c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_SHIFT;
    const copy = in.mods & shortcut == shortcut and base == c.XKB_KEY_c;
    const paste = in.shortcuts.paste(base, in.mods, pressed) or
        (in.mods & c.GHOSTTY_MODS_SHIFT != 0 and base == c.XKB_KEY_Insert);
    if (copy or paste) {
        if (action == c.GHOSTTY_KEY_ACTION_PRESS) {
            if (copy) in.clip.copy(serial) else in.clip.paste();
        }
        in.next = disabled;
        return;
    }
    // Resolve the keysym without applying Ctrl. Ghostty encodes Ctrl and Alt.
    var buf: [128]u8 = undefined;
    var len: c_int = 0;
    if (action != c.GHOSTTY_KEY_ACTION_RELEASE) {
        len = c.xkb_keysym_to_utf8(sym, &buf, buf.len) - 1;
        if (in.compose) |compose| {
            if (c.xkb_compose_state_feed(compose, sym) == c.XKB_COMPOSE_FEED_ACCEPTED) {
                switch (c.xkb_compose_state_get_status(compose)) {
                    c.XKB_COMPOSE_COMPOSING => return,
                    c.XKB_COMPOSE_COMPOSED => {
                        len = c.xkb_compose_state_get_utf8(compose, &buf, buf.len);
                        c.xkb_compose_state_reset(compose);
                    },
                    c.XKB_COMPOSE_CANCELLED => c.xkb_compose_state_reset(compose),
                    else => {},
                }
            }
        }
    }
    if (len <= 0 or len >= buf.len or buf[0] < 32 or buf[0] == 127) len = 0;
    in.controls.sendKey(Keys.keyFor(base), action, in.mods, c.xkb_keysym_to_utf32(base), buf[0..@intCast(len)]);
}

fn pointerEnter(data: Data, ptr: Pointer, serial: u32, _: ?*c.struct_wl_surface, x: i32, y: i32) callconv(.c) void {
    const in = from(data);
    in.x = x;
    in.y = y;
    if (in.theme == null) in.theme = c.wl_cursor_theme_load(null, 24, in.view.shm) orelse return;
    if (in.cursor == null) in.cursor = c.wl_compositor_create_surface(in.view.compositor) orelse return;
    const cursor = c.wl_cursor_theme_get_cursor(in.theme, "text") orelse c.wl_cursor_theme_get_cursor(in.theme, "xterm") orelse return;
    const image = cursor.*.images[0];
    c.wl_pointer_set_cursor(ptr, serial, in.cursor, @intCast(image.*.hotspot_x), @intCast(image.*.hotspot_y));
    c.wl_surface_attach(in.cursor, c.wl_cursor_image_get_buffer(image), 0, 0);
    c.wl_surface_damage_buffer(in.cursor, 0, 0, @intCast(image.*.width), @intCast(image.*.height));
    c.wl_surface_commit(in.cursor);
}
fn pointerLeave(data: Data, _: Pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
    from(data).scroll = .{ 0, 0 };
}
fn motion(data: Data, _: Pointer, _: u32, x: i32, y: i32) callconv(.c) void {
    const in = from(data);
    in.x = x;
    in.y = y;
    if (in.button != 0 or in.controls.session.mode(c.GHOSTTY_MODE_MOUSE_EVENT_ANY))
        in.pointerEvent(in.button, false, true, 0);
}
fn click(data: Data, _: Pointer, serial: u32, _: u32, code: u32, state: u32) callconv(.c) void {
    const in = from(data);
    const which: u32 = switch (code) {
        0x110 => 1,
        0x111 => 3,
        0x112 => 2,
        else => return,
    };
    const press = state == c.WL_POINTER_BUTTON_STATE_PRESSED;
    in.button = if (press) which else 0;
    in.clip.serial = serial;
    in.pointerEvent(which, press, false, serial);
}
fn axis(data: Data, _: Pointer, _: u32, which: u32, delta: i32) callconv(.c) void {
    const in = from(data);
    if (which > 1 or !in.controls.tracking()) return;
    const step = 10 * 256;
    const amount = &in.scroll[which];
    amount.* += std.math.clamp(delta, -32 * step, 32 * step);
    while (@abs(amount.*) >= step) {
        const up = amount.* < 0;
        in.pointerEvent(4 + 2 * which + @as(u32, @intFromBool(!up)), true, false, 0);
        amount.* += if (up) @as(i32, step) else -step;
    }
}
fn pointerEvent(in: *Input, which: u32, press: bool, moving: bool, serial: u32) void {
    const grid = in.controls.session.grid;
    const x: u32 = @intCast(@min(grid.columns * grid.cell_width - 1, @as(usize, @intCast(@max(0, in.x))) * in.view.scale / 256));
    const y: u32 = @intCast(@min(grid.rows * grid.cell_height - 1, @as(usize, @intCast(@max(0, in.y))) * in.view.scale / 256));
    if (in.controls.anchor != null or in.mods & c.GHOSTTY_MODS_SHIFT != 0 or !in.controls.tracking()) {
        if (which == 2 and press) in.clip.paste();
        if (which != 1) return;
        in.controls.select(y / grid.cell_height * grid.columns + x / grid.cell_width, press, moving);
        if (!press and !moving) in.clip.copy(serial);
    } else in.controls.pointer(x, y, which, in.mods, moving, press);
}
const seat_listener = c.struct_wl_seat_listener{ .capabilities = capabilities, .name = seatName };
const keyboard_listener = c.struct_wl_keyboard_listener{ .keymap = keymap, .enter = enter, .leave = leave, .key = key, .modifiers = modifiers, .repeat_info = repeatInfo };
const pointer_listener = c.struct_wl_pointer_listener{ .enter = pointerEnter, .leave = pointerLeave, .motion = motion, .button = click, .axis = axis };
