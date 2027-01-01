//! X11 input, UTF-8 selections and Ghostty's terminal-aware encoders.
const std = @import("std");
const common = @import("common.zig");
const Clip = @import("Clipboard.zig");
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
png: c.Atom = 0,
osc_copy: ?Clip.Content = null,
osc_read: ?Clip.Read = null,
osc_target: c.Atom = 0,
osc_owner: c.Window = 0,
result: Clip.Content = .{},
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
        .osc_atom = c.XInternAtom(d, "ZTERM_OSC", 0),
        .png = c.XInternAtom(d, Clip.png, 0),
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
    if (in.osc_copy) |*data| data.deinit();
    in.result.deinit();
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

fn oscWrite(ctx: *anyopaque, data: Clip.Content) bool {
    const in: *Input = @ptrCast(@alignCast(ctx));
    if (in.osc_copy) |*old| old.deinit();
    in.osc_copy = data.clone();
    _ = c.XSetSelectionOwner(in.view.d, in.clipboard, in.view.win, c.CurrentTime);
    return c.XGetSelectionOwner(in.view.d, in.clipboard) == in.view.win;
}

fn contents(in: *Input) Clip.Content {
    return in.osc_copy orelse .{ .text = in.controls.copy };
}

fn oscRead(ctx: *anyopaque, request: Clip.Read) void {
    const in: *Input = @ptrCast(@alignCast(ctx));
    if (in.osc_read != null) return request.status(in.session, "EBUSY");
    in.osc_owner = c.XGetSelectionOwner(in.view.d, in.clipboard);
    if (in.osc_owner == in.view.win) return request.finish(in.session, in.contents());
    if (in.osc_owner == 0) return request.finish(in.session, .{});
    in.osc_read = request;
    in.nextTarget(false);
}

fn nextTarget(in: *Input, failed: bool) void {
    const request = in.osc_read orelse return;
    const prev = in.osc_target;
    in.incremental = false;
    in.received.clearAndFree(common.allocator);
    if (!failed and c.XGetSelectionOwner(in.view.d, in.clipboard) == in.osc_owner) {
        in.osc_target = if (prev == 0 and request.list)
            in.targets
        else if (request.text and (prev == 0 or prev == in.targets))
            in.utf8
        else if (request.image and prev != in.png)
            in.png
        else
            0;
        if (in.osc_target != 0) {
            _ = c.XConvertSelection(in.view.d, in.clipboard, in.osc_target, in.osc_atom, in.view.win, c.CurrentTime);
            return;
        }
        request.finish(in.session, in.result);
    } else request.status(in.session, "EIO");
    in.result.deinit();
    in.osc_read = null;
    in.osc_target = 0;
}

// X11 owners can supply one property or stream INCR chunks, acknowledging
// each chunk by deleting the property. Never forward a partial clipboard.
fn oscProperty(in: *Input) void {
    if (in.osc_read == null) return;
    const v = in.view;
    var kind: c.Atom = 0;
    var format: c_int = 0;
    var n: c_ulong = 0;
    var remaining: c_ulong = 0;
    var ptr: [*c]u8 = null;
    const limit: usize = if (in.osc_target == in.png) Clip.limit else Session.clipboard_limit;
    const rc = c.XGetWindowProperty(v.d, v.win, in.osc_atom, 0, @intCast(limit / 4), 1, c.AnyPropertyType, &kind, &format, &n, &remaining, &ptr);
    defer if (ptr != null) {
        _ = c.XFree(ptr);
    };
    if (rc == c.Success and kind == in.incr and !in.incremental) {
        in.incremental = true;
        return;
    }
    if (rc == c.Success and kind == c.XA_ATOM and format == 32 and in.osc_target == in.targets and remaining == 0) {
        const atoms: [*]const c.Atom = @ptrCast(@alignCast(ptr));
        for (atoms[0..n]) |atom| {
            if (atom == in.utf8) in.result.text = "";
            if (atom == in.png) in.result.image = "";
        }
        if (!in.incremental or n == 0) in.nextTarget(false);
        return;
    }
    if (rc != c.Success or kind != in.osc_target or format != 8 or remaining != 0 or n > limit - in.received.items.len) {
        _ = c.XDeleteProperty(v.d, v.win, in.osc_atom);
        return in.nextTarget(true);
    }
    if (n > 0) {
        in.received.appendSlice(common.allocator, ptr[0..n]) catch common.fatal("out of memory");
        if (in.incremental) return;
    }
    const bytes = in.received.toOwnedSlice(common.allocator) catch return in.nextTarget(true);
    if (kind == in.png) in.result.image = bytes else in.result.text = bytes;
    in.nextTarget(false);
}

fn requestPaste(in: *Input, source: c.Atom, time: c.Time) void {
    if (source == in.clipboard and in.session.pasteEvent()) return;
    _ = c.XConvertSelection(in.view.d, source, in.utf8, in.paste_atom, in.view.win, time);
}

fn paste(in: *Input, e: c.XSelectionEvent) void {
    const v = in.view;
    if (e.requestor == v.win and e.property == in.osc_atom) return in.oscProperty();
    if (e.property == 0 and e.selection == in.clipboard and e.target == in.osc_target and in.osc_read != null)
        return in.nextTarget(false);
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
    const data: Clip.Content = if (req.selection == in.clipboard) in.contents() else .{ .text = in.controls.copy };
    const bytes = if (req.target == in.png) data.image else if (req.target == in.utf8) data.text else null;
    if (req.target == in.targets) {
        var types = [_]c.Atom{ in.targets, in.utf8, in.png };
        if (data.text == null) types[1] = in.png;
        const count: c_int = if (data.text != null and data.image != null) 3 else 2;
        _ = c.XChangeProperty(d, req.requestor, prop, c.XA_ATOM, 32, c.PropModeReplace, @ptrCast(&types), count);
        ev.xselection.property = prop;
    } else if (bytes) |text| {
        // Split large properties into requests that fit the X server.
        const limit: usize = @intCast((c.XMaxRequestSize(d) - 32) * 4);
        var off: usize = 0;
        while (true) {
            const n = @min(limit, text.len - off);
            const mode: c_int = if (off == 0) c.PropModeReplace else c.PropModeAppend;
            _ = c.XChangeProperty(d, req.requestor, prop, req.target, 8, mode, text.ptr + off, @intCast(n));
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
    if (in.osc_copy) |*old| old.deinit();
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
    const motion = ev.type == c.MotionNotify;
    const press = ev.type == c.ButtonPress;
    const x = if (motion) ev.xmotion.x else ev.xbutton.x;
    const y = if (motion) ev.xmotion.y else ev.xbutton.y;
    const state = if (motion) ev.xmotion.state else ev.xbutton.state;
    const button: c_uint = if (motion) heldButton(state) else ev.xbutton.button;
    switch (in.controls.pointer(x, y, button, modifiers(state), motion, press)) {
        .paste => in.requestPaste(c.XA_PRIMARY, ev.xbutton.time),
        .copy => in.copySelection(ev.xbutton.time),
        .none => {},
    }
}

pub fn handle(in: *Input, ev: *const c.XEvent) void {
    switch (ev.type) {
        c.KeyPress, c.KeyRelease => in.keyEvent(ev.xkey),
        c.PropertyNotify => {
            const evp = ev.xproperty;
            if (in.incremental and evp.atom == in.osc_atom and evp.state == c.PropertyNewValue) in.oscProperty();
        },
        c.SelectionClear => {
            if (ev.xselectionclear.selection == in.clipboard and c.XGetSelectionOwner(in.view.d, in.clipboard) != in.view.win) {
                if (in.osc_copy) |*old| old.deinit();
                in.osc_copy = null;
            }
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
