//! Pack changed cells for the native Metal view. No CPU pixel buffer on macOS.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const Grid = @This();
const Cluster = struct { points: []const u32, width: u8 };

cw: usize = 0,
ch: usize = 0,
tiles: []c.ZTermTile = &.{},
count: usize = 0,
marks: std.ArrayList(u32) = .empty,
preedit: std.ArrayList(u32) = .empty,
clusters: std.ArrayList(Cluster) = .empty,
preedit_width: usize = 0,

pub fn deinit(g: *Grid) void {
    common.allocator.free(g.tiles);
    g.marks.deinit(common.allocator);
    g.clusters.deinit(common.allocator);
    g.preedit.deinit(common.allocator);
}

pub fn resize(g: *Grid, n: usize) void {
    common.allocator.free(g.tiles);
    g.tiles = common.alloc(c.ZTermTile, n);
}

pub fn begin(g: *Grid) void {
    g.count = 0;
    g.marks.clearRetainingCapacity();
}

// Use libghostty's own cluster widths so committing a syllable does not
// change its column span. Cluster slices live until the next IME update.
pub fn setPreedit(g: *Grid, points: []const u32) void {
    g.clusters.clearRetainingCapacity();
    g.preedit.clearRetainingCapacity();
    g.preedit_width = 0;
    g.preedit.appendSlice(common.allocator, points) catch common.fatal("out of memory");
    var rest = g.preedit.items;
    while (rest.len > 0) {
        var width: u8 = 0;
        const n = c.ghostty_unicode_grapheme_width(rest.ptr, rest.len, &width);
        const cluster = rest[0..n];
        rest = rest[n..];
        if (width == 0) continue;
        g.clusters.append(common.allocator, .{ .points = cluster, .width = width }) catch common.fatal("out of memory");
        g.preedit_width += width;
    }
}

pub fn drawPreedit(g: *Grid, start: usize, y: usize, fg: u32, bg: u32, prev: []common.Cell) usize {
    var x = start;
    for (g.clusters.items) |cluster| {
        if (x + cluster.width > prev.len) break;
        const cell = common.Cell{
            .cp = cluster.points[0],
            .width = cluster.width,
            .fg = fg,
            .bg = bg,
            .line = fg,
            .flags = c.GHOSTTY_SGR_UNDERLINE_SINGLE << c.GHOSTTY_STYLE_UNDERLINE_SHIFT,
        };
        g.append(x, y, cell, fg, cluster.points[1..@min(16, cluster.points.len)]);
        x += cell.width;
    }
    // The retained texture now covers these cells. Restore the terminal's
    // actual contents on the next render, even when composition was cancelled.
    @memset(prev[start..x], .{ .width = 0 });
    return x;
}

pub fn append(g: *Grid, x: usize, y: usize, cell: common.Cell, cursor: u32, extra: []const u32) void {
    var decorations: u8 = 0;
    if (cell.flags & c.GHOSTTY_STYLE_UNDERLINE_MASK != 0) decorations |= 1;
    if (cell.flags & c.GHOSTTY_STYLE_FLAG_STRIKETHROUGH != 0) decorations |= 2;
    if (cell.flags & c.GHOSTTY_STYLE_FLAG_OVERLINE != 0) decorations |= 4;
    if (cell.cursor != 0) decorations |= switch (cell.cursor - 1) {
        c.GHOSTTY_CURSOR_STYLE_BAR => @as(u8, 8),
        c.GHOSTTY_CURSOR_STYLE_UNDERLINE => @as(u8, 16),
        c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW => @as(u8, 32),
        else => @as(u8, 0),
    };
    var style: u8 = 0;
    if (cell.flags & c.GHOSTTY_STYLE_FLAG_BOLD != 0) style |= 1;
    if (cell.flags & c.GHOSTTY_STYLE_FLAG_ITALIC != 0) style |= 2;
    g.tiles[g.count] = .{
        .cp = cell.cp,
        .x = @intCast(x * g.cw),
        .y = @intCast(y * g.ch),
        .width = cell.width,
        .style = style,
        .fg = cell.fg,
        .bg = cell.bg,
        .line = cell.line,
        .cursor = cursor,
        .decorations = decorations,
        .markStart = @intCast(g.marks.items.len),
        .markCount = @intCast(extra.len),
    };
    g.count += 1;
    if (extra.len > 0) g.marks.appendSlice(common.allocator, extra) catch common.fatal("out of memory");
}
