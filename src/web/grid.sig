//! Boxes in rows and columns whose sizes are asked for by the style.
const std = @import("std");
const st = @import("style.sig");
const css = @import("css.sig");
const boxes = @import("boxes.sig");
const layout = @import("layout.sig");
const flex = @import("flex.sig");
const Box = boxes.Box;
const Layout = layout.Layout;
const Oom = boxes.Oom;
const Place = st.Place;
const inf = std.math.inf(f32);
const max_tracks = 400;

const Item = struct { b: *Box, at: [2]i32 = .{ 0, 0 }, n: [2]i32 = .{ 1, 1 }, set: [2]bool = .{ false, false } };
const Track = struct { how: st.Track, base: f32 = 0, limit: f32 = 0, at: f32 = 0, empty: bool = false };
const Axis = struct {
    s: *const st.Tracks,
    /// How often the part in repeat(auto-…) stands there.
    reps: u32 = 1,
    n: i32 = 0,
    fn track(a: *const Axis, in0: usize) st.Track {
        var i = in0;
        const s = a.s;
        if (s.auto_n > 0) {
            const all = s.auto_n * a.reps;
            if (i >= s.auto_at + all) i -= all - s.auto_n else if (i >= s.auto_at) i = s.auto_at + (i - s.auto_at) % s.auto_n;
        }
        return s.list[i];
    }
};
pub const Grid = struct {
    items: []Item,
    cols: []Track,
    rows: []Track,
    /// Lines before the first of the template.
    off: [2]i32 = .{ 0, 0 },
};

fn fixed(t: st.TrackSize, base: ?f32) ?f32 {
    return switch (t) {
        .len => |x| x.get(base),
        else => null,
    };
}
fn repeats(s: *const st.Tracks, room: ?f32, gap: f32) u32 {
    if (s.auto_n == 0) return 1;
    const w = room orelse return 1;
    var once: f32 = 0;
    var others: f32 = 0;
    for (s.list, 0..) |t, i| {
        const x = @max(fixed(t.max, w) orelse 0, fixed(t.min, w) orelse 0);
        if (fixed(t.max, w) != null and fixed(t.min, w) != null and i >= s.auto_at and i < s.auto_at + s.auto_n) {
            once += @max(@min(fixed(t.max, w).?, inf), fixed(t.min, w).?) + gap;
        } else if (i >= s.auto_at and i < s.auto_at + s.auto_n) once += x + gap else others += x + gap;
    }
    if (once <= 0.01) return 1;
    return @intFromFloat(std.math.clamp(@floor((w + gap - others + 0.01) / once), 1, 300));
}

/// A line by its name or number as an index from 0; null when it says
/// nothing.
fn lineAt(b: *const Box, a: *const Axis, axis: u1, g: st.GridLine, end: bool) ?i32 {
    if (g.span) return null;
    if (g.name.len > 0) {
        // The edge of an area, then a named line
        if (areaOf(b, g.name)) |r| return if (axis == 0) (if (end) r[1] else r[0]) else (if (end) r[3] else r[2]);
        const plain = if (std.mem.endsWith(u8, g.name, "-start")) g.name[0 .. g.name.len - 6] else if (std.mem.endsWith(u8, g.name, "-end")) g.name[0 .. g.name.len - 4] else "";
        if (plain.len > 0) if (areaOf(b, plain)) |r| {
            const e = std.mem.endsWith(u8, g.name, "-end");
            return if (axis == 0) (if (e) r[1] else r[0]) else (if (e) r[3] else r[2]);
        };
        var k: i32 = @max(1, g.n);
        for (a.s.names) |q| if (std.mem.eql(u8, q.name, g.name)) {
            k -= 1;
            if (k == 0) {
                const s = a.s;
                return @intCast(if (s.auto_n > 0 and q.line >= s.auto_at + s.auto_n) q.line + s.auto_n * (a.reps - 1) else q.line);
            }
        };
        return null;
    }
    if (g.n > 0) return g.n - 1;
    if (g.n < 0) return a.n + 1 + g.n;
    return null;
}
/// [first column, after the last, first row, after the last]
fn areaOf(b: *const Box, name: []const u8) ?[4]i32 {
    var r: ?[4]i32 = null;
    for (b.style.grid_areas, 0..) |line, y| {
        var it = std.mem.tokenizeAny(u8, line, " \t\n\r");
        var x: i32 = 0;
        while (it.next()) |w| : (x += 1) if (std.mem.eql(u8, w, name)) {
            const yy: i32 = @intCast(y);
            if (r) |*q| {
                q[0] = @min(q[0], x);
                q[1] = @max(q[1], x + 1);
                q[2] = @min(q[2], yy);
                q[3] = @max(q[3], yy + 1);
            } else r = .{ x, x + 1, yy, yy + 1 };
        };
    }
    return r;
}

const Seats = struct {
    bits: []u64,
    cols: usize,
    rows: usize,
    fn free(o: *const Seats, x: i32, y: i32, w: i32, h: i32) bool {
        for (@intCast(y)..@intCast(y + h)) |r| for (@intCast(x)..@intCast(x + w)) |c| {
            const i = r * o.cols + c;
            if (r < o.rows and c < o.cols and (o.bits[i >> 6] >> @intCast(i & 63)) & 1 != 0) return false;
        };
        return true;
    }
    fn take(o: *Seats, x: i32, y: i32, w: i32, h: i32) void {
        for (@intCast(y)..@intCast(y + h)) |r| for (@intCast(x)..@intCast(x + w)) |c| if (r < o.rows and c < o.cols) {
            const i = r * o.cols + c;
            o.bits[i >> 6] |= @as(u64, 1) << @intCast(i & 63);
        };
    }
};

fn plan(l: *Layout, b: *Box, room: ?f32) Oom!Grid {
    const s = b.style;
    const kids = try flex.items(l, b);
    const items = try l.a.alloc(Item, kids.len);
    var axes = [2]Axis{ .{ .s = &s.grid_cols }, .{ .s = &s.grid_rows } };
    const gaps = [2]f32{ flex.gapOf(b, 0, room), flex.gapOf(b, 1, b.known) };
    var areas = [2]i32{ 0, @intCast(s.grid_areas.len) };
    for (s.grid_areas) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t\n\r");
        var x: i32 = 0;
        while (it.next()) |_| x += 1;
        areas[0] = @max(areas[0], x);
    }
    for (&axes, 0..) |*a, i| {
        a.reps = repeats(a.s, if (i == 0) room else b.known orelse if (b.lo_h > 0) b.lo_h else null, gaps[i]);
        a.n = @intCast(a.s.list.len + if (a.s.auto_n > 0) a.s.auto_n * (a.reps - 1) else 0);
        a.n = @min(a.n, max_tracks);
    }
    // Where each item says it stands
    var lo = [2]i32{ 0, 0 };
    var hi = [2]i32{ @max(axes[0].n, areas[0]), @max(axes[1].n, areas[1]) };
    for (items, kids) |*it, x| {
        it.* = .{ .b = x };
        for (0..2) |i| {
            const g0 = x.style.grid_at[i * 2];
            const g1 = x.style.grid_at[i * 2 + 1];
            const p0 = lineAt(b, &axes[i], @intCast(i), g0, false);
            const p1 = lineAt(b, &axes[i], @intCast(i), g1, true);
            if (p0 != null and p1 != null) {
                it.at[i] = @min(p0.?, p1.?);
                it.n[i] = @max(1, @max(p0.?, p1.?) - it.at[i]);
                it.set[i] = true;
            } else if (p0) |p| {
                it.at[i] = p;
                it.n[i] = if (g1.span) @max(1, g1.n) else 1;
                it.set[i] = true;
            } else if (p1) |p| {
                it.n[i] = if (g0.span) @max(1, g0.n) else 1;
                it.at[i] = p - it.n[i];
                it.set[i] = true;
            } else it.n[i] = if (g0.span) @max(1, g0.n) else if (g1.span) @max(1, g1.n) else 1;
            it.n[i] = @min(it.n[i], max_tracks);
            if (it.set[i]) {
                it.at[i] = std.math.clamp(it.at[i], -max_tracks, max_tracks);
                lo[i] = @min(lo[i], it.at[i]);
                hi[i] = @max(hi[i], it.at[i] + it.n[i]);
            } else hi[i] = @max(hi[i], it.n[i]);
        }
    }
    const main: usize = if (s.grid_flow.column) 1 else 0; // the axis along which it fills
    const other = 1 - main;
    hi[main] = @max(hi[main], lo[main] + 1);
    for (items) |*it| for (0..2) |i| {
        it.at[i] -= lo[i];
    };
    const width = hi[main] - lo[main];
    var most: usize = 8 + @as(usize, @intCast(hi[other] - lo[other]));
    for (items) |*it| most += @intCast(it.n[other]);
    most = @min(most, 20000);
    var seats = Seats{ .cols = @intCast(width), .rows = most, .bits = undefined };
    seats.bits = try l.a.alloc(u64, seats.cols * most / 64 + 1);
    @memset(seats.bits, 0);
    const put = struct {
        fn f(o: *Seats, it: *Item, m: usize) void {
            o.take(it.at[m], it.at[1 - m], it.n[m], it.n[1 - m]);
        }
    }.f;
    for (items) |*it| if (it.set[0] and it.set[1]) put(&seats, it, main);
    // Those with a row, then the others one after another
    for (items) |*it| if (it.set[other] and !it.set[main]) {
        var x: i32 = 0;
        while (x + it.n[main] < width and !seats.free(x, it.at[other], it.n[main], it.n[other])) x += 1;
        it.at[main] = x;
        put(&seats, it, main);
    };
    var cur = [2]i32{ 0, 0 };
    for (items) |*it| if (!it.set[other]) {
        if (s.grid_flow.dense) cur = .{ 0, 0 };
        if (it.set[main]) {
            if (it.at[main] < cur[0]) cur[1] += 1;
            cur[0] = it.at[main];
            while (!seats.free(cur[0], cur[1], it.n[main], it.n[other])) cur[1] += 1;
        } else while (true) {
            if (cur[0] + it.n[main] > width and cur[0] > 0) {
                cur = .{ 0, cur[1] + 1 };
                continue;
            }
            if (seats.free(cur[0], cur[1], it.n[main], it.n[other])) break;
            cur[0] += 1;
        }
        it.at[main] = cur[0];
        it.at[other] = cur[1];
        put(&seats, it, main);
        if (!it.set[main]) cur[0] += it.n[main];
    };
    var g = Grid{ .items = items, .cols = &.{}, .rows = &.{}, .off = lo };
    var count_ = [2]i32{ 0, 0 };
    for (0..2) |i| count_[i] = @max(axes[i].n, areas[i]) - lo[i];
    for (items) |it| for (0..2) |i| {
        count_[i] = @max(count_[i], it.at[i] + it.n[i]);
    };
    for (0..2) |i| {
        const t = try l.a.alloc(Track, @intCast(count_[i]));
        const auto = if (i == 0) s.auto_cols else s.auto_rows;
        for (t, 0..) |*q, k| {
            const at = @as(i32, @intCast(k)) + lo[i];
            q.* = .{ .how = if (at >= 0 and at < axes[i].n) axes[i].track(@intCast(at)) else if (auto.len > 0) auto[if (at < 0) auto.len - 1 - (@as(usize, @intCast(-at - 1)) % auto.len) else @as(usize, @intCast(at - axes[i].n)) % auto.len] else .{} };
            const a = &axes[i];
            if (a.s.auto_fit and a.s.auto_n > 0 and at >= a.s.auto_at and at < a.s.auto_at + a.s.auto_n * a.reps) {
                q.empty = true;
                for (items) |it| if (it.at[i] <= @as(i32, @intCast(k)) and it.at[i] + it.n[i] > @as(i32, @intCast(k))) {
                    q.empty = false;
                };
            }
        }
        if (i == 0) g.cols = t else g.rows = t;
    }
    return g;
}

const Need = struct { min: f32, max: f32 };
/// The sizes of the tracks of one axis; `need` has what each item asks for.
fn size(tracks: []Track, g: *const Grid, axis: usize, need: []const Need, room: ?f32, gap0: f32, stretch: bool) f32 {
    for (tracks) |*t| {
        t.base = if (t.empty) 0 else fixed(t.how.min, room) orelse 0;
        t.limit = if (t.empty) 0 else switch (t.how.max) {
            .len => |x| x.get(room) orelse if (x.kind == .px) 0 else t.base,
            .fr => t.base,
            .fit => t.base,
        };
        if (t.limit < t.base) t.limit = t.base;
    }
    const intrinsic = struct {
        fn min(t: *const Track, r: ?f32) bool {
            return fixed(t.how.min, r) == null and !t.empty;
        }
        fn max(t: *const Track, r: ?f32) bool {
            return !t.empty and switch (t.how.max) {
                .len => fixed(t.how.max, r) == null,
                .fr => r == null,
                .fit => true,
            };
        }
    };
    var spans: i32 = 1;
    var most: i32 = 1;
    for (g.items) |it| most = @max(most, it.n[axis]);
    while (spans <= most) : (spans += 1) for (g.items, need) |it, nd| if (it.n[axis] == spans) {
        const part = tracks[@intCast(it.at[axis])..][0..@intCast(spans)];
        if (spans == 1) {
            const t = &part[0];
            if (intrinsic.min(t, room)) {
                const want = switch (t.how.min) {
                    .len => |x| if (x.kind == .max) nd.max else nd.min,
                    else => nd.min,
                };
                t.base = @max(t.base, want);
            }
            if (intrinsic.max(t, room)) switch (t.how.max) {
                .len => |x| t.limit = @max(t.limit, if (x.kind == .min) nd.min else nd.max),
                .fr => t.limit = @max(t.limit, nd.max),
                .fit => |x| t.limit = @max(t.limit, @min(nd.max, x.get(room) orelse inf)),
            };
            t.limit = @max(t.limit, t.base);
            continue;
        }
        const gaps = gap0 * @as(f32, @floatFromInt(spans - 1));
        // (tracks that share what is free take it first)
        var flexible = false;
        for (part) |*t| flexible = flexible or t.how.max == .fr;
        for (0..2) |what| {
            var have = gaps;
            var n: f32 = 0;
            for (part) |*t| {
                have += if (what == 0) t.base else t.limit;
                const takes = if (what == 0) intrinsic.min(t, room) else intrinsic.max(t, room);
                if (takes and (!flexible or t.how.max == .fr)) n += 1;
            }
            const more = (if (what == 0) nd.min else nd.max) - have;
            if (more <= 0 or n == 0) continue;
            for (part) |*t| {
                const takes = if (what == 0) intrinsic.min(t, room) else intrinsic.max(t, room);
                if (!takes or (flexible and t.how.max != .fr)) continue;
                if (what == 0) t.base += more / n else t.limit += more / n;
            }
        }
        for (part) |*t| t.limit = @max(t.limit, t.base);
    };
    const gap = gap0 * @as(f32, @floatFromInt(count(tracks) -| 1));
    // Up to their limits
    if (room) |r| {
        var free = r - gap;
        for (tracks) |*t| free -= t.base;
        for (0..tracks.len + 1) |_| {
            var n: f32 = 0;
            for (tracks) |*t| if (t.how.max != .fr and t.limit > t.base + 0.001) {
                n += 1;
            };
            if (n == 0 or free <= 0.001) break;
            const each = free / n;
            for (tracks) |*t| if (t.how.max != .fr and t.limit > t.base + 0.001) {
                const d = @min(each, t.limit - t.base);
                t.base += d;
                free -= d;
            };
        }
    } else for (tracks) |*t| if (t.how.max != .fr) {
        t.base = @max(t.base, t.limit);
    };
    // Shares
    var fr: f32 = 0;
    if (room) |r| {
        for (0..tracks.len + 1) |_| {
            var free = r - gap;
            var sum: f32 = 0;
            for (tracks) |*t| if (t.how.max == .fr and t.at >= 0) {
                sum += t.how.max.fr;
            } else {
                free -= t.base;
            };
            fr = @max(0, free) / @max(1, sum);
            var again = false;
            for (tracks) |*t| if (t.how.max == .fr and t.at >= 0 and t.base > fr * t.how.max.fr + 0.001) {
                t.at = -1;
                again = true;
            };
            if (!again) break;
        }
    } else for (tracks) |*t| if (t.how.max == .fr) {
        fr = @max(fr, @max(t.base, t.limit) / @max(1, t.how.max.fr));
    };
    for (tracks) |*t| {
        if (t.how.max == .fr) t.base = @max(t.base, fr * t.how.max.fr);
        t.at = 0;
    }
    if (stretch) if (room) |r| {
        var free = r - gap;
        var n: f32 = 0;
        for (tracks) |*t| {
            free -= t.base;
            if (!t.empty and t.how.max == .len and t.how.max.len.kind == .auto) n += 1;
        }
        if (free > 0 and n > 0) for (tracks) |*t| if (!t.empty and t.how.max == .len and t.how.max.len.kind == .auto) {
            t.base += free / n;
        };
    };
    var sum = gap;
    for (tracks) |*t| sum += t.base;
    return sum;
}
fn count(tracks: []const Track) usize {
    var n: usize = 0;
    for (tracks) |t| n += @intFromBool(!t.empty);
    return n;
}
fn spanOf(tracks: []const Track, it: *const Item, axis: usize) [2]f32 {
    const a = tracks[@intCast(it.at[axis])];
    const z = tracks[@intCast(it.at[axis] + it.n[axis] - 1)];
    return .{ a.at, z.at + z.base - a.at };
}
fn arrange(tracks: []Track, room: ?f32, total: f32, gap: f32, how: Place) void {
    const sp = flex.spread(how, if (room) |r| r - total else 0, count(tracks));
    var at = sp[0];
    for (tracks) |*t| {
        t.at = at;
        if (!t.empty) at += t.base + gap + sp[1];
    }
}

pub fn sizes(l: *Layout, b: *Box) Oom![2]f32 {
    const g = try plan(l, b, null);
    const gap = flex.gapOf(b, 0, null);
    const need = try l.a.alloc(Need, g.items.len);
    for (g.items, need) |it, *n| {
        const z = try l.outer(it.b);
        n.* = .{ .min = z[0], .max = z[1] };
    }
    const max = size(g.cols, &g, 0, need, null, gap, false);
    for (need) |*n| n.max = n.min;
    // (as narrow as it gets: nothing free to share)
    const min = size(g.cols, &g, 0, need, 0, gap, false);
    return .{ @min(min, max), max };
}

pub fn lay(l: *Layout, b: *Box, cw: f32) Oom!f32 {
    const s = b.style;
    var g = try plan(l, b, cw);
    const gx = flex.gapOf(b, 0, cw);
    const gy = flex.gapOf(b, 1, b.known);
    const need = try l.a.alloc(Need, g.items.len);
    for (g.items, need) |it, *n| {
        const z = try l.outer(it.b);
        n.* = .{ .min = try leastWide(l, &g, it, z[0]), .max = z[1] };
        l.edgesOf(it.b, cw);
        if (it.b.kind == .replaced and it.b.style.max_w.hasPct()) n.min = 0;
    }
    const wide = size(g.cols, &g, 0, need, cw, gx, s.justify_content == .normal or s.justify_content == .stretch);
    arrange(g.cols, cw, wide, gx, s.justify_content);
    // Heights at those widths
    for (g.items, need) |*it, *n| {
        const x = it.b;
        const h = try l.heightFor(x, spaceOf(l, b, x, spanOf(g.cols, it, 0)[1], null) catch return error.OutOfMemory);
        const m = x.m[0] + x.m[2];
        // (a picture as high as part of its row lets the row be low)
        const gives = x.kind == .replaced and (x.style.height.hasPct() or x.style.max_h.hasPct());
        n.* = .{ .min = (if (gives) x.edges(1) else h) + m, .max = h + m };
    }
    const grow = s.align_content == .normal or s.align_content == .stretch;
    var tall = size(g.rows, &g, 1, need, b.known, gy, grow);
    var room = b.known;
    if (room == null and tall < b.lo_h) {
        room = b.lo_h;
        tall = size(g.rows, &g, 1, need, room, gy, grow);
    }
    arrange(g.rows, room, tall, gy, s.align_content);
    b.base = null;
    for (g.items) |*it| {
        const x = it.b;
        const c = spanOf(g.cols, it, 0);
        const r = spanOf(g.rows, it, 1);
        try l.box(x, try spaceOf(l, b, x, c[1], r[1]));
        const ms = &x.style.margin;
        const fx = c[1] - x.w - x.m[1] - x.m[3];
        const fy = r[1] - x.h - x.m[0] - x.m[2];
        const px = c[0] + x.m[3] + into(justify(b, x), fx, ms[3].kind == .auto, ms[1].kind == .auto, s.rtl);
        const py = r[0] + x.m[0] + into(flex.effective(x, b), fy, ms[0].kind == .auto, ms[2].kind == .auto, false);
        x.x = b.left() + if (s.rtl) cw - c[0] - c[1] + (px - c[0]) else px;
        x.y = b.head() + py;
        if (b.base == null) if (x.base) |v| {
            b.base = x.y + v;
        };
    }
    if (b.base == null and g.items.len > 0) b.base = g.items[0].b.y + g.items[0].b.h;
    b.base_last = b.base;
    return tall;
}
fn justify(b: *const Box, x: *const Box) Place {
    const a = if (x.style.justify_self == .auto) b.style.justify_items else x.style.justify_self;
    return if (a == .normal or a == .auto) .stretch else a;
}
fn into(how: Place, free: f32, a: bool, z: bool, rtl: bool) f32 {
    if (a or z) return if (free <= 0) 0 else if (a and z) free / 2 else if (a) free else 0;
    return switch (how) {
        .center => free / 2,
        .end, .right => if (rtl) 0 else free,
        .left => 0,
        else => if (rtl) free else 0,
    };
}
/// What a column must at least give an item: its min-width when it has one,
/// else its content, which counts for nothing where it scrolls or where
/// several columns share what is free.
fn leastWide(l: *Layout, g: *const Grid, it: Item, content: f32) Oom!f32 {
    const x = it.b;
    const s = x.style;
    if (s.width.kind != .auto and !s.width.hasPct()) return content;
    var auto = false;
    var shares = false;
    for (g.cols[@intCast(it.at[0])..][0..@intCast(it.n[0])]) |t| {
        auto = auto or (t.how.min == .len and t.how.min.len.kind == .auto);
        shares = shares or t.how.max == .fr;
    }
    if (!auto) return content;
    const none = x.edges(0) + @max(0, x.m[1]) + @max(0, x.m[3]);
    if (s.min_w.kind == .auto) return if (s.clips() or (shares and it.n[0] > 1)) @min(content, none) else content;
    if (s.min_w.kind == .fit) return content;
    if (s.min_w.hasPct()) return none;
    return @max(x.edges(0), try l.given(x, s.min_w, null, 0) orelse 0) + x.m[1] + x.m[3];
}
/// The room of an item in its area.
fn spaceOf(l: *Layout, b: *Box, x: *Box, w: f32, h: ?f32) Oom!boxes.Space {
    var in = boxes.Space{ .w = w, .h = h, .shrink = true };
    const s = x.style;
    l.edgesOf(x, w);
    const auto_x = s.margin[1].kind == .auto or s.margin[3].kind == .auto;
    const auto_y = s.margin[0].kind == .auto or s.margin[2].kind == .auto;
    const plain = x.kind != .replaced and s.ratio == 0;
    if (justify(b, x) == .stretch and s.width.kind == .auto and !auto_x and x.kind != .replaced) in.fix_w = try l.clampW(x, w - x.m[1] - x.m[3], w);
    if (h) |v| if (flex.effective(x, b) == .stretch and s.height.kind == .auto and !auto_y and plain) {
        in.fix_h = try l.clampH(x, v - x.m[0] - x.m[2], v);
    };
    return in;
}
