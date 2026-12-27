//! A unified diff of two texts, by lines (Myers), for approval cards and the
//! model. When the change is too large to compare in full it is shown as one
//! block, and a diff that does not fit says so at its end.
const std = @import("std");

const max_lines = 1 << 16;
const max_d = 1000;

/// About 2.5 MB: static storage.
pub const Differ = struct {
    old_at: [max_lines + 1]u32 = undefined,
    new_at: [max_lines + 1]u32 = undefined,
    keep_old: [max_lines]bool = undefined,
    keep_new: [max_lines]bool = undefined,
    trace: [(max_d + 1) * (max_d + 2) / 2]u32 = undefined,
    v: [2 * max_d + 3]u32 = undefined,

    pub const Result = struct { text: []const u8, added: usize, removed: usize, complete: bool };

    pub fn run(self: *Differ, old: []const u8, new: []const u8, out: []u8) Result {
        const a = split(old, &self.old_at);
        const b = split(new, &self.new_at);
        if (a == null or b == null) {
            const t = std.fmt.bufPrint(out, "[Too many lines to compare: {d} bytes become {d} bytes]\n", .{ old.len, new.len }) catch "";
            return .{ .text = t, .added = 0, .removed = 0, .complete = false };
        }
        const n = a.?;
        const m = b.?;
        const lines: Pair = .{ .old = old, .new = new, .a = self.old_at[0 .. n + 1], .b = self.new_at[0 .. m + 1] };
        var start: usize = 0;
        while (start < n and start < m and lines.same(start, start)) start += 1;
        var end: usize = 0;
        while (end < n - start and end < m - start and lines.same(n - 1 - end, m - 1 - end)) end += 1;
        @memset(self.keep_old[0..n], true);
        @memset(self.keep_new[0..m], true);
        @memset(self.keep_old[start .. n - end], false);
        @memset(self.keep_new[start .. m - end], false);
        self.middle(lines, start, n - end, m - end);
        return self.print(lines, n, m, out);
    }

    /// Mark the lines both have. Beyond `max_d` differences none is marked
    /// and the whole middle counts as replaced.
    fn middle(self: *Differ, lines: Pair, start: usize, a_end: usize, b_end: usize) void {
        const n: i64 = @intCast(a_end - start);
        const m: i64 = @intCast(b_end - start);
        if (n == 0 or m == 0) return;
        const mid: i64 = max_d + 1;
        self.v[@intCast(mid + 1)] = 0;
        var d: i64 = 0;
        search: while (d <= max_d) : (d += 1) {
            var i: i64 = 0;
            while (i <= d) : (i += 1) {
                const k = 2 * i - d;
                var x = self.step(k, d);
                var y = x - k;
                while (x < n and y >= 0 and y < m and lines.same(start + @as(usize, @intCast(x)), start + @as(usize, @intCast(y)))) {
                    x += 1;
                    y += 1;
                }
                self.v[@intCast(mid + k)] = @intCast(x);
                self.trace[@intCast(@divExact(d * (d + 1), 2) + i)] = @intCast(x);
                if (x >= n and y >= m) break :search;
            }
        } else return;
        // Walk back from the end.
        var x = n;
        var y = m;
        while (d > 0) : (d -= 1) {
            const k = x - y;
            const from = d - 1;
            // Values of round d-1, by k.
            const down = k == -d or (k != d and self.at(from, k - 1) < self.at(from, k + 1));
            const pk = if (down) k + 1 else k - 1;
            const px: i64 = self.at(from, pk);
            const py = px - pk;
            const sx = if (down) px else px + 1;
            while (x > sx) {
                x -= 1;
                y -= 1;
                self.keep_old[start + @as(usize, @intCast(x))] = true;
                self.keep_new[start + @as(usize, @intCast(y))] = true;
            }
            x = px;
            y = py;
        }
        while (x > 0 and y > 0) {
            x -= 1;
            y -= 1;
            self.keep_old[start + @as(usize, @intCast(x))] = true;
            self.keep_new[start + @as(usize, @intCast(y))] = true;
        }
    }
    fn step(self: *const Differ, k: i64, d: i64) i64 {
        const mid: i64 = max_d + 1;
        const low: i64 = if (k > -d) self.v[@intCast(mid + k - 1)] else -1;
        const high: i64 = if (k < d or d == 0) self.v[@intCast(mid + k + 1)] else -1;
        return if (k == -d or (k != d and low < high)) high else low + 1;
    }
    /// The furthest x of round `d` on diagonal `k`; -1 outside it.
    fn at(self: *const Differ, d: i64, k: i64) i64 {
        if (k < -d or k > d) return -1;
        return self.trace[@intCast(@divExact(d * (d + 1), 2) + @divExact(k + d, 2))];
    }

    fn print(self: *Differ, lines: Pair, n: usize, m: usize, out: []u8) Result {
        var r: Result = .{ .text = "", .added = 0, .removed = 0, .complete = true };
        const note = "[The diff is shortened here]\n";
        var len: usize = 0;
        const room = out.len -| note.len;
        for (self.keep_old[0..n]) |k| r.removed += @intFromBool(!k);
        for (self.keep_new[0..m]) |k| r.added += @intFromBool(!k);
        var i: usize = 0;
        var j: usize = 0;
        fill: while (i < n or j < m) {
            // To the next change.
            while (i < n and j < m and self.keep_old[i] and self.keep_new[j]) {
                i += 1;
                j += 1;
            }
            if (i == n and j == m) break;
            const back = @min(3, @min(i, j));
            const a0 = i - back;
            const b0 = j - back;
            // The end of this hunk: six equal lines or the end.
            var x = i;
            var y = j;
            var equal: usize = 0;
            while (x < n or y < m) {
                if (x < n and !self.keep_old[x]) {
                    x += 1;
                    equal = 0;
                } else if (y < m and !self.keep_new[y]) {
                    y += 1;
                    equal = 0;
                } else {
                    if (equal == 6) break;
                    equal += 1;
                    x += 1;
                    y += 1;
                }
            }
            const cut = equal -| 3;
            x -= cut;
            y -= cut;
            const head = std.fmt.bufPrint(out[len..room], "@@ -{d},{d} +{d},{d} @@\n", .{ if (x > a0) a0 + 1 else a0, x - a0, if (y > b0) b0 + 1 else b0, y - b0 }) catch {
                r.complete = false;
                break :fill;
            };
            len += head.len;
            i = a0;
            j = b0;
            while (i < x or j < y) {
                const mark: u8, const line = if (i < x and !self.keep_old[i]) .{ '-', lines.oldLine(i) } else if (j < y and !self.keep_new[j]) .{ '+', lines.newLine(j) } else .{ ' ', lines.oldLine(i) };
                if (mark != '+') i += 1;
                if (mark != '-') j += 1;
                const open = line.len == 0 or line[line.len - 1] != '\n';
                const tail = "\n\\ No newline at end of file\n";
                if (len + 1 + line.len + tail.len > room) {
                    r.complete = false;
                    break :fill;
                }
                out[len] = mark;
                @memcpy(out[len + 1 ..][0..line.len], line);
                len += 1 + line.len;
                if (open) {
                    @memcpy(out[len..][0..tail.len], tail);
                    len += tail.len;
                }
            }
        }
        if (!r.complete and out.len >= note.len) {
            @memcpy(out[len..][0..note.len], note);
            len += note.len;
        }
        r.text = out[0..len];
        return r;
    }
};

const Pair = struct {
    old: []const u8,
    new: []const u8,
    a: []const u32,
    b: []const u32,
    fn oldLine(self: Pair, i: usize) []const u8 {
        return self.old[self.a[i]..self.a[i + 1]];
    }
    fn newLine(self: Pair, i: usize) []const u8 {
        return self.new[self.b[i]..self.b[i + 1]];
    }
    fn same(self: Pair, i: usize, j: usize) bool {
        return std.mem.eql(u8, self.oldLine(i), self.newLine(j));
    }
};

fn split(source: []const u8, at: []u32) ?usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < source.len) {
        if (n + 1 >= at.len) return null;
        at[n] = @intCast(i);
        n += 1;
        i = if (std.mem.findScalarPos(u8, source, i, '\n')) |e| e + 1 else source.len;
    }
    at[n] = @intCast(source.len);
    return n;
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
var differ: Differ = .{};

/// Rebuild both sides from the marks: the diff is true whatever it shows.
fn truthful(old: []const u8, new: []const u8, out: []u8) !Differ.Result {
    const r = differ.run(old, new, out);
    const n = split(old, &differ.old_at).?;
    const m = split(new, &differ.new_at).?;
    const lines: Pair = .{ .old = old, .new = new, .a = differ.old_at[0 .. n + 1], .b = differ.new_at[0 .. m + 1] };
    var j: usize = 0;
    for (0..n) |i| if (differ.keep_old[i]) {
        while (!differ.keep_new[j]) j += 1;
        try testing.expect(lines.same(i, j));
        j += 1;
    };
    while (j < m) : (j += 1) try testing.expect(!differ.keep_new[j]);
    return r;
}

test "diff: shows what changed" {
    var out: [4096]u8 = undefined;
    const r = try truthful("a\nb\nc\nd\ne\nf\n", "a\nb\nX\nd\ne\nf\ng", &out);
    try testing.expectEqualStrings("@@ -1,6 +1,7 @@\n a\n b\n-c\n+X\n d\n e\n f\n+g\n\\ No newline at end of file\n", r.text);
    try testing.expectEqual(@as(usize, 2), r.added);
    try testing.expectEqualStrings("@@ -0,0 +1,1 @@\n+x\n", (try truthful("", "x\n", &out)).text);
    try testing.expectEqualStrings("", (try truthful("x\n", "x\n", &out)).text);
}

test "diff: random texts" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var out: [8192]u8 = undefined;
    for (0..400) |_| {
        var a: [80]u8 = undefined;
        var b: [80]u8 = undefined;
        const n = random.uintLessThan(usize, 40);
        const m = random.uintLessThan(usize, 40);
        for (0..n) |i| a[2 * i ..][0..2].* = .{ 'a' + random.uintLessThan(u8, 4), '\n' };
        for (0..m) |i| b[2 * i ..][0..2].* = .{ 'a' + random.uintLessThan(u8, 4), '\n' };
        const r = try truthful(a[0 .. 2 * n], b[0 .. 2 * m], &out);
        try testing.expect(r.complete);
    }
    // Too different to compare, and too long to show: said, not hidden.
    const s = struct {
        var a: [12000]u8 = undefined;
        var b: [12000]u8 = undefined;
    };
    for (0..6000) |i| {
        s.a[2 * i ..][0..2].* = .{ 'a', '\n' };
        s.b[2 * i ..][0..2].* = .{ 'b', '\n' };
    }
    const r = try truthful(&s.a, &s.b, &out);
    try testing.expect(!r.complete and r.added == 6000);
    try testing.expect(std.mem.endsWith(u8, r.text, "[The diff is shortened here]\n"));
}
