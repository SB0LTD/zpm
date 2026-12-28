//! Sequence diagrams.
const std = @import("std");
const rd = @import("reader.sig");
const sc = @import("scene.sig");
const gr = @import("graph.sig");
const color = @import("color.sig");
const Error = rd.Error;
const Reader = rd.Reader;

const Who = struct {
    id: []const u8,
    label: sc.Label = .{},
    actor: bool = false,
    x: f32 = 0,
    /// Boxes on its line that are open.
    open: u8 = 0,
    from: [8]f32 = undefined,
    gap: f32 = 0,
    born: f32 = -1,
    dies: f32 = -1,
    box: u16 = 0xFFFF,
};
const Kind = enum(u8) { message, note, open, split, close, on, off, create, destroy, number };
const Event = struct {
    kind: Kind,
    a: u16 = 0,
    b: u16 = 0,
    dashed: bool = false,
    head: gr.Head = .none,
    both: bool = false,
    label: sc.Label = .{},
    word: []const u8 = "",
    /// Of a note: -1 left, 0 over, 1 right.
    side: i8 = 0,
    rgb: ?u24 = null,
    number: u32 = 0,
};
const Bar = struct { who: u16, level: u8, y0: f32, y1: f32 };
const Frame = struct { word: []const u8, label: sc.Label, y: f32, lo: u16, hi: u16, rgb: ?u24, first: usize, parts: usize = 0 };
/// A part of a block: its line and its words, placed when the block closes.
const Split = struct { depth: usize, line: usize, words: usize, end: usize };

pub const Work = struct {
    labels: sc.Labels,
    who: [48]Who,
    n_who: usize,
    events: [1200]Event,
    n: usize,
    bars: [600]Bar,
    boxes: [16]struct { title: sc.Label, rgb: ?u24 },
};

const Seq = struct {
    r: Reader,
    k: *Work,
    m: sc.Measure,
    title: []const u8 = "",
    box: u16 = 0xFFFF,
    n_boxes: u16 = 0,

    fn person(q: *Seq, id: []const u8) Error!u16 {
        for (q.k.who[0..q.k.n_who], 0..) |w, i| if (std.mem.eql(u8, w.id, id)) return @intCast(i);
        if (q.k.n_who == q.k.who.len) return error.TooLarge;
        q.k.who[q.k.n_who] = .{ .id = id, .label = try q.k.labels.make(q.m, id, 14, false, 180), .box = q.box };
        q.k.n_who += 1;
        return @intCast(q.k.n_who - 1);
    }
    fn add(q: *Seq, e: Event) Error!void {
        if (q.k.n == q.k.events.len) return error.TooLarge;
        q.k.events[q.k.n] = e;
        q.k.n += 1;
    }

    fn declare(q: *Seq, l: []const u8, actor: bool, from: usize) Error!u16 {
        var id = l;
        var label: ?[]const u8 = null;
        if (std.mem.find(u8, l, " as ")) |at| {
            id = std.mem.trim(u8, l[0..at], " \t");
            label = std.mem.trim(u8, l[at + 4 ..], " \t");
        }
        // `id@{ "type": "actor" }`
        var is_actor = actor;
        if (std.mem.find(u8, id, "@{")) |at| {
            is_actor = is_actor or std.mem.find(u8, id[at..], "actor") != null;
            id = std.mem.trim(u8, id[0..at], " \t");
        }
        if (id.len == 0) return q.r.badAt(from, "a name is missing");
        const i = try q.person(id);
        const w = &q.k.who[i];
        w.actor = is_actor;
        if (label) |x| w.label = try q.k.labels.make(q.m, x, 14, false, 180);
        return i;
    }

    fn read(q: *Seq) Error!void {
        const r = &q.r;
        var deep: [16][]const u8 = undefined;
        var depth: usize = 0;
        var count: u32 = 0;
        var step: u32 = 0;
        while (true) {
            r.blank();
            if (r.end()) break;
            const from = r.at;
            // A message may hold a `;` in an entity: only whole lines are cut.
            const l = r.line();
            if (rd.after(l, "participant")) |x| {
                _ = try q.declare(x, false, from);
            } else if (rd.after(l, "actor")) |x| {
                _ = try q.declare(x, true, from);
            } else if (rd.after(l, "create")) |x| {
                const y = rd.after(x, "participant") orelse rd.after(x, "actor") orelse x;
                try q.add(.{ .kind = .create, .a = try q.declare(y, rd.after(x, "actor") != null, from) });
            } else if (rd.after(l, "destroy")) |x| {
                try q.add(.{ .kind = .destroy, .a = try q.person(x) });
            } else if (rd.after(l, "activate")) |x| {
                try q.add(.{ .kind = .on, .a = try q.person(x) });
            } else if (rd.after(l, "deactivate")) |x| {
                try q.add(.{ .kind = .off, .a = try q.person(x) });
            } else if (rd.after(l, "autonumber")) |x| {
                var it = std.mem.tokenizeAny(u8, x, " \t");
                const a = it.next() orelse "1";
                const b = it.next() orelse "1";
                if (std.mem.eql(u8, a, "off")) step = 0 else {
                    count = @min(1_000_000, std.fmt.parseInt(u32, a, 10) catch return r.badAt(from, "autonumber needs a number"));
                    step = @min(1000, std.fmt.parseInt(u32, b, 10) catch return r.badAt(from, "autonumber needs a number"));
                }
            } else if (rd.after(l, "title")) |x| {
                q.title = std.mem.trimStart(u8, x, ": ");
            } else if (rd.after(l, "note")) |x| {
                try q.note(x, from);
            } else if (rd.after(l, "box")) |x| {
                if (q.box != 0xFFFF) return r.badAt(from, "a box cannot be in a box");
                if (q.n_boxes == q.k.boxes.len) return error.TooLarge;
                var rgb: ?u24 = null;
                var rest = x;
                const cut = if (std.mem.startsWith(u8, x, "rgb") or std.mem.startsWith(u8, x, "hsl")) (std.mem.findScalar(u8, x, ')') orelse (x.len -| 1)) + 1 else std.mem.findAny(u8, x, " \t") orelse x.len;
                if (color.parse(x[0..@min(cut, x.len)])) |c| {
                    if (c.a > 0) rgb = c.rgb;
                    rest = x[@min(cut, x.len)..];
                }
                q.k.boxes[q.n_boxes] = .{ .title = try q.k.labels.make(q.m, rest, 13, true, 400), .rgb = rgb };
                q.box = q.n_boxes;
                q.n_boxes += 1;
            } else if (std.mem.eql(u8, l, "end")) {
                if (q.box != 0xFFFF) {
                    q.box = 0xFFFF;
                    continue;
                }
                if (depth == 0) return r.badAt(from, "\"end\" without a block");
                depth -= 1;
                try q.add(.{ .kind = .close });
            } else if (rd.after(l, "accTitle") != null or rd.after(l, "accDescr") != null or rd.after(l, "link") != null or rd.after(l, "links") != null) {
                // (nothing of it is shown)
            } else {
                const opens: ?[]const u8 = for ([_][]const u8{ "loop", "alt", "opt", "par", "critical", "break", "rect" }) |w| {
                    if (rd.after(l, w) != null) break w;
                } else null;
                const parts: ?[2][]const u8 = for ([_][2][]const u8{ .{ "else", "alt" }, .{ "and", "par" }, .{ "option", "critical" } }) |p| {
                    if (rd.after(l, p[0]) != null) break p;
                } else null;
                if (opens) |w| {
                    const x = rd.after(l, w).?;
                    if (depth == deep.len) return error.TooLarge;
                    deep[depth] = w;
                    depth += 1;
                    const rect = std.mem.eql(u8, w, "rect");
                    try q.add(.{ .kind = .open, .word = w, .label = if (rect) .{} else try q.k.labels.make(q.m, x, 13, false, 400), .rgb = if (rect) (if (color.parse(x)) |c| c.rgb else null) else null });
                } else if (parts) |p| {
                    if (depth == 0 or !std.mem.eql(u8, deep[depth - 1], p[1])) return r.badAt(from, "this part does not belong to an open block");
                    try q.add(.{ .kind = .split, .label = try q.k.labels.make(q.m, rd.after(l, p[0]).?, 13, false, 400) });
                } else {
                    try q.message(l, from, if (step > 0) count else 0);
                    count += step;
                }
            }
        }
        if (depth > 0) return r.bad("a block has no \"end\"");
        if (q.box != 0xFFFF) return r.bad("a box has no \"end\"");
        if (q.k.n_who == 0) return r.bad("nobody takes part");
    }

    fn note(q: *Seq, l: []const u8, from: usize) Error!void {
        const c = std.mem.findScalar(u8, l, ':') orelse return q.r.badAt(from, "a note needs a colon and its text");
        var side: i8 = 0;
        const who = rd.after(l[0..c], "over") orelse blk: {
            side = -1;
            break :blk rd.after(l[0..c], "left of") orelse {
                side = 1;
                break :blk rd.after(l[0..c], "right of") orelse return q.r.badAt(from, "a note stands \"left of\", \"right of\" or \"over\"");
            };
        };
        var it = std.mem.tokenizeScalar(u8, who, ',');
        const a = try q.person(std.mem.trim(u8, it.next() orelse return q.r.badAt(from, "the note names nobody"), " \t"));
        const b = if (it.next()) |x| try q.person(std.mem.trim(u8, x, " \t")) else a;
        try q.add(.{ .kind = .note, .a = @min(a, b), .b = @max(a, b), .side = side, .label = try q.k.labels.make(q.m, l[c + 1 ..], 13, false, 220) });
    }

    fn message(q: *Seq, l: []const u8, from: usize, number: u32) Error!void {
        const arrows = .{
            .{ "<<-->>", true, gr.Head.arrow, true }, .{ "<<->>", false, gr.Head.arrow, true },
            .{ "-->>", true, gr.Head.arrow, false },  .{ "->>", false, gr.Head.arrow, false },
            .{ "-->", true, gr.Head.none, false },    .{ "->", false, gr.Head.none, false },
            .{ "--x", true, gr.Head.cross, false },   .{ "-x", false, gr.Head.cross, false },
            .{ "--)", true, gr.Head.open, false },    .{ "-)", false, gr.Head.open, false },
        };
        const colon = std.mem.findScalar(u8, l, ':') orelse l.len;
        var i: usize = 0;
        const ends = l[0..colon];
        while (i < ends.len) : (i += 1) {
            if (ends[i] != '-' and ends[i] != '<') continue;
            inline for (arrows) |a| if (std.mem.startsWith(u8, ends[i..], a[0])) {
                const one = std.mem.trim(u8, ends[0..i], " \t");
                var two = std.mem.trim(u8, ends[i + a[0].len ..], " \t");
                var on = false;
                var off = false;
                if (two.len > 0 and (two[0] == '+' or two[0] == '-')) {
                    on = two[0] == '+';
                    off = !on;
                    two = std.mem.trim(u8, two[1..], " \t");
                }
                if (one.len == 0 or two.len == 0) return q.r.badAt(from, "a message needs a sender and a receiver");
                const x = try q.person(one);
                const y = try q.person(two);
                try q.add(.{ .kind = .message, .a = x, .b = y, .dashed = a[1], .head = a[2], .both = a[3], .number = number, .label = try q.k.labels.make(q.m, l[@min(l.len, colon + 1)..], 13, false, 260) });
                if (on) try q.add(.{ .kind = .on, .a = y });
                if (off) try q.add(.{ .kind = .off, .a = x });
                return;
            };
        }
        return q.r.badAt(from, "this is not a message, a note or a block");
    }
};

pub fn draw(r: Reader, k: *Work, m: sc.Measure, c: *sc.Scene) Error!void {
    k.labels.reset();
    k.n = 0;
    k.n_who = 0;
    var q: Seq = .{ .r = r, .k = k, .m = m };
    try q.read();
    const who = k.who[0..k.n_who];
    const events = k.events[0..k.n];

    // How far apart the people must stand: `gap` is the distance to the next.
    for (who, 0..) |*w, i| w.gap = if (i + 1 < who.len) @max(60, (@max(w.label.w, 40) + @max(who[i + 1].label.w, 40)) / 2 + 52) else 0;
    var left: f32 = 0;
    var right: f32 = 0;
    // Short spans first, long ones then share what is missing.
    for (1..who.len + 1) |span| for (events) |e| {
        const a = @min(e.a, e.b);
        const b = @max(e.a, e.b);
        if (e.kind != .message and e.kind != .note) continue;
        if (b - a != span - 1 and !(span == who.len and b - a >= span)) continue;
        if (a == b) {
            const need = if (e.kind == .message) e.label.w + 52 else if (e.side == 0) e.label.w / 2 + 28 else e.label.w + 44;
            if (e.kind == .message or e.side >= 0) {
                if (a + 1 < who.len) who[a].gap = @max(who[a].gap, need) else right = @max(right, need);
            }
            if (e.kind == .note and e.side <= 0) {
                if (a > 0) who[a - 1].gap = @max(who[a - 1].gap, need) else left = @max(left, need);
            }
            continue;
        }
        var have: f32 = 0;
        for (who[a..b]) |w| have += w.gap;
        const need = e.label.w + 44;
        if (need > have) for (who[a..b]) |*w| {
            w.gap += (need - have) / @as(f32, @floatFromInt(b - a));
        };
    };
    var x: f32 = 0;
    for (who) |*w| {
        w.x = x;
        x += w.gap;
    }

    // From top to bottom. Frames and bars lie under what comes later, so
    // their places are taken now and filled when they close.
    var titles: f32 = 0;
    for (k.boxes[0..q.n_boxes]) |b| titles = @max(titles, b.title.h + 6);
    const head_y = (if (q.title.len > 0) @as(f32, 34) else 0) + titles;
    var head_h: f32 = 38;
    for (who) |w| head_h = @max(head_h, w.label.h + 20 + if (w.actor) @as(f32, 34) else 0);
    var y = head_y + head_h + 18;

    var frames: [16]Frame = undefined;
    var depth: usize = 0;
    var splits: [64]Split = undefined;
    var n_splits: usize = 0;
    var n_bars: usize = 0;
    var last: ?usize = null;
    // The areas behind come first: count the frames, keep their places.
    const first_box = c.n;
    for (0..q.n_boxes) |_| try c.add(.{ .kind = .line });
    const first_rect = c.n;
    for (events) |e| if (e.kind == .open) {
        try c.add(.{ .kind = .line });
    };
    const first_line = c.n;
    for (who) |_| try c.add(.{ .kind = .line });
    var places: usize = 0;
    for (events, 0..) |e, i| {
        const lo = @min(e.a, e.b);
        const hi = @max(e.a, e.b);
        if (e.kind == .message or e.kind == .note) for (frames[0..depth]) |*f| {
            f.lo = @min(f.lo, lo);
            f.hi = @max(f.hi, hi);
        };
        switch (e.kind) {
            .message => {
                y += e.label.h + 6;
                last = i;
                const line: sc.Shape = .{ .kind = .line, .line = sc.ink(.line), .dash = if (e.dashed) .dashed else .solid };
                const a = &who[e.a];
                const b = &who[e.b];
                if (e.a == e.b) {
                    const s = a.x + @as(f32, @floatFromInt(a.open)) * 4;
                    var p: [14]sc.Point = undefined;
                    p[0] = .{ .x = s, .y = y };
                    for (p[1..13], 0..) |*o, j| {
                        const t = -std.math.pi / 2.0 + @as(f32, @floatFromInt(j)) / 11 * std.math.pi;
                        o.* = .{ .x = s + 26 + 9 * @cos(t), .y = y + 9 + 9 * @sin(t) };
                    }
                    p[13] = .{ .x = s, .y = y + 18 };
                    try way(c, &p, e, line);
                    try k.labels.draw(c, e.label, s + 42, y + 9, .start, sc.ink(.text));
                    y += @max(18, e.label.h - 6) + 14;
                } else {
                    const right_way = b.x > a.x;
                    var p = [2]sc.Point{ .{ .x = edge(a, right_way), .y = y }, .{ .x = edge(b, !right_way), .y = y } };
                    // A new one's box, or the mark of an end, is what it meets.
                    if (i > 0 and events[i - 1].kind == .create and events[i - 1].a == e.b) {
                        p[1].x += (@max(b.label.w, 40) / 2 + 14) * @as(f32, if (right_way) -1 else 1);
                        b.born = y;
                    }
                    try way(c, &p, e, line);
                    try k.labels.draw(c, e.label, (a.x + b.x) / 2, y - 4 - e.label.h / 2, .middle, sc.ink(.text));
                    y += 16;
                    if (b.born == p[0].y) y += head_h / 2;
                }
                if (e.number > 0) {
                    var buf: [12]u8 = undefined;
                    const at = y - @as(f32, if (e.a == e.b) @max(18, e.label.h - 6) + 14 else 16) - @as(f32, if (b.born > 0 and b.born > y - head_h and e.a != e.b) head_h / 2 else 0);
                    try c.add(.{ .kind = .oval, .x = a.x, .y = at, .w = 9, .h = 9, .fill = sc.ink(.line) });
                    try c.write(a.x, at, std.fmt.bufPrint(&buf, "{d}", .{e.number}) catch unreachable, .{ .kind = .text, .size = if (e.number > 99) 8 else 10, .fill = sc.ink(.back), .bold = true });
                }
                if (i > 0 and events[i - 1].kind == .destroy) {
                    const gone = &who[events[i - 1].a];
                    gone.dies = y - 16;
                    y += 8;
                }
            },
            .note => {
                y += 4;
                const w = e.label.w + 20;
                const h = e.label.h + 12;
                const a = who[e.a].x;
                const b = who[e.b].x;
                var x0 = if (e.side < 0) a - w - 12 else if (e.side > 0) a + 12 else (a + b) / 2 - w / 2;
                var w1 = w;
                if (e.side == 0 and e.a != e.b) {
                    x0 = @min(x0, a - 16);
                    w1 = @max(w, b - a + 32);
                }
                try c.add(.{ .kind = .box, .x = x0, .y = y, .w = w1, .h = h, .r = 3, .fill = sc.ink(.note), .line = sc.ink(.note_line), .thick = 1 });
                try k.labels.draw(c, e.label, x0 + w1 / 2, y + h / 2, .middle, sc.ink(.note_text));
                y += h + 10;
            },
            .open => {
                y += 6;
                const l = e.label;
                frames[depth] = .{ .word = e.word, .label = l, .y = y, .lo = 0xFFFF, .hi = 0, .rgb = e.rgb, .first = first_rect + places };
                places += 1;
                depth += 1;
                y += if (std.mem.eql(u8, e.word, "rect")) 8 else @max(20, l.h) + 10;
            },
            .split => {
                if (n_splits == splits.len) return error.TooLarge;
                y += 4;
                const at = c.n;
                try c.add(.{ .kind = .line, .y = y });
                try k.labels.draw(c, e.label, 0, y + 6 + e.label.h / 2, .middle, sc.ink(.dim_text));
                splits[n_splits] = .{ .depth = depth, .line = at, .words = at + 1, .end = c.n };
                n_splits += 1;
                y += e.label.h + 12;
            },
            .close => {
                depth -= 1;
                const f = &frames[depth];
                if (f.lo > f.hi) {
                    f.lo = 0;
                    f.hi = @intCast(who.len - 1);
                }
                for (frames[0..depth]) |*o| {
                    o.lo = @min(o.lo, f.lo);
                    o.hi = @max(o.hi, f.hi);
                }
                // Inner frames are a little smaller than those around them.
                const out: f32 = 34 - @min(18, @as(f32, @floatFromInt(depth)) * 6);
                const x0 = who[f.lo].x - out;
                var x1 = who[f.hi].x + out;
                x1 = @max(x1, x0 + m.of(f.word, 12, true) + f.label.w + 60);
                y += 4;
                const rect = std.mem.eql(u8, f.word, "rect");
                c.s.shapes[f.first] = if (rect)
                    .{ .kind = .box, .x = x0, .y = f.y, .w = x1 - x0, .h = y - f.y, .fill = if (f.rgb) |z| .own(z) else sc.ink(.group), .line = sc.ink(.group_line), .thick = 1 }
                else
                    .{ .kind = .box, .x = x0, .y = f.y, .w = x1 - x0, .h = y - f.y, .r = 3, .line = sc.ink(.node_line), .thick = 1 };
                if (!rect) {
                    const ww = m.of(f.word, 12, true) + 18;
                    try c.area(&.{ .{ .x = x0, .y = f.y }, .{ .x = x0 + ww, .y = f.y }, .{ .x = x0 + ww, .y = f.y + 12 }, .{ .x = x0 + ww - 6, .y = f.y + 19 }, .{ .x = x0, .y = f.y + 19 } }, .{ .x = x0 + 4, .y = f.y + 8 }, .{ .kind = .area, .fill = sc.ink(.node), .line = sc.ink(.node_line), .thick = 1 });
                    try c.write(x0 + ww / 2 - 2, f.y + 9.5, f.word, .{ .kind = .text, .size = 12, .bold = true, .fill = sc.ink(.text) });
                    try k.labels.draw(c, f.label, x0 + ww + 8, f.y + 4 + f.label.h / 2, .start, sc.ink(.dim_text));
                }
                // The lines between its parts.
                while (n_splits > 0 and splits[n_splits - 1].depth == depth + 1) {
                    n_splits -= 1;
                    const z = splits[n_splits];
                    const p = c.n_points;
                    try c.point(x0, c.s.shapes[z.line].y);
                    try c.point(x1, c.s.shapes[z.line].y);
                    c.s.shapes[z.line] = .{ .kind = .line, .first = @intCast(p), .count = 2, .line = sc.ink(.node_line), .thick = 1, .dash = .dashed };
                    for (c.s.shapes[z.words..z.end]) |*t| t.x = (x0 + x1) / 2;
                }
                y += 12;
            },
            .on => {
                const w = &who[e.a];
                if (w.open == w.from.len) return error.TooLarge;
                w.from[w.open] = if (last) |z| (if (events[z].b == e.a and z + 1 == i) y - 16 else y) else y;
                w.open += 1;
            },
            .off => {
                const w = &who[e.a];
                if (w.open == 0) {
                    r.fault.* = .{ .what = "somebody is deactivated who was not active" };
                    return error.Bad;
                }
                w.open -= 1;
                try bar(k, &n_bars, e.a, w.open, w.from[w.open], if (last != null and last.? + 1 >= i -| 1) y - 16 else y);
            },
            .create, .destroy, .number => {},
        }
    }
    // Boxes still open end with the diagram.
    for (who, 0..) |*w, i| while (w.open > 0) {
        w.open -= 1;
        try bar(k, &n_bars, @intCast(i), w.open, w.from[w.open], y);
    };
    y += 8;
    for (who, 0..) |*w, i| {
        const p = c.n_points;
        try c.point(w.x, if (w.born > 0) w.born else head_y + head_h);
        try c.point(w.x, if (w.dies > 0) w.dies else y);
        c.s.shapes[first_line + i] = .{ .kind = .line, .first = @intCast(p), .count = 2, .line = sc.ink(.group_line), .thick = 1 };
        try person(k, c, w, if (w.born > 0) w.born - head_h / 2 else head_y, head_h);
        if (w.dies > 0) {
            try c.segment(w.x - 8, w.dies - 8, w.x + 8, w.dies + 8, .{ .kind = .line, .line = sc.ink(.line), .thick = 2 });
            try c.segment(w.x - 8, w.dies + 8, w.x + 8, w.dies - 8, .{ .kind = .line, .line = sc.ink(.line), .thick = 2 });
        } else if (events.len > 6) try person(k, c, w, y, head_h);
    }
    if (events.len > 6) y += head_h;
    for (0..q.n_boxes) |i| {
        var x0: f32 = std.math.floatMax(f32);
        var x1: f32 = -std.math.floatMax(f32);
        for (who) |w| if (w.box == i) {
            const half = @max(w.label.w, 40) / 2 + 22;
            x0 = @min(x0, w.x - half);
            x1 = @max(x1, w.x + half);
        };
        if (x0 > x1) continue;
        const b = k.boxes[i];
        c.s.shapes[first_box + i] = .{ .kind = .box, .x = x0, .y = head_y - titles - 4, .w = x1 - x0, .h = y - head_y + titles + 12, .r = 4, .fill = if (b.rgb) |z| .own(z) else sc.ink(.group), .line = sc.ink(.group_line), .thick = 1 };
        try k.labels.draw(c, b.title, (x0 + x1) / 2, head_y - titles + b.title.h / 2, .middle, if (b.rgb) |z| gr.Graph.textOn(.{ .fill = z }, .text) else sc.ink(.text));
    }
    if (q.title.len > 0) {
        const l = try k.labels.make(m, q.title, 16, true, 560);
        try k.labels.draw(c, l, (who[0].x + who[who.len - 1].x) / 2, 10, .middle, sc.ink(.text));
    }
    // Places that were not needed go; the bars go in before the messages.
    try barsIn(k, c, k.bars[0..n_bars], first_line + who.len);
    var n: usize = 0;
    for (c.s.shapes[0..c.n]) |s| if (!(s.kind == .line and s.count < 2)) {
        c.s.shapes[n] = s;
        n += 1;
    };
    c.n = n;
    c.close(m, 12);
}

fn edge(w: *const Who, right: bool) f32 {
    if (w.open == 0) return w.x;
    return w.x + if (right) @as(f32, @floatFromInt(w.open - 1)) * 4 + 5 else -5;
}

fn way(c: *sc.Scene, p: []sc.Point, e: Event, like: sc.Shape) Error!void {
    var path = p;
    const tip = try gr.head(c, e.head, path, true, sc.ink(.line), 1.25);
    const tail = if (e.both) try gr.head(c, e.head, path, false, sc.ink(.line), 1.25) else 0;
    path = gr.trim(path, tip, true);
    path = gr.trim(path, tail, false);
    const first = c.n_points;
    for (path) |q| try c.point(q.x, q.y);
    try c.since(first, like);
}

fn bar(k: *Work, n: *usize, who: u16, level: u8, y0: f32, y1: f32) Error!void {
    if (n.* == k.bars.len) return error.TooLarge;
    k.bars[n.*] = .{ .who = who, .level = level, .y0 = y0, .y1 = @max(y1, y0 + 8) };
    n.* += 1;
}

/// Puts the bars after shape `at`, the outer ones first.
fn barsIn(k: *Work, c: *sc.Scene, bars: []const Bar, at: usize) Error!void {
    if (c.n + bars.len > c.s.shapes.len) return error.TooLarge;
    std.mem.copyBackwards(sc.Shape, c.s.shapes[at + bars.len .. c.n + bars.len], c.s.shapes[at..c.n]);
    c.n += bars.len;
    var n = at;
    for (0..8) |level| for (bars) |b| if (b.level == level) {
        c.s.shapes[n] = .{ .kind = .box, .x = k.who[b.who].x - 5 + @as(f32, @floatFromInt(b.level)) * 4, .y = b.y0, .w = 10, .h = b.y1 - b.y0, .r = 2, .fill = sc.ink(.strong), .line = sc.ink(.node_line), .thick = 1 };
        n += 1;
    };
}

fn person(k: *Work, c: *sc.Scene, w: *const Who, y: f32, h: f32) Error!void {
    if (w.actor) {
        const line: sc.Shape = .{ .kind = .line, .line = sc.ink(.node_line), .thick = 1.5 };
        const t = y + h - w.label.h - 40;
        try c.add(.{ .kind = .oval, .x = w.x, .y = t + 6, .w = 6, .h = 6, .fill = sc.ink(.node), .line = sc.ink(.node_line), .thick = 1.5 });
        try c.segment(w.x, t + 12, w.x, t + 24, line);
        try c.segment(w.x - 10, t + 16, w.x + 10, t + 16, line);
        try c.segment(w.x, t + 24, w.x - 8, t + 34, line);
        try c.segment(w.x, t + 24, w.x + 8, t + 34, line);
        return k.labels.draw(c, w.label, w.x, y + h - w.label.h / 2 - 3, .middle, sc.ink(.text));
    }
    const half = @max(w.label.w, 40) / 2 + 14;
    try c.add(.{ .kind = .box, .x = w.x - half, .y = y, .w = 2 * half, .h = h, .r = 5, .fill = sc.ink(.node), .line = sc.ink(.node_line) });
    try k.labels.draw(c, w.label, w.x, y + h / 2, .middle, sc.ink(.text));
}
