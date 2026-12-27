//! Where widgets go. Every widget takes a Rect; these cut one rectangle
//! into many. Plain values without a `Ui`: nothing is measured twice and
//! nothing moves between frames.
//!
//!     var col = layout.column(area, .{ .gap = 8, .pad = 12 });
//!     ui.label(col.next(24), "Name", .{});
//!     var row = layout.row(col.next(34), .{ .gap = 8 });
//!     const ok = row.last(90);          // from the far end
//!     _ = ui.textField(row.rest(), "name", s.name.ref(), .{});

const std = @import("std");
const canvas = @import("../canvas.sig");

const Rect = canvas.Rect;

pub const Axis = enum { x, y };

pub const Options = struct {
    gap: f32 = 0,
    /// Space inside the edges.
    pad: f32 = 0,
};

/// Hands out pieces of a rectangle one after another.
pub const Stack = struct {
    axis: Axis,
    gap: f32,
    area: Rect,

    /// The next piece, `size` long along the axis (not beyond what is left).
    pub fn next(s: *Stack, size: f32) Rect {
        var r = s.area;
        if (s.axis == .y) {
            r.h = std.math.clamp(size, 0, s.area.h);
            s.drop(size + s.gap);
        } else {
            r.w = std.math.clamp(size, 0, s.area.w);
            s.drop(size + s.gap);
        }
        return r;
    }

    /// The next piece from the far end.
    pub fn last(s: *Stack, size: f32) Rect {
        var r = s.area;
        if (s.axis == .y) {
            r.h = std.math.clamp(size, 0, s.area.h);
            r.y = s.area.bottom() - r.h;
            s.area.h = @max(0, s.area.h - size - s.gap);
        } else {
            r.w = std.math.clamp(size, 0, s.area.w);
            r.x = s.area.right() - r.w;
            s.area.w = @max(0, s.area.w - size - s.gap);
        }
        return r;
    }

    /// Leave `size` empty (without a gap).
    pub fn skip(s: *Stack, size: f32) void {
        s.drop(size);
    }

    fn drop(s: *Stack, size: f32) void {
        if (s.axis == .y) {
            const d = @min(size, s.area.h);
            s.area.y += d;
            s.area.h -= d;
        } else {
            const d = @min(size, s.area.w);
            s.area.x += d;
            s.area.w -= d;
        }
    }

    /// Everything left.
    pub fn rest(s: *const Stack) Rect {
        return s.area;
    }
};

pub fn column(r: Rect, o: Options) Stack {
    return .{ .axis = .y, .gap = o.gap, .area = r.inset(o.pad) };
}

pub fn row(r: Rect, o: Options) Stack {
    return .{ .axis = .x, .gap = o.gap, .area = r.inset(o.pad) };
}

/// A column inside a scroll area: no lower end. `used` is its height so far.
pub const Page = struct {
    x: f32,
    y: f32,
    w: f32,
    gap: f32,
    top: f32,

    pub fn next(p: *Page, h: f32) Rect {
        const r = Rect.init(p.x, p.y, p.w, h);
        p.y += h + p.gap;
        return r;
    }
    pub fn skip(p: *Page, h: f32) void {
        p.y += h;
    }
    pub fn used(p: *const Page) f32 {
        return @max(0, p.y - p.gap - p.top);
    }
};

pub fn page(r: Rect, gap: f32) Page {
    return .{ .x = r.x, .y = r.y, .w = r.w, .gap = gap, .top = r.y };
}

/// One part of a `flex`: a fixed size, or a share of what is left over.
pub const Part = struct {
    px: f32 = 0,
    share: f32 = 0,
    min: f32 = 0,
    max: f32 = std.math.floatMax(f32),
};

/// Divide `r` along `axis` among `parts`, `gap` apart, into `out`. Shares
/// that hit their min or max give the rest to the others.
pub fn flex(r: Rect, axis: Axis, gap: f32, parts: []const Part, out: []Rect) void {
    std.debug.assert(out.len >= parts.len and parts.len <= 64);
    if (parts.len == 0) return;
    const long = if (axis == .x) r.w else r.h;
    var size: [64]f32 = undefined;
    var fixed: [64]bool = @splat(false);
    var left = @max(0, long - gap * @as(f32, @floatFromInt(parts.len - 1)));
    for (parts, 0..) |p, i| {
        if (p.share > 0) continue;
        fixed[i] = true;
        size[i] = std.math.clamp(p.px, p.min, @max(p.min, p.max));
        left -= size[i];
    }
    while (true) {
        var shares: f32 = 0;
        for (parts, 0..) |p, i| {
            if (!fixed[i]) shares += p.share;
        }
        if (shares == 0) break;
        var again = false;
        const room = @max(0, left);
        for (parts, 0..) |p, i| {
            if (fixed[i]) continue;
            const want = room * p.share / shares;
            size[i] = std.math.clamp(want, p.min, @max(p.min, p.max));
            if (size[i] != want) {
                fixed[i] = true;
                left -= size[i];
                again = true;
                break;
            }
        }
        if (!again) break;
    }
    var at = if (axis == .x) r.x else r.y;
    for (out[0..parts.len], size[0..parts.len]) |*o, s| {
        o.* = if (axis == .x) Rect.init(at, r.y, s, r.h) else Rect.init(r.x, at, r.w, s);
        at += s + gap;
    }
}

/// Cells of equal size, row by row.
pub const Grid = struct {
    area: Rect,
    cols: usize,
    gap: f32,
    cell_w: f32,
    cell_h: f32,
    n: usize = 0,

    pub fn next(g: *Grid) Rect {
        const r = g.cell(g.n);
        g.n += 1;
        return r;
    }
    pub fn cell(g: *const Grid, i: usize) Rect {
        return Rect.init(
            g.area.x + (g.cell_w + g.gap) * @as(f32, @floatFromInt(i % g.cols)),
            g.area.y + (g.cell_h + g.gap) * @as(f32, @floatFromInt(i / g.cols)),
            g.cell_w,
            g.cell_h,
        );
    }
    /// The height `count` cells take.
    pub fn height(g: *const Grid, count: usize) f32 {
        const rows: f32 = @floatFromInt((count + g.cols - 1) / g.cols);
        return @max(0, rows * (g.cell_h + g.gap) - g.gap);
    }
};

/// As many columns at least `min_w` wide as fit (one at the least).
pub fn grid(r: Rect, min_w: f32, cell_h: f32, gap: f32) Grid {
    const n = @floor((r.w + gap) / @max(1, min_w + gap));
    const cols: usize = @intFromFloat(std.math.clamp(n, 1, 1024));
    const c: f32 = @floatFromInt(cols);
    return .{ .area = r, .cols = cols, .gap = gap, .cell_w = @max(0, (r.w - gap * (c - 1)) / c), .cell_h = cell_h };
}

/// Pieces of different widths that move to a new line when one is full.
pub const Wrap = struct {
    area: Rect,
    gap: f32,
    line_h: f32,
    x: f32 = 0,
    y: f32 = 0,

    pub fn next(w: *Wrap, width: f32) Rect {
        const size = @min(width, w.area.w);
        if (w.x > 0 and w.x + size > w.area.w + 0.01) {
            w.x = 0;
            w.y += w.line_h + w.gap;
        }
        const r = Rect.init(w.area.x + w.x, w.area.y + w.y, size, w.line_h);
        w.x += size + w.gap;
        return r;
    }
    /// The height so far.
    pub fn height(w: *const Wrap) f32 {
        return if (w.x == 0 and w.y == 0) 0 else w.y + w.line_h;
    }
};

pub fn wrap(r: Rect, line_h: f32, gap: f32) Wrap {
    return .{ .area = r, .gap = gap, .line_h = line_h };
}

/// A w x h box in the middle of `r` (no larger than it).
pub fn center(r: Rect, w: f32, h: f32) Rect {
    const cw = @min(w, r.w);
    const ch = @min(h, r.h);
    return Rect.init(r.x + (r.w - cw) / 2, r.y + (r.h - ch) / 2, cw, ch);
}

/// Different space on each side.
pub fn padded(r: Rect, left: f32, top: f32, right: f32, bottom: f32) Rect {
    return Rect.init(r.x + left, r.y + top, @max(0, r.w - left - right), @max(0, r.h - top - bottom));
}

/// How much room there is, for pages that rearrange themselves.
pub const SizeClass = enum(u8) {
    /// Below 640: one column, the sidebar becomes a sheet.
    small,
    /// Below 1000.
    medium,
    /// Below 1500.
    large,
    wide,

    pub fn of(width: f32) SizeClass {
        return if (width < 640) .small else if (width < 1000) .medium else if (width < 1500) .large else .wide;
    }
    pub fn atLeast(a: SizeClass, b: SizeClass) bool {
        return @intFromEnum(a) >= @intFromEnum(b);
    }
};

/// The class of an area at the theme's text size: large text needs a page to
/// rearrange itself earlier.
pub fn sizeClass(ui: anytype, r: Rect) SizeClass {
    return SizeClass.of(r.w * 14 / ui.theme.options.font_size);
}

const testing = std.testing;

test "stacks cut from both ends and never go negative" {
    var c = column(Rect.init(10, 10, 100, 100), .{ .gap = 5, .pad = 10 });
    try testing.expectEqual(Rect.init(20, 20, 80, 30), c.next(30));
    try testing.expectEqual(Rect.init(20, 80, 80, 20), c.last(20));
    try testing.expectEqual(Rect.init(20, 55, 80, 20), c.rest());
    _ = c.next(500);
    try testing.expectEqual(@as(f32, 0), c.rest().h);
    try testing.expectEqual(@as(f32, 0), c.next(10).h);
    var r = row(Rect.init(0, 0, 50, 20), .{ .gap = 4 });
    try testing.expectEqual(Rect.init(40, 0, 10, 20), r.last(10));
    try testing.expectEqual(Rect.init(0, 0, 36, 20), r.rest());
}

test "flex shares what fixed parts leave, within min and max" {
    var out: [4]Rect = undefined;
    flex(Rect.init(0, 0, 330, 10), .x, 10, &.{ .{ .px = 100 }, .{ .share = 1 }, .{ .share = 3 } }, &out);
    try testing.expectEqual(@as(f32, 52.5), out[1].w);
    try testing.expectEqual(@as(f32, 157.5), out[2].w);
    try testing.expectEqual(@as(f32, 330), out[2].right());
    flex(Rect.init(0, 0, 300, 10), .x, 0, &.{ .{ .share = 1, .min = 200 }, .{ .share = 1 }, .{ .share = 1, .max = 20 } }, &out);
    try testing.expectEqual(@as(f32, 200), out[0].w);
    try testing.expectEqual(@as(f32, 80), out[1].w);
    try testing.expectEqual(@as(f32, 20), out[2].w);
}

test "grid and wrap" {
    var g = grid(Rect.init(0, 0, 310, 500), 100, 50, 5);
    try testing.expectEqual(@as(usize, 3), g.cols);
    _ = g.next();
    _ = g.next();
    _ = g.next();
    try testing.expectEqual(@as(f32, 55), g.next().y);
    try testing.expectEqual(@as(f32, 105), g.height(4));
    try testing.expectEqual(@as(usize, 1), grid(Rect.init(0, 0, 10, 10), 100, 50, 5).cols);
    var w = wrap(Rect.init(0, 0, 100, 0), 20, 5);
    try testing.expectEqual(@as(f32, 0), w.height());
    _ = w.next(60);
    try testing.expectEqual(Rect.init(0, 25, 60, 20), w.next(60));
    try testing.expectEqual(Rect.init(0, 50, 100, 20), w.next(900));
    try testing.expectEqual(@as(f32, 70), w.height());
    try testing.expectEqual(SizeClass.medium, SizeClass.of(800));
    try testing.expect(SizeClass.wide.atLeast(.large));
}
