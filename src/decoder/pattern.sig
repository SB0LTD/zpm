//! Patterns of texts (the regular expressions of JSON schemas, ECMA-262) as
//! tables: a state and a sign give the next state. Several patterns that must
//! all fit, and some that must not, become one table; so does the question
//! which of some patterns a name fits. No state is kept from which the text
//! can not be brought to an end.
//!
//! Not here, because no table of fixed size can do them or because they would
//! need to look back: `\1`, `\b`, looking ahead or back in the middle of a
//! pattern, and classes by Unicode property (`\p{L}`).
const std = @import("std");

pub const Error = error{
    /// `Maker.why` says what of the pattern is not done.
    Refused,
    /// More states or signs than there is room for.
    TooLarge,
    /// No text fits.
    Nothing,
};
pub const dead = std.math.maxInt(u16);
pub const endless = std.math.maxInt(u16);
const last_sign = 0x10ffff;

/// Controls that have no short escape in JSON can not be asked for.
const writable: u128 = ~(@as(u128, 0xffff_ffff) & ~((@as(u128, 1) << 8) | (1 << 9) | (1 << 10) | (1 << 12) | (1 << 13)));
fn range(from: u8, to: u8) u128 {
    var out: u128 = 0;
    for (from..@as(usize, to) + 1) |c| out |= @as(u128, 1) << @intCast(c);
    return out;
}
const numerals = range('0', '9');
const letters = numerals | range('a', 'z') | range('A', 'Z') | range('_', '_');
const spaces = range(9, 13) | range(' ', ' ');

/// Some signs: a bit for each of ASCII, and pieces of what lies beyond.
const Set = struct {
    ascii: u128 = 0,
    wide: [most_wide][2]u21 = @splat(.{ 0, 0 }),
    n: u8 = 0,

    const most_wide = 12;
    const every: Set = .{ .ascii = writable, .wide = [1][2]u21{.{ 0x80, last_sign }} ++ @as([most_wide - 1][2]u21, @splat(.{ 0, 0 })), .n = 1 };
    /// All but the breaks of lines.
    const dot: Set = .{ .ascii = writable & ~(range('\n', '\n') | range('\r', '\r')), .wide = [3][2]u21{ .{ 0x80, 0x2027 }, .{ 0x202a, last_sign }, .{ 0, 0 } } ++ @as([most_wide - 3][2]u21, @splat(.{ 0, 0 })), .n = 2 };

    fn has(s: *const Set, c: u21) bool {
        if (c < 0x80) return (s.ascii >> @as(u7, @intCast(c))) & 1 != 0;
        return for (s.wide[0..s.n]) |w| {
            if (c >= w[0] and c <= w[1]) break true;
        } else false;
    }
    /// The signs from `from` to `to`; the pieces stay in order and apart.
    fn put(s: *Set, from: u21, to: u21) Error!void {
        var a = from;
        if (a < 0x80) {
            s.ascii |= range(@intCast(a), @intCast(@min(to, 0x7f)));
            if (to < 0x80) return;
            a = 0x80;
        }
        var b = to;
        var i: usize = 0;
        while (i < s.n) {
            const w = s.wide[i];
            if (w[1] + 1 < a or w[0] > b + 1) {
                i += 1;
                continue;
            }
            a = @min(a, w[0]);
            b = @max(b, w[1]);
            s.n -= 1;
            for (i..s.n) |k| s.wide[k] = s.wide[k + 1];
        }
        if (s.n == most_wide) return error.TooLarge;
        i = s.n;
        while (i > 0 and s.wide[i - 1][0] > a) : (i -= 1) s.wide[i] = s.wide[i - 1];
        s.wide[i] = .{ a, b };
        s.n += 1;
    }
    fn others(s: *const Set) Error!Set {
        var out: Set = .{ .ascii = ~s.ascii };
        var from: u21 = 0x80;
        for (s.wide[0..s.n]) |w| {
            if (w[0] > from) try out.put(from, w[0] - 1);
            from = w[1] + 1;
        }
        if (from <= last_sign) try out.put(from, last_sign);
        return out;
    }
    fn same(a: *const Set, b: *const Set) bool {
        if (a.ascii != b.ascii or a.n != b.n) return false;
        for (a.wide[0..a.n], b.wide[0..b.n]) |x, y| if (x[0] != y[0] or x[1] != y[1]) return false;
        return true;
    }
};

/// A finished table. Its rows lie in a `Store`.
pub const Table = struct {
    /// The column of each sign of ASCII, and of pieces of the rest in order.
    ascii: [128]u8 = undefined,
    from: [most_pieces]u21 = undefined,
    column: [most_pieces]u8 = undefined,
    pieces: u8 = 0,
    columns: u8 = 0,
    states: u16 = 0,
    rows: u32 = 0,
    marks: u32 = 0,

    const most_pieces = 48;

    fn columnOf(t: *const Table, c: u21) u8 {
        if (c < 0x80) return t.ascii[@intCast(c)];
        var i: usize = t.pieces;
        while (i > 1 and t.from[i - 1] > c) i -= 1;
        return t.column[i - 1];
    }
    pub fn next(t: *const Table, s: *const Store, state: u16, c: u21) u16 {
        return s.rows[t.rows + @as(usize, state) * t.columns + t.columnOf(c)];
    }
    pub fn mark(t: *const Table, s: *const Store, state: u16) *const Mark {
        return &s.marks[t.marks + state];
    }
};
/// Of one state.
pub const Mark = struct {
    /// 0: a text may not end here. Else 1, or a bit for each pattern that fits.
    tag: u8 = 0,
    /// Signs to the nearest end and to the farthest.
    least: u16 = dead,
    most: u16 = 0,
};
pub const Store = struct {
    tables: [96]Table = undefined,
    keys: [96]u64 = undefined,
    table_count: usize = 0,
    rows: [64 << 10]u16 = undefined,
    row_count: usize = 0,
    marks: [6 << 10]Mark = undefined,
    mark_count: usize = 0,

    pub fn reset(s: *Store) void {
        s.table_count = 0;
        s.row_count = 0;
        s.mark_count = 0;
    }
    /// The one that was made of the same.
    pub fn known(s: *const Store, key: u64) ?u16 {
        for (s.keys[0..s.table_count], 0..) |k, i| if (k == key) return @intCast(i);
        return null;
    }
    /// Texts may only end where the tag is one of the `good`; what can not
    /// come to such an end is left out.
    pub fn prune(s: *Store, table: u16, good: *const [256]bool) Error!void {
        const t = &s.tables[table];
        try measure(t, s.rows[t.rows..][0 .. @as(usize, t.states) * t.columns], s.marks[t.marks..][0..t.states], good);
    }
    /// The state after a whole text, or `dead`.
    pub fn after(s: *const Store, table: u16, text: []const u8) u16 {
        const t = &s.tables[table];
        var state: u16 = 0;
        var i: usize = 0;
        while (i < text.len) {
            const n = std.unicode.utf8ByteSequenceLength(text[i]) catch return dead;
            if (n > text.len - i) return dead;
            const c = std.unicode.utf8Decode(text[i..][0..n]) catch return dead;
            state = t.next(s, state, c);
            if (state == dead) return dead;
            i += n;
        }
        return state;
    }
};

const Step = struct {
    kind: enum(u8) {
        /// Reads a sign of `set`.
        sign,
        /// Goes to `a` and to `b`.
        split,
        /// Only at the start, only at the end.
        start,
        finish,
        /// The pattern fits.
        fits,
    },
    set: u16 = 0,
    a: u16 = 0,
    b: u16 = 0,
};

/// The memory to make a table in. One at a time.
pub const Maker = struct {
    steps: [most_steps]Step = undefined,
    step_count: usize = 0,
    sets: [256]Set = undefined,
    set_count: usize = 0,
    parts: [16]Part = undefined,
    part_count: usize = 0,
    why: []const u8 = "",
    /// In something that must not fit: signs of which programs do not say the
    /// same (is \u{e9} a \w, U+00A0 a \s?) count as fitting there, and as
    /// not fitting elsewhere.
    wary: bool = false,
    /// Tells tables of other patterns apart.
    key: std.hash.Wyhash = .init(0),

    table: Table = .{},
    /// For each set the columns whose signs are in it.
    reads: [256]u64 = undefined,
    held: [most_states]Bits = undefined,
    marks: [most_states]Mark = undefined,
    rows: [most_states * 32]u16 = undefined,
    places: [4096]u16 = undefined,
    stack: [most_steps * 2]u16 = undefined,
    lengths: [most_states][8]u64 = undefined,

    const most_steps = 2048;
    const most_states = 1536;
    const Bits = [most_steps / 64]u64;
    const Part = struct { first: u16, from: u16, to: u16, not: bool };

    pub fn reset(m: *Maker) void {
        m.step_count = 0;
        m.set_count = 0;
        m.part_count = 0;
        m.why = "";
        m.key = .init(7);
    }
    fn no(m: *Maker, why: []const u8) Error {
        m.why = why;
        return error.Refused;
    }

    // ── From a pattern to steps ─────────────────────────────────────────

    fn step(m: *Maker, s: Step) Error!u16 {
        if (m.step_count == m.steps.len) return error.TooLarge;
        m.steps[m.step_count] = s;
        m.step_count += 1;
        return @intCast(m.step_count - 1);
    }
    fn keepSet(m: *Maker, s: Set) Error!u16 {
        var x = s;
        x.ascii &= writable;
        for (m.sets[0..m.set_count], 0..) |*o, i| if (o.same(&x)) return @intCast(i);
        if (m.set_count == m.sets.len) return error.TooLarge;
        m.sets[m.set_count] = x;
        m.set_count += 1;
        return @intCast(m.set_count - 1);
    }
    fn addPart(m: *Maker, from: usize, first: u16, not: bool) Error!void {
        if (m.part_count == m.parts.len) return error.TooLarge;
        m.parts[m.part_count] = .{ .first = first, .from = @intCast(from), .to = @intCast(m.step_count), .not = not };
        m.part_count += 1;
    }
    /// Any signs, as many as one likes, then `next`.
    fn free(m: *Maker, next: u16) Error!u16 {
        const loop = try m.step(.{ .kind = .split, .b = next });
        m.steps[loop].a = try m.step(.{ .kind = .sign, .set = try m.keepSet(Set.every), .a = loop });
        return loop;
    }

    /// A pattern that the text must fit, or with `not` must not fit. As in
    /// ECMA-262 it may fit anywhere unless it says ^ and $.
    pub fn add(m: *Maker, pattern: []const u8, not: bool) Error!void {
        m.key.update(if (not) "\x00!" else "\x00=");
        m.key.update(pattern);
        var p = pattern;
        // What it wants to see ahead of its start is a pattern of its own.
        if (std.mem.startsWith(u8, p, "^(?=") or std.mem.startsWith(u8, p, "^(?!")) {
            if (not) return m.no("a pattern that must not fit can not look ahead");
            if (splits(p)) return m.no("a pattern with choices can not look ahead");
            while (std.mem.startsWith(u8, p[1..], "(?=") or std.mem.startsWith(u8, p[1..], "(?!")) {
                const end = try m.groupEnd(p, 1);
                const from = m.step_count;
                const done = try m.step(.{ .kind = .fits });
                m.wary = p[3] == '!';
                defer m.wary = false;
                const inner = try m.choices(p[4 .. end - 1], try m.free(done), 0);
                try m.addPart(from, try m.step(.{ .kind = .start, .a = inner }), p[3] == '!');
                // (the slice before it keeps its ^ in front)
                p = p[end - 1 ..];
                // p[0] is the bracket now and stands for the ^.
            }
            const from = m.step_count;
            const done = try m.step(.{ .kind = .fits });
            const rest = p[1..];
            const inner = try m.choices(rest, if (closed(rest)) done else try m.free(done), 0);
            return m.addPart(from, try m.step(.{ .kind = .start, .a = inner }), false);
        }
        m.wary = not;
        defer m.wary = false;
        const whole = !splits(p);
        const from = m.step_count;
        const done = try m.step(.{ .kind = .fits });
        const inner = try m.choices(p, if (whole and closed(p)) done else try m.free(done), 0);
        const first = if (whole and p.len > 0 and p[0] == '^') inner else try m.free(inner);
        try m.addPart(from, first, not);
    }
    /// The text must be none of these; `next` gives them.
    pub fn addNone(m: *Maker, list: anytype) Error!void {
        const from = m.step_count;
        const done = try m.step(.{ .kind = .fits });
        var first: ?u16 = null;
        m.key.update("\x00none");
        while (try list.next()) |word| {
            m.key.update("\x00,");
            m.key.update(word);
            var at = done;
            var i = word.len;
            while (i > 0) {
                var a = i - 1;
                while (a > 0 and word[a] & 0xc0 == 0x80) a -= 1;
                const c = std.unicode.utf8Decode(word[a..i]) catch return m.no("a text is not valid UTF-8");
                var one: Set = .{};
                try one.put(c, c);
                at = try m.step(.{ .kind = .sign, .set = try m.keepSet(one), .a = at });
                i = a;
            }
            first = if (first) |b| try m.step(.{ .kind = .split, .a = at, .b = b }) else at;
        }
        if (first) |x| try m.addPart(from, x, true) else m.step_count = from;
    }
    /// So many signs of any kind; `most` null: without an end.
    pub fn addLengths(m: *Maker, least: usize, most: ?usize) Error!void {
        m.key.update(std.mem.asBytes(&[2]u64{ least, most orelse std.math.maxInt(u64) }));
        const from = m.step_count;
        var at = try m.step(.{ .kind = .fits });
        const every = try m.keepSet(Set.every);
        if (most) |n| {
            for (least..@max(n, least)) |_| at = try m.step(.{ .kind = .split, .a = try m.step(.{ .kind = .sign, .set = every, .a = at }), .b = at });
        } else at = try m.free(at);
        for (0..least) |_| at = try m.step(.{ .kind = .sign, .set = every, .a = at });
        try m.addPart(from, at, false);
    }

    /// One kind of sign, so many of them, and nothing else: "^[a-z]{2,900}$".
    /// Its numbers do not need a state for each sign.
    pub const Row = struct { sign: []const u8, least: u32, most: ?u32 };
    pub fn row(m: *Maker, p: []const u8) ?Row {
        if (p.len < 5 or p[0] != '^' or p[p.len - 1] != '$' or p[p.len - 2] != '}') return null;
        const end = m.atomEnd(p, 1) catch return null;
        if (p[1] == '(' or p[end] != '{') return null;
        const c = m.count(p, end) catch return null;
        return if (c.end != p.len - 1) null else .{ .sign = p[1..end], .least = c.least, .most = c.most };
    }

    /// A | on the outside.
    fn splits(p: []const u8) bool {
        var deep: usize = 0;
        var class = false;
        var i: usize = 0;
        while (i < p.len) : (i += 1) switch (p[i]) {
            '\\' => i += 1,
            '[' => class = true,
            ']' => class = false,
            '(' => deep += @intFromBool(!class),
            ')' => deep -|= @intFromBool(!class),
            '|' => if (deep == 0 and !class) return true,
            else => {},
        };
        return false;
    }
    /// Ends in a $ that is one.
    fn closed(p: []const u8) bool {
        if (p.len == 0 or p[p.len - 1] != '$') return false;
        var n: usize = 0;
        while (n < p.len - 1 and p[p.len - 2 - n] == '\\') n += 1;
        return n % 2 == 0;
    }
    /// Behind the ) of the group at `from`.
    fn groupEnd(m: *Maker, p: []const u8, from: usize) Error!usize {
        var deep: usize = 0;
        var class = false;
        var i = from;
        while (i < p.len) : (i += 1) switch (p[i]) {
            '\\' => i += 1,
            '[' => class = true,
            ']' => class = false,
            '(' => deep += @intFromBool(!class),
            ')' => if (!class) {
                deep -= 1;
                if (deep == 0) return i + 1;
            },
            else => {},
        };
        return m.no("a group in the pattern is not closed");
    }
    fn atomEnd(m: *Maker, p: []const u8, from: usize) Error!usize {
        switch (p[from]) {
            '(' => return m.groupEnd(p, from),
            '[' => {
                var i = from + 1;
                while (i < p.len and p[i] != ']') i += if (p[i] == '\\') 2 else 1;
                return if (i < p.len) i + 1 else m.no("a class in the pattern is not closed");
            },
            '\\' => {
                var i = from;
                _ = try m.escape(p, &i, null);
                return i;
            },
            else => |c| {
                const n = std.unicode.utf8ByteSequenceLength(c) catch return m.no("the pattern is not valid UTF-8");
                return if (n > p.len - from) m.no("the pattern is not valid UTF-8") else from + n;
            },
        }
    }
    const Count = struct { least: u32 = 1, most: ?u32 = 1, end: usize };
    /// How often what stands before `i` comes.
    fn count(m: *Maker, p: []const u8, i: usize) Error!Count {
        var out: Count = .{ .end = i };
        if (i == p.len) return out;
        switch (p[i]) {
            '*' => out = .{ .least = 0, .most = null, .end = i + 1 },
            '+' => out = .{ .least = 1, .most = null, .end = i + 1 },
            '?' => out = .{ .least = 0, .end = i + 1 },
            '{' => {
                const end = std.mem.findScalarPos(u8, p, i, '}') orelse return m.no("a number in the pattern is not closed");
                const comma = std.mem.findScalarPos(u8, p[0..end], i, ',') orelse end;
                out.least = std.fmt.parseInt(u16, p[i + 1 .. comma], 10) catch return m.no("a number in the pattern can not be read");
                out.most = if (comma == end) out.least else if (comma + 1 == end) null else std.fmt.parseInt(u16, p[comma + 1 .. end], 10) catch return m.no("a number in the pattern can not be read");
                if (out.most) |n| if (n < out.least) return m.no("the numbers in the pattern are the wrong way round");
                out.end = end + 1;
            },
            else => return out,
        }
        // The same signs, only as few as possible.
        if (out.end < p.len and p[out.end] == '?') out.end += 1;
        return out;
    }

    /// The first step of what `p` says, before `next`.
    fn choices(m: *Maker, p: []const u8, next: u16, deep: usize) Error!u16 {
        if (deep > 24) return m.no("the groups in the pattern are nested too deep");
        var first: ?u16 = null;
        var at: usize = 0;
        while (true) {
            // Up to the next | outside of groups and classes.
            var i = at;
            while (i < p.len and p[i] != '|') i = try m.atomEnd(p, i);
            const one = try m.sequence(p[at..i], next, deep);
            first = if (first) |x| try m.step(.{ .kind = .split, .a = x, .b = one }) else one;
            if (i == p.len) return first.?;
            at = i + 1;
        }
    }
    const Item = struct { from: usize, to: usize, times: Count };
    fn sequence(m: *Maker, p: []const u8, next: u16, deep: usize) Error!u16 {
        var items: [200]Item = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < p.len) {
            if (std.mem.findScalar(u8, "*+?{", p[i]) != null) return m.no("the pattern has a \"*\", \"+\", \"?\" or \"{\" where nothing stands before it");
            if (p[i] == ')') return m.no("a group in the pattern has no beginning");
            if (n == items.len) return error.TooLarge;
            const to = try m.atomEnd(p, i);
            const times = try m.count(p, to);
            if ((p[i] == '^' or p[i] == '$') and times.end != to) return m.no("the pattern repeats its start or end");
            items[n] = .{ .from = i, .to = to, .times = times };
            n += 1;
            i = times.end;
        }
        // From the end to the start: each step knows the one behind it.
        var at = next;
        while (n > 0) {
            n -= 1;
            const x = items[n];
            const s = p[x.from..x.to];
            if (x.times.most) |most| {
                const behind = at;
                for (x.times.least..most) |_| at = try m.step(.{ .kind = .split, .a = try m.atom(s, at, deep), .b = behind });
            } else {
                const loop = try m.step(.{ .kind = .split, .b = at });
                m.steps[loop].a = try m.atom(s, loop, deep);
                at = loop;
            }
            for (0..x.times.least) |_| at = try m.atom(s, at, deep);
        }
        return at;
    }
    fn atom(m: *Maker, s: []const u8, next: u16, deep: usize) Error!u16 {
        switch (s[0]) {
            '^' => return m.step(.{ .kind = .start, .a = next }),
            '$' => return m.step(.{ .kind = .finish, .a = next }),
            '(' => {
                var inner = s[1 .. s.len - 1];
                if (std.mem.startsWith(u8, inner, "?:")) inner = inner[2..] else if (std.mem.startsWith(u8, inner, "?<") and inner.len > 2 and inner[2] != '=' and inner[2] != '!') {
                    const end = std.mem.findScalar(u8, inner, '>') orelse return m.no("the name of a group in the pattern is not closed");
                    inner = inner[end + 1 ..];
                } else if (inner.len > 0 and inner[0] == '?') return m.no("a pattern can only look ahead right after a \"^\" at its start, and never back");
                return m.choices(inner, next, deep + 1);
            },
            else => return m.step(.{ .kind = .sign, .set = try m.keepSet(try m.signs(s)), .a = next }),
        }
    }
    /// What one sign of the pattern, or a class, stands for.
    fn signs(m: *Maker, s: []const u8) Error!Set {
        var i: usize = 0;
        switch (s[0]) {
            '.' => return Set.dot,
            '\\' => return m.escape(s, &i, null),
            '[' => {},
            else => {
                var one: Set = .{};
                const c = std.unicode.utf8Decode(s) catch return m.no("the pattern is not valid UTF-8");
                try one.put(c, c);
                return one;
            },
        }
        i = 1;
        const not = i < s.len and s[i] == '^';
        if (not) i += 1;
        var out: Set = .{};
        var classes = false;
        while (i < s.len - 1) {
            const before = classes;
            const one = try m.classSign(s, &i, &classes);
            if (i + 1 < s.len - 1 and s[i] == '-') {
                i += 1;
                const to = try m.classSign(s, &i, &classes);
                const a = only(&one);
                const b = only(&to);
                if (a == null or b == null or a.? > b.? or classes != before) return m.no("a range in the pattern can not be read");
                try out.put(a.?, b.?);
                continue;
            }
            out.ascii |= one.ascii;
            for (one.wide[0..one.n]) |w| try out.put(w[0], w[1]);
        }
        if (!not) return out;
        var rest = try out.others();
        if (classes and !m.wary) rest.n = 0;
        if (classes and m.wary) try rest.put(0x80, last_sign);
        return rest;
    }
    fn classSign(m: *Maker, s: []const u8, i: *usize, classes: *bool) Error!Set {
        if (s[i.*] == '\\') return m.escape(s, i, classes);
        const n = std.unicode.utf8ByteSequenceLength(s[i.*]) catch return m.no("the pattern is not valid UTF-8");
        if (n > s.len - i.*) return m.no("the pattern is not valid UTF-8");
        const c = std.unicode.utf8Decode(s[i.*..][0..n]) catch return m.no("the pattern is not valid UTF-8");
        i.* += n;
        var one: Set = .{};
        try one.put(c, c);
        return one;
    }
    /// The sign, when there is just one.
    fn only(s: *const Set) ?u21 {
        if (s.n == 0) return if (@popCount(s.ascii) == 1) @ctz(s.ascii) else null;
        return if (s.ascii == 0 and s.n == 1 and s.wide[0][0] == s.wide[0][1]) s.wide[0][0] else null;
    }
    /// A \ and what belongs to it. `classes` is there inside of [].
    fn escape(m: *Maker, p: []const u8, i: *usize, classes: ?*bool) Error!Set {
        i.* += 1;
        if (i.* >= p.len) return m.no("the pattern ends in a \"\\\"");
        const c = p[i.*];
        i.* += 1;
        const set: ?u128 = switch (c) {
            'd' => numerals,
            'D' => ~numerals,
            'w' => letters,
            'W' => ~letters,
            's' => spaces,
            'S' => ~spaces,
            else => null,
        };
        if (set) |x| {
            if (classes) |to| to.* = true;
            var out: Set = .{ .ascii = x };
            if (m.wary) try out.put(0x80, last_sign);
            return out;
        }
        const sign: u21 = switch (c) {
            't' => 9,
            'n' => 10,
            'v' => 11,
            'f' => 12,
            'r' => 13,
            '0' => 0,
            'x' => try m.hex(p, i, 2),
            'u' => blk: {
                if (i.* < p.len and p[i.*] == '{') {
                    const end = std.mem.findScalarPos(u8, p, i.*, '}') orelse return m.no("a number in the pattern is not closed");
                    const v = std.fmt.parseInt(u21, p[i.* + 1 .. end], 16) catch return m.no("a number in the pattern can not be read");
                    i.* = end + 1;
                    break :blk v;
                }
                const v = try m.hex(p, i, 4);
                if (v < 0xd800 or v > 0xdbff) break :blk v;
                if (!std.mem.startsWith(u8, p[i.*..], "\\u")) return m.no("the pattern has half of a sign");
                i.* += 2;
                const w = try m.hex(p, i, 4);
                if (w < 0xdc00 or w > 0xdfff) return m.no("the pattern has half of a sign");
                break :blk 0x10000 + ((v - 0xd800) << 10) + (w - 0xdc00);
            },
            'b' => if (classes != null) 8 else return m.no("\"\\b\" in a pattern is not done here"),
            '1'...'9' => return m.no("a pattern can not ask for the same text again (\"\\1\")"),
            'p', 'P' => return m.no("a pattern can not name signs by their Unicode property (\"\\p\")"),
            'a', 'c', 'e', 'g'...'m', 'o', 'q', 'y', 'z', 'A'...'C', 'E'...'O', 'Q', 'R', 'T'...'V', 'X'...'Z' => return m.no("a letter after a \"\\\" in the pattern means nothing here"),
            0x80...0xff => return m.no("the pattern has a \"\\\" before a sign that needs none"),
            else => c,
        };
        if (sign > last_sign or (sign >= 0xd800 and sign <= 0xdfff)) return m.no("the pattern has a sign that is none");
        var one: Set = .{};
        try one.put(sign, sign);
        return one;
    }
    fn hex(m: *Maker, p: []const u8, i: *usize, n: usize) Error!u21 {
        if (n > p.len - i.*) return m.no("a number in the pattern can not be read");
        defer i.* += n;
        return std.fmt.parseInt(u21, p[i.*..][0..n], 16) catch return m.no("a number in the pattern can not be read");
    }

    // ── From steps to a table ───────────────────────────────────────────

    /// Signs that no set tells apart share a column.
    fn sort(m: *Maker) Error!void {
        const t = &m.table;
        t.* = .{};
        var first: [64]u21 = undefined;
        for (&t.ascii, 0..) |*to, c| to.* = try m.columnFor(&first, @intCast(c));
        // Where a set begins or ends beyond ASCII.
        t.from[0] = 0x80;
        t.pieces = 1;
        for (m.sets[0..m.set_count]) |*s| for (s.wide[0..s.n]) |w| for ([2]u32{ w[0], @as(u32, w[1]) + 1 }) |edge| {
            if (edge > last_sign) continue;
            const c: u21 = @intCast(edge);
            if (std.mem.findScalar(u21, t.from[0..t.pieces], c) != null) continue;
            if (t.pieces == t.from.len) return error.TooLarge;
            t.from[t.pieces] = c;
            t.pieces += 1;
        };
        std.mem.sort(u21, t.from[0..t.pieces], {}, std.sort.asc(u21));
        for (t.from[0..t.pieces], t.column[0..t.pieces]) |c, *to| to.* = try m.columnFor(&first, c);
        for (m.sets[0..m.set_count], m.reads[0..m.set_count]) |*s, *to| {
            to.* = 0;
            for (first[0..t.columns], 0..) |c, i| if (s.has(c)) {
                to.* |= @as(u64, 1) << @intCast(i);
            };
        }
    }
    fn columnFor(m: *Maker, first: *[64]u21, c: u21) Error!u8 {
        const t = &m.table;
        for (first[0..t.columns], 0..) |other, i| {
            for (m.sets[0..m.set_count]) |*s| {
                if (s.has(c) != s.has(other)) break;
            } else return @intCast(i);
        }
        if (t.columns == first.len) return error.TooLarge;
        first[t.columns] = c;
        t.columns += 1;
        return t.columns - 1;
    }

    /// `from` and all that can be reached from it without a sign. `ending`:
    /// also what only is there at the end of a text.
    fn reach(m: *Maker, set: *Bits, from: u16, starting: bool, ending: bool) void {
        var n: usize = 1;
        m.stack[0] = from;
        while (n > 0) {
            n -= 1;
            const i = m.stack[n];
            const bit = @as(u64, 1) << @intCast(i % 64);
            if (set[i / 64] & bit != 0) continue;
            set[i / 64] |= bit;
            const s = &m.steps[i];
            switch (s.kind) {
                .sign, .fits => {},
                .split => {
                    m.stack[n] = s.a;
                    m.stack[n + 1] = s.b;
                    n += 2;
                },
                .start => if (starting) {
                    m.stack[n] = s.a;
                    n += 1;
                },
                .finish => if (ending) {
                    m.stack[n] = s.a;
                    n += 1;
                },
            }
        }
    }
    /// A bit for each part that a text which ends here fits.
    fn ends(m: *Maker, set: *const Bits, starting: bool) u16 {
        var all = set.*;
        for (set, 0..) |word, k| {
            var left = word;
            while (left != 0) : (left &= left - 1) {
                const i = 64 * k + @ctz(left);
                if (m.steps[i].kind == .finish) m.reach(&all, m.steps[i].a, starting, true);
            }
        }
        var out: u16 = 0;
        for (m.parts[0..m.part_count], 0..) |p, k| for (p.from..p.to) |i| {
            if (m.steps[i].kind == .fits and (all[i / 64] >> @intCast(i % 64)) & 1 != 0) out |= @as(u16, 1) << @intCast(k);
        };
        return out;
    }
    fn alive(set: *const Bits, p: *const Part) bool {
        return for (p.from..p.to) |i| {
            if ((set[i / 64] >> @intCast(i % 64)) & 1 != 0) break true;
        } else false;
    }
    /// The state for `set`, new or known; `dead` when no text can fit any more.
    fn stateFor(m: *Maker, set: *const Bits, all: bool) Error!u16 {
        if (all) for (m.parts[0..m.part_count]) |*p| if (!p.not and !alive(set, p)) return dead;
        const t = &m.table;
        var at: usize = @truncate(std.hash.Wyhash.hash(1, std.mem.sliceAsBytes(set)));
        at %= m.places.len;
        while (m.places[at] != dead) : (at = (at + 1) % m.places.len) if (std.mem.eql(u64, &m.held[m.places[at]], set)) return m.places[at];
        if (t.states == most_states or (@as(usize, t.states) + 1) * t.columns > m.rows.len) return error.TooLarge;
        m.places[at] = t.states;
        m.held[t.states] = set.*;
        t.states += 1;
        return t.states - 1;
    }
    /// `all`: a text fits all parts (and none of those that it must not fit),
    /// and what can not come to that is left out. Else each state only says
    /// which parts fit, and every text can be read.
    pub fn build(m: *Maker, all: bool) Error!void {
        if (all) {
            for (m.parts[0..m.part_count]) |p| {
                if (!p.not) break;
            } else try m.addLengths(0, null);
        }
        try m.sort();
        const t = &m.table;
        @memset(&m.places, dead);
        var set: Bits = @splat(0);
        for (m.parts[0..m.part_count]) |p| m.reach(&set, p.first, true, false);
        // The first state is no other one: only there is a ^ right.
        t.states = 1;
        m.held[0] = set;
        var n: usize = 0;
        while (n < t.states) : (n += 1) {
            const fit = m.ends(&m.held[n], n == 0);
            m.marks[n] = .{};
            if (all) {
                m.marks[n].tag = for (m.parts[0..m.part_count], 0..) |p, k| {
                    if (((fit >> @intCast(k)) & 1 != 0) == p.not) break 0;
                } else 1;
            } else m.marks[n].tag = @truncate(fit);
            for (0..t.columns) |column| {
                set = @splat(0);
                for (m.held[n], 0..) |word, k| {
                    var left = word;
                    while (left != 0) : (left &= left - 1) {
                        const s = &m.steps[64 * k + @ctz(left)];
                        if (s.kind == .sign and (m.reads[s.set] >> @intCast(column)) & 1 != 0) m.reach(&set, s.a, false, false);
                    }
                }
                m.rows[n * t.columns + column] = try m.stateFor(&set, all);
            }
        }
        // What a text may end with: a tag for all parts, or any.
        var good: [256]bool = @splat(true);
        good[0] = !all;
        try measure(t, m.rows[0 .. @as(usize, t.states) * t.columns], m.marks[0..t.states], &good);
    }
    /// The table that was built takes the whole text.
    pub fn takes(m: *const Maker, text: []const u8) bool {
        const t = &m.table;
        var state: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const n = std.unicode.utf8ByteSequenceLength(text[i]) catch return false;
            if (n > text.len - i) return false;
            const c = std.unicode.utf8Decode(text[i..][0..n]) catch return false;
            const to = m.rows[state * t.columns + t.columnOf(c)];
            if (to == dead) return false;
            state = to;
            i += n;
        }
        return m.marks[state].tag != 0;
    }
    /// Between its nearest and its farthest end some state has a length with
    /// which no text ends: "(ab)*".
    pub fn gaps(m: *Maker) bool {
        const t = &m.table;
        const sets = m.lengths[0..t.states];
        for (sets, m.marks[0..t.states]) |*s, x| s.* = .{@intFromBool(x.tag != 0)} ++ @as([7]u64, @splat(0));
        var more = true;
        while (more) {
            more = false;
            var n = sets.len;
            while (n > 0) {
                n -= 1;
                for (m.rows[n * t.columns ..][0..t.columns]) |to| {
                    if (to == dead) continue;
                    var carry: u64 = 0;
                    const behind = sets[to];
                    for (&sets[n], behind) |*w, x| {
                        const with = w.* | (x << 1) | carry;
                        carry = x >> 63;
                        if (with != w.*) more = true;
                        w.* = with;
                    }
                }
            }
        }
        for (sets, m.marks[0..t.states]) |*s, x| if (x.least != dead) {
            for (x.least..@as(usize, @min(511, x.most)) + 1) |n| if ((s[n / 64] >> @intCast(n % 64)) & 1 == 0) return true;
        };
        return false;
    }
    /// Moves the table to where it is used.
    pub fn keep(m: *Maker, s: *Store, key: u64) Error!u16 {
        const t = &m.table;
        const n = @as(usize, t.states) * t.columns;
        if (s.table_count == s.tables.len or n > s.rows.len - s.row_count or t.states > s.marks.len - s.mark_count) return error.TooLarge;
        t.rows = @intCast(s.row_count);
        t.marks = @intCast(s.mark_count);
        @memcpy(s.rows[s.row_count..][0..n], m.rows[0..n]);
        @memcpy(s.marks[s.mark_count..][0..t.states], m.marks[0..t.states]);
        s.row_count += n;
        s.mark_count += t.states;
        s.tables[s.table_count] = t.*;
        s.keys[s.table_count] = key;
        s.table_count += 1;
        return @intCast(s.table_count - 1);
    }
};

/// How far it is to an end from each state; those without one are dead.
fn measure(t: *const Table, rows: []u16, marks: []Mark, good: *const [256]bool) Error!void {
    for (marks) |*x| x.least = if (good[x.tag]) 0 else dead;
    var more = true;
    while (more) {
        more = false;
        // Most states lead to later ones: from the back it takes few rounds.
        var n = marks.len;
        while (n > 0) {
            n -= 1;
            for (rows[n * t.columns ..][0..t.columns]) |to| {
                if (to == dead or marks[to].least == dead or marks[to].least + 1 >= marks[n].least) continue;
                marks[n].least = marks[to].least + 1;
                more = true;
            }
        }
    }
    if (marks[0].least == dead) return error.Nothing;
    for (rows) |*to| if (to.* != dead and marks[to.*].least == dead) {
        to.* = dead;
    };
    // The farthest end: known once it is known of all that follow.
    for (marks) |*x| x.most = endless;
    more = true;
    while (more) {
        more = false;
        var n = marks.len;
        while (n > 0) {
            n -= 1;
            if (marks[n].most != endless or marks[n].least == dead) continue;
            var far: u16 = 0;
            for (rows[n * t.columns ..][0..t.columns]) |to| {
                if (to == dead) continue;
                if (marks[to].most == endless) break;
                far = @max(far, marks[to].most + 1);
            } else {
                marks[n].most = far;
                more = more or far != endless;
            }
        }
    }
}

/// The formats of JSON Schema that say what a text looks like; null for one
/// that is only a remark. A pattern may be stricter than the standard, never
/// looser: RFC 3339 for days and times (section 5.6; with the right number of
/// days in each month) and durations (appendix A), RFC 5321 for addresses of
/// mail in their usual form, RFC 1123 for hosts, RFC 4291 for IPv6, RFC 3986
/// for URIs, RFC 9562 for UUIDs, RFC 6901 for pointers.
pub fn ofFormat(name: []const u8) ?[]const u8 {
    const month = "(?:(?:0[13578]|1[02])-(?:0[1-9]|[12]\\d|3[01])|(?:0[469]|11)-(?:0[1-9]|[12]\\d|30)|02-(?:0[1-9]|1\\d|2[0-8]))";
    const leap = "(?:\\d\\d(?:0[48]|[2468][048]|[13579][26])|(?:[02468][048]|[13579][26])00)-02-29";
    const date = "(?:\\d{4}-" ++ month ++ "|" ++ leap ++ ")";
    const time = "(?:[01]\\d|2[0-3]):[0-5]\\d:[0-5]\\d(?:\\.\\d{1,9})?(?:Z|[+-](?:[01]\\d|2[0-3]):[0-5]\\d)";
    const label = "[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?";
    const byte = "(?:25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)";
    const four = byte ++ "(?:\\." ++ byte ++ "){3}";
    const h = "[0-9A-Fa-f]{1,4}";
    const six = "(?:(?:" ++ h ++ ":){7}" ++ h ++ "|(?:" ++ h ++ ":){1,7}:|(?:" ++ h ++ ":){1,6}:" ++ h ++ "|(?:" ++ h ++ ":){1,5}(?::" ++ h ++ "){1,2}|(?:" ++ h ++ ":){1,4}(?::" ++ h ++ "){1,3}|(?:" ++ h ++ ":){1,3}(?::" ++ h ++ "){1,4}|(?:" ++ h ++ ":){1,2}(?::" ++ h ++ "){1,5}|" ++ h ++ ":(?::" ++ h ++ "){1,6}|:(?:(?::" ++ h ++ "){1,7}|:)|::(?:[Ff]{4}:)?" ++ four ++ ")";
    const plain = "[A-Za-z0-9._~!$&'()*+,;=:@/?-]";
    const coded = "%[0-9A-Fa-f]{2}";
    const known = [_]struct { []const u8, []const u8 }{
        .{ "date", "^" ++ date ++ "$" },
        .{ "time", "^" ++ time ++ "$" },
        .{ "date-time", "^" ++ date ++ "T" ++ time ++ "$" },
        // Weeks alone, or days and larger, or the parts of a day after a T.
        .{ "duration", "^P(?:\\d+W|" ++ days ++ "(?:T" ++ hours ++ ")?|T" ++ hours ++ ")$" },
        .{ "email", "^[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\\.[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+)*@" ++ label ++ "(?:\\." ++ label ++ ")+$" },
        .{ "hostname", "^" ++ label ++ "(?:\\." ++ label ++ ")*$" },
        .{ "ipv4", "^" ++ four ++ "$" },
        .{ "ipv6", "^" ++ six ++ "$" },
        .{ "uri", "^[A-Za-z][A-Za-z0-9+.-]*:(?:" ++ plain ++ "|" ++ coded ++ ")+(?:#(?:" ++ plain ++ "|" ++ coded ++ ")*)?$" },
        .{ "uri-reference", "^(?:(?:[A-Za-z][A-Za-z0-9+.-]*:|[A-Za-z0-9._~/-])(?:" ++ plain ++ "|" ++ coded ++ ")*)?(?:#(?:" ++ plain ++ "|" ++ coded ++ ")*)?$" },
        .{ "uuid", "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$" },
        .{ "json-pointer", "^(?:/(?:[^~/]|~[01])*)*$" },
        .{ "byte", "^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$" },
    };
    const same = [_][2][]const u8{ .{ "url", "uri" }, .{ "iri", "uri" }, .{ "iri-reference", "uri-reference" }, .{ "idn-email", "email" }, .{ "idn-hostname", "hostname" }, .{ "datetime", "date-time" }, .{ "base64", "byte" } };
    const asked = for (same) |x| {
        if (std.mem.eql(u8, x[0], name)) break x[1];
    } else name;
    for (known) |x| if (std.mem.eql(u8, x[0], asked)) return x[1];
    return null;
}
const days = "(?:\\d+Y(?:\\d+M(?:\\d+D)?)?|\\d+M(?:\\d+D)?|\\d+D)";
const hours = "(?:\\d+H(?:\\d+M(?:\\d+S)?)?|\\d+M(?:\\d+S)?|\\d+S)";

const Tests = struct {
    var maker: Maker = .{};
    var store: Store = .{};

    fn table(p: []const u8) !u16 {
        maker.reset();
        store.reset();
        maker.add(p, false) catch |e| {
            std.debug.print("{s}: {s}\n", .{ p, maker.why });
            return e;
        };
        try maker.build(true);
        return maker.keep(&store, 0);
    }
    fn fits(t: u16, text: []const u8) bool {
        const s = store.after(t, text);
        return s != dead and store.tables[t].mark(&store, s).tag != 0;
    }
};

test "patterns: what fits and what does not" {
    const T = Tests;
    const cases = .{
        .{ "^(a|b)$", .{ "a", "b" }, .{ "", "ab", "c" } },
        .{ "^(cat|dog|bird)s?$", .{ "cat", "cats", "birds" }, .{ "ca", "catss", "cow" } },
        .{ "^(?:ab)*$", .{ "", "ab", "abab" }, .{ "a", "aba" } },
        .{ "^$", .{""}, .{ "a", " " } },
        .{ "a|^b$", .{ "xax", "b", "a" }, .{ "xb", "bb", "" } },
        .{ "cat", .{ "cat", "a cat!", "\u{e9}cat" }, .{ "ca", "" } },
        .{ "^(?=.*[A-Z])(?=.*\\d)(?!.*\\s).{4,}$", .{ "abC1", "1234X" }, .{ "abc1", "AB1", "aB1 x" } },
        .{ "^[\\u00e4\u{f6}\u{fc}a-z]+$", .{ "\u{e4}pfel", "m\u{fc}ll" }, .{ "\u{c4}pfel", "caf\u{e9}" } },
        .{ "^\\x41\\u{1f600}\\ud83d\\ude00$", .{"A\u{1f600}\u{1f600}"}, .{"A\u{1f600}"} },
        .{ "^(?<year>\\d{4})(?:-(0[1-9]|1[0-2]))?$", .{ "2026", "2026-12" }, .{ "2026-13", "2026-" } },
        .{ "^[^\\]\\-a]+?$", .{ "bc", "\u{4f60}" }, .{ "a", "]", "-" } },
        .{ "^((a{2}|b){2,3}c)+$", .{ "aabc", "bbcaaaaaac" }, .{ "aac", "bbbbc" } },
        .{ "^a$|^b$|c", .{ "a", "b", "xcx" }, .{ "ab", "ba" } },
        .{ "^(?!.*\\s)a", .{"ab"}, .{ "a b", "a\u{a0}b", "b" } },
        .{ "^.\\.$", .{ "a.", "\u{1f600}." }, .{ "\n.", "ab", "\u{2028}." } },
    };
    inline for (cases) |c| {
        const t = try T.table(c[0]);
        inline for (c[1]) |good| if (!T.fits(t, good)) {
            std.debug.print("{s} should take {s}\n", .{ c[0], good });
            return error.NotTaken;
        };
        inline for (c[2]) |bad| if (T.fits(t, bad)) {
            std.debug.print("{s} should not take {s}\n", .{ c[0], bad });
            return error.Taken;
        };
    }
}

test "formats: what fits and what does not" {
    const T = Tests;
    const cases = .{
        .{ "date", .{ "2026-12-28", "2024-02-29", "2000-02-29" }, .{ "2026-02-29", "1900-02-29", "2026-04-31", "2026-13-01", "26-01-01" } },
        .{ "time", .{ "23:59:59Z", "07:00:00.5+02:00" }, .{ "24:00:00Z", "07:00Z", "07:00:00" } },
        .{ "date-time", .{"2026-12-28T10:20:30Z"}, .{ "2026-12-28 10:20:30Z", "2026-12-28" } },
        .{ "duration", .{ "P3D", "PT5M", "P1Y2M3DT4H5M6S", "P2W" }, .{ "P", "PT", "P1D2Y", "3D", "P1YT" } },
        .{ "email", .{ "a.b@x.org", "a+b@mail.x-y.de" }, .{ "a@b", "@x.org", "a..b@x.org", "a@-x.org", "a b@x.org" } },
        .{ "hostname", .{ "localhost", "a-b.x.org" }, .{ "-a.org", "a..b", "a_b" } },
        .{ "ipv4", .{ "0.0.0.0", "255.249.199.9" }, .{ "256.1.1.1", "1.1.1", "01.1.1.1" } },
        .{ "ipv6", .{ "::", "::1", "2001:db8::ff00:42:8329", "1:2:3:4:5:6:7:8", "1::", "::ffff:1.2.3.4", "fe80::1:2" }, .{ ":", "1:2", "1:::2", "12345::", "1:2:3:4:5:6:7:8:9", "1::2::3" } },
        .{ "uri", .{ "https://x.org/a?b=c#d", "mailto:a@x.org", "urn:x%20y" }, .{ "x.org", "https://x y", "a:%2", ":a", "a:b#c#d" } },
        .{ "uuid", .{"01234567-89ab-cdef-0123-456789abcdef"}, .{"0123456789abcdef0123456789abcdef"} },
        .{ "json-pointer", .{ "", "/a/b", "/~0~1" }, .{ "a", "/~2" } },
        .{ "byte", .{ "", "TWFu", "TWE=", "TQ==" }, .{ "T", "TWE", "TQ=" } },
    };
    inline for (cases) |c| {
        const t = try T.table(ofFormat(c[0]).?);
        inline for (c[1]) |good| if (!T.fits(t, good)) {
            std.debug.print("{s} should take {s}\n", .{ c[0], good });
            return error.NotTaken;
        };
        inline for (c[2]) |bad| if (T.fits(t, bad)) {
            std.debug.print("{s} should not take {s}\n", .{ c[0], bad });
            return error.Taken;
        };
    }
    try std.testing.expectEqual(null, ofFormat("colour"));
}

test "patterns: several at once, lengths, and which of them fit" {
    const T = Tests;
    const m = &T.maker;
    const t = &T.store;
    m.reset();
    t.reset();
    try m.add("^[a-z]+$", false);
    try m.add("b", false);
    try m.add("^ab", true);
    var words: struct {
        i: usize = 0,
        pub fn next(w: *@This()) Error!?[]const u8 {
            const all = [_][]const u8{ "b", "cb\u{e9}", "xb" };
            if (w.i == all.len) return null;
            defer w.i += 1;
            return all[w.i];
        }
    } = .{};
    try m.addNone(&words);
    try m.build(true);
    const one = try m.keep(t, 1);
    for ([_][]const u8{ "bb", "cb", "bab" }) |s| try std.testing.expect(T.fits(one, s));
    for ([_][]const u8{ "b", "xb", "ab", "abb", "c", "Bb" }) |s| try std.testing.expect(!T.fits(one, s));
    try std.testing.expectEqual(1, t.known(1).? + 1);

    // No text fits both.
    m.reset();
    try m.add("^a+$", false);
    try m.add("^b+$", false);
    try std.testing.expectError(error.Nothing, m.build(true));

    // (ab)* has no text of three signs; with the lengths in it there is no
    // way that ends nowhere.
    m.reset();
    try m.add("^(ab)*$", false);
    try m.build(true);
    try std.testing.expect(m.gaps());
    m.reset();
    try m.add("^(ab)*$", false);
    try m.addLengths(3, 5);
    try m.build(true);
    try std.testing.expect(!m.gaps());
    const two = try m.keep(t, 2);
    try std.testing.expect(T.fits(two, "abab") and !T.fits(two, "ab") and !T.fits(two, "ababab"));
    try std.testing.expectEqual(4, t.tables[two].mark(t, 0).least);
    try std.testing.expectEqual(4, t.tables[two].mark(t, 0).most);

    m.reset();
    try m.add("^x-", false);
    try m.add("[0-9]$", false);
    try m.build(false);
    const names = try m.keep(t, 3);
    for ([_]struct { []const u8, u8 }{ .{ "x-a", 1 }, .{ "x-1", 3 }, .{ "a1", 2 }, .{ "a", 0 }, .{ "", 0 } }) |c|
        try std.testing.expectEqual(c[1], t.tables[names].mark(t, t.after(names, c[0])).tag);

    const r = m.row("^[a-z\\]]{2,900}$").?;
    try std.testing.expect(std.mem.eql(u8, r.sign, "[a-z\\]]") and r.least == 2 and r.most.? == 900);
    try std.testing.expectEqual(null, m.row("^a[a-z]{2,900}$"));
}

test "patterns that no table can do say why; broken ones are no crash" {
    const T = Tests;
    const m = &T.maker;
    for ([_]struct { []const u8, []const u8 }{
        .{ "(a)\\1", "same text" },
        .{ "\\bword\\b", "\\b" },
        .{ "a(?=b)", "ahead" },
        .{ "^(?<=b)", "back" },
        .{ "\\p{L}", "property" },
        .{ "a**", "nothing stands" },
        .{ "(a", "closed" },
        .{ "a)", "beginning" },
        .{ "[a", "closed" },
        .{ "[z-a]", "range" },
        .{ "a{3,2}", "wrong way" },
        .{ "a{x}", "read" },
        .{ "\\", "ends in" },
        .{ "\\u12", "read" },
        .{ "\\ud83dx", "half" },
    }) |c| {
        m.reset();
        try std.testing.expectError(error.Refused, m.add(c[0], false));
        if (std.mem.find(u8, m.why, c[1]) == null) {
            std.debug.print("{s}: {s}\n", .{ c[0], m.why });
            return error.WrongReason;
        }
    }
    m.reset();
    try std.testing.expectError(error.TooLarge, m.add("^(.{60}){60}$", false));
    // Signs of patterns in any order.
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    for (0..20_000) |_| {
        var b: [14]u8 = undefined;
        const s = b[0..r.uintLessThan(usize, b.len + 1)];
        for (s) |*c| c.* = "ab(|)[]^$*+?{}1,2\\d-.:=!<\xc3\xa9"[r.uintLessThan(usize, 28)];
        m.reset();
        m.add(s, r.boolean()) catch continue;
        m.build(r.boolean()) catch continue;
        T.store.reset();
        const t = m.keep(&T.store, 0) catch continue;
        _ = T.fits(t, "ab1");
    }
}
