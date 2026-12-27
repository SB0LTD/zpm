const std = @import("std");
const diff = @import("diff.sig");
const t = std.testing;

var buf: diff.Buffers(1 << 19, 1 << 16, 1000) = .{};

/// Both texts must come back out of the edits.
fn check(a: []const u8, b: []const u8, r: diff.Result) !void {
    var i: u32 = 0;
    var j: u32 = 0;
    var before: ?diff.Op = null;
    for (r.edits) |e| {
        try t.expectEqual(i, e.a_start);
        try t.expectEqual(j, e.b_start);
        try t.expect(e.a_end > e.a_start or e.b_end > e.b_start);
        try t.expect(before != e.op);
        before = e.op;
        switch (e.op) {
            .equal => {
                try t.expectEqual(e.a_end - e.a_start, e.b_end - e.b_start);
                for (r.a[e.a_start..e.a_end], r.b[e.b_start..e.b_end]) |x, y| try t.expectEqualStrings(a[x.start..x.end], b[y.start..y.end]);
            },
            .delete => try t.expectEqual(e.b_start, e.b_end),
            .insert => try t.expectEqual(e.a_start, e.a_end),
        }
        i = e.a_end;
        j = e.b_end;
    }
    try t.expectEqual(r.a.len, i);
    try t.expectEqual(r.b.len, j);
}

fn show(a: []const u8, b: []const u8, out: []u8) ![]const u8 {
    const r = try diff.words(a, b, buf.storage());
    try check(a, b, r);
    var n: usize = 0;
    for (r.edits) |e| {
        const x = r.oldBytes(e);
        const y = r.newBytes(e);
        const s = switch (e.op) {
            .equal => try std.fmt.bufPrint(out[n..], "{s}", .{a[x[0]..x[1]]}),
            .delete => try std.fmt.bufPrint(out[n..], "[-{s}-]", .{a[x[0]..x[1]]}),
            .insert => try std.fmt.bufPrint(out[n..], "{{+{s}+}}", .{b[y[0]..y[1]]}),
        };
        n += s.len;
    }
    return out[0..n];
}

test "words" {
    var out: [500]u8 = undefined;
    const cases = [_][3][]const u8{
        .{ "the quick fox", "the slow fox", "the [-quick-]{+slow+} fox" },
        .{ "a b c", "a b c", "a b c" },
        .{ "", "new", "{+new+}" },
        .{ "old", "", "[-old-]" },
        .{ "foo(a, b)", "foo(a, b, c)", "foo(a, b{+, c+})" },
        .{ "caf\u{e9} noir", "caf\u{e9}s noir", "[-caf\u{e9}-]{+caf\u{e9}s+} noir" },
        .{ "\u{65e5}\u{672c}\u{8a9e}", "\u{65e5}\u{82f1}\u{8a9e}", "\u{65e5}[-\u{672c}-]{+\u{82f1}+}\u{8a9e}" },
    };
    for (cases) |c| try t.expectEqualStrings(c[2], try show(c[0], c[1], &out));
}

test "lines and rows" {
    const a = "one\ntwo\nthree\nfour\nfive\nsix\nseven\n";
    const b = "one\ntwo\n3\nfour\nfive\nsix\nseven\r\neight";
    const r = try diff.lines(a, b, buf.storage());
    try check(a, b, r);
    try t.expect(r.exact);
    try t.expectEqual(diff.Result.Count{ .added = 2, .removed = 1 }, r.count());
    var rows: diff.Rows = .{ .r = r, .context = 1 };
    var got: [16]u8 = undefined;
    var n: usize = 0;
    var skipped: u32 = 0;
    while (rows.next()) |w| {
        got[n] = switch (w.op) {
            .equal => ' ',
            .delete => '-',
            .insert => '+',
        };
        if (n == 1) try t.expectEqual(2, w.pair);
        if (n == 2) try t.expectEqual(1, w.pair);
        n += 1;
        skipped += rows.skipped;
    }
    try t.expectEqualStrings(" -+  +", got[0..n]);
    try t.expectEqual(3, skipped);
}

/// Length of the longest common subsequence, the slow and certain way.
fn common(a: []const u8, b: []const u8) u32 {
    var row: [64]u32 = @splat(0);
    for (a) |x| {
        var corner: u32 = 0;
        for (b, 1..) |y, j| {
            const up = row[j];
            row[j] = if (x == y) corner + 1 else @max(up, row[j - 1]);
            corner = up;
        }
    }
    return row[b.len];
}

test "random texts: correct and shortest" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    for (0..20000) |_| {
        var x: [40]u8 = undefined;
        var y: [40]u8 = undefined;
        const n = r.uintAtMost(usize, 40);
        const m = r.uintAtMost(usize, 40);
        for (x[0..n]) |*c| c.* = "+-*/"[r.uintLessThan(usize, 4)];
        for (y[0..m]) |*c| c.* = "+-*/"[r.uintLessThan(usize, 4)];
        const d = try diff.words(x[0..n], y[0..m], buf.storage());
        try check(x[0..n], y[0..m], d);
        const c = d.count();
        try t.expectEqual(n + m - 2 * common(x[0..n], y[0..m]), c.added + c.removed);
    }
}

var big: [2][1 << 20]u8 = undefined;
fn ms(from: i96) f64 {
    return @as(f64, @floatFromInt(std.Io.Timestamp.now(t.io, .awake).nanoseconds - from)) / 1e6;
}

test "large and hostile texts end in time" {
    var prng = std.Random.DefaultPrng.init(4);
    const r = prng.random();
    var worst: f64 = 0;
    for (0..4) |kind| {
        for (&big, 0..) |*text, side| for (text, 0..) |*c, i| {
            c.* = if (i % 8 == 7) '\n' else switch (kind) {
                0 => 'a',
                1 => r.intRangeAtMost(u8, 'a', 'z'),
                2 => if (r.uintLessThan(u8, 30) == 0) 'b' else 'a',
                else => if ((i / 8 + side) % 2 == 0) 'x' else 'y',
            };
        };
        const cut = big[1][0 .. big[1].len - 8 * 77];
        const at = std.Io.Timestamp.now(t.io, .awake).nanoseconds;
        const d = try diff.lines(&big[0], cut, buf.storage());
        worst = @max(worst, ms(at));
        try check(&big[0], cut, d);
    }
    std.debug.print("diff: slowest 1 MiB pair {d:.1} ms\n", .{worst});
    try t.expect(worst < 1000);
    // Too small a storage is said, not hidden.
    var few: diff.Buffers(4, 2, 3) = .{};
    var short: diff.Buffers(4, 2, 9) = .{};
    try t.expectError(error.TokensFull, diff.lines("a\nb\nc\nd\ne", "a", few.storage()));
    try t.expectError(error.EditsFull, diff.lines("a\nb\nc", "x\nb\ny", short.storage()));
    // Past the effort limit the middle is replaced as a whole.
    const d = try diff.words("+-*/", "****", few.storage());
    try check("+-*/", "****", d);
    try t.expect(!d.exact);
}
