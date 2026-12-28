//! Boxes in a row or a column that share the room between them.
const std = @import("std");
const st = @import("style.sig");
const boxes = @import("boxes.sig");
const layout = @import("layout.sig");
const Box = boxes.Box;
const Layout = layout.Layout;
const Oom = boxes.Oom;
const Place = st.Place;
const inf = std.math.inf(f32);

const Item = struct {
    b: *Box,
    base: f32 = 0,
    size: f32 = 0,
    min: f32 = 0,
    max: f32 = inf,
    /// Margins along and across.
    mm: f32 = 0,
    mc: f32 = 0,
    cross: f32 = 0,
    asc: f32 = 0,
    at: f32 = 0,
    done: bool = false,
    how: Place = .stretch,
    fn outer(i: *const Item) f32 {
        return i.size + i.mm;
    }
};

pub fn gapOf(b: *const Box, axis: u1, base: ?f32) f32 {
    const g = if (axis == 0) b.style.col_gap else b.style.row_gap;
    return if (g.kind == .normal) 0 else @max(0, g.or0(base));
}
fn isRow(b: *const Box) bool {
    return b.style.flex_dir == .row or b.style.flex_dir == .row_reverse;
}
/// The children that take part, by `order`.
pub fn items(l: *Layout, b: *Box) Oom![]*Box {
    var n: usize = 0;
    var c = b.first;
    while (c) |x| : (c = x.next) n += @intFromBool(x.out != .absolute);
    const r = try l.a.alloc(*Box, n);
    n = 0;
    c = b.first;
    while (c) |x| : (c = x.next) {
        x.up = b;
        if (x.out == .absolute) {
            x.static_up = b;
            x.static = .{ b.left(), b.head() };
            continue;
        }
        // (in order, and stable)
        var i = n;
        while (i > 0 and r[i - 1].style.order > x.style.order) : (i -= 1) r[i] = r[i - 1];
        r[i] = x;
        n += 1;
    }
    return r;
}
pub fn sizes(l: *Layout, b: *Box) Oom![2]f32 {
    var r = [2]f32{ 0, 0 };
    const row = isRow(b);
    const gap = gapOf(b, 0, null);
    var n: f32 = 0;
    var c = b.first;
    while (c) |x| : (c = x.next) {
        if (x.out == .absolute) continue;
        var z = try l.outer(x);
        if (row) {
            const m = x.m[1] + x.m[3];
            if (x.style.basis.kind == .px and !x.style.basis.hasPct() and x.style.basis.px > 0) {
                const w = (try l.given(x, x.style.basis, 0, 0)).? + m;
                z[1] = if (x.style.grow > 0) @max(z[1], w) else @max(z[0], w);
            }
            if (x.style.shrink == 0) z[0] = z[1];
            if (x.style.clips() and x.style.min_w.kind == .auto and x.style.shrink > 0) z[0] = @min(z[0], x.edges(0) + m);
            r[1] += z[1];
            if (b.style.flex_wrap == .no) r[0] += z[0] else r[0] = @max(r[0], z[0]);
        } else r = .{ @max(r[0], z[0]), @max(r[1], z[1]) };
        n += 1;
    }
    if (row and n > 1) {
        r[1] += gap * (n - 1);
        if (b.style.flex_wrap == .no) r[0] += gap * (n - 1);
    }
    return r;
}

fn resolve(list: []Item, room: f32, gap: f32) void {
    var sum: f32 = gap * @as(f32, @floatFromInt(list.len -| 1));
    for (list) |*i| {
        i.size = std.math.clamp(i.base, i.min, @max(i.min, i.max));
        sum += i.outer();
    }
    const grow = sum < room;
    for (list) |*i| {
        const k = if (grow) i.b.style.grow else i.b.style.shrink;
        i.done = k == 0 or (grow and i.base > i.size) or (!grow and i.base < i.size);
    }
    for (0..list.len + 1) |_| {
        var free = room - gap * @as(f32, @floatFromInt(list.len -| 1));
        var k: f32 = 0;
        var weight: f32 = 0;
        var open = false;
        for (list) |*i| {
            free -= i.mm + if (i.done) i.size else i.base;
            if (i.done) continue;
            open = true;
            k += if (grow) i.b.style.grow else i.b.style.shrink;
            weight += i.b.style.shrink * @max(0, i.base - i.b.edges(0) * 0);
        }
        if (!open) return;
        if (k < 1) {
            // Together less than one: only that part of the room
            const whole = blk: {
                var f = room - gap * @as(f32, @floatFromInt(list.len -| 1));
                for (list) |*i| f -= i.mm + i.base;
                break :blk f;
            };
            if (@abs(whole * k) < @abs(free)) free = whole * k;
        }
        var off: f32 = 0;
        for (list) |*i| if (!i.done) {
            const want = i.base + if (grow) @max(0, free) * i.b.style.grow / k else if (weight > 0) @min(0, free) * i.b.style.shrink * i.base / weight else 0;
            i.size = std.math.clamp(want, i.min, @max(i.min, i.max));
            i.at = i.size - want;
            off += i.at;
        };
        for (list) |*i| if (!i.done) {
            if (@abs(off) < 0.001 or (off > 0 and i.at > 0) or (off < 0 and i.at < 0)) i.done = true;
        };
    }
}

pub fn effective(x: *const Box, b: *const Box) Place {
    const a = if (x.style.align_self == .auto) b.style.align_items else x.style.align_self;
    return if (a == .normal or a == .auto) .stretch else a;
}

pub fn lay(l: *Layout, b: *Box, cw: f32) Oom!f32 {
    const s = b.style;
    const row = isRow(b);
    const kids = try items(l, b);
    const list = try l.a.alloc(Item, kids.len);
    b.base = null;
    b.base_last = null;
    const gap = gapOf(b, if (row) 0 else 1, if (row) cw else b.known);
    const cross_gap = gapOf(b, if (row) 1 else 0, if (row) b.known else cw);
    const single = s.flex_wrap == .no;
    // 1. What each would like along the line
    for (kids, list) |x, *i| {
        l.edgesOf(x, cw);
        const xs = x.style;
        i.* = .{ .b = x, .how = effective(x, b) };
        i.mm = if (row) x.m[1] + x.m[3] else x.m[0] + x.m[2];
        i.mc = if (row) x.m[0] + x.m[2] else x.m[1] + x.m[3];
        const auto_cross = if (row) xs.margin[0].kind == .auto or xs.margin[2].kind == .auto else xs.margin[1].kind == .auto or xs.margin[3].kind == .auto;
        const free_cross = if (row) xs.height.kind == .auto or (xs.height.hasPct() and b.known == null) else xs.width.kind == .auto;
        if (i.how == .stretch and (auto_cross or !free_cross)) i.how = if (auto_cross) .start else .start;
        const plain = x.kind != .replaced;
        if (row) {
            const want: ?f32 = if (xs.basis.kind == .auto) try l.given(x, xs.width, cw, 0) else try l.given(x, xs.basis, cw, 0);
            const z = try l.sizesOf(x);
            l.edgesOf(x, cw);
            i.base = want orelse blk: {
                if (xs.ratio > 0) {
                    if (try l.given(x, xs.height, b.known, 1)) |h| break :blk h * xs.ratio;
                    if (i.how == .stretch and single) if (b.known) |h| break :blk (h - i.mc) * xs.ratio;
                }
                // (percentages of padding count now)
                break :blk if (plain and xs.width.kind != .px) (try l.inner(x))[1] + x.edges(0) else z[1];
            };
            if (xs.min_w.kind == .auto) {
                if (!xs.clips()) {
                    var m = (try l.inner(x))[0] + x.edges(0);
                    if (!plain and xs.width.kind == .auto and xs.max_w.hasPct()) m = 0;
                    if (try l.given(x, xs.width, cw, 0)) |w| m = @min(m, w);
                    if (try l.given(x, xs.max_w, cw, 0)) |w| m = @min(m, w);
                    i.min = m;
                }
            } else i.min = try l.given(x, xs.min_w, cw, 0) orelse 0;
            i.min = @max(i.min, x.edges(0));
            i.max = try l.given(x, xs.max_w, cw, 0) orelse inf;
        } else {
            // `flex: 1` means a share of a height; there may be none yet.
            const want: ?f32 = if (xs.basis.kind == .auto) try l.given(x, xs.height, b.known, 1) else if (b.known == null and xs.basis.is0()) null else try l.given(x, xs.basis, b.known, 1);
            const w = try across(l, x, i, cw, single);
            const need = want == null or (xs.min_h.kind == .auto and !xs.clips());
            const h = if (need) try l.heightFor(x, .{ .w = cw, .fix_w = w }) else 0;
            i.base = want orelse h;
            if (xs.min_h.kind == .auto) {
                if (!xs.clips()) i.min = if (try l.given(x, xs.height, b.known, 1)) |v| @min(v, h) else if ((want != null and want.? == 0) or xs.basis.kind == .auto or xs.basis.kind == .px) h else 0;
            } else i.min = try l.given(x, xs.min_h, b.known, 1) orelse 0;
            i.min = @max(i.min, x.edges(1));
            i.max = try l.given(x, xs.max_h, b.known, 1) orelse inf;
            if (i.max < i.min and xs.min_h.kind == .auto) i.min = @max(i.max, x.edges(1));
        }
    }
    // 2. Lines
    var room: f32 = if (row) cw else b.known orelse blk: {
        var sum = gap * @as(f32, @floatFromInt(list.len -| 1));
        for (list) |*i| sum += std.math.clamp(i.base, i.min, @max(i.min, i.max)) + i.mm;
        break :blk std.math.clamp(sum, b.lo_h, @max(b.lo_h, b.hi_h));
    };
    if (!row and b.known == null and !single and b.hi_h < inf) room = b.hi_h;
    const Row = struct { from: usize, to: usize, cross: f32 = 0, asc: f32 = 0, at: f32 = 0 };
    const rows = try l.a.alloc(Row, list.len + 1);
    var n: usize = 0;
    var in0: usize = 0;
    while (in0 < list.len) {
        var e = in0;
        var sum: f32 = 0;
        while (e < list.len) : (e += 1) {
            const i = &list[e];
            const w = std.math.clamp(i.base, i.min, @max(i.min, i.max)) + i.mm + if (e > in0) gap else 0;
            if (!single and e > in0 and sum + w > room + 0.02) break;
            sum += w;
        }
        rows[n] = .{ .from = in0, .to = e };
        n += 1;
        in0 = e;
    }
    // 3. Sizes along, then across
    var total: f32 = cross_gap * @as(f32, @floatFromInt(n -| 1));
    for (rows[0..n]) |*r| {
        resolve(list[r.from..r.to], room, gap);
        var asc: f32 = 0;
        var desc: f32 = 0;
        for (list[r.from..r.to]) |*i| {
            if (row) {
                i.cross = try l.heightFor(i.b, .{ .w = cw, .h = b.known, .fix_w = i.size });
                if (i.how == .baseline) {
                    i.asc = i.b.m[0] + (i.b.base orelse i.cross);
                    asc = @max(asc, i.asc);
                    desc = @max(desc, i.cross + i.mc - i.asc);
                }
            } else i.cross = try across(l, i.b, i, cw, single);
            r.cross = @max(r.cross, i.cross + i.mc);
        }
        r.asc = asc;
        r.cross = @max(r.cross, asc + desc);
        total += r.cross;
    }
    const across_room: ?f32 = if (row) b.known orelse if (total < b.lo_h) b.lo_h else if (total > b.hi_h) b.hi_h else null else cw;
    if (single and n > 0) {
        if (across_room) |x| rows[0].cross = x;
        rows[0].at = 0;
    } else {
        var free = if (across_room) |x| x - total else 0;
        if (free > 0 and (s.align_content == .normal or s.align_content == .stretch) and n > 0) {
            for (rows[0..n]) |*r| r.cross += free / @as(f32, @floatFromInt(n));
            free = 0;
        }
        const sp = spread(s.align_content, free, n);
        var at = sp[0];
        for (rows[0..n]) |*r| {
            r.at = at;
            at += r.cross + cross_gap + sp[1];
        }
    }
    const height_all = if (row) (if (single and n > 0) rows[0].cross else total) else room;
    const cross_all = if (row) across_room orelse height_all else cw;
    // 4. Places
    const reverse = s.flex_dir == .row_reverse or s.flex_dir == .column_reverse;
    const mirror = if (row) reverse != s.rtl else reverse;
    for (rows[0..n]) |*r| {
        const part = list[r.from..r.to];
        var free = room - gap * @as(f32, @floatFromInt(part.len - 1));
        var autos: f32 = 0;
        for (part) |*i| {
            free -= i.outer();
            const m = &i.b.style.margin;
            const a, const z = if (row) .{ m[3].kind == .auto, m[1].kind == .auto } else .{ m[0].kind == .auto, m[2].kind == .auto };
            autos += @floatFromInt(@as(u8, @intFromBool(a)) + @intFromBool(z));
        }
        var sp = [2]f32{ 0, 0 };
        var each: f32 = 0;
        if (autos > 0) {
            if (free > 0) each = free / autos;
        } else sp = spread(switch (s.justify_content) {
            .left => if (row and mirror) .end else .start,
            .right => if (row and !mirror) .end else .start,
            else => |x| x,
        }, free, part.len);
        var at = sp[0];
        for (part) |*i| {
            const x = i.b;
            const m = &x.style.margin;
            const first, const last = if (row) .{ m[if (mirror) 1 else 3].kind == .auto, m[if (mirror) 3 else 1].kind == .auto } else .{ m[if (mirror) 2 else 0].kind == .auto, m[if (mirror) 0 else 2].kind == .auto };
            if (first) at += each;
            var in = boxes.Space{ .w = cw, .h = b.known, .fix_w = i.size };
            if (!row) in = .{ .w = cw, .h = b.known, .fix_w = i.cross, .fix_h = i.size };
            if (i.how == .stretch) {
                if (row) {
                    in.fix_h = try l.clampH(x, r.cross - i.mc, b.known);
                } else in.fix_w = try l.clampW(x, r.cross - i.mc, cw);
            }
            // (nothing is gained by asking for the height it has)
            if (row and in.fix_h != null and x.laid != null and in.fix_h.? == x.h and x.known == null and !needs(x)) in.fix_h = null;
            try l.box(x, in);
            i.cross = if (row) x.h else x.w;
            // Along
            const lead = if (row) x.m[if (mirror) 1 else 3] else x.m[if (mirror) 2 else 0];
            const size = if (row) x.w else x.h;
            var p = at + lead;
            at += size + i.mm + gap + sp[1];
            if (last) at += each;
            if (mirror) p = room - p - size;
            // Across
            const left = r.cross - i.cross - i.mc;
            const a, const z = if (row) .{ m[0].kind == .auto, m[2].kind == .auto } else .{ m[3].kind == .auto, m[1].kind == .auto };
            var c = if (row) x.m[0] else x.m[3];
            if (a or z) {
                if (left > 0) c += if (a and z) left / 2 else if (a) left else 0;
            } else c += switch (i.how) {
                .center => left / 2,
                .end, .right => left,
                .baseline => if (row) r.asc - i.asc else 0,
                .stretch, .start => if (!row and s.rtl) left else 0,
                else => 0,
            };
            if (!row and s.rtl and i.how == .end) c = x.m[3];
            c += r.at;
            if (s.flex_wrap == .reverse) c = cross_all - c - i.cross + (if (row) x.m[0] - x.m[2] else x.m[3] - x.m[1]);
            x.x = b.left() + if (row) p else c;
            x.y = b.head() + if (row) c else p;
            if (b.base == null) if (x.base) |v| {
                b.base = x.y + v;
            };
        }
    }
    if (b.base == null and list.len > 0) b.base = list[0].b.y + list[0].b.h;
    b.base_last = b.base;
    return height_all;
}
/// Something inside counts on the height that is given.
fn needs(x: *const Box) bool {
    if (x.kind != .block or x.centered) return true;
    var c = x.first;
    while (c) |k| : (c = k.next) if (k.style.height.hasPct() or k.style.min_h.hasPct() or k.out == .absolute) return true;
    return false;
}
/// The width of an item of a column.
fn across(l: *Layout, x: *Box, i: *Item, cw: f32, single: bool) Oom!f32 {
    const s = x.style;
    if (try l.given(x, s.width, cw, 0)) |w| return l.clampW(x, w, cw);
    if (i.how == .stretch and single and x.kind != .replaced) return l.clampW(x, cw - i.mc, cw);
    if (x.kind == .replaced or s.ratio > 0) {
        x.laid = null;
        try l.box(x, .{ .w = cw, .shrink = true });
        return x.w;
    }
    const z = try l.inner(x);
    const e = x.edges(0);
    return l.clampW(x, @max(z[0] + e, @min(cw - i.mc, z[1] + e)), cw);
}
/// Room before the first and extra room between.
pub fn spread(how: Place, free: f32, n: usize) [2]f32 {
    const k: f32 = @floatFromInt(n);
    return switch (how) {
        .end, .right => .{ free, 0 },
        .center => .{ free / 2, 0 },
        .between => if (free > 0 and n > 1) .{ 0, free / (k - 1) } else .{ 0, 0 },
        .around => if (free > 0 and n > 0) .{ free / k / 2, free / k } else .{ free / 2 * @as(f32, if (free < 0) 1 else 0), 0 },
        .evenly => if (free > 0) .{ free / (k + 1), free / (k + 1) } else .{ free / 2 * @as(f32, if (free < 0) 1 else 0), 0 },
        else => .{ 0, 0 },
    };
}
/// Where an absolute child without offsets stands: as if alone.
pub fn standing(b: *const Box, x: *const Box) [2]f32 {
    const row = b.kind == .grid or isRow(b);
    const s = b.style;
    const fw = b.innerW() - x.w - x.m[1] - x.m[3];
    const fh = b.innerH() - x.h - x.m[0] - x.m[2];
    const self = effective(x, b);
    const main: Place = if (b.kind == .grid) (if (x.style.justify_self != .auto) x.style.justify_self else s.justify_items) else s.justify_content;
    const f = struct {
        fn at(how: Place, free: f32, back: bool) f32 {
            return switch (how) {
                .center, .around, .evenly => free / 2,
                .end, .right => if (back) 0 else free,
                else => if (back) free else 0,
            };
        }
    }.at;
    const back = s.flex_dir == .row_reverse or s.flex_dir == .column_reverse;
    return .{
        b.left() + if (row) f(main, fw, back != s.rtl) else f(self, fw, s.rtl),
        b.head() + if (row) f(self, fh, false) else f(main, fh, back),
    };
}
