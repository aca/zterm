//! Standard clipboard representations shared by the desktop backends.
//! A present but empty slice also describes a format in a targets-only reply.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const Session = @import("Session.zig");
const Clipboard = @This();

pub const limit = 16 * 1024 * 1024;
pub const plain = "text/plain";
pub const utf8 = "text/plain;charset=utf-8";
pub const png = "image/png";

ctx: *anyopaque,
write: *const fn (*anyopaque, Content) bool,
read: *const fn (*anyopaque, Read) void,

pub const Content = struct {
    text: ?[]const u8 = null,
    image: ?[]const u8 = null,

    pub fn clone(data: Content) Content {
        var owned: Content = .{};
        if (data.text) |bytes| owned.text = common.allocator.dupe(u8, bytes) catch common.fatal("out of memory");
        if (data.image) |bytes| owned.image = common.allocator.dupe(u8, bytes) catch common.fatal("out of memory");
        return owned;
    }

    pub fn deinit(data: *Content) void {
        if (data.text) |bytes| common.allocator.free(bytes);
        if (data.image) |bytes| common.allocator.free(bytes);
        data.* = .{};
    }
};

pub fn writeRequest(cb: Clipboard, req: c.GhosttyClipboardWrite) c.GhosttyClipboardWriteResult {
    if (req.location != c.GHOSTTY_CLIPBOARD_LOCATION_STANDARD) return c.GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED;
    var data: Content = .{};
    if (req.contents_len == 0) data.text = "";
    for (0..req.contents_len) |i| {
        const item = req.contents[i];
        if (item.mime.len == 0) continue;
        const mime = item.mime.ptr[0..item.mime.len];
        const bytes: []const u8 = if (item.data.len == 0) "" else item.data.ptr[0..item.data.len];
        if (std.mem.eql(u8, mime, plain) or std.ascii.eqlIgnoreCase(mime, utf8)) {
            if (bytes.len > Session.clipboard_limit) return c.GHOSTTY_CLIPBOARD_WRITE_RESULT_INVALID_DATA;
            data.text = bytes;
        } else if (std.mem.eql(u8, mime, png)) {
            if (bytes.len > limit) return c.GHOSTTY_CLIPBOARD_WRITE_RESULT_INVALID_DATA;
            data.image = bytes;
        }
    }
    if (data.text == null and data.image == null) return c.GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED;
    return if (cb.write(cb.ctx, data)) c.GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS else c.GHOSTTY_CLIPBOARD_WRITE_RESULT_IO_ERROR;
}

const Format = enum {
    plain_text,
    utf8_text,
    image,

    fn name(f: Format) []const u8 {
        return switch (f) {
            .plain_text => plain,
            .utf8_text => utf8,
            .image => png,
        };
    }
};

const prefix = "\x1b]5522;type=read:status=";
const legacy = "\x1b]52;c;";
const encoder = std.base64.standard.Encoder;
const Writer = std.Io.Writer;

// libghostty's read callback must finish synchronously. Capture its busy
// response, which carries the normalized id and terminator missing from
// GhosttyClipboardRead. Replace it once the OS finishes the transfer.
// No callback pointer, password or untrusted escape string survives the call.
pub const Envelope = struct {
    bytes: [600]u8 = undefined,
    len: usize = 0,

    pub fn append(e: *Envelope, bytes: []const u8) void {
        if (bytes.len > e.bytes.len - e.len) return;
        @memcpy(e.bytes[e.len..][0..bytes.len], bytes);
        e.len += bytes.len;
    }
};

pub const Read = struct {
    kind: enum { osc52, kitty, paste } = .kitty,
    text: bool = false,
    image: bool = false,
    list: bool = false,
    order: [3]Format = undefined,
    count: usize = 0,
    id: [":id=".len + 512]u8 = undefined,
    id_len: usize = 0,
    end: []const u8 = "\x1b\\",

    pub fn start(s: *Session, req: [*c]const c.GhosttyClipboardRead) void {
        if (req.*.location != c.GHOSTTY_CLIPBOARD_LOCATION_STANDARD or s.clipboard == null) return;
        var envelope: Envelope = .{};
        s.clipboard_envelope = &envelope;
        req.*.reply.?(req, &.{ .size = @sizeOf(c.GhosttyClipboardReadReply), .result = c.GHOSTTY_CLIPBOARD_READ_RESULT_BUSY });
        s.clipboard_envelope = null;

        const frame = envelope.bytes[0..envelope.len];
        var read: Read = .{ .list = req.*.list };
        if (std.mem.endsWith(u8, frame, "\x07")) read.end = "\x07";
        if (!std.mem.endsWith(u8, frame, read.end)) return s.enqueue(frame);
        const body = frame[0 .. frame.len - read.end.len];
        if (std.mem.eql(u8, body, legacy)) {
            read.kind = .osc52;
            read.text = true;
        } else {
            const busy = prefix ++ "EBUSY";
            if (!std.mem.startsWith(u8, body, busy)) return s.enqueue(frame);
            const id = body[busy.len..];
            if (id.len > read.id.len) return s.enqueue(frame);
            @memcpy(read.id[0..id.len], id);
            read.id_len = id.len;
            if (req.*.mimes_len > 0 and !req.*.granted and !s.allow_clipboard_read)
                return read.status(s, "EPERM");
            for (0..req.*.mimes_len) |i| {
                const mime = req.*.mimes[i];
                if (mime.len == 0) continue;
                const name = mime.ptr[0..mime.len];
                for ([_]Format{ .plain_text, .utf8_text, .image }) |f| {
                    if (!std.mem.eql(u8, name, f.name()) or std.mem.findScalar(Format, read.order[0..read.count], f) != null) continue;
                    read.order[read.count] = f;
                    read.count += 1;
                    if (f == .image) read.image = true else read.text = true;
                }
            }
        }
        const cb = s.clipboard.?;
        cb.read(cb.ctx, read);
    }

    pub fn status(r: *const Read, s: *Session, code: []const u8) void {
        switch (r.kind) {
            .paste => {},
            .osc52 => s.clipboardReply("", r.end.len == 2),
            .kitty => {
                var buf: [600]u8 = undefined;
                s.enqueue(std.fmt.bufPrint(&buf, prefix ++ "{s}{s}{s}", .{ code, r.id[0..r.id_len], r.end }) catch unreachable);
            },
        }
    }

    pub fn finish(r: *const Read, s: *Session, data: Content) void {
        if (r.kind == .paste) return pasteEvent(s, data);
        if (r.kind == .osc52) return s.clipboardReply(data.text orelse "", r.end.len == 2);
        const image: []const u8 = data.image orelse "";
        const text: []const u8 = data.text orelse "";
        if (image.len > limit or text.len > Session.clipboard_limit) return r.status(s, "EIO");
        var buf: Writer.Allocating = .init(common.allocator);
        defer buf.deinit();
        r.encode(&buf.writer, data) catch return r.status(s, "EIO");
        const bytes = buf.written();
        if (bytes.len > Session.queue_limit - s.pending().len) return r.status(s, "EBUSY");
        // Move a large reply into an idle queue instead of copying the
        // entire Base64 stream a second time.
        if (bytes.len > 1024 * 1024 and s.pending().len == 0) {
            s.queue.deinit(common.allocator);
            s.queue = buf.toArrayList();
        } else s.enqueue(bytes);
    }

    fn encode(r: *const Read, w: *Writer, data: Content) Writer.Error!void {
        const id = r.id[0..r.id_len];
        try w.print(prefix ++ "OK{s}{s}", .{ id, r.end });
        if (r.list) {
            const names: []const u8 = if (data.text != null)
                (if (data.image != null) plain ++ " " ++ png ++ "\n" else plain ++ "\n")
            else if (data.image != null) png ++ "\n" else "";
            try r.packet(w, ".", names);
        }
        for (r.order[0..r.count]) |f| {
            var bytes = (if (f == .image) data.image else data.text) orelse continue;
            while (bytes.len > 0) {
                const n = @min(4096, bytes.len);
                try r.packet(w, f.name(), bytes[0..n]);
                bytes = bytes[n..];
            }
        }
        try w.print(prefix ++ "DONE{s}{s}", .{ id, r.end });
    }

    fn packet(r: *const Read, w: *Writer, mime: []const u8, bytes: []const u8) Writer.Error!void {
        try w.print(prefix ++ "DATA{s}:mime=", .{r.id[0..r.id_len]});
        try encoder.encodeWriter(w, mime);
        if (bytes.len != 0) {
            try w.writeByte(';');
            try encoder.encodeWriter(w, bytes);
        }
        try w.writeAll(r.end);
    }
};

// In mode 5522 libghostty writes a MIME listing with a one-use password.
// Data is requested separately. Never fall back to inserting image bytes.
fn noText(_: ?*anyopaque, _: c.GhosttyString, _: c.GhosttyWriter) callconv(.c) bool {
    return false;
}

fn pasteEvent(s: *Session, data: Content) void {
    if (!s.mode(c.GHOSTTY_MODE_KITTY_PASTE_EVENTS)) return;
    var names: [2]c.GhosttyString = undefined;
    var n: usize = 0;
    if (data.text != null) {
        names[n] = .{ .ptr = plain, .len = plain.len };
        n += 1;
    }
    if (data.image != null) {
        names[n] = .{ .ptr = png, .len = png.len };
        n += 1;
    }
    const event = c.GhosttyPaste{ .size = @sizeOf(c.GhosttyPaste), .mimes = &names, .mimes_len = n, .reader = .{ .read = noText } };
    _ = c.ghostty_terminal_paste(s.vt, &event, null);
}
