//! X11 input, UTF-8 selections and Ghostty's terminal-aware encoders.
const std = @import("std");
const common = @import("common.zig");
const Controls = @import("Controls.zig");
const Keys = @import("Keys.zig");
const c = @import("c");
const Session = @import("Session.zig");
const View = @import("View.zig");
const Input = @This();

session: *Session,
view: *View,
controls: Controls,
shortcuts: Keys.Shortcuts = .{},
n_release: ?c.Time = null,
im: c.XIM = null,
ic: c.XIC = null,
clipboard: c.Atom = 0,
targets: c.Atom = 0,
utf8: c.Atom = 0,
paste_atom: c.Atom = 0,
osc_atom: c.Atom = 0,
incr: c.Atom = 0,
osc_copy: ?[]u8 = null,
osc_read: ?bool = null,
incremental: bool = false,
received: std.ArrayList(u8) = .empty,

pub fn init(s: *Session, v: *View) Input {
    const d = v.d;
    var in = Input{
        .session = s,
        .controls = Controls.init(s),
        .view = v,
        .clipboard = c.XInternAtom(d, "CLIPBOARD", 0),
        .targets = c.XInternAtom(d, "TARGETS", 0),
        .utf8 = c.XInternAtom(d, "UTF8_STRING", 0),
        .osc_atom = c.XInternAtom(d, "ZTERM_OSC52", 0),
        .incr = c.XInternAtom(d, "INCR", 0),
        .paste_atom = c.XInternAtom(d, "ZTERM_PASTE", 0),
    };
    _ = c.XSetLocaleModifiers("");
    in.im = c.XOpenIM(d, null, null, null);
    if (in.im != null) {
        const style: c.XIMStyle = c.XIMPreeditNothing | c.XIMStatusNothing;
        in.ic = c.XCreateIC(
            in.im,
            c.XNInputStyle,
            style,
            c.XNClientWindow,
            v.win,
            c.XNFocusWindow,
            v.win,
            @as(?*anyopaque, null),
        );
    }
    return in;
}

pub fn deinit(in: *Input) void {
    if (in.ic != null) c.XDestroyIC(in.ic);
    if (in.im != null) _ = c.XCloseIM(in.im);
    if (in.osc_copy) |text| common.allocator.free(text);
    in.received.deinit(common.allocator);
    in.controls.deinit();
}

fn modifiers(state: c_uint) c.GhosttyMods {
    var mods: c.GhosttyMods = 0;
    if (state & c.ShiftMask != 0) mods |= c.GHOSTTY_MODS_SHIFT;
    if (state & c.ControlMask != 0) mods |= c.GHOSTTY_MODS_CTRL;
    if (state & c.Mod1Mask != 0) mods |= c.GHOSTTY_MODS_ALT;
    if (state & c.Mod4Mask != 0) mods |= c.GHOSTTY_MODS_SUPER;
    if (state & c.LockMask != 0) mods |= c.GHOSTTY_MODS_CAPS_LOCK;
    if (state & c.Mod2Mask != 0) mods |= c.GHOSTTY_MODS_NUM_LOCK;
    return mods;
}

pub fn bindClipboard(in: *Input) void {
    in.session.clipboard = .{ .ctx = in, .read = oscRead, .write = oscWrite };
}

fn oscWrite(ctx: *anyopaque, text: []const u8) void {
    const in: *Input = @ptrCast(@alignCast(ctx));
    if (in.osc_copy) |old| common.allocator.free(old);
    in.osc_copy = common.allocator.dupe(u8, text) catch common.fatal("out of memory");
    _ = c.XSetSelectionOwner(in.view.d, in.clipboard, in.view.win, c.CurrentTime);
}

fn oscRead(ctx: *anyopaque, st: bool) void {
    const in: *Input = @ptrCast(@alignCast(ctx));
    const owner = c.XGetSelectionOwner(in.view.d, in.clipboard);
    if (owner == in.view.win) return in.session.clipboardReply(in.osc_copy orelse in.controls.copy, st);
    if (owner == 0) return in.session.clipboardReply("", st);
    if (in.osc_read != null) return;
    in.osc_read = st;
    _ = c.XConvertSelection(in.view.d, in.clipboard, in.utf8, in.osc_atom, in.view.win, c.CurrentTime);
}

// X11 owners can supply one property or stream INCR chunks, acknowledging
// each chunk by deleting the property. Never forward a partial clipboard.
fn oscProperty(in: *Input) void {
    const st = in.osc_read orelse return;
    const v = in.view;
    var kind: c.Atom = 0;
    var format: c_int = 0;
    var n: c_ulong = 0;
    var remaining: c_ulong = 0;
    var ptr: [*c]u8 = null;
    const rc = c.XGetWindowProperty(v.d, v.win, in.osc_atom, 0, Session.clipboard_limit / 4, 1, c.AnyPropertyType, &kind, &format, &n, &remaining, &ptr);
    defer if (ptr != null) {
        _ = c.XFree(ptr);
    };
    if (rc == c.Success and kind == in.incr and !in.incremental) {
        in.incremental = true;
        return;
    }
    if (rc == c.Success and kind == in.utf8 and format == 8 and remaining == 0 and n <= Session.clipboard_limit - in.received.items.len) {
        if (n > 0) {
            in.received.appendSlice(common.allocator, ptr[0..n]) catch common.fatal("out of memory");
            if (in.incremental) return;
        }
        in.session.clipboardReply(in.received.items, st);
    } else {
        _ = c.XDeleteProperty(v.d, v.win, in.osc_atom);
    }
    in.received.clearAndFree(common.allocator);
    in.osc_read = null;
    in.incremental = false;
}

fn requestPaste(in: *Input, source: c.Atom, time: c.Time) void {
    _ = c.XConvertSelection(in.view.d, source, in.utf8, in.paste_atom, in.view.win, time);
}

fn paste(in: *Input, e: c.XSelectionEvent) void {
    const v = in.view;
    if (e.requestor == v.win and e.property == in.osc_atom) return in.oscProperty();
    if (e.property == 0 and e.selection == in.clipboard and in.osc_read != null) {
        in.session.clipboardReply("", in.osc_read.?);
        in.osc_read = null;
    }
    if (e.property != in.paste_atom or e.requestor != v.win) return;
    var kind: c.Atom = 0;
    var format: c_int = 0;
    var n: c_ulong = 0;
    var remaining: c_ulong = 0;
    var text: [*c]u8 = null;
    const rc = c.XGetWindowProperty(v.d, v.win, e.property, 0, 262144, 1, c.AnyPropertyType, &kind, &format, &n, &remaining, &text);
    defer if (text != null) {
        _ = c.XFree(text);
    };
    if (rc != c.Success or kind != in.utf8 or format != 8 or n == 0 or remaining != 0) {
        _ = c.XDeleteProperty(v.d, v.win, e.property);
        return;
    }
    in.controls.paste(text[0..n]);
}

fn selectionRequest(in: *Input, req: c.XSelectionRequestEvent) void {
    const d = in.view.d;
    const prop = if (req.property != 0) req.property else req.target;
    var ev = c.XEvent{ .xselection = .{
        .type = c.SelectionNotify,
        .display = d,
        .requestor = req.requestor,
        .selection = req.selection,
        .target = req.target,
        .time = req.time,
    } };
    if (req.target == in.targets) {
        const types = [_]c.Atom{ in.targets, in.utf8 };
        _ = c.XChangeProperty(d, req.requestor, prop, c.XA_ATOM, 32, c.PropModeReplace, @ptrCast(&types), 2);
        ev.xselection.property = prop;
    } else if (req.target == in.utf8) {
        const text = if (req.selection == in.clipboard) in.osc_copy orelse in.controls.copy else in.controls.copy;
        // Split large properties into requests that fit the X server.
        const limit: usize = @intCast((c.XMaxRequestSize(d) - 32) * 4);
        var off: usize = 0;
        while (true) {
            const n = @min(limit, text.len - off);
            const mode: c_int = if (off == 0) c.PropModeReplace else c.PropModeAppend;
            _ = c.XChangeProperty(d, req.requestor, prop, in.utf8, 8, mode, text.ptr + off, @intCast(n));
            off += n;
            if (off == text.len) break;
        }
        ev.xselection.property = prop;
    }
    _ = c.XSendEvent(d, req.requestor, 0, 0, &ev);
}

fn copySelection(in: *Input, time: c.Time) void {
    const v = in.view;
    if (!in.controls.copySelection()) return;
    if (in.osc_copy) |old| common.allocator.free(old);
    in.osc_copy = null;
    _ = c.XSetSelectionOwner(v.d, c.XA_PRIMARY, v.win, time);
    _ = c.XSetSelectionOwner(v.d, in.clipboard, v.win, time);
}

fn keyEvent(in: *Input, ev: c.XKeyEvent) void {
    var event = ev;
    const pressed = event.type == c.KeyPress;
    var base = c.XLookupKeysym(&event, 0);
    const state = event.state;
    const mods = modifiers(state);
    // X11 repeats arrive as matching release/press timestamps, even when
    // the original press went to a different window.
    if (!pressed and base == c.XK_n) in.n_release = event.time;
    switch (in.shortcuts.handle(base, mods, pressed, &in.view.px)) {
        .new_window => {
            if (in.n_release != event.time) @import("Pty.zig").newWindow();
            return;
        },
        .consumed => return,
        .pass => {},
    }
    if (in.shortcuts.paste(base, mods, pressed)) {
        if (pressed) in.requestPaste(in.clipboard, event.time);
        return;
    }
    const shortcut = c.ControlMask | c.ShiftMask;
    if (state & shortcut == shortcut and base == c.XK_c) {
        if (pressed) in.copySelection(event.time);
        return;
    }
    if (base == c.XK_Insert and state & c.ShiftMask != 0) {
        if (pressed) in.requestPaste(c.XA_PRIMARY, event.time);
        return;
    }
    // The input method provides unmodified text, Ghostty applies Ctrl/Alt.
    event.state &= ~@as(c_uint, c.ControlMask | c.Mod1Mask);
    var text: [4096]u8 = undefined;
    var n: c_int = 0;
    var sym: c.KeySym = 0;
    if (pressed and in.ic != null) {
        var status: c_int = 0;
        n = c.Xutf8LookupString(in.ic, &event, &text, text.len, &sym, &status);
        if (status == c.XBufferOverflow or status == c.XLookupNone) return;
    } else if (pressed) n = c.XLookupString(&event, &text, text.len, &sym, null);
    if (n < 0) return;
    if (n > 0 and (text[0] < 32 or text[0] == 127)) n = 0;
    if (sym >= c.XK_KP_0 and sym <= c.XK_KP_9) base = sym;
    const action: c.GhosttyKeyAction = if (pressed) c.GHOSTTY_KEY_ACTION_PRESS else c.GHOSTTY_KEY_ACTION_RELEASE;
    in.controls.sendKey(Keys.keyFor(base), action, mods, if (base >= 32 and base < 127) @intCast(base) else 0, text[0..@intCast(n)]);
}

fn heldButton(state: c_uint) c_uint {
    if (state & c.Button1Mask != 0) return 1;
    if (state & c.Button2Mask != 0) return 2;
    if (state & c.Button3Mask != 0) return 3;
    return 0;
}

fn pointer(in: *Input, ev: *const c.XEvent) void {
    const grid = in.session.grid;
    const motion = ev.type == c.MotionNotify;
    const press = ev.type == c.ButtonPress;
    const width = grid.columns * grid.cell_width;
    const height = grid.rows * grid.cell_height;
    const x: u32 = @intCast(@min(width - 1, @max(0, if (motion) ev.xmotion.x else ev.xbutton.x)));
    const y: u32 = @intCast(@min(height - 1, @max(0, if (motion) ev.xmotion.y else ev.xbutton.y)));
    const state = if (motion) ev.xmotion.state else ev.xbutton.state;
    const button: c_uint = if (motion) heldButton(state) else ev.xbutton.button;
    if (!in.controls.tracking() or state & c.ShiftMask != 0 or in.controls.anchor != null) {
        const pos: usize = y / grid.cell_height * grid.columns + x / grid.cell_width;
        if (button == 2 and press) in.requestPaste(c.XA_PRIMARY, ev.xbutton.time);
        if (button != 1) return;
        in.controls.select(pos, press, motion);
        if (!press and !motion) in.copySelection(ev.xbutton.time);
        return;
    }
    in.controls.pointer(x, y, button, modifiers(state), motion, press);
}

pub fn handle(in: *Input, ev: *const c.XEvent) void {
    switch (ev.type) {
        c.KeyPress, c.KeyRelease => in.keyEvent(ev.xkey),
        c.PropertyNotify => {
            const evp = ev.xproperty;
            if (in.incremental and evp.atom == in.osc_atom and evp.state == c.PropertyNewValue) in.oscProperty();
        },
        c.SelectionRequest => in.selectionRequest(ev.xselectionrequest),
        c.SelectionNotify => in.paste(ev.xselection),
        c.ButtonPress, c.ButtonRelease, c.MotionNotify => in.pointer(ev),
        c.FocusIn, c.FocusOut => {
            const focused = ev.type == c.FocusIn;
            if (!focused) in.shortcuts = .{};
            if (in.ic != null) {
                if (focused) c.XSetICFocus(in.ic) else c.XUnsetICFocus(in.ic);
            }
            in.controls.focus(focused);
        },
        else => {},
    }
}
