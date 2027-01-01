//! Shared cell decoder and damage tracking. All retained cell state belongs to the visible grid.
const std = @import("std");
const c = @import("c");
const common = @import("common.zig");
const check = common.check;
const Cell = common.Cell;
const Rect = common.Rect;
const wayland = @hasDecl(c, "ZTERM_WAYLAND");
const metal = @hasDecl(c, "ZTermTile");
const Font = if (metal) @import("MetalGrid.zig") else @import("Font.zig");
const Renderer = @This();
const Kitty = @import("Kitty.zig");

const Plain = struct { raw: c.GhosttyCell = 0, cp: u32 = 0, width: u8 = 0 };
const Cursor = c.GhosttyRenderStateCursor;
const Colors = c.GhosttyRenderStateColors;
const hidden = std.math.maxInt(usize);

state: c.GhosttyRenderState = null,
iter: c.GhosttyRenderStateRowIterator = null,
cells: c.GhosttyRenderStateRowCells = null,
font: Font = .{},
kitty: Kitty = .{},
previous: []Cell = &.{},
damage: []Rect = &.{},
count: usize = 0,
plain: [256]Plain = undefined,
cols: usize = 0,
rows: usize = 0,
cursor_x: usize = hidden,
cursor_y: usize = hidden,
cursor_color: u32 = 0,
background: u32 = 0,
bgr: bool = false,
fresh: bool = true,
preedit: []const u32 = &.{},
preedit_width: usize = 0,

pub fn setPreedit(r: *Renderer, points: []const u32) void {
    r.preedit = points;
    r.preedit_width = 0;
    var rest = points;
    while (rest.len > 0) {
        var width: u8 = 0;
        const n = c.ghostty_unicode_grapheme_width(rest.ptr, rest.len, &width);
        rest = rest[n..];
        r.preedit_width += width;
    }
}

fn preeditWidth(r: *const Renderer) usize {
    return if (metal) r.font.preedit_width else if (wayland) r.preedit_width else 0;
}

fn drawPreedit(r: *Renderer, start: usize, y: usize, fg: u32, prev: []Cell, dst: []u32, stride: usize) usize {
    if (metal) return r.font.drawPreedit(start, y, fg, r.background, prev);
    var x = start;
    var rest = r.preedit;
    while (rest.len > 0) {
        var width: u8 = 0;
        const n = c.ghostty_unicode_grapheme_width(rest.ptr, rest.len, &width);
        const cluster = rest[0..n];
        rest = rest[n..];
        if (width == 0) continue;
        if (x + width > prev.len) break;
        const cell = Cell{ .cp = cluster[0], .width = width, .fg = fg, .bg = r.background };
        const p = dst[x * r.font.cw ..];
        r.font.draw(p, stride, cell, cluster[1..]);
        @memset(p[(r.font.ch - 2) * stride ..][0 .. width * r.font.cw], fg);
        x += width;
    }
    @memset(prev[start..x], .{ .width = 0 });
    return x;
}

pub fn init(r: *Renderer, family: [*:0]const u8, px: u32) void {
    @memset(&r.plain, .{});
    if (!metal) r.font.init(family, px);
    check(c.ghostty_render_state_new(null, &r.state));
    check(c.ghostty_render_state_row_iterator_new(null, &r.iter));
    check(c.ghostty_render_state_row_cells_new(null, &r.cells));
}

pub fn resize(r: *Renderer, cols: usize, rows: usize) void {
    common.allocator.free(r.previous);
    common.allocator.free(r.damage);
    r.cols = cols;
    r.rows = rows;
    r.previous = common.alloc(Cell, rows * cols);
    @memset(r.previous, .{ .width = 0 });
    // Two spans per row and one extra rectangle for X11 Expose.
    if (metal) r.font.resize(rows * cols) else r.damage = common.alloc(Rect, 2 * rows + 1);
    r.cursor_y = hidden;
    r.fresh = true;
}

pub fn deinit(r: *Renderer) void {
    c.ghostty_render_state_row_cells_free(r.cells);
    c.ghostty_render_state_row_iterator_free(r.iter);
    c.ghostty_render_state_free(r.state);
    r.kitty.deinit();
    r.font.deinit();
    common.allocator.free(r.previous);
    common.allocator.free(r.damage);
}

fn pixel(r: *const Renderer, rgb: c.GhosttyColorRgb) u32 {
    const hi: u32 = if (r.bgr) rgb.b else rgb.r;
    const lo: u32 = if (r.bgr) rgb.r else rgb.b;
    return hi << 16 | @as(u32, rgb.g) << 8 | lo;
}

fn color(r: *const Renderer, colors: *const Colors, value: c.GhosttyStyleColor, fallback: u32) u32 {
    return switch (value.tag) {
        c.GHOSTTY_STYLE_COLOR_PALETTE => r.pixel(colors.palette[value.value.palette]),
        c.GHOSTTY_STYLE_COLOR_RGB => r.pixel(value.value.rgb),
        else => fallback,
    };
}

fn decorate(r: *const Renderer, cell: Cell, p: []u32, stride: usize, cursor: u32) void {
    const w = cell.width * r.font.cw;
    const h = r.font.ch;
    if (cell.flags & c.GHOSTTY_STYLE_UNDERLINE_MASK != 0) @memset(p[(h - 2) * stride ..][0..w], cell.line);
    if (cell.flags & c.GHOSTTY_STYLE_FLAG_STRIKETHROUGH != 0) @memset(p[h / 2 * stride ..][0..w], cell.fg);
    if (cell.flags & c.GHOSTTY_STYLE_FLAG_OVERLINE != 0) @memset(p[0..w], cell.fg);
    if (cell.cursor == 0) return;
    switch (cell.cursor - 1) {
        c.GHOSTTY_CURSOR_STYLE_BAR => for (0..h) |y| {
            @memset(p[y * stride ..][0..2], cursor);
        },
        c.GHOSTTY_CURSOR_STYLE_UNDERLINE => for (h - 2..h) |y| {
            @memset(p[y * stride ..][0..w], cursor);
        },
        c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW => {
            @memset(p[0..w], cursor);
            @memset(p[(h - 1) * stride ..][0..w], cursor);
            for (0..h) |y| {
                p[y * stride] = cursor;
                p[y * stride + w - 1] = cursor;
            }
        },
        else => {},
    }
}

fn span(r: *Renderer, y: usize, left: usize, right: usize) void {
    if (left >= right) return;
    const b = Rect{ .x = left * r.font.cw, .y = y * r.font.ch, .w = (right - left) * r.font.cw, .h = r.font.ch };
    // Merge matching spans from adjacent rows into the same X request.
    for (r.damage[r.count -| 2..r.count]) |*last| {
        if (last.x == b.x and last.w == b.w and last.y + last.h == b.y) {
            last.h += b.h;
            return;
        }
    }
    r.damage[r.count] = b;
    r.count += 1;
}

inline fn getCell(raw: c.GhosttyCell, field: c.GhosttyCellData, comptime T: type) T {
    var out: T = undefined;
    check(c.ghostty_cell_get(raw, field, &out));
    return out;
}

// Style IDs can be reused across pages. Resolve repeated runs within one row.
const RowStyle = struct {
    id: c.GhosttyStyleId = 0,
    cell: Cell = .{},
};

// Cache only self-contained unstyled characters. Style IDs may be
// recycled, and a grapheme's extra codepoints live outside its packed cell.
fn decode(r: *Renderer, raw: c.GhosttyCell, x: usize, colors: *const Colors, cell: *Cell, entry: *Plain, last: *RowStyle) bool {
    const wide = getCell(raw, c.GHOSTTY_CELL_DATA_WIDE, c.GhosttyCellWide);
    const tag = getCell(raw, c.GHOSTTY_CELL_DATA_CONTENT_TAG, c.GhosttyCellContentTag);
    const id = getCell(raw, c.GHOSTTY_CELL_DATA_STYLE_ID, c.GhosttyStyleId);
    const styled = id != 0;
    const cluster = tag == c.GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME;
    const resolve = styled and id != last.id;
    if (resolve or cluster) check(c.ghostty_render_state_row_cells_select(r.cells, @intCast(x)));
    if (resolve) {
        var style: c.GhosttyStyle = undefined;
        check(c.ghostty_render_state_row_cells_get(r.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style));
        cell.fg = r.color(colors, style.fg_color, cell.fg);
        cell.bg = r.color(colors, style.bg_color, cell.bg);
        cell.flags = style.flags;
        if (style.flags & c.GHOSTTY_STYLE_UNDERLINE_MASK != 0)
            cell.line = r.color(colors, style.underline_color, 0xffffffff);
        last.* = .{ .id = id, .cell = cell.* };
    } else if (styled) cell.* = last.cell;
    const linked = getCell(raw, c.GHOSTTY_CELL_DATA_HAS_HYPERLINK, bool);
    if (linked and cell.flags & (c.GHOSTTY_STYLE_UNDERLINE_MASK | c.GHOSTTY_STYLE_FLAG_INVISIBLE) == 0) {
        cell.flags |= c.GHOSTTY_SGR_UNDERLINE_SINGLE << c.GHOSTTY_STYLE_UNDERLINE_SHIFT;
        cell.line = 0xffffffff;
    }
    if (wide == c.GHOSTTY_CELL_WIDE_WIDE and x + 1 < r.cols) cell.width = 2;
    switch (tag) {
        c.GHOSTTY_CELL_CONTENT_BG_COLOR_RGB => cell.bg = r.pixel(getCell(raw, c.GHOSTTY_CELL_DATA_COLOR_RGB, c.GhosttyColorRgb)),
        c.GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE => cell.bg = r.pixel(colors.palette[getCell(raw, c.GHOSTTY_CELL_DATA_COLOR_PALETTE, u8)]),
        else => if (cell.flags & c.GHOSTTY_STYLE_FLAG_INVISIBLE == 0) {
            cell.cp = getCell(raw, c.GHOSTTY_CELL_DATA_CODEPOINT, u32);
            if (!styled and !linked and !cluster and (wide == c.GHOSTTY_CELL_WIDE_NARROW or cell.width == 2))
                entry.* = .{ .raw = raw, .cp = cell.cp, .width = cell.width };
        },
    }
    if (cell.flags & c.GHOSTTY_STYLE_FLAG_FAINT != 0)
        cell.fg = ((cell.fg & 0xfefefe) >> 1) + ((cell.bg & 0xfefefe) >> 1);
    return cluster;
}

fn marks(r: *Renderer, buf: []u32) []const u32 {
    var cps = c.GhosttyCodepointBuffer{ .ptr = buf.ptr, .cap = buf.len };
    const result = c.ghostty_render_state_row_cells_get(r.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, &cps);
    if (result != c.GHOSTTY_OUT_OF_SPACE) check(result);
    return if (cps.len > 1) buf[1..@min(buf.len, cps.len)] else &.{};
}

// Compare every resolved field without short-circuiting on common ASCII rows.
fn sameCell(a: Cell, b: Cell) bool {
    var different: u32 = 0;
    inline for (@typeInfo(Cell).@"struct".field_names) |field|
        different |= @field(a, field) ^ @field(b, field);
    return different == 0;
}

fn drawRow(r: *Renderer, y: usize, cursor_x: usize, shape: c.GhosttyCursorStyle, colors: *const Colors, dst: []u32, stride: usize) void {
    var raw: c.GhosttyCellsView = undefined;
    check(c.ghostty_render_state_row_get(r.iter, c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS_RAW, &raw));
    check(c.ghostty_render_state_row_get(r.iter, c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, @ptrCast(&r.cells)));
    var sel = c.GhosttyRenderStateRowSelection{ .size = @sizeOf(c.GhosttyRenderStateRowSelection) };
    const selected = c.ghostty_render_state_row_get(r.iter, c.GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &sel) == c.GHOSTTY_SUCCESS;
    const prev = r.previous[y * r.cols ..][0..r.cols];
    var left = r.cols;
    var right: usize = 0;
    var gap_start: usize = 0;
    var gap_end: usize = 0;
    const fg = r.pixel(colors.foreground);
    const cursor = if (colors.cursor_has_value) r.pixel(colors.cursor) else fg;
    var cx = cursor_x;
    var preedit_x: usize = hidden;
    if ((metal or wayland) and cx != hidden and r.preeditWidth() != 0) {
        preedit_x = @min(cx, r.cols -| r.preeditWidth());
        // At the right edge, moving the preedit left can land on a wide tail.
        if (preedit_x > 0 and getCell(raw.ptr[preedit_x - 1], c.GHOSTTY_CELL_DATA_WIDE, c.GhosttyCellWide) == c.GHOSTTY_CELL_WIDE_WIDE)
            preedit_x -= 1;
        r.cursor_x = preedit_x;
        cx = hidden;
    }
    var last: RowStyle = .{};
    var x: usize = 0;
    while (x < r.cols) {
        if ((metal or wayland) and x == preedit_x) {
            const end = r.drawPreedit(x, y, fg, prev, dst, stride);
            if (end > x) {
                left = @min(left, x);
                right = end;
                x = end;
                continue;
            }
        }
        var cell = Cell{ .fg = fg, .bg = r.background };
        const data = raw.ptr[x];
        const entry = &r.plain[(data *% 11400714819323198485) >> 56];
        var cluster = false;
        if (entry.width == 1 and entry.raw == data) {
            cell.cp = entry.cp;
            // Most dirty rows still contain many unchanged plain cells.
            if (!selected and cx != x and sameCell(prev[x], cell)) {
                x += 1;
                continue;
            }
        } else if (entry.width == 2 and entry.raw == data and x + 1 < r.cols) {
            cell.cp = entry.cp;
            cell.width = 2;
        } else cluster = r.decode(data, x, colors, &cell, entry, &last);
        if (cell.cp == 0x10eeee) cell.cp = 0;
        const highlight = selected and x <= sel.end_x and x + cell.width > sel.start_x;
        if (highlight != (cell.flags & c.GHOSTTY_STYLE_FLAG_INVERSE != 0)) std.mem.swap(u32, &cell.fg, &cell.bg);
        if (cx >= x and cx < x + cell.width) {
            cell.cursor = @intCast(1 + shape);
            if (shape == c.GHOSTTY_CURSOR_STYLE_BLOCK) {
                cell.fg = cell.bg;
                cell.bg = cursor;
                if (cell.fg == cell.bg) cell.fg ^= 0xffffff;
            }
        }
        if (cell.line == 0xffffffff) cell.line = cell.fg;
        if (cluster or !sameCell(prev[x], cell) or (cell.cursor != 0 and r.cursor_color != cursor)) {
            var cps: [16]u32 = undefined;
            const extra = if (cluster and cell.cp != 0) r.marks(&cps) else &.{};
            if (metal) {
                r.font.append(x, y, cell, cursor, extra);
            } else {
                const p = dst[x * r.font.cw ..];
                var underlay = false;
                for (r.kitty.images.items) |image| {
                    if (image.layer == c.GHOSTTY_IMAGE_LAYER_ABOVE_TEXT) break;
                    if (image.layer == c.GHOSTTY_IMAGE_LAYER_BELOW_BACKGROUND and cell.bg != r.background) continue;
                    const rect = Rect{ .x = x * r.font.cw, .y = y * r.font.ch, .w = cell.width * r.font.cw, .h = r.font.ch };
                    if (rect.x >= image.x + image.w or rect.x + rect.w <= image.x or rect.y >= image.y + image.h or rect.y + rect.h <= image.y) continue;
                    if (!underlay) {
                        for (0..rect.h) |row| @memset(p[row * stride ..][0..rect.w], cell.bg);
                        underlay = true;
                    }
                    Kitty.paint(image, p, stride, rect, r.bgr);
                }
                r.font.drawOver(p, stride, cell, extra, underlay);
                if (cell.flags != 0 or cell.cursor != 0) r.decorate(cell, p, stride, cursor);
            }
            prev[x] = cell;
            if (cluster) prev[x].width = 0;
            if (cell.width == 2) prev[x + 1].width = 0;
            if (left > x) {
                left = x;
            } else if (x - right > gap_end - gap_start) {
                gap_start = right;
                gap_end = x;
            }
            right = x + cell.width;
        }
        x += cell.width;
    }
    if (metal) return;
    // Skip the widest gap between updates in separate panes or status items.
    if (gap_end - gap_start >= 4) {
        r.span(y, left, gap_start);
        left = gap_end;
    }
    r.span(y, left, right);
}

pub fn render(r: *Renderer, vt: c.GhosttyTerminal, pixels: []u32, stride: usize) void {
    check(c.ghostty_render_state_update(r.state, vt));
    var colors = Colors{ .size = @sizeOf(Colors) };
    var cursor = Cursor{ .size = @sizeOf(Cursor) };
    var dirty: c.GhosttyRenderStateDirty = undefined;
    check(c.ghostty_render_state_get(r.state, c.GHOSTTY_RENDER_STATE_DATA_COLORS, &colors));
    check(c.ghostty_render_state_get(r.state, c.GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor));
    check(c.ghostty_render_state_get(r.state, c.GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty));
    check(c.ghostty_render_state_get(r.state, c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, @ptrCast(&r.iter)));
    // Invalidate both old and new spans. An image-only update may have no dirty VT rows.
    var first = r.rows;
    var end: usize = 0;
    for (0..2) |pass| {
        if (pass == 1) r.kitty.collect(vt, r.state, r.font.cw, r.font.ch, r.cols * r.font.cw, r.rows * r.font.ch);
        for (r.kitty.images.items) |image| {
            first = @min(first, image.y / r.font.ch);
            end = @max(end, @min(r.rows, (image.y + image.h + r.font.ch - 1) / r.font.ch));
        }
    }
    if (first < end) @memset(r.previous[first * r.cols .. end * r.cols], .{ .width = 0 });
    const composing = r.preeditWidth() != 0;
    const cy: usize = if ((cursor.visible or composing) and cursor.viewport_has_value) cursor.viewport_y else hidden;
    r.cursor_x = if (cy == hidden) hidden else cursor.viewport_x;
    const bg = r.pixel(colors.background);
    const margins = r.fresh or bg != r.background;
    if (metal and !r.fresh and bg != r.background) @memset(r.previous, .{ .width = 0 });
    r.background = bg;
    r.count = 0;
    if (metal) r.font.begin();
    var y: usize = 0;
    while (c.ghostty_render_state_row_iterator_next(r.iter)) : (y += 1) {
        var changed = (y >= first and y < end) or margins or dirty == c.GHOSTTY_RENDER_STATE_DIRTY_FULL or y == cy or y == r.cursor_y;
        if (!changed and dirty == c.GHOSTTY_RENDER_STATE_DIRTY_PARTIAL)
            check(c.ghostty_render_state_row_get(r.iter, c.GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY, &changed));
        if (changed) {
            const cx: usize = if (y == cy) cursor.viewport_x else hidden;
            r.drawRow(y, cx, cursor.visual_style, &colors, pixels[y * r.font.ch * stride ..], stride);
        }
    }
    if (!metal) for (r.kitty.images.items) |image| {
        if (image.layer == c.GHOSTTY_IMAGE_LAYER_ABOVE_TEXT)
            Kitty.paint(image, pixels, stride, .{ .x = 0, .y = 0, .w = r.cols * r.font.cw, .h = r.rows * r.font.ch }, r.bgr);
    };
    if (!metal and margins) {
        const w = r.cols * r.font.cw;
        const h = r.rows * r.font.ch;
        for (0..h) |row| @memset(pixels[row * stride + w ..][0 .. stride - w], bg);
        @memset(pixels[h * stride ..], bg);
        r.damage[0] = .{ .x = 0, .y = 0, .w = stride, .h = pixels.len / stride };
        r.count = 1;
    }
    r.fresh = false;
    r.cursor_y = cy;
    r.cursor_color = r.pixel(if (colors.cursor_has_value) colors.cursor else colors.foreground);
    check(c.ghostty_render_state_clean(r.state));
}
