//! What is done to whole datasets: a seeded order, a held-out part, slices,
//! finding repeats, and numbers about the columns. Memory is the caller's
//! and does not grow with the rows, except where a limit is said.
const std = @import("std");
const rows = @import("rows.sig");

/// The mixer of splitmix64: small, and the same on every machine. All
/// chance in datasets and recipes comes from here, so a seed means the same
/// rows for good.
pub fn mix(x: u64) u64 {
    var z = x +% 0x9E37_79B9_7F4A_7C15;
    z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
    z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
    return z ^ (z >> 31);
}

/// A shuffle without a list: `at` tells which row comes i-th, at once and
/// for any size, so a shuffled file can be paged and resumed anywhere.
pub const Order = struct {
    n: u64,
    seed: u64,
    half: u6,
    /// Off: the order of the file.
    on: bool = true,

    pub fn init(n: u64, seed: u64) Order {
        const bits: u7 = if (n <= 2) 2 else 64 - @clz(n - 1);
        return .{ .n = n, .seed = seed, .half = @intCast((bits + 1) / 2) };
    }
    pub const plain: Order = .{ .n = 0, .seed = 0, .half = 1, .on = false };

    pub fn at(o: Order, i: u64) u64 {
        if (!o.on or o.n < 2) return i;
        std.debug.assert(i < o.n);
        const mask = (@as(u64, 1) << o.half) - 1;
        var x = i;
        // A Feistel network over the next power of four; places outside of
        // the rows are walked over.
        while (true) {
            var l = x >> o.half;
            var r = x & mask;
            for (0..6) |round| {
                const f = mix(o.seed ^ mix(r ^ (@as(u64, round) << 56))) & mask;
                const next = l ^ f;
                l = r;
                r = next;
            }
            x = (l << o.half) | r;
            if (x < o.n) return x;
        }
    }
};

/// How many rows to keep for evaluation when the user did not say: 5 per
/// cent, 16 to 128, never more than half; none from fewer than 32 rows.
pub fn heldOut(n: u64) u64 {
    if (n < 32) return 0;
    return @min(n / 2, std.math.clamp(n / 20, 16, 128));
}

/// Two parts of a dataset. Which rows go where depends on the seed and the
/// number of rows only.
pub const Split = struct {
    order: Order,
    held: u64,

    pub fn init(n: u64, held: u64, seed: u64) Split {
        return .{ .order = .init(n, seed), .held = @min(n, held) };
    }
    pub fn trainRows(s: Split) u64 {
        return s.order.n - s.held;
    }
    /// The file's row that is i-th of the evaluation part, or of training.
    pub fn evaluation(s: Split, i: u64) u64 {
        return s.order.at(i);
    }
    pub fn training(s: Split, i: u64) u64 {
        return s.order.at(s.held + i);
    }
};

/// "train", "train[:10%]", "train[100:200]+test[-50:]".
pub const Slice = struct {
    name: []const u8,
    from: ?Bound = null,
    to: ?Bound = null,

    pub const Bound = struct { value: i64, percent: bool };
    pub const Range = struct { from: u64, to: u64 };

    pub fn of(s: Slice, n: u64) Range {
        const a = place(s.from orelse .{ .value = 0, .percent = false }, n);
        const b = place(s.to orelse .{ .value = 100, .percent = true }, n);
        return .{ .from = a, .to = @max(a, b) };
    }
    fn place(b: Bound, n: u64) u64 {
        const all: i128 = n;
        var v: i128 = b.value;
        if (b.percent) v = @divFloor(v * all * 2 + 100, 200); // to the nearest row
        if (v < 0) v += all;
        return @intCast(std.math.clamp(v, 0, all));
    }
};

pub const SliceError = error{ BadSlice, TooManySlices };

/// `streaming`: only a bare name works, as the length is not known.
pub fn parseSlices(text: []const u8, streaming: bool, out: []Slice) SliceError![]Slice {
    if (text.len > 128) return error.BadSlice;
    var it = std.mem.splitScalar(u8, text, '+');
    var n: usize = 0;
    while (it.next()) |raw| : (n += 1) {
        const part = std.mem.trim(u8, raw, " ");
        if (n == out.len) return error.TooManySlices;
        const open = std.mem.findScalar(u8, part, '[') orelse {
            out[n] = .{ .name = try nameOf(part) };
            continue;
        };
        if (part[part.len - 1] != ']') return error.BadSlice;
        const in = part[open + 1 .. part.len - 1];
        const colon = std.mem.findScalar(u8, in, ':') orelse return error.BadSlice;
        out[n] = .{ .name = try nameOf(part[0..open]), .from = try bound(in[0..colon]), .to = try bound(in[colon + 1 ..]) };
        const s = out[n];
        if (s.from != null and s.to != null and s.from.?.percent != s.to.?.percent) return error.BadSlice;
    }
    if (streaming and (n > 1 or out[0].from != null or out[0].to != null)) return error.BadSlice;
    return out[0..n];
}
fn nameOf(s: []const u8) SliceError![]const u8 {
    if (s.len == 0 or std.mem.find(u8, s, "..") != null) return error.BadSlice;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return error.BadSlice;
    return s;
}
fn bound(raw: []const u8) SliceError!?Slice.Bound {
    var s = std.mem.trim(u8, raw, " ");
    if (s.len == 0) return null;
    const percent = s[s.len - 1] == '%';
    if (percent) s = s[0 .. s.len - 1];
    const digits = if (s.len > 0 and s[0] == '-') s[1..] else s;
    if (digits.len == 0 or digits.len > 15) return error.BadSlice;
    for (digits) |c| if (!std.ascii.isDigit(c)) return error.BadSlice;
    const v = std.fmt.parseInt(i64, s, 10) catch return error.BadSlice;
    if (percent and @abs(v) > 100) return error.BadSlice;
    return .{ .value = v, .percent = percent };
}

/// Finds rows that came before. 16 bytes a row; two different rows are
/// taken for the same with a chance far below any disk error's.
pub const Repeats = struct {
    /// All zero at first; a power of two.
    slots: []u128,
    len: usize = 0,
    found: u64 = 0,
    /// Compare only these columns; empty: the whole row.
    columns: []const []const u8 = &.{},
    /// Take "Hi  there" and "hi there" for the same.
    loose: bool = false,

    pub fn init(slots: []u128) Repeats {
        std.debug.assert(std.math.isPowerOfTwo(slots.len));
        @memset(slots, 0);
        return .{ .slots = slots };
    }
    /// True when the row was there before; else it is remembered.
    pub fn seen(r: *Repeats, row: []const u8) error{Full}!bool {
        var h: Double = .{};
        if (r.columns.len == 0) {
            var it = (rows.Value{ .raw = row }).members();
            while (it.next()) |m| r.add(&h, m.key, m.value.raw);
        } else for (r.columns) |c| r.add(&h, c, rows.get(row, c).raw);
        const key = h.final();
        var i: usize = @truncate(key);
        while (true) : (i +%= 1) {
            const s = &r.slots[i & (r.slots.len - 1)];
            if (s.* == key) {
                r.found += 1;
                return true;
            }
            if (s.* != 0) continue;
            if (r.len >= r.slots.len / 8 * 7) return error.Full;
            s.* = key;
            r.len += 1;
            return false;
        }
    }
    fn add(r: *const Repeats, h: *Double, key: []const u8, value: []const u8) void {
        h.update(key);
        h.update("\x00");
        if (r.loose) {
            // Words, in small letters, one blank between.
            var word = false;
            var gap = false;
            for ((rows.Value{ .raw = value }).escaped() orelse value) |c| {
                if (c == ' ') {
                    gap = word;
                    continue;
                }
                if (gap) h.update(" ");
                gap = false;
                word = true;
                h.update(&.{std.ascii.toLower(c)});
            }
        } else h.update(value);
        h.update("\x01");
    }
    const Double = struct {
        a: std.hash.Wyhash = .init(0x5B0),
        b: std.hash.Wyhash = .init(0xD47A),
        fn update(d: *Double, s: []const u8) void {
            d.a.update(s);
            d.b.update(s);
        }
        fn final(d: *Double) u128 {
            return @max(1, (@as(u128, d.a.final()) << 64) | d.b.final());
        }
    };
};

pub const ColumnStats = struct {
    name_buf: [128]u8 = undefined,
    name_len: u8 = 0,
    type: rows.Type = .empty,
    count: u64 = 0,
    nulls: u64 = 0,
    unique: u64 = 0,
    /// Numbers only.
    least: f64 = std.math.inf(f64),
    most: f64 = -std.math.inf(f64),
    sum: f64 = 0,
    numbers: u64 = 0,
    /// Characters, of text.
    shortest: u64 = std.math.maxInt(u64),
    longest: u64 = 0,
    chars: u64 = 0,
    texts: u64 = 0,
    bytes: u64 = 0,

    pub fn name(c: *const ColumnStats) []const u8 {
        return c.name_buf[0..c.name_len];
    }
    pub fn mean(c: *const ColumnStats) f64 {
        return if (c.numbers == 0) 0 else c.sum / @as(f64, @floatFromInt(c.numbers));
    }
    pub fn meanLength(c: *const ColumnStats) f64 {
        return if (c.texts == 0) 0 else @as(f64, @floatFromInt(c.chars)) / @as(f64, @floatFromInt(c.texts));
    }
    pub fn nullShare(c: *const ColumnStats) f64 {
        return if (c.count == 0) 0 else @as(f64, @floatFromInt(c.nulls)) / @as(f64, @floatFromInt(c.count));
    }
    /// About, from the length of the text; a tokenizer knows better.
    pub fn tokens(c: *const ColumnStats) u64 {
        return rows.guessTokens(@intCast(c.bytes));
    }
};

pub const Stats = struct {
    columns: []ColumnStats,
    n: usize = 0,
    rows: u64 = 0,
    /// Counting different values; all zero at first, a power of two.
    slots: []u64,
    used: usize = 0,
    /// `slots` ran full: `unique` is "at least".
    at_least: bool = false,
    /// Columns that found no place.
    left_out: bool = false,

    pub fn init(columns: []ColumnStats, slots: []u64) Stats {
        std.debug.assert(std.math.isPowerOfTwo(slots.len));
        @memset(slots, 0);
        return .{ .columns = columns, .slots = slots };
    }

    pub fn add(s: *Stats, row: []const u8) void {
        var it = (rows.Value{ .raw = row }).members();
        while (it.next()) |m| {
            const at = s.column(m.key) orelse {
                s.left_out = true;
                continue;
            };
            const c = &s.columns[at];
            const t = rows.typeOf(m.value);
            c.type = c.type.join(t);
            c.count += 1;
            c.bytes += if (m.value.escaped()) |e| e.len else m.value.raw.len;
            if (t == .empty) {
                c.nulls += 1;
                c.bytes -= m.value.raw.len;
                continue;
            }
            if (m.value.float()) |x| {
                c.least = @min(c.least, x);
                c.most = @max(c.most, x);
                c.sum += x;
                c.numbers += 1;
            }
            if (m.value.escaped()) |e| {
                const n = length(e);
                c.shortest = @min(c.shortest, n);
                c.longest = @max(c.longest, n);
                c.chars += n;
                c.texts += 1;
            }
            const key = @max(1, std.hash.Wyhash.hash(at, m.value.raw));
            var i: usize = @truncate(key);
            while (true) : (i +%= 1) {
                const slot = &s.slots[i & (s.slots.len - 1)];
                if (slot.* == key) break;
                if (slot.* != 0) continue;
                if (s.used >= s.slots.len / 8 * 7) {
                    s.at_least = true;
                    break;
                }
                slot.* = key;
                s.used += 1;
                c.unique += 1;
                break;
            }
        }
        s.rows += 1;
        // A row without a column has a null there.
        for (s.columns[0..s.n]) |*c| if (c.count < s.rows) {
            c.nulls += s.rows - c.count;
            c.count = s.rows;
        };
    }

    fn column(s: *Stats, key: []const u8) ?usize {
        for (s.columns[0..s.n], 0..) |*c, i| if (std.mem.eql(u8, c.name(), key)) return i;
        if (s.n == s.columns.len or key.len > 128) return null;
        const c = &s.columns[s.n];
        c.* = .{ .name_len = @intCast(key.len), .count = s.rows, .nulls = s.rows };
        @memcpy(c.name_buf[0..key.len], key);
        s.n += 1;
        return s.n - 1;
    }

    pub const Hint = struct { column: usize, kind: enum { many_nulls, always_same, few_values, very_long } };
    /// What a person should look at.
    pub fn hints(s: *const Stats, out: []Hint) []Hint {
        var n: usize = 0;
        for (s.columns[0..s.n], 0..) |*c, i| {
            const some = c.count - c.nulls;
            const kind: @FieldType(Hint, "kind") = if (c.nullShare() > 0.1) .many_nulls else if (some >= 10 and c.unique == 1) .always_same else if (some >= 50 and c.type == .text and !s.at_least and c.unique * 20 < some and c.meanLength() > 40) .few_values else if (c.longest > 100_000) .very_long else continue;
            if (n == out.len) break;
            out[n] = .{ .column = i, .kind = kind };
            n += 1;
        }
        return out[0..n];
    }
    pub fn hintText(s: *const Stats, h: Hint, out: []u8) []const u8 {
        const c = &s.columns[h.column];
        return (switch (h.kind) {
            .many_nulls => std.fmt.bufPrint(out, "{s}: {d:.0}% of the rows have nothing here.", .{ c.name(), c.nullShare() * 100 }),
            .always_same => std.fmt.bufPrint(out, "{s}: every row has the same value.", .{c.name()}),
            .few_values => std.fmt.bufPrint(out, "{s}: only {d} different texts in {d} rows.", .{ c.name(), c.unique, c.count - c.nulls }),
            .very_long => std.fmt.bufPrint(out, "{s}: the longest text has {d} characters.", .{ c.name(), c.longest }),
        }) catch out[0..0];
    }
};

/// Characters of an escaped JSON string.
fn length(e: []const u8) u64 {
    var n: u64 = 0;
    var i: usize = 0;
    while (i < e.len) : (n += 1) {
        if (e[i] == '\\') {
            i += if (i + 1 < e.len and e[i + 1] == 'u') 6 else 2;
        } else i += std.unicode.utf8ByteSequenceLength(e[i]) catch 1;
    }
    return n;
}

const testing = std.testing;
test "ops: an order holds every row once and never changes" {
    const S = struct {
        var seen: [5000]bool = undefined;
    };
    for ([_]u64{ 1, 2, 3, 17, 64, 65, 1000, 5000 }) |n| {
        @memset(&S.seen, false);
        const o: Order = .init(n, 42);
        var same: u64 = 0;
        for (0..n) |i| {
            const k = o.at(i);
            try testing.expect(!S.seen[k]);
            S.seen[k] = true;
            same += @intFromBool(k == i);
        }
        if (n > 100) try testing.expect(same < n / 20);
    }
    // Written down: a seed must give these rows in every future version.
    const o: Order = .init(1000, 7);
    var first: [5]u64 = undefined;
    for (&first, 0..) |*f, i| f.* = o.at(i);
    try testing.expectEqual(fixed, first);
    try testing.expect(Order.init(1000, 8).at(0) != first[0] or Order.init(1000, 8).at(1) != first[1]);
}
const fixed = [5]u64{ 778, 923, 883, 408, 758 };

test "ops: split and slices" {
    try testing.expectEqual([_]u64{ 0, 16, 50, 128 }, [_]u64{ heldOut(31), heldOut(32), heldOut(1000), heldOut(100_000) });
    const s: Split = .init(1000, heldOut(1000), 3);
    try testing.expectEqual(@as(u64, 950), s.trainRows());
    var all: u64 = 0;
    for (0..50) |i| all += s.evaluation(i);
    for (0..950) |i| all += s.training(i);
    try testing.expectEqual(@as(u64, 999 * 500), all);
    var b: [3]Slice = undefined;
    const got = try parseSlices("train[:50%] + test[-50:]+val", false, &b);
    try testing.expectEqual(Slice.Range{ .from = 0, .to = 51 }, got[0].of(101));
    try testing.expectEqual(Slice.Range{ .from = 51, .to = 101 }, got[1].of(101));
    try testing.expectEqual(Slice.Range{ .from = 0, .to = 101 }, got[2].of(101));
    for ([_][]const u8{ "", "a[", "a[1]", "a/b", "../a", "a[:120%]", "a[1:2%]", "a[x:]", "a+" }) |bad| try testing.expectError(error.BadSlice, parseSlices(bad, false, &b));
    try testing.expectError(error.BadSlice, parseSlices("train[:5]", true, &b));
}

test "ops: repeats and numbers about columns" {
    var slots: [16]u128 = undefined;
    var r: Repeats = .init(&slots);
    try testing.expect(!try r.seen("{\"a\":1,\"b\":\"Hi\"}"));
    try testing.expect(try r.seen("{ \"a\" : 1, \"b\":\"Hi\"}"));
    try testing.expect(!try r.seen("{\"a\":1,\"b\":\"hi\"}"));
    r = .init(&slots);
    r.columns = &.{"b"};
    r.loose = true;
    try testing.expect(!try r.seen("{\"a\":1,\"b\":\"Hi  there\"}"));
    try testing.expect(try r.seen("{\"a\":2,\"b\":\"hi there \"}"));
    var b: [40]u8 = undefined;
    const full = for (0..20) |i| {
        _ = r.seen(try std.fmt.bufPrint(&b, "{{\"b\":{d}}}", .{i})) catch break true;
    } else false;
    try testing.expect(full);

    var cols: [3]ColumnStats = undefined;
    var uniq: [64]u64 = undefined;
    var s: Stats = .init(&cols, &uniq);
    s.add("{\"n\":1,\"t\":\"h\\u00e9\\\"\"}");
    s.add("{\"n\":2.5,\"t\":\"\"}");
    s.add("{\"n\":null,\"late\":true}");
    s.add("{\"n\":1}");
    try testing.expectEqual(@as(usize, 3), s.n);
    try testing.expectEqual(rows.Type.float, cols[0].type);
    try testing.expectEqual(@as(f64, 1.5), cols[0].mean());
    try testing.expectEqual([_]u64{ 4, 1, 2 }, [_]u64{ cols[0].count, cols[0].nulls, cols[0].unique });
    try testing.expectEqual([_]u64{ 0, 3, 2 }, [_]u64{ cols[1].shortest, cols[1].longest, cols[1].nulls });
    try testing.expectEqual(@as(u64, 3), cols[2].nulls);
    var h: [4]Stats.Hint = undefined;
    try testing.expectEqual(@as(usize, 3), s.hints(&h).len);
    try testing.expectEqualStrings("n: 25% of the rows have nothing here.", s.hintText(h[0], &b));
}
