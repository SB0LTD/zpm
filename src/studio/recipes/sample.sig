//! Values by chance. Each depends only on the run's seed, the step's name
//! and the row's number: the same recipe gives the same rows on every
//! machine, in any order, and after any stop.
const std = @import("std");
const json = @import("json_pull");
const rows = @import("rows.sig");
const when = @import("when.sig");
const ops = @import("ops.sig");
const template = @import("template.sig");
const recipe = @import("recipe.sig");
const people = @import("people.sig");
const Recipe = recipe.Recipe;
const Value = rows.Value;

pub const Dice = struct {
    state: u64,

    pub fn init(seed: u64, name: []const u8, row: u64) Dice {
        // FNV-1a, written out: it must never change.
        var h: u64 = 0xCBF2_9CE4_8422_2325;
        for (name) |c| h = (h ^ c) *% 0x100_0000_01B3;
        return .{ .state = ops.mix(ops.mix(seed ^ h) ^ row) };
    }
    pub fn next(d: *Dice) u64 {
        d.state +%= 0x9E37_79B9_7F4A_7C15;
        return ops.mix(d.state);
    }
    /// 0 up to n - 1.
    pub fn below(d: *Dice, n: u64) u64 {
        return @intCast((@as(u128, d.next()) * n) >> 64);
    }
    /// 0 up to, but not, 1.
    pub fn unit(d: *Dice) f64 {
        return @as(f64, @floatFromInt(d.next() >> 11)) * 0x1p-53;
    }
    /// Around 0, two of three within 1.
    pub fn bell(d: *Dice) f64 {
        // The polar way needs only a logarithm and a root.
        while (true) {
            const x = d.unit() * 2 - 1;
            const y = d.unit() * 2 - 1;
            const s = x * x + y * y;
            if (s >= 1 or s == 0) continue;
            return x * @sqrt(-2 * @log(s) / s);
        }
    }
    pub fn between(d: *Dice, a: i64, b: i64) i64 {
        if (b <= a) return a;
        return a + @as(i64, @intCast(d.below(@intCast(b - a + 1))));
    }
};

pub const Error = error{ TextFull,
    /// `why` says what.
Failed };

/// The value of a field step for one row, as JSON.
pub fn value(r: *const Recipe, i: usize, seed: u64, row: u64, lookup: template.Lookup, arena: *rows.Arena, w: *json.Writer, why: *[]const u8) Error!void {
    var d: Dice = .init(seed, r.all()[i].name(), row);
    var b: [420]u8 = undefined;
    switch (r.all()[i].kind) {
        .category => {
            var list = r.get(i, "values");
            var rules = r.get(i, "rules").items();
            while (rules.next()) |rule| {
                var p: template.Problem = .{};
                const yes = template.evaluate(try arena.string(rule.get("when")), lookup, arena, &p) catch |err| {
                    why.* = if (err == error.Bad) p.text else "A condition is too long.";
                    return error.Failed;
                };
                if (!yes.truth()) continue;
                list = rule.get("values");
                break;
            }
            w.raw((weighted(list, &d) orelse return none(why)).raw);
        },
        .subcategory => {
            const key = lookup.get(lookup.ctx, r.get(i, "parent").escaped() orelse "") orelse return none(why);
            const name = try rows.plain(key, arena);
            const list = rows.get(r.get(i, "values").raw, name);
            var n: u64 = 0;
            var it = list.items();
            while (it.next()) |_| n += 1;
            if (n == 0) return none(why);
            var k = d.below(n);
            it = list.items();
            while (it.next()) |v| : (k -= 1) if (k == 0) return w.raw(v.raw);
        },
        .number => {
            const lo = r.number(i, "low");
            const hi = r.number(i, "high");
            const c = r.get(i, "convert");
            if (c.is("integer")) return w.int(d.between(@ceil(lo), @floor(hi)));
            converted(w, c, lo + (hi - lo) * d.unit(), &b);
        },
        .bell => converted(w, r.get(i, "convert"), r.number(i, "mean") + r.number(i, "deviation") * d.bell(), &b),
        .yes_no => w.boolean(d.unit() < r.number(i, "chance")),
        .date => {
            const from = when.parse(r.get(i, "start").escaped() orelse "") orelse return none(why);
            const to = when.parse(r.get(i, "end").escaped() orelse "") orelse return none(why);
            const unit = r.get(i, "unit");
            var t = from;
            if (unit.is("month") or unit.is("year")) {
                const step: i64 = if (unit.is("year")) 12 else 1;
                var n: i64 = 0;
                while (n < 12_000 and when.addMonths(from, @intCast((n + 1) * step)) < to) n += 1;
                t = when.addMonths(from, @intCast(d.between(0, n) * step));
            } else {
                const size = seconds(unit);
                t = from + d.between(0, @divFloor(@max(0, to - from - 1), size)) * size;
            }
            w.string(when.stamp(&b, t, 1, "").?);
        },
        .offset => {
            const base = lookup.get(lookup.ctx, r.get(i, "base").escaped() orelse "") orelse return none(why);
            const from = when.parse(base.escaped() orelse "") orelse {
                why.* = "The date before is not a date.";
                return error.Failed;
            };
            const n = d.between(@intCast(r.integer(i, "least")), @intCast(r.integer(i, "most")));
            w.string(when.stamp(&b, from + n * seconds(r.get(i, "unit")), 1, "").?);
        },
        .unique_id => {
            // The row's number goes through a mixer that never gives the same
            // twice, so there are no equal IDs in one step.
            const base: Dice = .init(seed, r.all()[i].name(), 0);
            const own = ops.mix(base.state ^ row);
            const upper = r.flag(i, "upper");
            var id: []u8 = undefined;
            if (r.flag(i, "short")) {
                var x = own;
                for (b[0..13]) |*c| {
                    c.* = "0123456789abcdefghijklmnopqrstuv"[@as(usize, @intCast(x & 31))];
                    x >>= 5;
                }
                id = b[0..13];
            } else {
                var raw: [16]u8 = undefined;
                std.mem.writeInt(u64, raw[0..8], own, .big);
                std.mem.writeInt(u64, raw[8..], d.next(), .big);
                raw[6] = (raw[6] & 0x0F) | 0x40;
                raw[8] = (raw[8] & 0x3F) | 0x80;
                id = @constCast(rows.uuid(&b, raw));
            }
            if (upper) for (id) |*c| {
                c.* = std.ascii.toUpper(c.*);
            };
            const prefix = try arena.string(r.get(i, "prefix"));
            const all = try arena.add(prefix);
            const rest = try arena.add(id);
            w.string(all.ptr[0 .. all.len + rest.len]);
        },
        .person => {
            const from: i64 = @intCast(r.integer(i, "age_from"));
            const to: i64 = @intCast(r.integer(i, "age_to"));
            try people.write(w, &d, .{
                .locale = r.get(i, "locale").escaped() orelse "en_US",
                .sex = if (r.get(i, "sex").is("female")) .female else if (r.get(i, "sex").is("male")) .male else null,
                .age = d.between(from, to),
                .city = try arena.string(r.get(i, "city")),
            });
        },
        else => unreachable,
    }
}

fn none(why: *[]const u8) Error {
    why.* = "There are no values to choose from.";
    return error.Failed;
}

/// One of a list of {"value", "weight"}; without weights all are equal.
fn weighted(list: Value, d: *Dice) ?Value {
    var sum: f64 = 0;
    var it = list.items();
    while (it.next()) |v| sum += weight(v);
    if (!(sum > 0)) return null;
    var x = d.unit() * sum;
    var last: ?Value = null;
    it = list.items();
    while (it.next()) |v| {
        const share = weight(v);
        if (share <= 0) continue;
        last = v.get("value");
        x -= share;
        if (x < 0) break;
    }
    return last;
}
pub fn weight(v: Value) f64 {
    const w = v.get("weight");
    return if (w.kind() == .number) @max(0, w.float() orelse 0) else 1;
}

fn converted(w: *json.Writer, kind: Value, x: f64, b: []u8) void {
    if (kind.is("integer")) return w.int(@as(i64, @round(std.math.clamp(x, -9e15, 9e15))));
    const s = rows.float(b, x);
    if (kind.is("text")) w.string(s) else w.raw(s);
}
fn seconds(unit: Value) i64 {
    return if (unit.is("second")) 1 else if (unit.is("minute")) 60 else if (unit.is("hour")) 3600 else 86_400;
}

const testing = std.testing;
test "sample: chance is fair, and the same for good" {
    var d: Dice = .init(1, "a", 0);
    try testing.expectEqual(first, .{ d.next(), d.below(1000), d.between(-5, 5) });
    var counts: [4]u32 = @splat(0);
    var sum: f64 = 0;
    var squares: f64 = 0;
    for (0..20_000) |i| {
        var x: Dice = .init(7, "step", i);
        counts[@intCast(x.below(4))] += 1;
        const b = x.bell();
        sum += b;
        squares += b * b;
    }
    for (counts) |c| try testing.expect(c > 4800 and c < 5200);
    try testing.expect(@abs(sum / 20_000) < 0.03 and @abs(squares / 20_000 - 1) < 0.05);
}
const first: struct { u64, u64, i64 } = .{ 5277204854267386010, 190, 4 };

test "sample: every kind of field" {
    const S = struct {
        var mem: recipe.Storage(16, 1 << 15, 0) = undefined;
        var r: Recipe = undefined;
        var row: [4096]u8 = undefined;
        var len: usize = 0;
        fn get(_: *anyopaque, name: []const u8) ?Value {
            const v = rows.get(row[0..len], name);
            return if (v.kind() == .missing) null else v;
        }
        fn make(seed: u64, n: u64, out: []u8) ![]const u8 {
            // Each step sees the ones before it.
            var w = json.Writer.init(out);
            w.beginObject();
            for (r.all(), 0..) |*s, i| {
                var text: [1024]u8 = undefined;
                var a: rows.Arena = .{ .buf = &text };
                var why: []const u8 = "";
                @memcpy(row[0..w.len], w.bytes());
                row[w.len] = '}';
                len = w.len + 1;
                w.key(s.name());
                value(&r, i, seed, n, .{ .ctx = @ptrCast(&len), .get = get }, &a, &w, &why) catch |err| {
                    std.debug.print("{s}: {s}\n", .{ s.name(), why });
                    return err;
                };
            }
            w.endObject();
            try testing.expect(!w.overflow and rows.valid(w.bytes()));
            return w.bytes();
        }
    };
    const r = &S.r;
    r.init(S.mem.memory());
    const add = struct {
        fn f(kind: recipe.Kind, set: []const [2][]const u8) !void {
            const i = try S.r.add(kind, 0, 0);
            for (set) |s| try S.r.set(i, s[0], s[1]);
        }
    }.f;
    try add(.category, &.{ .{ "values", "[{\"value\":\"a\",\"weight\":3},{\"value\":\"b\",\"weight\":1},{\"value\":\"never\",\"weight\":0}]" } });
    try add(.subcategory, &.{ .{ "parent", "\"category\"" }, .{ "values", "{\"a\":[1,2],\"b\":[\"x\"]}" } });
    try add(.category, &.{ .{ "values", "[{\"value\":1},{\"value\":2}]" }, .{ "rules", "[{\"when\":\"category == 'b'\",\"values\":[{\"value\":9}]}]" } });
    try add(.number, &.{ .{ "low", "5" }, .{ "high", "6" } });
    try add(.number, &.{ .{ "low", "1.5" }, .{ "high", "4" }, .{ "convert", "\"integer\"" } });
    try add(.bell, &.{ .{ "mean", "100" }, .{ "convert", "\"text\"" } });
    try add(.yes_no, &.{.{ "chance", "1" }});
    try add(.date, &.{ .{ "start", "\"2024-01-31\"" }, .{ "end", "\"2024-06-01\"" }, .{ "unit", "\"month\"" } });
    try add(.offset, &.{ .{ "base", "\"date\"" }, .{ "least", "2" }, .{ "most", "3" }, .{ "unit", "\"hour\"" } });
    try add(.unique_id, &.{ .{ "prefix", "\"T-\"" }, .{ "short", "true" }, .{ "upper", "true" } });
    try add(.unique_id, &.{});
    try add(.person, &.{ .{ "age_from", "20" }, .{ "age_to", "30" }, .{ "locale", "\"de_DE\"" } });
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var as: usize = 0;
    var ids: [200][15]u8 = undefined;
    for (0..200) |n| {
        const x = try S.make(3, n, &a);
        const cat = rows.get(x, "category");
        as += @intFromBool(cat.is("a"));
        const sub = rows.get(x, "subcategory");
        try testing.expect(if (cat.is("a")) sub.kind() == .number else sub.is("x"));
        try testing.expect((rows.get(x, "category_2").int(u8).? == 9) == cat.is("b"));
        const f = rows.get(x, "number").float().?;
        try testing.expect(f >= 5 and f < 6);
        const whole = rows.get(x, "number_2").int(i64).?;
        try testing.expect(whole >= 2 and whole <= 4);
        try testing.expect(rows.get(x, "yes_no").boolean().? and rows.get(x, "bell").kind() == .string);
        const from = when.parse(rows.get(x, "date").escaped().?).?;
        const later = when.parse(rows.get(x, "later").escaped().?).?;
        try testing.expect(later - from == 7200 or later - from == 10_800);
        const age = rows.get(x, "person").get("age").int(u8).?;
        try testing.expect(age >= 20 and age <= 30);
        @memcpy(&ids[n], rows.get(x, "id").escaped().?);
        for (ids[0..n]) |o| try testing.expect(!std.mem.eql(u8, &o, &ids[n]));
        // Again, after all the others: the same row.
        if (n == 7) {
            _ = try S.make(3, 199, &b);
            try testing.expectEqualStrings(x, try S.make(3, 7, &b));
            try testing.expect(!std.mem.eql(u8, x, try S.make(4, 7, &b)));
        }
    }
    try testing.expect(as > 130 and as < 170);
}
