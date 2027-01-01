//! Deterministic CPU-only checks. Link the same renderer as the application.
const c = @import("c");
const std = @import("std");
const common = @import("common.zig");
const Renderer = @import("Renderer.zig");
const Theme = @import("Theme.zig");
const check = common.check;

var r: Renderer = .{};
var session: @import("Session.zig") = .{};
var pixels: []u32 = &.{};
var stride: usize = 0;

fn expect(ok: bool) void {
    if (!ok) @panic("renderer check failed");
}

fn size(cols: usize, rows: usize) void {
    r.resize(cols, rows);
    session.resize(&r);
    stride = cols * r.font.cw + 5;
    common.allocator.free(pixels);
    pixels = common.alloc(u32, stride * (rows * r.font.ch + 7));
}

fn write(data: []const u8) void {
    c.ghostty_terminal_vt_write(session.vt, data.ptr, data.len);
}

fn frame(data: []const u8) void {
    write(data);
    r.render(session.vt, pixels, stride);
}

fn area() usize {
    var updated: usize = 0;
    for (r.damage[0..r.count]) |b| updated += b.w * b.h;
    return updated;
}

fn testDamage() void {
    size(80, 24);
    const w = r.font.cw;
    const h = r.font.ch;
    frame("\x1b[?25l\x1b[2J\x1b[H");
    expect(r.count == 1 and area() == pixels.len and pixels[pixels.len - 1] == r.background);
    frame("");
    expect(r.count == 0);
    const bg = "\x1b[3;6H\x1b[48;2;12;34;56m \x1b[0m";
    frame(bg);
    expect(area() == w * h and r.damage[0].x == 5 * w and r.damage[0].y == 2 * h);
    expect(pixels[h * 2 * stride + 5 * w] == 0x0c2238);
    frame(bg);
    expect(r.count == 0);
    frame("\x1b[4;1H\x1b[1;4;38;2;111;22;33mA\x1b[0m한글");
    const row = r.previous[3 * r.cols ..];
    expect(row[0].fg == 0x6f1621 and row[0].flags & c.GHOSTTY_STYLE_FLAG_BOLD != 0);
    expect(pixels[(4 * h - 2) * stride] == 0x6f1621);
    expect(row[1].cp == '한' and row[1].width == 2 and row[3].cp == '글');
    frame("\x1b[4;2Hab");
    expect(row[1].width == 1 and row[2].cp == 'b');
    frame("\x1b[5;1He\u{301}");
    expect(r.count == 1);
    frame("\x1b[5;1He");
    expect(r.count == 1);
    frame("\x1b[H\x1b[?25h");
    expect(r.previous[0].cursor != 0);
    frame("\x1b[10;10H");
    expect(r.previous[0].cursor == 0 and r.previous[9 * r.cols + 9].cursor != 0);
    frame("\x1b[?25l");
    expect(r.previous[9 * r.cols + 9].cursor == 0);
    frame("\x1b[?1049h\x1b[Halt");
    expect(r.previous[0].cp == 'a');
    frame("\x1b[?1049l");
    expect(row[0].cp == 'A');
    frame("\x1b[H─┼─");
    for (0..3 * w) |x| expect(pixels[h / 2 * stride + x] == r.previous[0].fg);
    for (0..h) |y| expect(pixels[y * stride + w + w / 2] == r.previous[1].fg);
    size(1, 1);
    frame("a\r\n한");
    size(100, 37);
    frame("\x1b[2J\x1b[H\x1b[48;2;5;6;7m\x1b[K");
    expect(pixels[99 * w] == 0x050607);
    size(120, 40);
    frame("\x1b[0m\x1b[2J\x1b[H\x1b[?25l");
    frame("\x1b[1;2Hx\x1b[1;119Hx\x1b[2;2Hx\x1b[2;119Hx");
    expect(r.count == 2 and area() == 4 * w * h);
    expect(r.damage[0].x == w and r.damage[1].x == 118 * w);
    expect(r.damage[0].h == 2 * h and r.damage[1].h == 2 * h);
    frame("\x1b[1;2H\x1b[4;58;2;0;0;0mx\x1b[0m\x1b[1;119H한");
    expect(r.count == 2 and area() == 3 * w * h);
    expect(r.previous[1].line == 0 and r.previous[118].width == 2);
    const replace = "\x1b[1;2Hx\x1b[1;119Hxx";
    frame(replace);
    expect(r.previous[1].flags == 0 and r.previous[118].width == 1 and r.previous[119].cp == 'x');
    frame(replace);
    expect(r.count == 0);
    _ = c.puts("render and sparse updates passed");
}

fn testTiles() void {
    size(20, 2);
    // Revisiting a glyph with different colors/styles must not modify its
    // original pixels. The underline is applied after the cached tile.
    const first = "\x1b[H\x1b[1;32mA한\x1b[0m";
    frame("\x1bc\x1b[?25l" ++ first);
    const original = common.alloc(u32, pixels.len);
    defer common.allocator.free(original);
    @memcpy(original, pixels);
    frame("\x1b[H\x1b[3;4;31;44mA한\x1b[0m");
    expect(!std.mem.eql(u32, original, pixels));
    frame(first);
    expect(std.mem.eql(u32, original, pixels));
    if (@hasDecl(c, "ZTERM_WAYLAND")) {
        frame("\x1b[1;2H");
        r.setPreedit(&.{'글'});
        frame("");
        const start = (r.font.ch - 2) * stride + r.font.cw;
        const line = pixels[start..][0 .. r.font.cw * 2];
        for (line) |pixel| expect(pixel == Theme.foreground);
        expect(area() == 2 * r.font.cw * r.font.ch);
        r.setPreedit(&.{});
        frame("");
        expect(std.mem.eql(u32, original, pixels));
        _ = c.puts("Wayland Hangul preedit and cancellation passed");
    }
    _ = c.puts("colored and styled glyph cache passed");
}

fn noHistory() void {
    var lines: usize = undefined;
    check(c.ghostty_terminal_get(session.vt, c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &lines));
    expect(lines == 0);
}

fn testLinks() void {
    size(20, 3);
    const link = "\x1b]8;id=example;https://example.org/\x1b\\";
    const end = "\x1b]8;;\x1b\\";
    frame("\x1bc\x1b[?25l" ++ link ++ "aa한" ++ end ++ "a");
    const line = (r.font.ch - 2) * stride;
    for (pixels[line..][0 .. 4 * r.font.cw]) |pixel| expect(pixel == Theme.foreground);
    expect(r.previous[4].flags == 0);
    frame("\x1b[H" ++ link ++ "aa한" ++ end ++ "a");
    expect(r.count == 0);
    frame("\x1b[Haa한a");
    expect(r.previous[0].flags == 0 and r.previous[2].flags == 0);
    frame("\x1b[H\x1b[4;58;2;1;2;3m" ++ link ++ "a" ++ end ++ "\x1b[0m");
    expect(pixels[line] == 0x010203);
    _ = c.puts("OSC 8 link underline, wide cells and redraw passed");
}

fn testScrollback() void {
    size(80, 24);
    frame("\x1bc");
    for (0..10000) |_| write("hello\r\n");
    noHistory();
    size(80, 12);
    frame("\x1b[?1049h\x1b[?1049l");
    noHistory();
    _ = c.puts("scrollback disabled after 10000 lines and resize");
}

fn testClipboard() void {
    const Clipboard = @import("Clipboard.zig");
    const Clip = struct {
        data: Clipboard.Content = .{},
        writes: usize = 0,

        fn set(ctx: *anyopaque, data: Clipboard.Content) bool {
            const clip: *@This() = @ptrCast(@alignCast(ctx));
            clip.data.deinit();
            clip.data = data.clone();
            clip.writes += 1;
            return true;
        }

        fn get(ctx: *anyopaque, request: Clipboard.Read) void {
            const clip: *@This() = @ptrCast(@alignCast(ctx));
            request.finish(&session, clip.data);
        }
    };
    var clip: Clip = .{};
    defer clip.data.deinit();
    session.clipboard = .{ .ctx = &clip, .read = Clip.get, .write = Clip.set };
    defer session.clipboard = null;
    session.consumed(session.pending().len);
    const prefix = "\x1b]52;c;";
    const st = "\x1b\\";
    const bel = "\x07";
    const input = prefix ++ "SGk=" ++ bel ++ "\x1b]52;;?" ++ st;
    for (input) |byte| session.output(&.{byte});
    expect(std.mem.eql(u8, session.pending(), prefix ++ "SGk=" ++ st));
    session.consumed(session.pending().len);
    session.output(prefix ++ "?\x18" ++ prefix ++ "!!!!" ++ bel);
    expect(session.pending().len == 0 and clip.writes == 1);

    const limit = @import("Session.zig").clipboard_limit;
    const raw = common.alloc(u8, limit + 1);
    defer common.allocator.free(raw);
    @memset(raw, 'x');
    const enc = std.base64.standard.Encoder;
    const encoded = common.alloc(u8, enc.calcSize(raw.len));
    defer common.allocator.free(encoded);
    for ([_]usize{ limit, limit + 1 }) |len| {
        session.output(prefix);
        session.output(enc.encode(encoded, raw[0..len]));
        session.output(bel);
        expect(clip.writes == 2 and clip.data.text.?.len == limit);
    }
    session.output(prefix ++ "?" ++ bel);
    const result = session.pending();
    expect(std.mem.startsWith(u8, result, prefix) and std.mem.endsWith(u8, result, bel));
    expect(std.mem.eql(u8, result[prefix.len .. result.len - 1], enc.encode(encoded, raw[0..limit])));
    session.consumed(result.len);
    session.output(prefix ++ bel ++ prefix ++ "?" ++ bel);
    expect(std.mem.eql(u8, session.pending(), prefix ++ bel));
    session.consumed(session.pending().len);
    _ = c.puts("OSC 52 reads, writes and 4 MiB limit passed");

    const osc = "\x1b]5522;type=";
    const png = "aW1hZ2UvcG5n";
    const upload = osc ++ "write:id=test" ++ st ++
        osc ++ "wdata:mime=" ++ png ++ ";AP" ++ st ++
        osc ++ "wdata:mime=" ++ png ++ ";8B" ++ st ++
        osc ++ "wdata:mime=dGV4dC9wbGFpbg==;SGk=" ++ st ++ osc ++ "wdata" ++ st;
    for (upload) |byte| session.output(&.{byte});
    expect(std.mem.eql(u8, clip.data.image.?, "\x00\xff\x01"));
    expect(std.mem.eql(u8, clip.data.text.?, "Hi"));
    expect(std.mem.eql(u8, session.pending(), osc ++ "write:status=DONE:id=test" ++ st));
    session.consumed(session.pending().len);
    const read = osc ++ "read:id=42;" ++ png ++ st;
    const response = osc ++ "read:status=";
    session.allow_clipboard_read = false;
    session.output(read);
    expect(std.mem.eql(u8, session.pending(), response ++ "EPERM:id=42" ++ st));
    session.consumed(session.pending().len);
    session.output(osc ++ "read;Lg==" ++ bel);
    expect(std.mem.eql(u8, session.pending(), response ++ "OK" ++ bel ++
        response ++ "DATA:mime=Lg==;dGV4dC9wbGFpbiBpbWFnZS9wbmcK" ++ bel ++ response ++ "DONE" ++ bel));
    session.consumed(session.pending().len);
    session.allow_clipboard_read = true;
    for (read) |byte| session.output(&.{byte});
    expect(std.mem.eql(u8, session.pending(), response ++ "OK:id=42" ++ st ++
        response ++ "DATA:id=42:mime=" ++ png ++ ";AP8B" ++ st ++ response ++ "DONE:id=42" ++ st));
    session.consumed(session.pending().len);
    session.allow_clipboard_read = false;
    session.output("\x1b[?5522h");
    expect(session.pasteEvent());
    const event = session.pending();
    const start = (std.mem.find(u8, event, ":pw=") orelse unreachable) + 4;
    const end = std.mem.findPos(u8, event, start, st) orelse unreachable;
    var buf: [1024]u8 = undefined;
    const follow = std.fmt.bufPrint(&buf, osc ++ "read:name=dGVzdA==:pw={s};" ++ png ++ st, .{event[start..end]}) catch unreachable;
    session.consumed(event.len);
    session.output(follow);
    expect(std.mem.find(u8, session.pending(), ";AP8B") != null);
    session.consumed(session.pending().len);
    session.output(follow);
    expect(std.mem.eql(u8, session.pending(), response ++ "EPERM" ++ st));
    session.consumed(session.pending().len);
    session.output("\x1b[?5522l");
    expect(!session.pasteEvent());
    _ = c.puts("OSC 5522 text, PNG, listing, permission and single-use paste passed");
}

fn testPriority() void {
    const now = @import("Session.zig").now();
    session.beginFrame(now, 1);
    session.output("background");
    expect(session.deadline() == now + 1000000);
    session.input("a");
    expect(!session.urgent);
    session.output("a");
    expect(session.urgent and session.deadline() == 0);
    session.output("\x1b[?2026h");
    expect(session.deadline() > now);
    session.output("\x1b[?2026l");
    expect(session.deadline() == 0);
    // Another pane can update before the echo.
    for (0..2) |_| {
        session.beginFrame(now, 60);
        session.output("other");
        expect(session.urgent and session.deadline() == 0);
    }
    session.beginFrame(now, 60);
    session.output("next");
    expect(!session.urgent and session.deadline() > now);
    _ = c.puts("input priority and synchronized rendering passed");
}

fn elapsed(start: c.clock_t, rounds: usize) f64 {
    return @as(f64, @floatFromInt(c.clock() - start)) * 1e6 / @as(f64, @floatFromInt(c.CLOCKS_PER_SEC)) / @as(f64, @floatFromInt(rounds));
}

fn bench() void {
    const reset = "\x1b[0m\x1b[2J\x1b[H\x1b[?25l";
    size(120, 40);
    frame(reset);
    var total: usize = 0;
    var start = c.clock();
    for (0..2000) |i| {
        frame(if (i % 2 == 1) "\x1b[12;9Hx" else "\x1b[12;9Hy");
        total += area();
    }
    _ = c.printf("single-cell update: %.2f us/frame, %zu pixels/frame\n", elapsed(start, 2000), total / 2000);
    expect(total == 2000 * r.font.cw * r.font.ch);
    var batch: [40 * 122]u8 = undefined;
    for (0..40) |j| @memcpy(batch[j * 122 + 120 ..][0..2], "\r\n");
    start = c.clock();
    for (0..400) |i| {
        for (0..40) |j| @memset(batch[j * 122 ..][0..120], @intCast('a' + (j + i) % 26));
        frame(&batch);
    }
    _ = c.printf("40 lines/frame: %.2f us/frame (CPU, no display transfer)\n", elapsed(start, 400));
    size(120, 40);
    frame(reset);
    total = 0;
    start = c.clock();
    for (0..4000) |i| {
        frame(if (i % 2 == 1) "\x1b[40;2Hy\x1b[40;119H9" else "\x1b[40;2Hx\x1b[40;119H0");
        total += area();
    }
    _ = c.printf("status line: %.2f us/frame, %zu pixels/frame\n", elapsed(start, 4000), total / 4000);
    var rows: [64][180]u8 = undefined;
    for (&rows, 0..) |*buf, y| {
        const n: usize = @intCast(c.snprintf(buf, buf.len, "\x1b[3%dm[%02d:37:50] \x1b[0m", @as(c_int, @intCast(y % 7 + 1)), @as(c_int, @intCast(y))));
        for (0..92) |x| buf[n + x] = @intCast(32 + (x * 47 + y * 11) % 95);
        @memcpy(buf[n + 92 ..][0..3], "\r\n\x00");
    }
    start = c.clock();
    for (0..500) |i| frame(std.mem.sliceTo(&rows[i % 64], 0));
    _ = c.printf("scrolling log: %.2f us/frame\n", elapsed(start, 500));
    const styled = "\x1b[1;32mBUILD 한글\x1b[0;31mBUILD 한글\x1b[0m";
    const line = styled ++ styled ++ styled ++ styled ++ styled ++ "\r\n";
    start = c.clock();
    for (0..500) |i| frame(if (i % 2 == 0) line else "  " ++ line);
    _ = c.printf("colored ASCII + Hangul: %.2f us/frame\n", elapsed(start, 500));
}

fn testKitty() void {
    frame("\x1bc\x1b[?25l\x1b_Ga=T,q=2,C=1,i=1,c=2,r=1,f=24,s=1,v=1;/wAA\x1b\\");
    expect(pixels[0] == 0xff0000 and pixels[r.font.cw] == 0xff0000);
    frame("\x1b_Ga=T,q=2,C=1,i=2,z=1,c=1,r=1,f=32,s=1,v=1;AAD/gA==\x1b\\");
    expect(pixels[0] == 0x7f0080 and pixels[r.font.cw] == 0xff0000);
    frame("\x1b_Ga=d,d=A,q=2\x1b\\");
    expect(pixels[0] == r.background and pixels[r.font.cw] == r.background);
    frame("\x1b_Ga=T,q=2,C=1,i=3,z=-1,c=1,r=1,f=100;iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNg+M8AAAICAQB7CYF4AAAAAElFTkSuQmCC\x1b\\");
    expect(pixels[0] == 0x00ff00);
    frame("\x1b_Ga=d,d=A,q=2\x1b\\");
    // Crop the second pixel (green) and offset it within the cell.
    frame("\x1b_Ga=T,q=2,C=1,i=5,f=24,s=2,v=1,x=1,w=1,h=1,X=1,Y=1;/wAAAP8A\x1b\\");
    expect(pixels[0] == r.background and pixels[stride + 1] == 0x00ff00);
    frame("\x1b_Ga=d,d=A,q=2\x1b\\");
    write("\x1b_Ga=T,q=2,C=1,i=4,c=1,r=1,f=32,s=1,v=1;/wAA/w==\x1b\\" ++
        "\x1b_Ga=f,q=2,i=4,f=32,s=1,v=1,z=40;AAD//w==\x1b\\" ++
        "\x1b_Ga=a,q=2,i=4,r=1,z=30\x1b\\\x1b_Ga=a,q=2,i=4,s=3\x1b\\");
    session.beginFrame(1000000, 60);
    frame("");
    expect(session.deadline() == 1030000 and pixels[0] == 0xff0000);
    session.beginFrame(1030000, 60);
    frame("");
    expect(session.deadline() == 1070000 and pixels[0] == 0x0000ff);
    frame("\x1b_Ga=d,d=A,q=2\x1b\\");
    session.beginFrame(1070000, 60);
    expect(!session.needsFrame());
    _ = c.printf("Kitty RGB, RGBA, PNG, deletion and animation passed\n");
}

export fn main(argc: c_int, argv: [*][*:0]u8) c_int {
    r.init("DejaVu Sans Mono", 18);
    defer r.deinit();
    defer common.allocator.free(pixels);
    r.resize(80, 24);
    session.init(&r);
    defer session.deinit();
    testDamage();
    testTiles();
    testLinks();
    testScrollback();
    testClipboard();
    testPriority();
    testKitty();
    if (argc == 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--bench")) bench();
    return 0;
}
