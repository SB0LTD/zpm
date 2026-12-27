//! Differences between two texts, by lines and by words.
//!
//! `lines` compares two versions of a message or of code; `words` compares
//! two pieces of text, for marking what changed inside a line. `Rows` joins
//! both into the rows of a unified view. Myers' shortest edit is used up to a
//! fixed effort; past it the differing middle is reported as replaced, which
//! is correct but not the smallest, and `Result.exact` is false.
const std = @import("std");

pub const Error = error{ TokensFull, EditsFull };

pub const Op = enum(u8) { equal, delete, insert };

/// `equal` names both ranges, `delete` only `a`, `insert` only `b` (the other
/// range is empty and marks the place). Units are tokens, see `Storage.a`.
pub const Edit = struct {
    op: Op,
    a_start: u32,
    a_end: u32,
    b_start: u32,
    b_end: u32,
};

pub const Token = struct { start: u32, end: u32, hash: u64 };

pub const Storage = struct {
    a: []Token,
    b: []Token,
    edits: []Edit,
    /// Furthest points, for all rounds: `trace` of a search with D rounds
    /// takes (D + 1)^2 entries. Its length is the effort limit.
    trace: []u32,
};

pub fn Buffers(comptime tokens: usize, comptime edits: usize, comptime rounds: usize) type {
    return struct {
        a: [tokens]Token = undefined,
        b: [tokens]Token = undefined,
        edits: [edits]Edit = undefined,
        trace: [(rounds + 1) * (rounds + 1)]u32 = undefined,

        pub fn storage(x: *@This()) Storage {
            return .{ .a = &x.a, .b = &x.b, .edits = &x.edits, .trace = &x.trace };
        }
    };
}

pub const Result = struct {
    edits: []const Edit,
    a: []const Token,
    b: []const Token,
    exact: bool,

    pub const Count = struct { added: u32 = 0, removed: u32 = 0 };
    /// Tokens (lines, for `lines`) added and removed.
    pub fn count(r: Result) Count {
        var c: Count = .{};
        for (r.edits) |e| switch (e.op) {
            .equal => {},
            .delete => c.removed += e.a_end - e.a_start,
            .insert => c.added += e.b_end - e.b_start,
        };
        return c;
    }
    /// Byte range of an edit in the old text.
    pub fn oldBytes(r: Result, e: Edit) [2]u32 {
        return range(r.a, e.a_start, e.a_end);
    }
    /// Byte range of an edit in the new text.
    pub fn newBytes(r: Result, e: Edit) [2]u32 {
        return range(r.b, e.b_start, e.b_end);
    }
    fn range(t: []const Token, x: u32, y: u32) [2]u32 {
        if (x == y) {
            const at = if (x < t.len) t[x].start else if (t.len > 0) t[t.len - 1].end else 0;
            return .{ at, at };
        }
        return .{ t[x].start, t[y - 1].end };
    }
};

/// By lines. A line's token leaves out its line ending, so a missing newline
/// at the end and CRLF against LF are not differences.
pub fn lines(old: []const u8, new: []const u8, s: Storage) Error!Result {
    return run(old, new, try splitLines(old, s.a), try splitLines(new, s.b), s);
}

/// By words: runs of letters and digits, runs of spaces, single other signs.
pub fn words(old: []const u8, new: []const u8, s: Storage) Error!Result {
    return run(old, new, try splitWords(old, s.a), try splitWords(new, s.b), s);
}

fn splitLines(text: []const u8, out: []Token) Error![]const Token {
    var n: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const nl = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
        const end = if (nl > at and text[nl - 1] == '\r') nl - 1 else nl;
        if (n == out.len) return error.TokensFull;
        out[n] = token(text, at, end);
        n += 1;
        at = nl + 1;
    }
    return out[0..n];
}

fn splitWords(text: []const u8, out: []Token) Error![]const Token {
    var n: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const k = class(text[at]);
        var end = at + 1;
        if (k != .sign) while (end < text.len and class(text[end]) == k) : (end += 1) {};
        if (k == .wide) {
            // Scripts without spaces: one character at a time.
            end = at + 1;
            while (end < text.len and end < at + 4 and text[end] & 0xC0 == 0x80) end += 1;
            // Accented Latin, Greek and Cyrillic letters belong to words.
            if (text[at] < 0xE0) while (end < text.len and (class(text[end]) == .word or (text[end] >= 0xC3 and text[end] < 0xE0) or text[end] & 0xC0 == 0x80)) : (end += 1) {};
        } else if (k == .word) {
            while (end < text.len and (class(text[end]) == .word or (text[end] >= 0xC3 and text[end] < 0xE0) or (text[end] & 0xC0 == 0x80))) end += 1;
        }
        if (n == out.len) return error.TokensFull;
        out[n] = token(text, at, end);
        n += 1;
        at = end;
    }
    return out[0..n];
}

const Class = enum { word, space, sign, wide };
fn class(c: u8) Class {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_' => .word,
        ' ', '\t', '\r' => .space,
        0x80...0xFF => .wide,
        else => .sign,
    };
}

fn token(text: []const u8, start: usize, end: usize) Token {
    return .{ .start = @intCast(start), .end = @intCast(end), .hash = std.hash.Wyhash.hash(0, text[start..end]) };
}

const Search = struct {
    old: []const u8,
    new: []const u8,
    a: []const Token,
    b: []const Token,

    fn same(s: Search, i: usize, j: usize) bool {
        const x = s.a[i];
        const y = s.b[j];
        return x.hash == y.hash and std.mem.eql(u8, s.old[x.start..x.end], s.new[y.start..y.end]);
    }
};

fn run(old: []const u8, new: []const u8, a: []const Token, b: []const Token, st: Storage) Error!Result {
    const s: Search = .{ .old = old, .new = new, .a = a, .b = b };
    // What both have at the start and at the end needs no search.
    var head: usize = 0;
    while (head < a.len and head < b.len and s.same(head, head)) head += 1;
    var tail: usize = 0;
    while (tail < a.len - head and tail < b.len - head and s.same(a.len - 1 - tail, b.len - 1 - tail)) tail += 1;
    // Filled from the back, as the search is walked backwards.
    var out: Edits = .{ .out = st.edits, .at = st.edits.len };
    const a_end = a.len - tail;
    const b_end = b.len - tail;
    try out.add(.equal, a_end, a.len, b_end, b.len);
    const exact = try middle(s, head, a_end, head, b_end, st.trace, &out);
    try out.add(.equal, 0, head, 0, head);
    return .{ .edits = st.edits[out.at..], .a = a, .b = b, .exact = exact };
}

const Edits = struct {
    out: []Edit,
    at: usize,

    fn add(e: *Edits, op: Op, a0: usize, a1: usize, b0: usize, b1: usize) Error!void {
        if (a0 == a1 and b0 == b1) return;
        if (e.at < e.out.len) {
            const next = &e.out[e.at];
            if (next.op == op and next.a_start == a1 and next.b_start == b1) {
                next.a_start = @intCast(a0);
                next.b_start = @intCast(b0);
                return;
            }
            // Within one change the deletion comes first.
            if (op == .insert and next.op == .delete and next.b_start == b1) {
                const d = next.*;
                // Join an insertion that already follows it.
                if (e.at + 1 < e.out.len and e.out[e.at + 1].op == .insert) {
                    const i = &e.out[e.at + 1];
                    i.b_start = @intCast(b0);
                    next.b_start = @intCast(b0);
                    next.b_end = @intCast(b0);
                    return;
                }
                if (e.at == 0) return error.EditsFull;
                e.at -= 1;
                e.out[e.at] = .{ .op = .delete, .a_start = d.a_start, .a_end = d.a_end, .b_start = @intCast(b0), .b_end = @intCast(b0) };
                e.out[e.at + 1] = .{ .op = .insert, .a_start = d.a_end, .a_end = d.a_end, .b_start = @intCast(b0), .b_end = @intCast(b1) };
                return;
            }
        }
        if (e.at == 0) return error.EditsFull;
        e.at -= 1;
        e.out[e.at] = .{ .op = op, .a_start = @intCast(a0), .a_end = @intCast(a1), .b_start = @intCast(b0), .b_end = @intCast(b1) };
    }
};

/// Myers' greedy search from `a0, b0`. Round d fills entries d*d .. (d+1)^2
/// of `trace` with the furthest x on diagonals -d ... d.
fn middle(s: Search, a0: usize, a1: usize, b0: usize, b1: usize, trace: []u32, out: *Edits) Error!bool {
    const n = a1 - a0;
    const m = b1 - b0;
    if (n > 0 and m > 0) {
        // Comparisons are bounded as well, so repeated text cannot make the
        // rounds long.
        var effort: usize = 16 * (n + m) + (1 << 20);
        var d: usize = 0;
        search: while ((d + 1) * (d + 1) <= trace.len) : (d += 1) {
            const now = trace[d * d ..][0 .. 2 * d + 1];
            const was: []const u32 = if (d == 0) &.{} else trace[(d - 1) * (d - 1) ..][0 .. 2 * d - 1];
            var i: usize = 0;
            while (i <= 2 * d) : (i += 1) now[i] = NONE;
            i = 0;
            while (i <= 2 * d) : (i += 2) {
                // Diagonal k = x - y = i - d. Outside the box: left empty.
                const k = @as(i64, @intCast(i)) - @as(i64, @intCast(d));
                if (k > @as(i64, @intCast(n)) or -k > @as(i64, @intCast(m))) continue;
                var x: usize = 0;
                if (d > 0) {
                    const down = from(was, i, d, .insert);
                    const right = from(was, i, d, .delete);
                    const best = @max(if (down) |v| @as(i64, v) else -1, if (right) |v| @as(i64, v) + 1 else -1);
                    if (best < 0) continue;
                    x = @intCast(best);
                }
                const y_signed = @as(i64, @intCast(x)) - k;
                if (x > n or y_signed < 0 or y_signed > m) continue;
                var y: usize = @intCast(y_signed);
                while (x < n and y < m and s.same(a0 + x, b0 + y)) {
                    x += 1;
                    y += 1;
                    effort -|= 1;
                }
                now[i] = @intCast(x);
                if (x == n and y == m) {
                    try walk(a0, b0, n, m, d, trace, out);
                    return true;
                }
                effort -|= 1;
                if (effort == 0) break :search;
            }
        }
    }
    try out.add(.insert, a1, a1, b0, b1);
    try out.add(.delete, a0, a1, b0, b0);
    return n == 0 or m == 0;
}

const NONE = std.math.maxInt(u32);

/// Furthest x of the round before that leads to entry `i` of round `d`.
fn from(was: []const u32, i: usize, d: usize, op: Op) ?u32 {
    // Entry j of round d-1 is diagonal j - (d-1); an insertion comes from
    // k + 1 (j = i), a deletion from k - 1 (j = i - 2).
    _ = d;
    const j = if (op == .insert) i else if (i >= 2) i - 2 else return null;
    if (j >= was.len or was[j] == NONE) return null;
    return was[j];
}

fn walk(a0: usize, b0: usize, n: usize, m: usize, rounds: usize, trace: []const u32, out: *Edits) Error!void {
    var x = n;
    var y = m;
    var d = rounds;
    while (d > 0) : (d -= 1) {
        const was = trace[(d - 1) * (d - 1) ..][0 .. 2 * d - 1];
        const i = x + d - y;
        const down = from(was, i, d, .insert);
        const right = from(was, i, d, .delete);
        const insert = if (down) |v| (if (right) |w| v >= w + 1 else true) else false;
        const px: usize = if (insert) down.? else right.?;
        const mx = if (insert) px else px + 1;
        const my = mx + y - x;
        try out.add(.equal, a0 + mx, a0 + x, b0 + my, b0 + y);
        if (insert) try out.add(.insert, a0 + px, a0 + px, b0 + my - 1, b0 + my) else try out.add(.delete, a0 + px, a0 + mx, b0 + my, b0 + my);
        x = px;
        y = if (insert) my - 1 else my;
    }
    try out.add(.equal, a0, a0 + x, b0, b0 + y);
}

// ── Unified view ─────────────────────────────────────────────────────────

pub const Row = struct {
    /// `delete`: line `a` of the old text, `insert`: line `b` of the new one,
    /// `equal`: both.
    op: Op,
    a: u32,
    b: u32,
    /// Row of the other version of this line when a line was changed rather
    /// than removed or added: compare the two with `words`. Counted from the
    /// first row of `Rows`; `none` otherwise.
    pair: u32 = none,

    pub const none = NONE;
};

/// Walks the rows of a unified view of a line diff. Unchanged lines further
/// than `context` from a change are skipped; `skipped` says how many came
/// before the row just returned.
pub const Rows = struct {
    r: Result,
    context: u32 = NONE,
    edit: usize = 0,
    at: u32 = 0,
    index: u32 = 0,
    skipped: u32 = 0,

    pub fn next(w: *Rows) ?Row {
        w.skipped = 0;
        while (w.edit < w.r.edits.len) {
            const e = w.r.edits[w.edit];
            const len = @max(e.a_end - e.a_start, e.b_end - e.b_start);
            if (w.at == len) {
                w.edit += 1;
                w.at = 0;
                continue;
            }
            if (e.op == .equal and w.context != NONE) {
                const head: u32 = if (w.edit == 0) 0 else w.context;
                const tail: u32 = if (w.edit + 1 == w.r.edits.len) 0 else w.context;
                const cut: u32 = if (len > @as(u64, head) + tail) len - head - tail else 0;
                if (w.at == head and cut > 0) {
                    w.skipped = cut;
                    w.at += cut;
                    if (w.at == len) continue;
                }
            }
            var row: Row = .{ .op = e.op, .a = e.a_start + if (e.op == .insert) 0 else w.at, .b = e.b_start + if (e.op == .delete) 0 else w.at };
            if (e.op == .delete and w.edit + 1 < w.r.edits.len) {
                const o = w.r.edits[w.edit + 1];
                if (o.op == .insert and w.at < o.b_end - o.b_start) row.pair = w.index + len;
            } else if (e.op == .insert and w.edit > 0) {
                const o = w.r.edits[w.edit - 1];
                const olds = o.a_end - o.a_start;
                if (o.op == .delete and w.at < olds) row.pair = w.index - olds;
            }
            w.at += 1;
            w.index += 1;
            return row;
        }
        return null;
    }
};

test {
    _ = @import("diff_test.sig");
}
