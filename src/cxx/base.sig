//! @zpm/cxx: memory, symbols and messages. Everything lives in arrays carved from one block the
//! caller owns; a table that is full is `error.NoSpace`. Things refer to each other by index.

const std = @import("std");
const lex = @import("lex.sig");
const Kind = lex.Kind;

/// `Invalid`: the program is wrong or uses what is not implemented; `Log` has the message.
pub const Error = error{ NoSpace, Invalid };

pub const none: u32 = 0xffff_ffff;

/// Makes memory usable that is only reserved so far; twice is harmless. false: there is none.
pub const Commit = *const fn (memory: []u8) bool;

/// Memory given out front to back.
pub const Arena = struct {
    mem: []align(16) u8,
    pos: usize = 0,
    /// The memory is only reserved: every part is committed before it is used, that of lists when they
    /// grow. Tables are made for large files, and most files are small.
    commit: ?Commit = null,
    /// A part that is committed without a hole.
    sure: [2]usize = .{ 0, 0 },

    const step = 1 << 16;

    pub fn take(a: *Arena, comptime T: type, n: usize) Error![]T {
        const r = try a.reserve(T, n);
        const start = @intFromPtr(r.ptr) - @intFromPtr(a.mem.ptr);
        try a.use(start, start + n * @sizeOf(T));
        return r;
    }
    fn use(a: *Arena, start: usize, end: usize) Error!void {
        const commit = a.commit orelse return;
        const inside = start >= a.sure[0] and start <= a.sure[1];
        if (end == start or (inside and end <= a.sure[1])) return;
        const to = @min(a.mem.len, std.mem.alignForward(usize, end, step));
        if (!commit(a.mem[start..to])) return error.NoSpace;
        a.sure = .{ if (inside) a.sure[0] else start, to };
    }
    /// All that is left, to use as one likes.
    pub fn rest(a: *Arena) Error![]align(16) u8 {
        const start = @min(std.mem.alignForward(usize, a.pos, 16), a.mem.len);
        try a.use(start, a.mem.len);
        return @alignCast(a.mem[start..]);
    }
    /// The next `n` bytes, or what there is: whoever uses some moves `pos`.
    pub fn ahead(a: *Arena, n: usize) Error![]u8 {
        const end = a.pos + @min(n, a.mem.len - a.pos);
        try a.use(a.pos, end);
        return a.mem[a.pos..end];
    }
    /// What is left, for another arena with the same `commit`.
    pub fn left(a: *const Arena) []align(16) u8 {
        return @alignCast(a.mem[@min(std.mem.alignForward(usize, a.pos, 16), a.mem.len)..]);
    }
    /// Not committed.
    pub fn reserve(a: *Arena, comptime T: type, n: usize) Error![]T {
        const start = std.mem.alignForward(usize, a.pos, @alignOf(T));
        const len = std.math.mul(usize, n, @sizeOf(T)) catch return error.NoSpace;
        if (start > a.mem.len or len > a.mem.len - start) return error.NoSpace;
        a.pos = start + len;
        const p: [*]T = @ptrCast(@alignCast(a.mem.ptr + start));
        return p[0..n];
    }
    pub fn fill(a: *Arena, comptime T: type, n: usize, x: T) Error![]T {
        const r = try a.take(T, n);
        @memset(r, x);
        return r;
    }
};

/// A growing array of fixed capacity.
pub fn List(comptime T: type) type {
    return struct {
        items: []T,
        len: u32 = 0,
        /// The last elements, whose memory is not committed.
        away: u32 = 0,
        commit: ?Commit = null,

        const Self = @This();

        pub fn init(a: *Arena, cap: usize) Error!Self {
            if (a.commit == null or cap * @sizeOf(T) <= Arena.step or cap > std.math.maxInt(u32)) return .{ .items = try a.take(T, cap) };
            return .{ .items = try a.reserve(T, cap), .away = @intCast(cap), .commit = a.commit };
        }
        /// For lists that are also used from their end.
        pub fn full(a: *Arena, cap: usize) Error!Self {
            return .{ .items = try a.take(T, cap) };
        }
        /// The next `n` elements, which are not in the list yet: whoever writes some raises `len`.
        pub fn ahead(l: *Self, n: usize) Error![]T {
            if (n > l.items.len - l.away - l.len) try l.need(n);
            return l.items[l.len..][0..n];
        }
        /// Room for `n` more.
        fn need(l: *Self, n: usize) Error!void {
            @branchHint(.unlikely);
            if (n > l.items.len - l.len) return error.NoSpace;
            const have = l.items.len - l.away;
            // Half as much again each time.
            const to = @min(l.items.len, @max(l.len + n, have + have / 2 + Arena.step / @sizeOf(T) + 1));
            if (!l.commit.?(std.mem.sliceAsBytes(l.items[have..to]))) return error.NoSpace;
            l.away = @intCast(l.items.len - to);
        }
        /// The index of the new element.
        pub fn add(l: *Self, x: T) Error!u32 {
            if (l.len == l.items.len - l.away) try l.need(1);
            l.items[l.len] = x;
            l.len += 1;
            return l.len - 1;
        }
        /// Room for `n` elements, not written; the index of the first.
        pub fn grow(l: *Self, n: usize) Error!u32 {
            if (n > l.items.len - l.away - l.len) try l.need(n);
            const first = l.len;
            l.len += @intCast(n);
            return first;
        }
        /// `xs` may be a part of the list itself.
        pub fn addAll(l: *Self, xs: []const T) Error!u32 {
            const first = try l.grow(xs.len);
            for (xs, l.items[first..][0..xs.len]) |x, *to| to.* = x;
            return first;
        }
        pub fn slice(l: *const Self) []T {
            return l.items[0..l.len];
        }
        pub fn at(l: *const Self, i: u32) *T {
            return &l.items[0..l.len][i];
        }
        pub fn from(l: *const Self, first: u32) []T {
            return l.items[first..l.len];
        }
    };
}

/// A spelling: the index of its entry in `Symbols`.
pub const Sym = u32;

/// Every identifier and literal once. The keywords come first, in the order of `Kind`.
pub const Symbols = struct {
    pub const Entry = struct {
        off: u32,
        len: u32,
        hash: u32,
        /// `ident`, or the keyword or operator this word is.
        kind: Kind = .ident,
        /// pp.sig: the macro of this name; the loaded file of this path, or the
        /// number of the table that a token `table` is.
        macro: u32 = none,
        file: u32 = none,
    };

    bytes: List(u8),
    list: List(Entry),
    /// Open addressing; a power of two.
    table: []u32,

    pub fn init(a: *Arena, max_symbols: u32, max_bytes: u32) Error!Symbols {
        var size: u32 = 1024;
        while (size < @as(u64, max_symbols) * 2) size *= 2;
        var s: Symbols = .{
            .bytes = try .init(a, max_bytes),
            .list = try .init(a, max_symbols),
            .table = try a.fill(u32, size, none),
        };
        for (std.enums.values(Kind)) |k| if (k.isKeyword()) {
            const y = try s.intern(@tagName(k)[3..]);
            s.list.at(y).kind = k;
        };
        for (lex.word_aliases) |w| {
            const y = try s.intern(w[0]);
            s.list.at(y).kind = w[1];
        }
        return s;
    }

    fn hashOf(x: []const u8) u32 {
        var h: u32 = 2166136261;
        for (x) |c| h = (h ^ c) *% 16777619;
        return h ^ (h >> 15);
    }

    pub fn intern(s: *Symbols, x: []const u8) Error!Sym {
        const h = hashOf(x);
        const mask: u32 = @intCast(s.table.len - 1);
        var i = h & mask;
        while (s.table[i] != none) : (i = (i + 1) & mask) {
            const e = s.list.at(s.table[i]);
            if (e.hash == h and std.mem.eql(u8, s.bytes.items[e.off..][0..e.len], x)) return s.table[i];
        }
        const off = try s.bytes.addAll(x);
        const y = try s.list.add(.{ .off = off, .len = @intCast(x.len), .hash = h });
        s.table[i] = y;
        return y;
    }

    /// The symbol if this spelling was seen before.
    pub fn find(s: *const Symbols, x: []const u8) ?Sym {
        const h = hashOf(x);
        const mask: u32 = @intCast(s.table.len - 1);
        var i = h & mask;
        while (s.table[i] != none) : (i = (i + 1) & mask) {
            const e = s.list.at(s.table[i]);
            if (e.hash == h and std.mem.eql(u8, s.bytes.items[e.off..][0..e.len], x)) return s.table[i];
        }
        return null;
    }

    pub fn text(s: *const Symbols, y: Sym) []const u8 {
        if (y == none) return "";
        const e = s.list.at(y);
        return s.bytes.items[e.off..][0..e.len];
    }
};

pub const Severity = enum(u8) { err, warning, note };

pub const Message = struct {
    severity: Severity,
    loc: u32,
    /// Fixed text; `{s}` in it stands for `arg`.
    text: []const u8,
    arg: Sym = none,
};

/// What there is to say about the program. While `quiet` is above 0 (a tentative parse, a
/// substitution that may fail) errors are only counted, not kept.
pub const Log = struct {
    list: List(Message),
    errors: u32 = 0,
    /// Up to this many errors have the notes about instances behind them (trace.sig).
    traced: u32 = 0,
    quiet: u32 = 0,
    /// Quiet messages that name something this compiler does not support yet: then the failure
    /// says nothing about the program. `blame` makes it an error after all.
    refused: u32 = 0,
    refused_text: []const u8 = "",
    refused_loc: u32 = 0,
    refused_arg: Sym = none,

    pub fn init(a: *Arena, cap: u32) Error!Log {
        return .{ .list = try .init(a, cap) };
    }
    pub fn fail(g: *Log, loc: u32, text: []const u8, arg: Sym) error{Invalid} {
        if (g.quiet == 0) {
            g.errors += 1;
            _ = g.list.add(.{ .severity = .err, .loc = loc, .text = text, .arg = arg }) catch {};
        } else if (std.mem.indexOf(u8, text, "not supported") != null) {
            g.refused += 1;
            g.refused_text = text;
            g.refused_loc = loc;
            g.refused_arg = arg;
        }
        return error.Invalid;
    }
    /// A substitution failed quietly, and the program goes another way because of it. If something
    /// not supported was met since `refused` was `before`, that way may be wrong: an error, however quiet it is.
    pub fn blame(g: *Log, before: u32) void {
        if (g.refused == before) return;
        g.refused = before;
        g.errors += 1;
        _ = g.list.add(.{ .severity = .err, .loc = g.refused_loc, .text = g.refused_text, .arg = g.refused_arg }) catch {};
    }
    pub fn note(g: *Log, severity: Severity, loc: u32, text: []const u8, arg: Sym) void {
        if (g.quiet != 0) return;
        _ = g.list.add(.{ .severity = severity, .loc = loc, .text = text, .arg = arg }) catch {};
    }
    /// The message without its position.
    pub fn write(m: Message, symbols: *const Symbols, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (std.mem.indexOf(u8, m.text, "{s}")) |i| {
            try w.writeAll(m.text[0..i]);
            try w.writeAll(symbols.text(m.arg));
            try w.writeAll(m.text[i + 3 ..]);
        } else try w.writeAll(m.text);
    }
};

test "symbols" {
    var mem: [1 << 18]u8 align(16) = undefined;
    var a: Arena = .{ .mem = &mem };
    var s = try Symbols.init(&a, 1000, 20000);
    const x = try s.intern("hello");
    try std.testing.expectEqual(x, try s.intern("hello"));
    try std.testing.expect(x != try s.intern("hell"));
    try std.testing.expectEqualStrings("hello", s.text(x));
    try std.testing.expectEqual(Kind.kw_template, s.list.at(try s.intern("template")).kind);
    try std.testing.expectEqual(Kind.amp_amp, s.list.at(try s.intern("and")).kind);
    try std.testing.expectEqual(Kind.kw_inline, s.list.at(try s.intern("__inline__")).kind);
    try std.testing.expect(s.find("nothing") == null);
    var small: [64]u8 align(16) = undefined;
    a = .{ .mem = &small };
    try std.testing.expectError(error.NoSpace, Symbols.init(&a, 1000, 20000));
}
