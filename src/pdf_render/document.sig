//! Reading the structure of any PDF 1.0 to 2.0 file, damaged and hostile ones
//! included: classic and stream cross-references, object streams, hybrid
//! files, incremental updates, a rebuild by scanning when the references are
//! wrong, the general filters, and the page tree with inherited resources.
//!
//! No allocator: the caller lends the memory (`Memory`). Values are slices of
//! the file or of its unpacked object streams, looked up when asked for.
//! All work is counted against `budget` bytes, so a file made to loop or to
//! be read over and over ends with `error.TooMuchWork`, not a hang.
//!
//! `parser.sig` is the older, smaller reader for simple files.
const std = @import("std");
const inflate = @import("inflate");

pub const Error = error{
    NotPdf,
    /// Needs a password or a cipher this reader does not have.
    Encrypted,
    Damaged,
    /// The file, or one of its parts, unpacks to more than the memory lent.
    TooLarge,
    TooManyObjects,
    TooManyPages,
    TooMuchWork,
    UnsupportedFilter,
};

pub const Entry = struct {
    kind: enum(u8) { free, offset, packed_in } = .free,
    /// Byte offset, or the number of the object stream.
    at: u64 = 0,
    index: u32 = 0,
};

pub const PackedStream = struct { number: u32 = 0, count: u32 = 0, first: u32 = 0, text: []const u8 = "" };

pub const Page = struct {
    dict: []const u8,
    /// The page's own or inherited resources, without the brackets.
    resources: []const u8 = "",
};

pub const Memory = struct {
    entries: []Entry,
    pages: []Page,
    streams: []PackedStream,
    /// Unpacked object streams; they stay for the life of the document.
    object_text: []u8,
};

pub const String = struct {
    raw: []const u8,
    hex: bool,

    /// The bytes meant, in `out`; null when it is too small.
    pub fn bytes(s: String, out: []u8) ?[]u8 {
        var it = s.iterator();
        var n: usize = 0;
        while (it.next()) |b| : (n += 1) {
            if (n == out.len) return null;
            out[n] = b;
        }
        return out[0..n];
    }

    pub fn iterator(s: String) Iterator {
        return .{ .raw = s.raw, .hex = s.hex };
    }

    pub const Iterator = struct {
        raw: []const u8,
        hex: bool,
        i: usize = 0,

        pub fn next(it: *Iterator) ?u8 {
            if (it.hex) {
                const hi = it.digit() orelse return null;
                return (hi << 4) | (it.digit() orelse 0);
            }
            while (it.i < it.raw.len) {
                const c = it.raw[it.i];
                it.i += 1;
                if (c == '\r') {
                    if (it.i < it.raw.len and it.raw[it.i] == '\n') it.i += 1;
                    return '\n';
                }
                if (c != '\\') return c;
                if (it.i == it.raw.len) return null;
                const e = it.raw[it.i];
                it.i += 1;
                switch (e) {
                    'n' => return '\n',
                    'r' => return '\r',
                    't' => return '\t',
                    'b' => return 8,
                    'f' => return 12,
                    '\n' => continue,
                    '\r' => {
                        if (it.i < it.raw.len and it.raw[it.i] == '\n') it.i += 1;
                        continue;
                    },
                    '0'...'7' => {
                        var v: u32 = e - '0';
                        for (0..2) |_| {
                            if (it.i == it.raw.len or it.raw[it.i] < '0' or it.raw[it.i] > '7') break;
                            v = v * 8 + it.raw[it.i] - '0';
                            it.i += 1;
                        }
                        return @truncate(v);
                    },
                    else => return e,
                }
            }
            return null;
        }

        fn digit(it: *Iterator) ?u8 {
            while (it.i < it.raw.len) {
                const c = it.raw[it.i];
                it.i += 1;
                if (hexDigit(c)) |d| return d;
            }
            return null;
        }
    };
};

pub const Value = union(enum) {
    /// Missing, or the null object.
    none,
    boolean: bool,
    number: f64,
    /// As written, without the slash: see `nameIs` for escapes.
    name: []const u8,
    string: String,
    /// What is between the brackets.
    array: []const u8,
    dict: []const u8,
    ref: u32,
    /// Any other word: an operator, `obj`, `stream`.
    word: []const u8,

    pub fn int(v: Value) ?i64 {
        return switch (v) {
            .number => |x| toInt(x),
            else => null,
        };
    }
};

pub fn toInt(x: f64) i64 {
    if (!(x > -9e15)) return -9_000_000_000_000_000;
    if (x > 9e15) return 9_000_000_000_000_000;
    return @trunc(x);
}

/// A size or number that must not be negative, or null.
fn natural(v: Value) ?usize {
    const n = v.int() orelse return null;
    return if (n < 0) null else @intCast(n);
}

pub fn isSpace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\r' or c == '\t' or c == 0 or c == 12;
}
fn isDelimiter(c: u8) bool {
    return switch (c) {
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}
fn isRegular(c: u8) bool {
    return !isSpace(c) and !isDelimiter(c);
}
pub fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// A name with its #xx escapes resolved, in `out`; null when it is longer.
pub fn plainName(raw: []const u8, out: []u8) ?[]const u8 {
    if (std.mem.findScalar(u8, raw, '#') == null) return raw;
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (n += 1) {
        if (n == out.len) return null;
        if (raw[i] == '#' and i + 2 < raw.len and hexDigit(raw[i + 1]) != null and hexDigit(raw[i + 2]) != null) {
            out[n] = (hexDigit(raw[i + 1]).? << 4) | hexDigit(raw[i + 2]).?;
            i += 3;
        } else {
            out[n] = raw[i];
            i += 1;
        }
    }
    return out[0..n];
}

pub fn nameIs(raw: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, raw, name)) return true;
    var buf: [128]u8 = undefined;
    const p = plainName(raw, &buf) orelse return false;
    return std.mem.eql(u8, p, name);
}

pub const Lexer = struct {
    s: []const u8,
    i: usize = 0,
    /// `1 0 R` is a reference; not so in page contents.
    refs: bool = true,

    pub fn skipSpace(l: *Lexer) void {
        while (l.i < l.s.len) {
            const c = l.s[l.i];
            if (isSpace(c)) {
                l.i += 1;
            } else if (c == '%') {
                while (l.i < l.s.len and l.s[l.i] != '\n' and l.s[l.i] != '\r') l.i += 1;
            } else return;
        }
    }

    /// The next value, null at the end. Stray closing brackets are skipped.
    pub fn next(l: *Lexer) ?Value {
        while (true) {
            l.skipSpace();
            if (l.i >= l.s.len) return null;
            const c = l.s[l.i];
            switch (c) {
                '/' => {
                    const start = l.i + 1;
                    l.i = start;
                    while (l.i < l.s.len and isRegular(l.s[l.i])) l.i += 1;
                    return .{ .name = l.s[start..l.i] };
                },
                '(' => {
                    const start = l.i + 1;
                    l.skipString();
                    return .{ .string = .{ .raw = l.s[start..@max(start, l.closed(')'))], .hex = false } };
                },
                '<' => {
                    if (l.i + 1 < l.s.len and l.s[l.i + 1] == '<') {
                        const start = l.i + 2;
                        l.skipContainer();
                        const whole = l.s[start..@max(start, l.i)];
                        return .{ .dict = if (std.mem.endsWith(u8, whole, ">>")) whole[0 .. whole.len - 2] else whole };
                    }
                    const start = l.i + 1;
                    l.i = start;
                    while (l.i < l.s.len and l.s[l.i] != '>') l.i += 1;
                    const end = l.i;
                    if (l.i < l.s.len) l.i += 1;
                    return .{ .string = .{ .raw = l.s[start..end], .hex = true } };
                },
                '[' => {
                    const start = l.i + 1;
                    l.skipContainer();
                    return .{ .array = l.s[start..@max(start, l.closed(']'))] };
                },
                ')', ']', '>', '{', '}' => l.i += 1,
                '0'...'9', '+', '-', '.' => return l.numberOrRef(),
                else => {
                    const start = l.i;
                    while (l.i < l.s.len and isRegular(l.s[l.i])) l.i += 1;
                    const w = l.s[start..l.i];
                    if (std.mem.eql(u8, w, "true")) return .{ .boolean = true };
                    if (std.mem.eql(u8, w, "false")) return .{ .boolean = false };
                    if (std.mem.eql(u8, w, "null")) return .none;
                    return .{ .word = w };
                },
            }
        }
    }

    /// Where the text before a closing bracket just passed ends.
    fn closed(l: *const Lexer, c: u8) usize {
        return if (l.i > 0 and l.s[l.i - 1] == c) l.i - 1 else l.i;
    }

    fn number(l: *Lexer) f64 {
        var neg = false;
        while (l.i < l.s.len and (l.s[l.i] == '+' or l.s[l.i] == '-')) : (l.i += 1) neg = neg or l.s[l.i] == '-';
        var v: f64 = 0;
        var scale: f64 = 0;
        while (l.i < l.s.len) : (l.i += 1) {
            const c = l.s[l.i];
            if (c == '.') {
                if (scale == 0) scale = 1;
            } else if (c >= '0' and c <= '9') {
                if (scale == 0) {
                    v = v * 10 + @as(f64, @floatFromInt(c - '0'));
                } else {
                    scale /= 10;
                    v += scale * @as(f64, @floatFromInt(c - '0'));
                }
            } else if (isRegular(c)) {
                // "12abc" and "1-2" are not numbers; readers take the start.
                if (c != '-') return if (neg) -v else v;
            } else break;
        }
        if (!(v < 1e30)) v = 1e30;
        return if (neg) -v else v;
    }

    fn numberOrRef(l: *Lexer) Value {
        const start = l.i;
        const v = l.number();
        if (l.i == start) l.i += 1;
        if (!l.refs or l.s[start] < '0' or l.s[start] > '9' or v > 1e9) return .{ .number = v };
        var i = l.i;
        while (i < l.s.len and isSpace(l.s[i])) i += 1;
        const gen = i;
        while (i < l.s.len and i - gen < 6 and l.s[i] >= '0' and l.s[i] <= '9') i += 1;
        if (i == gen) return .{ .number = v };
        const after = i;
        while (i < l.s.len and isSpace(l.s[i])) i += 1;
        if (i == after or i >= l.s.len or l.s[i] != 'R' or (i + 1 < l.s.len and isRegular(l.s[i + 1]))) return .{ .number = v };
        l.i = i + 1;
        return .{ .ref = @intCast(toInt(v)) };
    }

    fn skipString(l: *Lexer) void {
        var depth: usize = 0;
        while (l.i < l.s.len) : (l.i += 1) switch (l.s[l.i]) {
            '\\' => l.i += 1,
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) {
                    l.i += 1;
                    return;
                }
            },
            else => {},
        };
        l.i = l.s.len;
    }

    fn skipContainer(l: *Lexer) void {
        var depth: usize = 0;
        while (l.i < l.s.len) switch (l.s[l.i]) {
            '(' => l.skipString(),
            '%' => l.skipSpace(),
            '[' => {
                depth += 1;
                l.i += 1;
            },
            ']' => {
                l.i += 1;
                depth -= 1;
                if (depth == 0) return;
            },
            '<' => if (l.i + 1 < l.s.len and l.s[l.i + 1] == '<') {
                depth += 1;
                l.i += 2;
            } else {
                while (l.i < l.s.len and l.s[l.i] != '>') l.i += 1;
                if (l.i < l.s.len) l.i += 1;
            },
            '>' => if (l.i + 1 < l.s.len and l.s[l.i + 1] == '>') {
                l.i += 2;
                depth -= 1;
                if (depth == 0) return;
            } else {
                l.i += 1;
            },
            else => l.i += 1,
        };
    }
};

pub const Object = struct {
    value: Value = .none,
    /// Still packed.
    stream: ?[]const u8 = null,

    pub fn dict(o: Object) []const u8 {
        return switch (o.value) {
            .dict => |d| d,
            else => "",
        };
    }
};

pub const Document = struct {
    data: []const u8 = "",
    mem: Memory = undefined,
    count: usize = 0,
    page_count: usize = 0,
    stream_count: usize = 0,
    text_used: usize = 0,
    trailer: []const u8 = "",
    /// The references were wrong and the file was scanned instead.
    rebuilt: bool = false,
    /// Bytes this document may still read or make, all passes together.
    budget: u64 = 0,
    work: u64 = 0,
    in_hybrid: bool = false,

    pub const default_budget: u64 = 8 << 30;

    pub fn open(self: *Document, file: []const u8, mem: Memory) Error!void {
        const start = std.mem.find(u8, file[0..@min(file.len, 1024)], "%PDF-") orelse return error.NotPdf;
        self.* = .{ .data = file[start..], .mem = mem, .budget = @min(default_budget, 64 * @as(u64, file.len) + (512 << 20)) };
        const usable = blk: {
            self.readReferences() catch |err| switch (err) {
                error.Damaged, error.UnsupportedFilter => break :blk false,
                else => return err,
            };
            if (try self.get(self.trailer, "Encrypt") != .none) return error.Encrypted;
            self.readPages() catch |err| switch (err) {
                error.Damaged, error.UnsupportedFilter => break :blk false,
                else => return err,
            };
            break :blk self.page_count > 0;
        };
        if (usable) return;
        try self.rebuild();
        if (try self.get(self.trailer, "Encrypt") != .none) return error.Encrypted;
        self.readPages() catch |err| if (err != error.Damaged) return err;
        if (self.page_count == 0) try self.findPages();
        if (self.page_count == 0) return error.Damaged;
    }

    pub fn pages(self: *const Document) []const Page {
        return self.mem.pages[0..self.page_count];
    }

    pub fn charge(self: *Document, n: usize) error{TooMuchWork}!void {
        self.work += n + 16;
        if (self.work > self.budget) return error.TooMuchWork;
    }

    // ── Values ──

    /// The value of `key`, references followed.
    pub fn get(self: *Document, dict: []const u8, key: []const u8) Error!Value {
        return self.resolve(try self.getRaw(dict, key));
    }

    pub fn getRaw(self: *Document, dict: []const u8, key: []const u8) Error!Value {
        try self.charge(dict.len);
        var l: Lexer = .{ .s = dict };
        while (l.next()) |k| {
            if (k != .name) continue;
            const v = l.next() orelse return .none;
            if (nameIs(k.name, key)) return v;
        }
        return .none;
    }

    pub fn resolve(self: *Document, value: Value) Error!Value {
        var v = value;
        for (0..16) |_| {
            if (v != .ref) return v;
            v = (try self.object(v.ref)).value;
        }
        return .none;
    }

    pub fn getDict(self: *Document, dict: []const u8, key: []const u8) Error![]const u8 {
        return switch (try self.get(dict, key)) {
            .dict => |d| d,
            else => "",
        };
    }

    pub fn getInt(self: *Document, dict: []const u8, key: []const u8, default: i64) Error!i64 {
        return (try self.get(dict, key)).int() orelse default;
    }

    /// Object `number`; an object that is missing is null, as the format says.
    pub fn object(self: *Document, number: u32) Error!Object {
        return self.objectAt(number, 0);
    }

    fn objectAt(self: *Document, number: u32, depth: u8) Error!Object {
        if (number >= self.count) return .{};
        const e = self.mem.entries[number];
        switch (e.kind) {
            .free => return .{},
            .offset => {
                if (e.at >= self.data.len) return error.Damaged;
                return self.readObject(@intCast(e.at), number, depth);
            },
            .packed_in => {
                if (depth > 4) return error.Damaged;
                const s = try self.packedStream(@intCast(@min(e.at, std.math.maxInt(u32))), depth);
                try self.charge(s.first);
                var l: Lexer = .{ .s = s.text[0..s.first], .refs = false };
                var i: u32 = 0;
                while (i < s.count) : (i += 1) {
                    const num = natural(l.next() orelse break) orelse break;
                    const off = natural(l.next() orelse break) orelse break;
                    if (num != number) continue;
                    if (off > s.text.len - s.first) return error.Damaged;
                    var body: Lexer = .{ .s = s.text, .i = s.first + off };
                    const from = body.i;
                    const v = body.next() orelse Value.none;
                    try self.charge(body.i - from);
                    return .{ .value = v };
                }
                return .{};
            },
        }
    }

    fn readObject(self: *Document, at: usize, number: ?u32, depth: u8) Error!Object {
        var l: Lexer = .{ .s = self.data, .i = at, .refs = false };
        const num = natural(l.next() orelse return error.Damaged) orelse return error.Damaged;
        _ = natural(l.next() orelse return error.Damaged) orelse return error.Damaged;
        const word = l.next() orelse return error.Damaged;
        if (word != .word or !std.mem.startsWith(u8, word.word, "obj")) return error.Damaged;
        if (number) |n| if (n != num) return error.Damaged;
        // "obj12" with no space between.
        l.i -= word.word.len - 3;
        l.refs = true;
        const v = l.next() orelse return .{};
        try self.charge(l.i - at);
        if (v != .dict) return .{ .value = if (v == .word) .none else v };
        l.skipSpace();
        if (!std.mem.startsWith(u8, self.data[l.i..], "stream")) return .{ .value = v };
        var start = l.i + 6;
        if (start < self.data.len and self.data[start] == '\r') start += 1;
        if (start < self.data.len and self.data[start] == '\n') start += 1;
        start = @min(start, self.data.len);
        const raw_len = try self.getRaw(v.dict, "Length");
        const len: ?usize = switch (raw_len) {
            .number => natural(raw_len),
            .ref => |r| if (depth > 4) null else natural((self.objectAt(r, depth + 1) catch Object{}).value),
            else => null,
        };
        if (len) |n| if (n <= self.data.len - start) {
            var tail = start + n;
            while (tail < self.data.len and isSpace(self.data[tail])) tail += 1;
            if (std.mem.startsWith(u8, self.data[tail..], "endstream") or std.mem.startsWith(u8, self.data[tail..], "endobj"))
                return .{ .value = v, .stream = self.data[start..][0..n] };
        };
        const n = std.mem.find(u8, self.data[start..], "endstream") orelse
            std.mem.find(u8, self.data[start..], "endobj") orelse (self.data.len - start);
        try self.charge(n);
        var end = start + n;
        if (end > start and self.data[end - 1] == '\n') end -= 1;
        if (end > start and self.data[end - 1] == '\r') end -= 1;
        return .{ .value = v, .stream = self.data[start..end] };
    }

    fn packedStream(self: *Document, number: u32, depth: u8) Error!PackedStream {
        for (self.mem.streams[0..self.stream_count]) |s| if (s.number == number) return s;
        try self.charge(self.stream_count);
        if (self.stream_count == self.mem.streams.len) return error.TooManyObjects;
        if (number >= self.count or self.mem.entries[number].kind != .offset) return error.Damaged;
        const o = try self.objectAt(number, depth + 1);
        const text = try self.unpack(o, self.mem.object_text[self.text_used..]);
        const first = natural(try self.getAt(o.dict(), "First", depth)) orelse return error.Damaged;
        const n = natural(try self.getAt(o.dict(), "N", depth)) orelse return error.Damaged;
        if (first > text.len) return error.Damaged;
        self.text_used += text.len;
        const s: PackedStream = .{ .number = number, .count = @intCast(@min(n, text.len)), .first = @intCast(first), .text = text };
        self.mem.streams[self.stream_count] = s;
        self.stream_count += 1;
        return s;
    }

    fn getAt(self: *Document, dict: []const u8, key: []const u8, depth: u8) Error!Value {
        const v = try self.getRaw(dict, key);
        return if (v == .ref) (try self.objectAt(v.ref, depth + 1)).value else v;
    }

    // ── Filters ──

    /// The object's stream with every filter undone, in `out`. Pictures
    /// (DCT, JPX, CCITT, JBIG2) are `error.UnsupportedFilter`.
    pub fn unpack(self: *Document, o: Object, out: []u8) Error![]const u8 {
        const raw = o.stream orelse return error.Damaged;
        const dict = o.dict();
        const filter = try self.firstOf(dict, "Filter", "F");
        const params = try self.firstOf(dict, "DecodeParms", "DP");
        var in = raw;
        var used: usize = 0;
        var list: Lexer = .{ .s = switch (filter) {
            .array => |a| a,
            else => "",
        } };
        var param_list: Lexer = .{ .s = switch (params) {
            .array => |a| a,
            else => "",
        } };
        var single: ?Value = if (filter == .name) filter else null;
        var steps: usize = 0;
        while (true) : (steps += 1) {
            const f = if (single) |s| s else try self.resolve(list.next() orelse break);
            single = null;
            if (f != .name) return error.Damaged;
            if (steps == 8) return error.UnsupportedFilter;
            const p = if (params == .array) try self.resolve(param_list.next() orelse .none) else params;
            try self.charge(in.len);
            const to = out[used..];
            const n = try self.undo(f.name, if (p == .dict) p.dict else "", in, to);
            try self.charge(n);
            in = to[0..n];
            used += n;
            if (filter == .name) {
                steps += 1;
                break;
            }
        }
        if (steps == 0) {
            if (raw.len > out.len) return error.TooLarge;
            try self.charge(raw.len);
            @memcpy(out[0..raw.len], raw);
            return out[0..raw.len];
        }
        if (in.ptr != out.ptr) @memmove(out[0..in.len], in);
        return out[0..in.len];
    }

    fn firstOf(self: *Document, dict: []const u8, a: []const u8, b: []const u8) Error!Value {
        const v = try self.get(dict, a);
        return if (v == .none) self.get(dict, b) else v;
    }

    fn undo(self: *Document, name: []const u8, params: []const u8, in: []const u8, out: []u8) Error!usize {
        const is = struct {
            fn is(a: []const u8, long: []const u8, short: []const u8) bool {
                return nameIs(a, long) or std.mem.eql(u8, a, short);
            }
        }.is;
        const flate = is(name, "FlateDecode", "Fl");
        if (flate or is(name, "LZWDecode", "LZW")) {
            const n = if (flate) try unzlib(in, out) else try unlzw(in, out, try self.getInt(params, "EarlyChange", 1) != 0);
            const predictor = try self.getInt(params, "Predictor", 1);
            if (predictor <= 1) return n;
            const colors = std.math.clamp(try self.getInt(params, "Colors", 1), 1, 64);
            const bits = std.math.clamp(try self.getInt(params, "BitsPerComponent", 8), 1, 32);
            const columns = std.math.clamp(try self.getInt(params, "Columns", 1), 1, 1 << 24);
            return unpredict(out[0..n], predictor, @intCast(@divTrunc(colors * bits + 7, 8)), @intCast(@divTrunc(colors * bits * columns + 7, 8)), bits);
        }
        if (is(name, "ASCIIHexDecode", "AHx")) {
            const end = std.mem.findScalar(u8, in, '>') orelse in.len;
            const s: String = .{ .raw = in[0..end], .hex = true };
            return (s.bytes(out) orelse return error.TooLarge).len;
        }
        if (is(name, "ASCII85Decode", "A85")) return un85(in, out);
        if (is(name, "RunLengthDecode", "RL")) return unrun(in, out);
        if (nameIs(name, "Crypt")) {
            if (in.len > out.len) return error.TooLarge;
            @memcpy(out[0..in.len], in);
            return in.len;
        }
        return error.UnsupportedFilter;
    }

    // ── References ──

    fn readReferences(self: *Document) Error!void {
        const tail_at = self.data.len -| 2048;
        const s = std.mem.findLast(u8, self.data[tail_at..], "startxref") orelse return error.Damaged;
        var l: Lexer = .{ .s = self.data, .i = tail_at + s + 9, .refs = false };
        var at = natural(l.next() orelse return error.Damaged) orelse return error.Damaged;
        var seen: [1024]usize = undefined;
        for (0..seen.len) |n| {
            for (seen[0..n]) |x| if (x == at) return;
            seen[n] = at;
            if (at >= self.data.len) return error.Damaged;
            const dict = try self.readSection(at);
            if (self.trailer.len == 0) self.trailer = dict;
            // A hybrid file's extra table counts before the older ones.
            if (natural(try self.getRaw(dict, "XRefStm"))) |x| if (x < self.data.len) {
                // It names the objects that the table shows as free.
                self.in_hybrid = true;
                defer self.in_hybrid = false;
                _ = self.readSection(x) catch |err| if (err != error.Damaged) return err;
            };
            at = natural(try self.getRaw(dict, "Prev")) orelse return;
        }
        return error.Damaged;
    }

    fn readSection(self: *Document, at: usize) Error![]const u8 {
        var l: Lexer = .{ .s = self.data, .i = at, .refs = false };
        l.skipSpace();
        if (!std.mem.startsWith(u8, self.data[l.i..], "xref")) return self.readStreamSection(l.i);
        l.i += 4;
        while (true) {
            const head = l.next() orelse return error.Damaged;
            if (head == .word) {
                if (!std.mem.startsWith(u8, head.word, "trailer")) return error.Damaged;
                l.i -= head.word.len - 7;
                l.refs = true;
                const from = l.i;
                const d = l.next() orelse return error.Damaged;
                try self.charge(l.i - from);
                return if (d == .dict) d.dict else error.Damaged;
            }
            var number = natural(head) orelse return error.Damaged;
            const n = natural(l.next() orelse return error.Damaged) orelse return error.Damaged;
            for (0..n) |i| {
                const offset = natural(l.next() orelse return error.Damaged) orelse return error.Damaged;
                const gen = natural(l.next() orelse return error.Damaged) orelse return error.Damaged;
                const flag = l.next() orelse return error.Damaged;
                try self.charge(20);
                if (flag != .word) return error.Damaged;
                // A common fault: the table starts at 1 but means 0.
                if (i == 0 and number == 1 and gen == 65535 and flag.word[0] == 'f') number = 0;
                const used = flag.word[0] == 'n' and offset != 0;
                try self.addEntry(number, .{ .kind = if (used) .offset else .free, .at = offset });
                number += 1;
            }
        }
    }

    fn readStreamSection(self: *Document, at: usize) Error![]const u8 {
        const o = try self.readObject(at, null, 0);
        const dict = o.dict();
        const rows = try self.unpack(o, self.mem.object_text[self.text_used..]);
        var widths: [3]usize = undefined;
        const w = switch (try self.getRaw(dict, "W")) {
            .array => |a| a,
            else => return error.Damaged,
        };
        var wl: Lexer = .{ .s = w };
        for (&widths) |*x| {
            x.* = natural(wl.next() orelse return error.Damaged) orelse return error.Damaged;
            if (x.* > 8) return error.Damaged;
        }
        const row = widths[0] + widths[1] + widths[2];
        if (row == 0) return error.Damaged;
        const size = natural(try self.getRaw(dict, "Size")) orelse return error.Damaged;
        const index = switch (try self.getRaw(dict, "Index")) {
            .array => |a| a,
            else => "",
        };
        var il: Lexer = .{ .s = index };
        var pos: usize = 0;
        while (true) {
            const first = if (index.len == 0) 0 else natural(il.next() orelse break) orelse return error.Damaged;
            const n = if (index.len == 0) size else natural(il.next() orelse break) orelse return error.Damaged;
            var i: usize = 0;
            while (i < n and rows.len - pos >= row) : ({
                i += 1;
                pos += row;
            }) {
                var f: [3]u64 = .{ 1, 0, 0 };
                var p = pos;
                for (widths, 0..) |width, k| {
                    if (width > 0) f[k] = 0;
                    for (rows[p..][0..width]) |b| f[k] = (f[k] << 8) | b;
                    p += width;
                }
                try self.addEntry(first +| i, switch (f[0]) {
                    1 => .{ .kind = .offset, .at = f[1] },
                    2 => .{ .kind = .packed_in, .at = f[1], .index = @truncate(f[2]) },
                    else => .{},
                });
            }
            if (index.len == 0) break;
        }
        return dict;
    }

    /// Sections are read newest first: what is known stays.
    fn addEntry(self: *Document, number: usize, e: Entry) Error!void {
        // A wrong /Size or a stray row must not cost the whole file.
        if (number >= 1 << 23) return;
        if (number >= self.mem.entries.len) return if (e.kind == .free) {} else error.TooManyObjects;
        self.growTo(number + 1);
        const known = &self.mem.entries[number];
        if (known.index != unknown and !(self.in_hybrid and known.kind == .free)) return;
        known.* = e;
        known.index = @min(e.index, unknown - 1);
    }
    const unknown = std.math.maxInt(u32);

    fn growTo(self: *Document, n: usize) void {
        if (n <= self.count) return;
        @memset(self.mem.entries[self.count..n], .{ .index = unknown });
        self.count = n;
    }

    /// Forget the references and look for the objects themselves.
    fn rebuild(self: *Document) Error!void {
        self.rebuilt = true;
        self.count = 0;
        self.page_count = 0;
        self.stream_count = 0;
        self.text_used = 0;
        self.trailer = "";
        try self.charge(self.data.len);
        var i: usize = 0;
        while (std.mem.findPos(u8, self.data, i, "obj")) |at| {
            i = at + 3;
            // Back over "12 0 ".
            var p = at;
            const gen_end = backSpace(self.data, p);
            const gen = backDigits(self.data, gen_end);
            p = backSpace(self.data, gen);
            const num = backDigits(self.data, p);
            if (gen == gen_end or p == gen or num == p or p - num > 9) continue;
            const number = std.fmt.parseInt(usize, self.data[num..p], 10) catch continue;
            if (number >= self.mem.entries.len) {
                if (number < 1 << 23) return error.TooManyObjects;
                continue;
            }
            self.growTo(number + 1);
            self.mem.entries[number] = .{ .kind = .offset, .at = num };
        }
        i = 0;
        while (std.mem.findPos(u8, self.data, i, "trailer")) |at| {
            i = at + 7;
            var l: Lexer = .{ .s = self.data, .i = i };
            const d = l.next() orelse break;
            try self.charge(l.i - at);
            if (d == .dict and try self.getRaw(d.dict, "Root") != .none) {
                self.trailer = d.dict;
                i = l.i;
            }
        }
        // Object streams, and what stands in for a trailer.
        const direct = self.count;
        for (0..direct) |n| {
            if (self.mem.entries[n].kind != .offset) continue;
            const o = self.object(@intCast(n)) catch |err| switch (err) {
                error.Damaged => continue,
                else => return err,
            };
            const d = o.dict();
            const kind = switch (try self.getRaw(d, "Type")) {
                .name => |s| s,
                else => continue,
            };
            if (nameIs(kind, "XRef") and try self.getRaw(d, "Root") != .none) {
                if (self.trailer.len == 0) self.trailer = d;
            } else if (nameIs(kind, "ObjStm")) {
                const s = self.packedStream(@intCast(n), 0) catch |err| switch (err) {
                    error.Damaged, error.UnsupportedFilter => continue,
                    else => return err,
                };
                var l: Lexer = .{ .s = s.text[0..s.first], .refs = false };
                try self.charge(s.first);
                for (0..s.count) |k| {
                    const number = natural(l.next() orelse break) orelse break;
                    _ = l.next() orelse break;
                    if (number >= self.mem.entries.len) continue;
                    self.growTo(number + 1);
                    if (self.mem.entries[number].kind != .offset) self.mem.entries[number] = .{ .kind = .packed_in, .at = n, .index = @intCast(k) };
                }
            }
        }
    }

    // ── Pages ──

    fn readPages(self: *Document) Error!void {
        const Frame = struct { kids: Lexer, resources: []const u8, id: usize };
        var stack: [48]Frame = undefined;
        var depth: usize = 0;
        self.page_count = 0;
        const root = try self.getDict(self.trailer, "Root");
        const top = try self.getDict(root, "Pages");
        if (top.len == 0) return error.Damaged;
        var node = top;
        var inherited: []const u8 = "";
        while (true) {
            // `node` is a new part of the tree.
            const own = try self.getDict(node, "Resources");
            const resources = if (own.len > 0) own else inherited;
            const kids = try self.get(node, "Kids");
            if (kids == .array) {
                const id = @intFromPtr(node.ptr);
                const loops = for (stack[0..depth]) |f| {
                    if (f.id == id) break true;
                } else false;
                if (!loops and depth < stack.len) {
                    stack[depth] = .{ .kids = .{ .s = kids.array }, .resources = resources, .id = id };
                    depth += 1;
                    try self.charge(kids.array.len);
                }
            } else if (node.len > 0) {
                if (self.page_count == self.mem.pages.len) return error.TooManyPages;
                self.mem.pages[self.page_count] = .{ .dict = node, .resources = resources };
                self.page_count += 1;
            }
            // The next one, up the tree when a branch is done.
            node = while (depth > 0) {
                const f = &stack[depth - 1];
                const kid = f.kids.next() orelse {
                    depth -= 1;
                    continue;
                };
                const v = try self.resolve(kid);
                try self.charge(0);
                inherited = f.resources;
                if (v == .dict and v.dict.len > 0) break v.dict;
            } else return;
        }
    }

    /// Without a page tree: every page object, in number order.
    fn findPages(self: *Document) Error!void {
        for (0..self.count) |n| {
            const o = self.object(@intCast(n)) catch |err| switch (err) {
                error.Damaged => continue,
                else => return err,
            };
            const d = o.dict();
            const t = try self.getRaw(d, "Type");
            if (t != .name or !nameIs(t.name, "Page")) continue;
            if (self.page_count == self.mem.pages.len) return error.TooManyPages;
            self.mem.pages[self.page_count] = .{ .dict = d, .resources = try self.getDict(d, "Resources") };
            self.page_count += 1;
        }
    }
};

fn backSpace(s: []const u8, end: usize) usize {
    var i = end;
    while (i > 0 and end - i < 8 and isSpace(s[i - 1])) i -= 1;
    return i;
}
fn backDigits(s: []const u8, end: usize) usize {
    var i = end;
    while (i > 0 and end - i < 12 and s[i - 1] >= '0' and s[i - 1] <= '9') i -= 1;
    return i;
}

/// Zlib data, or bare deflate when the header is missing.
fn unzlib(in: []const u8, out: []u8) Error!usize {
    const headed = in.len >= 2 and in[0] & 15 == 8 and ((@as(u32, in[0]) << 8) | in[1]) % 31 == 0;
    var state = inflate.Inflate.init();
    const r = state.decompress(if (headed) in[2..] else in, out) catch |err| return switch (err) {
        error.OutputFull => error.TooLarge,
        else => error.Damaged,
    };
    return r.out_produced;
}

fn unlzw(in: []const u8, out: []u8, early: bool) Error!usize {
    // Code n is the text of an earlier code and the byte after it, both of
    // which are already in the output.
    var start: [4096]u32 = undefined;
    var len: [4096]u16 = undefined;
    var next: usize = 258;
    var n: usize = 0;
    var prev: ?usize = null;
    var bits: u64 = 0;
    var have: u6 = 0;
    var i: usize = 0;
    while (true) {
        const e: usize = @intFromBool(early);
        const width: u6 = if (next + e >= 2048) 12 else if (next + e >= 1024) 11 else if (next + e >= 512) 10 else 9;
        while (have < width) {
            if (i == in.len) return n;
            bits = (bits << 8) | in[i];
            i += 1;
            have += 8;
        }
        have -= width;
        const code: usize = @intCast((bits >> have) & ((@as(u64, 1) << width) - 1));
        if (code == 257) return n;
        if (code == 256) {
            next = 258;
            prev = null;
            continue;
        }
        const at = n;
        if (code < 256) {
            if (n == out.len) return error.TooLarge;
            out[n] = @intCast(code);
            n += 1;
        } else {
            if (prev == null or code > next or (code == next and next == 4096)) return error.Damaged;
            // The code being defined right now is the previous text plus one.
            const from: usize = if (code == next) prev.? else start[code];
            const count: usize = if (code == next) at - prev.? + 1 else len[code];
            if (count > out.len - n) return error.TooLarge;
            for (0..count) |k| out[n + k] = out[from + k];
            n += count;
        }
        if (prev) |p| if (next < 4096) {
            const count = at - p + 1;
            if (count > 65535) return error.Damaged;
            start[next] = @intCast(p);
            len[next] = @intCast(count);
            next += 1;
        };
        prev = at;
    }
}

fn un85(in: []const u8, out: []u8) Error!usize {
    var n: usize = 0;
    var group: u64 = 0;
    var have: usize = 0;
    const body = if (std.mem.startsWith(u8, in, "<~")) in[2..] else in;
    for (body) |c| {
        if (isSpace(c)) continue;
        if (c == '~') break;
        if (c == 'z' and have == 0) {
            if (out.len - n < 4) return error.TooLarge;
            @memset(out[n..][0..4], 0);
            n += 4;
            continue;
        }
        if (c < '!' or c > 'u') return error.Damaged;
        group = group * 85 + (c - '!');
        have += 1;
        if (have == 5) {
            if (out.len - n < 4) return error.TooLarge;
            std.mem.writeInt(u32, out[n..][0..4], @truncate(group), .big);
            n += 4;
            group = 0;
            have = 0;
        }
    }
    if (have > 1) {
        for (have..5) |_| group = group * 85 + 84;
        var tmp: [4]u8 = undefined;
        std.mem.writeInt(u32, &tmp, @truncate(group), .big);
        if (out.len - n < have - 1) return error.TooLarge;
        @memcpy(out[n..][0 .. have - 1], tmp[0 .. have - 1]);
        n += have - 1;
    }
    return n;
}

fn unrun(in: []const u8, out: []u8) Error!usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < in.len and in[i] != 128) {
        const c = in[i];
        i += 1;
        const count: usize = if (c < 128) @as(usize, c) + 1 else 257 - @as(usize, c);
        if (count > out.len - n) return error.TooLarge;
        if (c < 128) {
            const have = @min(count, in.len - i);
            @memcpy(out[n..][0..have], in[i..][0..have]);
            i += have;
            n += have;
        } else {
            if (i == in.len) break;
            @memset(out[n..][0..count], in[i]);
            i += 1;
            n += count;
        }
    }
    return n;
}

/// Undo a PNG or TIFF predictor in place; the new length.
fn unpredict(data: []u8, predictor: i64, pixel: usize, row: usize, bits: i64) Error!usize {
    if (predictor == 2) {
        if (bits != 8) return error.UnsupportedFilter;
        var at: usize = 0;
        while (at < data.len) : (at += row) {
            const line = data[at..@min(at + row, data.len)];
            for (pixel..@max(pixel, line.len)) |i| line[i] +%= line[i - pixel];
        }
        return data.len;
    }
    var in: usize = 0;
    var out: usize = 0;
    while (in + 1 < data.len) {
        const kind = data[in];
        in += 1;
        const n = @min(row, data.len - in);
        for (0..n) |i| {
            const a: i32 = if (i >= pixel) data[out + i - pixel] else 0;
            const b: i32 = if (out >= row) data[out + i - row] else 0;
            const c: i32 = if (i >= pixel and out >= row) data[out + i - row - pixel] else 0;
            const add: i32 = switch (kind) {
                1 => a,
                2 => b,
                3 => (a + b) >> 1,
                4 => blk: {
                    const p = a + b - c;
                    const pa = @abs(p - a);
                    const pb = @abs(p - b);
                    const pc = @abs(p - c);
                    break :blk if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
                },
                else => 0,
            };
            data[out + i] = data[in + i] +% @as(u8, @intCast(add));
        }
        in += n;
        out += n;
    }
    return out;
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "pdf document: values" {
    var l: Lexer = .{ .s = "/A#42 12 -3.5 (a\\(b(c)\\)\\101) <48 6> [1 [2] (])] <</K 7 0 R/L 3 4>> true null % c\n BT 5 0 R" };
    try testing.expect(nameIs(l.next().?.name, "AB"));
    try testing.expectEqual(@as(?i64, 12), l.next().?.int());
    try testing.expectEqual(@as(f64, -3.5), l.next().?.number);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("a(b(c))A", l.next().?.string.bytes(&buf).?);
    try testing.expectEqualStrings("H`", l.next().?.string.bytes(&buf).?);
    try testing.expectEqualStrings("1 [2] (])", l.next().?.array);
    const d = l.next().?.dict;
    try testing.expectEqualStrings("/K 7 0 R/L 3 4", d);
    try testing.expect(l.next().?.boolean);
    try testing.expect(l.next().? == .none);
    try testing.expectEqualStrings("BT", l.next().?.word);
    try testing.expectEqual(@as(u32, 5), l.next().?.ref);
    try testing.expect(l.next() == null);
}

test "pdf document: filters" {
    var out: [64]u8 = undefined;
    // The example of the PDF specification, 7.4.4.2.
    const lzw = [_]u8{ 0x80, 0x0B, 0x60, 0x50, 0x22, 0x0C, 0x0C, 0x85, 0x01 };
    try testing.expectEqualSlices(u8, &.{ 45, 45, 45, 45, 45, 65, 45, 45, 45, 66 }, out[0..try unlzw(&lzw, &out, true)]);
    try testing.expectEqualStrings("Man sure", out[0..try un85("9jqo^F*2M7~>", &out)]);
    try testing.expectEqualStrings("Man ", out[0..try un85("9jqo^", &out)]);
    try testing.expectEqualStrings("abcxxx", out[0..try unrun(&.{ 2, 'a', 'b', 'c', 254, 'x', 128, 9 }, &out)]);
    try testing.expectError(error.TooLarge, unrun(&.{ 129, 'x' }, &out));
    var rows = [_]u8{ 1, 1, 1, 1, 2, 1, 1, 1 };
    try testing.expectEqual(@as(usize, 6), try unpredict(&rows, 12, 1, 3, 8));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 2, 3, 4 }, rows[0..6]);
}
