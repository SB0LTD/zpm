//! Parquet files made here byte by byte, after the published format, and
//! read back. (No file of another program was at hand when this was written.)
const std = @import("std");
const parquet = @import("parquet.sig");
const src = @import("source.sig");
const codec = @import("codec.sig");
const testing = std.testing;

/// Compact Thrift and the encodings, written.
pub const Out = struct {
    b: []u8,
    n: usize = 0,

    pub fn raw(o: *Out, s: []const u8) void {
        @memcpy(o.b[o.n..][0..s.len], s);
        o.n += s.len;
    }
    pub fn byte(o: *Out, c: u8) void {
        o.raw(&.{c});
    }
    pub fn varint(o: *Out, v_: u64) void {
        var v = v_;
        while (v >= 0x80) : (v >>= 7) o.byte(@as(u8, @truncate(v)) | 0x80);
        o.byte(@truncate(v));
    }
    pub fn zig(o: *Out, v: i64) void {
        o.varint(@bitCast((v << 1) ^ (v >> 63)));
    }
    pub fn int(o: *Out, comptime T: type, v: T) void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        o.raw(&b);
    }
    /// A field `step` after the last one.
    pub fn f(o: *Out, step: u8, kind: u8) void {
        o.byte((step << 4) | kind);
    }
    pub fn fi(o: *Out, step: u8, v: i64) void {
        o.f(step, 5);
        o.zig(v);
    }
    pub fn fs(o: *Out, step: u8, s: []const u8) void {
        o.f(step, 8);
        o.varint(s.len);
        o.raw(s);
    }
    pub fn end(o: *Out) void {
        o.byte(0);
    }
    pub fn bytes(o: *const Out) []const u8 {
        return o.b[0..o.n];
    }
    /// Runs only.
    pub fn levels(o: *Out, vals: []const u8) void {
        var i: usize = 0;
        while (i < vals.len) {
            var k = i;
            while (k < vals.len and vals[k] == vals[i]) k += 1;
            o.varint((k - i) << 1);
            o.byte(vals[i]);
            i = k;
        }
    }
    /// One packed group sequence of `width` bits.
    pub fn bitPacked(o: *Out, vals: []const u32, width: u6) void {
        const groups = (vals.len + 7) / 8;
        o.varint((groups << 1) | 1);
        const from = o.n;
        @memset(o.b[from..][0 .. groups * width], 0);
        for (vals, 0..) |v, i| for (0..width) |k| {
            const bit = i * width + k;
            if ((v >> @intCast(k)) & 1 == 1) o.b[from + bit / 8] |= @as(u8, 1) << @intCast(bit % 8);
        };
        o.n = from + groups * width;
    }
    pub fn delta(o: *Out, vals: []const i64) void {
        o.varint(128);
        o.varint(4);
        o.varint(vals.len);
        o.zig(if (vals.len > 0) vals[0] else 0);
        var i: usize = 1;
        while (i < vals.len) : (i += 128) {
            const in = vals[i..@min(vals.len, i + 128)];
            var least: i64 = std.math.maxInt(i64);
            for (in, i..) |v, k| least = @min(least, v - vals[k - 1]);
            o.zig(least);
            const widths = o.n;
            o.raw(&.{ 0, 0, 0, 0 });
            for (0..4) |m| {
                if (m * 32 >= in.len) break;
                const part = in[m * 32 .. @min(in.len, m * 32 + 32)];
                var most: u64 = 0;
                for (part, i + m * 32..) |v, k| most = @max(most, @as(u64, @intCast(v - vals[k - 1] - least)));
                const width: usize = 64 - @clz(most);
                o.b[widths + m] = @intCast(width);
                const from = o.n;
                @memset(o.b[from..][0 .. 4 * width], 0);
                for (part, i + m * 32.., 0..) |v, k, at| for (0..width) |bit| {
                    const d: u64 = @intCast(v - vals[k - 1] - least);
                    const to = at * width + bit;
                    if ((d >> @intCast(bit)) & 1 == 1) o.b[from + to / 8] |= @as(u8, 1) << @intCast(to % 8);
                };
                o.n = from + 4 * width;
            }
        }
    }
    pub fn page1(o: *Out, values: usize, encoding: i64, size: usize, body: []const u8) void {
        o.fi(1, 0);
        o.fi(1, @intCast(size));
        o.fi(1, @intCast(body.len));
        o.f(2, 12);
        o.fi(1, @intCast(values));
        o.fi(1, encoding);
        o.fi(1, 3);
        o.fi(1, 3);
        o.end();
        o.end();
        o.raw(body);
    }
    pub fn dictionary(o: *Out, values: usize, size: usize, body: []const u8) void {
        o.fi(1, 2);
        o.fi(1, @intCast(size));
        o.fi(1, @intCast(body.len));
        o.f(4, 12);
        o.fi(1, @intCast(values));
        o.fi(1, 0);
        o.end();
        o.end();
        o.raw(body);
    }
    pub fn page2(o: *Out, values: usize, encoding: i64, reps: []const u8, defs: []const u8, size: usize, body: []const u8, is_packed: bool) void {
        o.fi(1, 3);
        o.fi(1, @intCast(reps.len + defs.len + size));
        o.fi(1, @intCast(reps.len + defs.len + body.len));
        o.f(5, 12);
        o.fi(1, @intCast(values));
        o.fi(1, 0);
        o.fi(1, 0);
        o.fi(1, encoding);
        o.fi(1, @intCast(defs.len));
        o.fi(1, @intCast(reps.len));
        o.f(1, if (is_packed) 1 else 2);
        o.end();
        o.end();
        o.raw(reps);
        o.raw(defs);
        o.raw(body);
    }
};

pub const Chunk = struct { kind: i64, codec: i64 = 0, values: usize, data: usize, dict: usize = 0 };

/// Schema elements: name, physical or -1, repetition, children, converted or -1.
pub const Element = struct { []const u8, i64, i64, usize, i64 };

pub fn footer(o: *Out, elements: []const Element, groups: []const []const Chunk, counts: []const usize) void {
    const from = o.n;
    o.fi(1, 1);
    o.f(1, 9);
    list(o, elements.len);
    for (elements, 0..) |e, i| {
        var last: u8 = 0;
        if (e[1] >= 0) {
            o.fi(1, e[1]);
            last = 1;
        }
        if (i > 0) {
            o.fi(3 - last, e[2]);
            last = 3;
        }
        o.fs(4 - last, e[0]);
        last = 4;
        if (e[3] > 0) {
            o.fi(1, @intCast(e[3]));
            last = 5;
        }
        if (e[4] >= 0) o.fi(6 - last, e[4]);
        o.end();
    }
    var total: usize = 0;
    for (counts) |c| total += c;
    o.f(1, 6);
    o.zig(@intCast(total));
    o.f(1, 9);
    list(o, groups.len);
    for (groups, counts) |g, count| {
        o.f(1, 9);
        list(o, g.len);
        for (g) |c| {
            o.f(2, 6);
            o.zig(0);
            o.f(1, 12);
            o.fi(1, c.kind);
            o.fi(3, c.codec);
            o.f(1, 6);
            o.zig(@intCast(c.values));
            o.f(4, 6);
            o.zig(@intCast(c.data));
            if (c.dict > 0) {
                o.f(2, 6);
                o.zig(@intCast(c.dict));
            }
            o.end();
            o.end();
        }
        o.f(1, 6);
        o.zig(0);
        o.f(1, 6);
        o.zig(@intCast(count));
        o.end();
    }
    o.end();
    o.int(u32, @intCast(o.n - from));
    o.raw("PAR1");
}
fn list(o: *Out, n: usize) void {
    if (n < 15) o.byte(@intCast((n << 4) | 12)) else {
        o.byte(0xFC);
        o.varint(n);
    }
}

const S = struct {
    var file: [256 << 10]u8 = undefined;
    var a: [64 << 10]u8 = undefined;
    var b: [64 << 10]u8 = undefined;
    var memory: [8 << 20]u8 = undefined;
    var reader: parquet.Reader = undefined;
    var row: [64 << 10]u8 = undefined;
};

/// Literals only.
fn snap(in: []const u8, out: []u8) []const u8 {
    var o: Out = .{ .b = out };
    o.varint(in.len);
    var i: usize = 0;
    while (i < in.len) {
        const n: usize = @min(60, in.len - i);
        o.byte(@intCast((n - 1) << 2));
        o.raw(in[i..][0..n]);
        i += n;
    }
    return o.bytes();
}

/// 200 rows in two groups; every column another encoding.
fn flat() []const u8 {
    var o: Out = .{ .b = &S.file };
    o.raw("PAR1");
    var chunks: [2][9]Chunk = undefined;
    for (&chunks, 0..) |*g, gi| {
        const base = gi * 100;
        var in: Out = .{ .b = &S.a };
        // id: delta, two pages
        g[0] = .{ .kind = 2, .values = 100, .data = o.n };
        for ([_]usize{ 0, 60 }, [_]usize{ 60, 100 }) |x, y| {
            var ids: [100]i64 = undefined;
            for (ids[x..y], x..) |*v, i| v.* = @as(i64, @intCast((base + i) * 7)) - 300;
            in.n = 0;
            in.delta(ids[x..y]);
            o.page1(y - x, 5, in.n, in.bytes());
        }
        // name: optional, dictionary, Snappy; every fifth is null
        g[1] = .{ .kind = 6, .codec = 1, .values = 100, .data = 0, .dict = o.n };
        in.n = 0;
        for ([_][]const u8{ "ann", "bo", "\xD7\xA2\xD7\x93" }) |s| {
            in.int(u32, @intCast(s.len));
            in.raw(s);
        }
        o.dictionary(3, in.n, snap(in.bytes(), &S.b));
        g[1].data = o.n;
        in.n = 4;
        var defs: [100]u8 = undefined;
        var keys: [100]u32 = undefined;
        var nk: usize = 0;
        for (&defs, 0..) |*d, i| {
            d.* = @intFromBool(i % 5 != 4);
            if (d.* == 1) {
                keys[nk] = @intCast(i % 3);
                nk += 1;
            }
        }
        in.levels(&defs);
        std.mem.writeInt(u32, in.b[0..4], @intCast(in.n - 4), .little);
        in.byte(2);
        in.bitPacked(keys[0..nk], 2);
        o.page1(100, 8, in.n, snap(in.bytes(), &S.b));
        // price: byte stream split
        g[2] = .{ .kind = 5, .values = 100, .data = o.n };
        in.n = 800;
        for (0..100) |i| {
            const v: u64 = @bitCast(@as(f64, @floatFromInt(base + i)) / 4);
            for (0..8) |k| in.b[k * 100 + i] = @truncate(v >> @intCast(8 * k));
        }
        o.page1(100, 9, in.n, in.bytes());
        // ok: run-length booleans
        g[3] = .{ .kind = 0, .values = 100, .data = o.n };
        in.n = 4;
        in.varint(50 << 1);
        in.byte(1);
        in.varint(50 << 1);
        in.byte(0);
        std.mem.writeInt(u32, in.b[0..4], @intCast(in.n - 4), .little);
        o.page1(100, 3, in.n, in.bytes());
        // day: plain dates; flag: plain booleans
        g[4] = .{ .kind = 1, .values = 100, .data = o.n };
        in.n = 0;
        for (0..100) |i| in.int(i32, @intCast(19000 + i));
        o.page1(100, 0, in.n, in.bytes());
        g[5] = .{ .kind = 0, .values = 100, .data = o.n };
        in.n = 13;
        @memset(in.b[0..13], 0b10101010);
        o.page1(100, 0, in.n, in.bytes());
        // url: delta strings with shared starts; short: delta lengths
        var one: [100]i64 = undefined;
        var two: [100]i64 = undefined;
        g[6] = .{ .kind = 6, .values = 100, .data = o.n };
        var tail: Out = .{ .b = &S.b };
        var last: [32]u8 = undefined;
        var last_n: usize = 0;
        for (0..100) |i| {
            var now: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&now, "https://x.test/{d}", .{base + i}) catch unreachable;
            const same = std.mem.findDiff(u8, s, last[0..last_n]) orelse s.len;
            one[i] = @intCast(same);
            two[i] = @intCast(s.len - same);
            tail.raw(s[same..]);
            @memcpy(last[0..s.len], s);
            last_n = s.len;
        }
        in.n = 0;
        in.delta(&one);
        in.delta(&two);
        in.raw(tail.bytes());
        o.page1(100, 7, in.n, in.bytes());
        g[7] = .{ .kind = 6, .values = 100, .data = o.n };
        tail.n = 0;
        for (0..100) |i| {
            one[i] = @intCast(i % 4);
            tail.raw("wxyz"[0 .. i % 4]);
        }
        in.n = 0;
        in.delta(&one);
        in.raw(tail.bytes());
        o.page1(100, 6, in.n, in.bytes());
        // cost: decimal(9,2) in 3 fixed bytes
        g[8] = .{ .kind = 7, .values = 100, .data = o.n };
        in.n = 0;
        for (0..100) |i| {
            const v: i24 = @as(i24, @intCast(i)) - 5;
            in.raw(&std.mem.toBytes(std.mem.nativeToBig(i24, v))[0..3].*);
        }
        o.page1(100, 0, in.n, in.bytes());
    }
    footer(&o, &.{
        .{ "schema", -1, 0, 9, -1 }, .{ "id", 2, 0, 0, -1 },   .{ "name", 6, 1, 0, 0 }, .{ "price", 5, 0, 0, -1 }, .{ "ok", 0, 0, 0, -1 },
        .{ "day", 1, 0, 0, 6 },      .{ "flag", 0, 0, 0, -1 }, .{ "url", 6, 0, 0, 0 },  .{ "short", 6, 0, 0, 0 },  .{ "raw", 7, 0, 0, -1 },
    }, &.{ &chunks[0], &chunks[1] }, &.{ 100, 100 });
    return o.bytes();
}

test "parquet: every encoding, groups, pages and paging" {
    var m: src.Memory = .{ .bytes = flat() };
    const r = &S.reader;
    // The fixed column has no length in this footer: refused, not guessed.
    try r.open(m.source(), &S.memory, .{});
    r.skipColumn(8, true);
    try testing.expectEqual(@as(u64, 200), r.total);
    try testing.expectEqual(@as(usize, 9), r.columnCount());
    try testing.expectEqualStrings("name", r.column(1).name);
    try testing.expect(r.column(1).nullable and r.column(1).type == .text and r.column(4).type == .date);
    try testing.expectEqualStrings(
        \\{"id":-300,"name":"ann","price":0.0,"ok":true,"day":"2022-01-08","flag":false,"url":"https://x.test/0","short":""}
    , (try r.next(&S.row)).?);
    var hash = std.hash.Wyhash.init(0);
    r.seek(0);
    var n: usize = 0;
    var kept: [200]u64 = undefined;
    while (try r.next(&S.row)) |row| : (n += 1) {
        hash.update(row);
        kept[n] = std.hash.Wyhash.hash(0, row);
        var want: [32]u8 = undefined;
        try testing.expect(std.mem.find(u8, row, try std.fmt.bufPrint(&want, "\"https://x.test/{d}\"", .{n})) != null);
    }
    try testing.expectEqual(@as(usize, 200), n);
    // Any place, in any order, gives the same row.
    for ([_]u64{ 199, 3, 150, 59, 60, 61, 100, 99, 0, 177 }) |at| {
        r.seek(at);
        try testing.expectEqual(kept[at], std.hash.Wyhash.hash(0, (try r.next(&S.row)).?));
    }
    r.seek(161);
    try testing.expectEqualStrings(
        \\{"id":827,"name":"bo","price":40.25,"ok":false,"day":"2022-03-10","flag":true,"url":"https://x.test/161","short":"w"}
    , (try r.next(&S.row)).?);
    r.seek(4);
    try testing.expect(std.mem.find(u8, (try r.next(&S.row)).?, "\"name\":null") != null);
    // Too little memory says how much is needed, and then it is enough.
    const small = S.memory[0 .. r.footer.len + 1000];
    try r.open(m.source(), small, .{});
    r.skipColumn(8, true);
    try testing.expectError(error.MemoryTooSmall, r.next(&S.row));
    const need: usize = @intCast(r.needed);
    try r.open(m.source(), S.memory[0..need], .{});
    r.skipColumn(8, true);
    try testing.expect(try r.next(&S.row) != null);
}

test "parquet: lists of structures, empty and null, version 2 pages" {
    // messages: optional list<struct<role: string, content: optional string>>
    // rows: [{u,a},{a,null}] | null | [] | [{u,b}]
    var o: Out = .{ .b = &S.file };
    o.raw("PAR1");
    var in: Out = .{ .b = &S.a };
    var reps: Out = .{ .b = S.b[0..100] };
    var defs: Out = .{ .b = S.b[100..200] };
    reps.levels(&.{ 0, 1, 0, 0, 0 });
    defs.levels(&.{ 2, 2, 0, 1, 2 });
    for ([_][]const u8{ "user", "assistant", "user" }) |s| {
        in.int(u32, @intCast(s.len));
        in.raw(s);
    }
    const role: Chunk = .{ .kind = 6, .values = 5, .data = o.n };
    o.page2(5, 0, reps.bytes(), defs.bytes(), in.n, in.bytes(), false);
    defs.n = 0;
    defs.levels(&.{ 3, 2, 0, 1, 3 });
    in.n = 0;
    for ([_][]const u8{ "hi \"you\"", "again" }) |s| {
        in.int(u32, @intCast(s.len));
        in.raw(s);
    }
    const content: Chunk = .{ .kind = 6, .codec = 1, .values = 5, .data = o.n };
    o.page2(5, 0, reps.bytes(), defs.bytes(), in.n, snap(in.bytes(), S.b[200..]), true);
    // scores: map<string, int32>, required; {"a":1,"b":2} | {} | {} | {"c":3}
    reps.n = 0;
    reps.levels(&.{ 0, 1, 0, 0, 0 });
    defs.n = 0;
    defs.levels(&.{ 1, 1, 0, 0, 1 });
    in.n = 0;
    for ([_][]const u8{ "a", "b", "c" }) |s| {
        in.int(u32, 1);
        in.raw(s);
    }
    const key: Chunk = .{ .kind = 6, .values = 5, .data = o.n };
    o.page2(5, 0, reps.bytes(), defs.bytes(), in.n, in.bytes(), false);
    in.n = 0;
    for ([_]i32{ 1, 2, 3 }) |v| in.int(i32, v);
    const val: Chunk = .{ .kind = 1, .values = 5, .data = o.n };
    o.page2(5, 0, reps.bytes(), defs.bytes(), in.n, in.bytes(), false);
    // tags: a bare repeated number; pic: bytes
    reps.n = 0;
    reps.levels(&.{ 0, 1, 1, 0, 0, 0 });
    defs.n = 0;
    defs.levels(&.{ 1, 1, 1, 0, 0, 0 });
    in.n = 0;
    for ([_]i32{ 7, 8, 9 }) |v| in.int(i32, v);
    const tags: Chunk = .{ .kind = 1, .values = 6, .data = o.n };
    o.page2(6, 0, reps.bytes(), defs.bytes(), in.n, in.bytes(), false);
    in.n = 0;
    for ([_][]const u8{ "\x89PNG\x00", "", "text", "\xFF" }) |s| {
        in.int(u32, @intCast(s.len));
        in.raw(s);
    }
    const pic: Chunk = .{ .kind = 6, .values = 4, .data = o.n };
    o.page2(4, 0, "", "", in.n, in.bytes(), false);
    footer(&o, &.{
        .{ "schema", -1, 0, 4, -1 },      .{ "messages", -1, 1, 1, 3 }, .{ "list", -1, 2, 1, -1 },  .{ "element", -1, 0, 2, -1 },
        .{ "role", 6, 0, 0, 0 },          .{ "content", 6, 1, 0, 0 },   .{ "scores", -1, 0, 1, 1 }, .{ "key_value", -1, 2, 2, -1 },
        .{ "key", 6, 0, 0, 0 },           .{ "value", 1, 0, 0, -1 },    .{ "tags", 1, 2, 0, -1 },   .{ "pic", 6, 0, 0, -1 },
    }, &.{&.{ role, content, key, val, tags, pic }}, &.{4});
    var m: src.Memory = .{ .bytes = o.bytes() };
    const r = &S.reader;
    try r.open(m.source(), &S.memory, .{});
    const want = [_][]const u8{
        \\{"messages":[{"role":"user","content":"hi \"you\""},{"role":"assistant","content":null}],"scores":{"a":1,"b":2},"tags":[7,8,9],"pic":"data:image/png;base64,iVBORwA="}
        ,
        \\{"messages":null,"scores":{},"tags":[],"pic":""}
        ,
        \\{"messages":[],"scores":{},"tags":[],"pic":"text"}
        ,
        \\{"messages":[{"role":"user","content":"again"}],"scores":{"c":3},"tags":[],"pic":"data:application/octet-stream;base64,/w=="}
    };
    for (want) |row| try testing.expectEqualStrings(row, (try r.next(&S.row)).?);
    try testing.expectEqual(null, try r.next(&S.row));
    r.seek(3);
    try testing.expectEqualStrings(want[3], (try r.next(&S.row)).?);
    try r.open(m.source(), &S.memory, .{ .blobs = .note });
    try testing.expect(std.mem.endsWith(u8, (try r.next(&S.row)).?, "\"pic\":\"[image/png, 5 bytes]\"}"));
    // (a row that does not fit is an error, and the next one is still right)
    r.seek(0);
    try testing.expectError(error.RowTooLarge, r.next(S.row[0..40]));
}

const zst = "28b52ffd64b602fd030012040d13a06b3800e9f6bee78caa0e4d132b63b13f9a3c6ddbb6edffff932449f2300a62103ab7920212849c66089d85d99992166c2515272080a3d20389d4b766b5a8af666ba94fcd6a515fcdd4525fcdd6529f9ad5727d736b26b796b8f5c1add9db5adcd6d7b6666c6b595b831a780aa3887214a608e514c614812ad10995bf41f2";
const gz = "1f8b080000000000000375d2c10dc2401043d13b554c09d88600e52c12392d8a9420d13e1430fffa6f4ff6be7deb5cdb5aa38ef798b33ee3395fa7fd9fd567f7397dbef4f9dae7a5cfb73edffbfc000e31c129800aa402aac02ac00ab402aec06bf09a7605afc16bf01abc06afc16bf01abc016fc01b3a327803de8037e00d7803de34de1fe40ed23cb6030000";

test "parquet: pages packed by the real zstd and gzip" {
    var text: Out = .{ .b = &S.b };
    for (0..40) |i| {
        var line: [40]u8 = undefined;
        text.raw(std.fmt.bufPrint(&line, "row {d} of a small table\n", .{i}) catch unreachable);
    }
    var packed_: [200]u8 = undefined;
    for ([_][]const u8{ zst, gz }, [_]i64{ 6, 2 }) |hex, kind| {
        const in = try std.fmt.hexToBytes(&packed_, hex);
        const out = S.memory[0 .. 950 + codec.slack];
        if (kind == 6) try codec.zstd(in, out, 950) else try codec.gzip(in, out, 950);
        try testing.expectEqualStrings(text.bytes(), out[0..950]);
        // Cut or changed: an error.
        const f = if (kind == 6) &codec.zstd else &codec.gzip;
        try testing.expectError(error.Damaged, f(in[0 .. in.len - 9], out, 950));
        try testing.expectError(error.Damaged, f(in, out[0 .. 949 + codec.slack], 949));
    }
}

test "parquet: damage gives errors" {
    const file = flat();
    var m: src.Memory = .{ .bytes = file };
    var random = std.Random.DefaultPrng.init(11);
    const x = random.random();
    for (0..400) |_| {
        const at = x.uintLessThan(usize, file.len);
        const was = S.file[at];
        S.file[at] = x.int(u8);
        defer S.file[at] = was;
        S.reader.open(m.source(), &S.memory, .{}) catch continue;
        var n: usize = 0;
        while (S.reader.next(&S.row) catch null) |row| : (n += 1) {
            if (n == 500) break;
            try testing.expect(row[row.len - 1] == '}');
        }
    }
    m.bytes = file[0 .. file.len / 2];
    try testing.expectError(error.NotParquet, S.reader.open(m.source(), &S.memory, .{}));
}
