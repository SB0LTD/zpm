//! @zpm/cxx: long lists of numbers, as `xxd -i` and the makers of fonts and firmware write them, and what
//! `#embed` puts in. With `Options.tables` the preprocessor makes one token `table` of a run of numbers with
//! commas between them: its elements stay what they are in the source, and number_table.sig turns them into
//! the bytes of the array. Without that every element would be two tokens, and trees later.
//!
//! A run is only looked for directly in a list in braces, in a file and not in a macro; the comma behind it
//! and what follows are tokens as always.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const pp_ = @import("pp.sig");
const testkit = @import("testkit.sig");

const none = base.none;
const Error = base.Error;
const Preprocessor = pp_.Preprocessor;
const Token = pp_.Token;

/// Shorter runs are not worth it.
pub const least = 1024;

pub const Table = struct {
    /// The numbers, with all that stands between them; or bytes, one for each element.
    text: []const u8,
    count: u32,
    raw: bool = false,
    /// Where the text begins; of bytes: where `#embed` is.
    loc: u32,
};

/// What is open where the preprocessor is.
pub const Nest = struct {
    depth: u32 = 0,
    levels: [max_depth]Level = undefined,
    /// In `file` no run begins before this place.
    file: u32 = none,
    skip: u32 = 0,

    const max_depth = 200;
    const Level = struct {
        /// In braces, without a `;` so far.
        list: bool,
        /// Of `<`: a list of template arguments may be open.
        angles: u32 = 0,
    };

    pub fn see(n: *Nest, k: lex.Kind) void {
        switch (k) {
            .l_paren, .l_square, .l_brace => {
                if (n.depth < max_depth) n.levels[n.depth] = .{ .list = k == .l_brace };
                n.depth += 1;
            },
            .r_paren, .r_square, .r_brace => n.depth -|= 1,
            .semi => if (n.top()) |l| {
                l.list = false;
            },
            .less => if (n.top()) |l| {
                l.angles += 1;
            },
            .greater => if (n.top()) |l| {
                l.angles -|= 1;
            },
            else => {},
        }
    }
    fn top(n: *Nest) ?*Level {
        return if (n.depth == 0 or n.depth > max_depth) null else &n.levels[n.depth - 1];
    }
};

/// Whether the next token begins an element of a list in braces.
fn begins(p: *Preprocessor) bool {
    if (p.mute != 0 or p.out.len == 0) return false;
    switch (p.out.at(p.out.len - 1).kind) {
        .l_brace, .comma => {},
        else => return false,
    }
    const l = p.nest.top() orelse return false;
    return l.list and l.angles == 0;
}

fn token(p: *Preprocessor, first: Token, t: Table) Error!Token {
    const n = try p.tables.add(t);
    var buf: [40]u8 = undefined;
    // For messages; no word of a program is spelled like this.
    const y = try p.symbols.intern(std.fmt.bufPrint(&buf, "{d} numbers (list {d})", .{ t.count, n }) catch unreachable);
    // Not `macro`, which an imported module takes away for as long as it is read.
    p.symbols.list.at(y).file = n;
    return .{ .kind = .table, .flags = first.flags, .sym = y, .loc = first.loc };
}

/// The table that begins with `t`, the token the innermost file just gave; null when there is none.
pub fn take(p: *Preprocessor, t: Token) Error!?Token {
    if (!begins(p)) return null;
    const o = p.top();
    if (p.nest.file == o.file and t.loc < p.nest.skip) return null;
    const f = p.topFile();
    const at = t.loc - f.base;
    const r = run(f.src, at);
    if (r.count < least) {
        p.nest.file = o.file;
        p.nest.skip = f.base + @as(u32, @intCast(r.end)) + 1;
        return null;
    }
    const x = try token(p, t, .{ .text = f.src[at..r.end], .count = r.count, .loc = t.loc });
    // The comma is next.
    o.lexer.i = @intCast(r.end);
    return x;
}

/// Gives out `bytes` as elements of the list that is open; false: they have to be ordinary tokens.
pub fn embed(p: *Preprocessor, hash: Token, bytes: []const u8) Error!bool {
    if (bytes.len <= least or !begins(p)) return false;
    var t = hash;
    t.flags = .{ .space = true, .system = hash.flags.system };
    // The last one is a number, so that there is a comma behind every table.
    const n = bytes.len - 1;
    if (n > std.math.maxInt(u32) / 2) return error.NoSpace;
    try p.emit(try token(p, t, .{ .text = bytes[0..n], .count = @intCast(n), .raw = true, .loc = hash.loc }));
    try p.emit(.{ .kind = .comma, .loc = hash.loc });
    var buf: [4]u8 = undefined;
    try p.emit(.{ .kind = .number, .flags = t.flags, .sym = try p.symbols.intern(std.fmt.bufPrint(&buf, "{d}", .{bytes[n]}) catch unreachable), .loc = hash.loc });
    return true;
}

// ---- the text ----

/// The first place from `from` on that is neither blank nor in a comment; null: that is for the lexer.
fn behindBlanks(src: []const u8, from: usize) ?usize {
    var i = from;
    while (i < src.len) switch (src[i]) {
        ' ', '\t', '\r', '\n', 0x0b, 0x0c => i += 1,
        '/' => {
            if (i + 1 == src.len) return i;
            if (src[i + 1] == '/') {
                const end = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse return src.len;
                const line = std.mem.trimEnd(u8, src[i..end], " \t\r");
                // It goes on in the next line.
                if (line[line.len - 1] == '\\') return null;
                i = end;
            } else if (src[i + 1] == '*') {
                i = (std.mem.indexOfPos(u8, src, i + 2, "*/") orelse return null) + 2;
            } else return i;
        },
        else => return i,
    };
    return i;
}

/// The end of the number that begins at `from`, which may have a sign; null when none does, or one that is
/// not simple.
fn behindNumber(src: []const u8, from: usize) ?usize {
    var i = from;
    if (i < src.len and (src[i] == '-' or src[i] == '+')) i += 1;
    const first = i;
    while (i < src.len) switch (src[i]) {
        '0'...'9' => i += 1,
        '.' => i += 1,
        'a'...'f', 'A'...'F', 'x', 'X', 'p', 'P', 'u', 'U', 'l', 'L' => {
            const exponent = src[i] == 'e' or src[i] == 'E' or src[i] == 'p' or src[i] == 'P';
            i += 1;
            if (exponent and i < src.len and (src[i] == '+' or src[i] == '-')) i += 1;
        },
        else => break,
    };
    if (i == first) return null;
    const digit = if (src[first] == '.') (if (first + 1 < i) src[first + 1] else 0) else src[first];
    if (digit < '0' or digit > '9') return null;
    if (i < src.len and (lex.isIdentPart(src[i]) or src[i] == '\'' or src[i] == '\\')) return null;
    return i;
}

/// How many numbers with a comma behind each begin at `from`, and where the last of these commas is.
fn run(src: []const u8, from: usize) struct { count: u32, end: usize } {
    var count: u32 = 0;
    var end = from;
    var i = from;
    while (count < std.math.maxInt(u32) / 2) {
        const e = behindNumber(src, i) orelse break;
        const comma = behindBlanks(src, e) orelse break;
        if (comma >= src.len or src[comma] != ',') break;
        count += 1;
        end = comma;
        i = behindBlanks(src, comma + 1) orelse break;
    }
    return .{ .count = count, .end = end };
}

pub const Item = struct {
    /// "" for a byte.
    text: []const u8,
    byte: u8 = 0,
    /// `-`, `+` or 0.
    sign: u8 = 0,
    loc: u32,
};
/// The elements, one after the other.
pub const Walk = struct {
    t: Table,
    i: usize = 0,

    pub fn next(w: *Walk) ?Item {
        const t = &w.t;
        if (w.i >= t.text.len) return null;
        if (t.raw) {
            w.i += 1;
            return .{ .text = "", .byte = t.text[w.i - 1], .loc = t.loc };
        }
        const from = w.i;
        // `run` has seen the same.
        const e = behindNumber(t.text, from) orelse return null;
        const comma = behindBlanks(t.text, e) orelse t.text.len;
        w.i = if (comma >= t.text.len) comma else behindBlanks(t.text, comma + 1) orelse t.text.len;
        const signed = t.text[from] == '-' or t.text[from] == '+';
        return .{ .text = t.text[from + @intFromBool(signed) .. e], .sign = if (signed) t.text[from] else 0, .loc = t.loc + @as(u32, @intCast(from)) };
    }
};

test "runs of numbers" {
    const src = "1, -2 /* , 3 */ ,\n// four, 4,\n0x1e+3u,\r\n .5e-3f , 6L\n#if 1";
    const r = run(src, 0);
    try std.testing.expectEqual(@as(u32, 4), r.count);
    var w: Walk = .{ .t = .{ .text = src[0..r.end], .count = r.count, .loc = 100 } };
    const wanted = [_]struct { []const u8, u8 }{ .{ "1", 0 }, .{ "2", '-' }, .{ "0x1e+3u", 0 }, .{ ".5e-3f", 0 } };
    for (wanted) |x| {
        const it = w.next().?;
        try std.testing.expectEqualStrings(x[0], it.text);
        try std.testing.expectEqual(x[1], it.sign);
        try std.testing.expect(std.mem.startsWith(u8, src[it.loc - 100 + @intFromBool(it.sign != 0) ..], x[0]));
    }
    try std.testing.expectEqual(@as(?Item, null), w.next());
    for ([_][]const u8{ "a, 1,", "1_x, 2,", "1'000, 2,", "- 1, 2,", "., 1,", "1 + 2, 3,", "" }) |s| try std.testing.expectEqual(@as(u32, 0), run(s, 0).count);
}

/// `head`, 3000 numbers with commas, and `tail`: the tokens but the end.
fn testTokens(b: *testkit.Bench, a: *base.Arena, comptime head: []const u8, comptime tail: []const u8) ![]const Token {
    const S = struct {
        var text: [32_000]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&S.text);
    try w.writeAll(head);
    for (0..3000) |i| try w.print("{d},{s}", .{ i, if (i % 16 == 15) "\n" else " " });
    try w.writeAll(tail);
    try b.setup(a, &.{.{ "main.cc", w.buffered() }}, .{ .tables = true });
    try b.p.run("main.cc");
    try std.testing.expectEqual(@as(u32, 0), b.log.errors);
    return b.p.out.slice()[0 .. b.p.out.len - 1];
}

test "a list in braces becomes one token, others stay" {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var b: testkit.Bench = undefined;
    {
        const ts = try testTokens(&b, &a, "int x[] = { ", "7 };\nint y;");
        // int x [ ] = { table , 7 } ; int y ;
        try std.testing.expectEqual(@as(usize, 14), ts.len);
        try std.testing.expectEqual(lex.Kind.table, ts[6].kind);
        try std.testing.expectEqual(@as(u32, 3000), b.p.tables.at(0).count);
        try std.testing.expect(ts[11].flags.bol);
    }
    a.pos = 0;
    {
        // What stands in front, and directives behind.
        const ts = try testTokens(&b, &a, "int x[] = { A(1), ", "\n#if 1\n7\n#endif\n};");
        try std.testing.expectEqual(lex.Kind.table, ts[11].kind);
        try std.testing.expectEqual(lex.Kind.comma, ts[12].kind);
        try std.testing.expectEqual(lex.Kind.number, ts[13].kind);
    }
    a.pos = 0;
    {
        const ts = try testTokens(&b, &a, "int x = f(", "7);");
        for (ts) |t| try std.testing.expect(t.kind != .table);
    }
    a.pos = 0;
    {
        const ts = try testTokens(&b, &a, "void g() { h<1, ", "7>(); }");
        for (ts) |t| try std.testing.expect(t.kind != .table);
    }
}
