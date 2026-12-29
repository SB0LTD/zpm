//! A small matcher for regular expressions, for `search_files`: does a line
//! hold what the pattern describes?
//!
//! zpm has two others. The one of the JavaScript engine goes back and tries
//! again, so a pattern from a model could keep it busy for years, and it
//! needs the engine's memory; the one of the SQL engine brings that engine's
//! types along. This one moves all places the pattern can be at along the
//! line together: the time is the pattern's length times the line's, and a
//! budget ends even that.
//!
//! It knows letters, `.`, `[a-z]`, `[^x]`, `\d \w \s \D \W \S \b \B`, `^`,
//! `$`, groups, `|`, `* + ? {2,5}`, `\t`, `\xHH`, `\uHHHH` and `(?i)` at the
//! start. What needs going back (`\1`, `(?=`) is refused with a reason.
//! Letters are Unicode; the classes and case are ASCII.
const std = @import("std");

pub const max_pattern = 1000;
const max_steps = 2000;

pub const Error = error{ BadRegex, NotSupported, TooLarge };

pub fn explain(err: Error) []const u8 {
    return switch (err) {
        error.BadRegex => "This is not a complete regular expression. Put \\ before a bracket, *, + or ? that is meant as a letter.",
        error.NotSupported => "This regular expression uses something this search does not know: only groups, |, classes, repeats, ^, $ and \\b.",
        error.TooLarge => "The regular expression is too large.",
    };
}

const Range = struct { from: u21, to: u21 };
const last: u21 = 0x10FFFF;
const digits = [_]Range{.{ .from = '0', .to = '9' }};
const word = [_]Range{ .{ .from = '0', .to = '9' }, .{ .from = 'A', .to = 'Z' }, .{ .from = '_', .to = '_' }, .{ .from = 'a', .to = 'z' } };
const space = [_]Range{ .{ .from = 9, .to = 13 }, .{ .from = ' ', .to = ' ' }, .{ .from = 0xA0, .to = 0xA0 }, .{ .from = 0x2028, .to = 0x2029 } };

/// All that a class does not hold; its ranges are in order.
fn others(comptime ranges: []const Range) [ranges.len + 1]Range {
    var out: [ranges.len + 1]Range = undefined;
    var from: u21 = 0;
    for (ranges, 0..) |r, i| {
        out[i] = .{ .from = from, .to = r.from - 1 };
        from = r.to + 1;
    }
    out[ranges.len] = .{ .from = from, .to = last };
    return out;
}
const no_digits = others(&digits);
const no_word = others(&word);
const no_space = others(&space);
fn class(letter: u8) ?[]const Range {
    return switch (letter) {
        'd' => &digits,
        'D' => &no_digits,
        'w' => &word,
        'W' => &no_word,
        's' => &space,
        'S' => &no_space,
        else => null,
    };
}

const Step = union(enum) {
    letter: u21,
    any,
    set: u16,
    split: [2]u16,
    jump: u16,
    begin,
    end,
    edge,
    no_edge,
    done,
};

/// Static storage, about 100 KB.
pub const Regex = struct {
    steps: [max_steps]Step = undefined,
    n: usize = 0,
    block: [max_steps]Step = undefined,
    ranges: [2000]Range = undefined,
    ranges_n: usize = 0,
    sets: [200]struct { at: u16, n: u16, not: bool } = undefined,
    sets_n: usize = 0,
    any_case: bool = false,
    pattern: []const u8 = "",
    at: usize = 0,

    /// Bytes a match can begin with; `anywhere`: also with none.
    first: [256]bool = undefined,
    anywhere: bool = false,

    lists: [2][max_steps]u16 = undefined,
    seen: [max_steps]u32 = undefined,
    turn: u32 = 0,
    stack: [2 * max_steps]u16 = undefined,
    hit: bool = false,

    /// `pattern` need not stay.
    pub fn compile(self: *Regex, pattern: []const u8, any_case: bool) Error!void {
        if (pattern.len > max_pattern) return error.TooLarge;
        if (!std.unicode.utf8ValidateSlice(pattern)) return error.BadRegex;
        self.n = 0;
        self.ranges_n = 0;
        self.sets_n = 0;
        self.any_case = any_case;
        self.pattern = pattern;
        self.at = 0;
        if (std.mem.startsWith(u8, pattern, "(?i)")) {
            self.any_case = true;
            self.at = 4;
        }
        try self.choice(0);
        if (self.at < pattern.len) return error.BadRegex;
        try self.add(.done);
        self.pattern = "";
        @memset(self.seen[0..self.n], 0);
        self.turn = 0;
        self.begins();
    }

    // ── From text to steps ──

    fn add(self: *Regex, step: Step) Error!void {
        if (self.n == max_steps - 1 and step != .done) return error.TooLarge;
        self.steps[self.n] = step;
        self.n += 1;
    }
    fn next(self: *const Regex) ?u8 {
        return if (self.at < self.pattern.len) self.pattern[self.at] else null;
    }
    /// Make room for one step at `from`; what is behind moves on by one.
    fn insert(self: *Regex, from: usize, step: Step) Error!void {
        try self.add(.any);
        var i = self.n - 1;
        while (i > from) : (i -= 1) self.steps[i] = moved(self.steps[i - 1], 1);
        self.steps[from] = step;
    }
    /// Steps only lead to places within their own piece.
    fn moved(step: Step, by: usize) Step {
        const d: u16 = @intCast(by);
        return switch (step) {
            .split => |s| .{ .split = .{ s[0] + d, s[1] + d } },
            .jump => |to| .{ .jump = to + d },
            else => step,
        };
    }

    fn choice(self: *Regex, depth: usize) Error!void {
        if (depth > 100) return error.TooLarge;
        // Ends of the choices, chained through their jumps until the end is
        // known. 0 ends the chain: a split comes before every jump.
        var chain: usize = 0;
        while (true) {
            const from = self.n;
            try self.sequence(depth);
            if (self.next() != '|') break;
            self.at += 1;
            try self.insert(from, .any);
            try self.add(.{ .jump = @intCast(chain) });
            chain = self.n - 1;
            self.steps[from] = .{ .split = .{ @intCast(from + 1), @intCast(self.n) } };
        }
        while (chain != 0) {
            const before = self.steps[chain].jump;
            self.steps[chain] = .{ .jump = @intCast(self.n) };
            chain = before;
        }
    }

    fn sequence(self: *Regex, depth: usize) Error!void {
        while (self.next()) |c| {
            if (c == '|' or c == ')') return;
            const from = self.n;
            try self.atom(depth);
            // `a**` is as good as `a*`; it can only make the steps more.
            while (self.next()) |q| {
                const times: [2]?usize = switch (q) {
                    '*' => .{ 0, null },
                    '+' => .{ 1, null },
                    '?' => .{ 0, 1 },
                    '{' => self.count() orelse break,
                    else => break,
                };
                if (q != '{') self.at += 1;
                // The shortest or the longest: the line fits all the same.
                if (self.next() == '?') self.at += 1;
                try self.repeat(from, times[0].?, times[1]);
            }
        }
    }

    /// `{2}`, `{2,}`, `{2,5}` or `{,5}`; anything else is a letter.
    fn count(self: *Regex) ?[2]?usize {
        const end = std.mem.findScalarPos(u8, self.pattern, self.at, '}') orelse return null;
        const body = self.pattern[self.at + 1 .. end];
        const comma = std.mem.findScalar(u8, body, ',');
        const low = number(body[0 .. comma orelse body.len]) orelse (if (comma == 0 and body.len > 1) 0 else return null);
        const high: ?usize = if (comma) |k| (if (k + 1 == body.len) null else number(body[k + 1 ..]) orelse return null) else low;
        self.at = end + 1;
        return .{ low, high };
    }
    fn number(text: []const u8) ?usize {
        if (text.len == 0) return null;
        for (text) |c| if (!std.ascii.isDigit(c)) return null;
        return std.fmt.parseInt(usize, text, 10) catch std.math.maxInt(u32);
    }

    /// The piece from `from` to the end, that many times.
    fn repeat(self: *Regex, from: usize, low: usize, high: ?usize) Error!void {
        const len = self.n - from;
        // Nothing, any number of times, is nothing.
        if (len == 0) return;
        if (high) |h| if (h < low) return error.BadRegex;
        if ((high orelse low) > max_steps) return error.TooLarge;
        @memcpy(self.block[0..len], self.steps[from..self.n]);
        self.n = from;
        for (0..low) |_| try self.again(from, len);
        if (high) |h| {
            const start = self.n;
            const end = start + (h - low) * (len + 1);
            if (end >= max_steps) return error.TooLarge;
            for (low..h) |_| {
                try self.add(.{ .split = .{ @intCast(self.n + 1), @intCast(end) } });
                try self.again(from, len);
            }
        } else if (low > 0) {
            try self.add(.{ .split = .{ @intCast(self.n - len), @intCast(self.n + 1) } });
        } else {
            try self.add(.{ .split = .{ @intCast(from + 1), @intCast(from + len + 2) } });
            try self.again(from, len);
            try self.add(.{ .jump = @intCast(from) });
        }
    }
    fn again(self: *Regex, from: usize, len: usize) Error!void {
        const by = self.n - from;
        if (self.n + len >= max_steps) return error.TooLarge;
        for (self.block[0..len]) |s| try self.add(moved(s, by));
    }

    fn atom(self: *Regex, depth: usize) Error!void {
        const c = self.next().?;
        switch (c) {
            '(' => {
                self.at += 1;
                if (self.next() == '?') {
                    if (!std.mem.startsWith(u8, self.pattern[self.at..], "?:")) return error.NotSupported;
                    self.at += 2;
                }
                try self.choice(depth + 1);
                if (self.next() != ')') return error.BadRegex;
                self.at += 1;
            },
            '[' => try self.set(),
            '.' => {
                self.at += 1;
                try self.add(.any);
            },
            '^' => {
                self.at += 1;
                try self.add(.begin);
            },
            '$' => {
                self.at += 1;
                try self.add(.end);
            },
            '*', '+', '?' => return error.BadRegex,
            '\\' => {
                const e = if (self.at + 1 < self.pattern.len) self.pattern[self.at + 1] else return error.BadRegex;
                if (class(e)) |ranges| {
                    self.at += 2;
                    const from = self.ranges_n;
                    for (ranges) |r| try self.range(r);
                    return self.close(from, false);
                }
                if (e == 'b' or e == 'B') {
                    self.at += 2;
                    return self.add(if (e == 'b') .edge else .no_edge);
                }
                try self.add(.{ .letter = self.fold(try self.escaped()) });
            },
            else => try self.add(.{ .letter = self.fold(self.plain()) }),
        }
    }
    fn plain(self: *Regex) u21 {
        // (the pattern was checked to be UTF-8)
        const n = std.unicode.utf8ByteSequenceLength(self.pattern[self.at]) catch unreachable;
        defer self.at += n;
        return std.unicode.utf8Decode(self.pattern[self.at..][0..n]) catch unreachable;
    }
    fn escaped(self: *Regex) Error!u21 {
        self.at += 1;
        const c = self.next() orelse return error.BadRegex;
        const hex: usize = switch (c) {
            'x' => 2,
            'u' => 4,
            else => 0,
        };
        if (hex > 0) {
            if (self.at + 1 + hex > self.pattern.len) return error.BadRegex;
            const v = std.fmt.parseInt(u21, self.pattern[self.at + 1 ..][0..hex], 16) catch return error.BadRegex;
            self.at += 1 + hex;
            return v;
        }
        // Letters and digits that mean something elsewhere: \1, \k, \p.
        if (std.ascii.isAlphanumeric(c)) {
            const v: u21 = switch (c) {
                't' => '\t',
                'n' => '\n',
                'r' => '\r',
                'f' => 12,
                'v' => 11,
                '0' => 0,
                else => return error.NotSupported,
            };
            self.at += 1;
            return v;
        }
        return self.plain();
    }
    fn set(self: *Regex) Error!void {
        self.at += 1;
        const not = self.next() == '^';
        if (not) self.at += 1;
        const from = self.ranges_n;
        var start = true;
        while (true) : (start = false) {
            const c = self.next() orelse return error.BadRegex;
            // A ] right at the start is a letter, as in grep.
            if (c == ']' and !start) break;
            if (c == '\\' and self.at + 1 < self.pattern.len) if (class(self.pattern[self.at + 1])) |ranges| {
                self.at += 2;
                for (ranges) |r| try self.range(r);
                continue;
            };
            const low = try self.member();
            const rest = self.pattern[self.at..];
            if (rest.len > 1 and rest[0] == '-' and rest[1] != ']') {
                self.at += 1;
                // [\w-x]: the class ended; [a-\w] has no end.
                if (self.next() == '\\' and self.at + 1 < self.pattern.len and class(self.pattern[self.at + 1]) != null) return error.BadRegex;
                const high = try self.member();
                if (high < low) return error.BadRegex;
                try self.range(.{ .from = low, .to = high });
            } else try self.range(.{ .from = low, .to = low });
        }
        self.at += 1;
        try self.close(from, not);
    }
    fn member(self: *Regex) Error!u21 {
        if ((self.next() orelse return error.BadRegex) != '\\') return self.plain();
        if (self.at + 1 < self.pattern.len and self.pattern[self.at + 1] == 'b') {
            self.at += 2;
            return 8;
        }
        return self.escaped();
    }
    fn range(self: *Regex, r: Range) Error!void {
        if (self.ranges_n == self.ranges.len) return error.TooLarge;
        self.ranges[self.ranges_n] = r;
        self.ranges_n += 1;
    }
    fn close(self: *Regex, from: usize, not: bool) Error!void {
        if (self.sets_n == self.sets.len) return error.TooLarge;
        self.sets[self.sets_n] = .{ .at = @intCast(from), .n = @intCast(self.ranges_n - from), .not = not };
        self.sets_n += 1;
        try self.add(.{ .set = @intCast(self.sets_n - 1) });
    }

    fn fold(self: *const Regex, c: u21) u21 {
        return if (self.any_case and c < 128) std.ascii.toLower(@intCast(c)) else c;
    }

    // ── Along a line ──

    fn holds(self: *const Regex, index: u16, c: u21) bool {
        const s = self.sets[index];
        var found = false;
        for (self.ranges[s.at..][0..s.n]) |r| {
            if (c >= r.from and c <= r.to) found = true;
            if (self.any_case and c < 128) {
                const low = std.ascii.toLower(@intCast(c));
                const high = std.ascii.toUpper(@intCast(c));
                if ((low >= r.from and low <= r.to) or (high >= r.from and high <= r.to)) found = true;
            }
        }
        return found != s.not;
    }
    fn takes(self: *const Regex, step: Step, c: u21) bool {
        return switch (step) {
            .letter => |l| l == self.fold(c),
            .any => true,
            .set => |i| self.holds(i, c),
            else => false,
        };
    }

    /// Which bytes a match can begin with, so that most of a file is passed
    /// over at once.
    fn begins(self: *Regex) void {
        self.first = @splat(false);
        self.anywhere = false;
        var n: usize = 1;
        self.stack[0] = 0;
        self.turn += 1;
        self.seen[0] = self.turn;
        while (n > 0) {
            n -= 1;
            const at = self.stack[n];
            var to: [2]u16 = .{ at + 1, at + 1 };
            switch (self.steps[at]) {
                .done => {
                    self.anywhere = true;
                    continue;
                },
                .split => |s| to = s,
                .jump => |t| to = .{ t, t },
                // Here they may hold.
                .begin, .end, .edge, .no_edge => {},
                .letter, .any, .set => {
                    const step = self.steps[at];
                    for (0..128) |c| {
                        if (self.takes(step, @intCast(c))) self.first[c] = true;
                    }
                    if (step == .letter) {
                        if (step.letter >= 128) {
                            var bytes: [4]u8 = undefined;
                            const len = std.unicode.utf8Encode(step.letter, &bytes) catch 0;
                            if (len > 0) self.first[bytes[0]] = true;
                        }
                    } else @memset(self.first[128..], true);
                    continue;
                },
            }
            for (to) |t| if (self.seen[t] != self.turn) {
                self.seen[t] = self.turn;
                self.stack[n] = t;
                n += 1;
            };
        }
    }

    fn isWord(line: []const u8, at: usize) bool {
        return at < line.len and (std.ascii.isAlphanumeric(line[at]) or line[at] == '_');
    }
    /// Put a place on a list, or those it leads to without a letter.
    fn reach(self: *Regex, list: *[max_steps]u16, n_: usize, step: usize, line: []const u8, at: usize) usize {
        var n = n_;
        if (self.seen[step] == self.turn) return n;
        self.seen[step] = self.turn;
        self.stack[0] = @intCast(step);
        var open: usize = 1;
        while (open > 0) {
            open -= 1;
            const s = self.stack[open];
            const edge = (at > 0 and isWord(line, at - 1)) != isWord(line, at);
            var to: [2]u16 = .{ s + 1, s + 1 };
            switch (self.steps[s]) {
                .done => {
                    self.hit = true;
                    continue;
                },
                .split => |t| to = t,
                .jump => |t| to = .{ t, t },
                .begin => if (at != 0) continue,
                .end => if (at != line.len) continue,
                .edge => if (!edge) continue,
                .no_edge => if (edge) continue,
                .letter, .any, .set => {
                    list[n] = s;
                    n += 1;
                    continue;
                },
            }
            for (to) |t| if (self.seen[t] != self.turn) {
                self.seen[t] = self.turn;
                self.stack[open] = t;
                open += 1;
            };
        }
        return n;
    }
    fn nextTurn(self: *Regex) void {
        if (self.turn == std.math.maxInt(u32)) {
            @memset(self.seen[0..self.n], 0);
            self.turn = 0;
        }
        self.turn += 1;
    }

    /// The line, without its end, holds a match. `budget` is steps of work
    /// and is used up; it is meant for a whole file.
    pub fn matches(self: *Regex, line: []const u8, budget: *u64) error{TooMuch}!bool {
        var now: usize = 0;
        var n: usize = 0;
        var at: usize = 0;
        self.hit = false;
        self.nextTurn();
        while (true) {
            if (n == 0 and !self.anywhere) {
                const from = at;
                while (at < line.len and !self.first[line[at]]) at += 1;
                if (at == line.len) return false;
                if (at != from) self.nextTurn();
            }
            n = self.reach(&self.lists[now], n, 0, line, at);
            if (self.hit) return true;
            if (at == line.len) return false;
            if (budget.* < n + 1) return error.TooMuch;
            budget.* -= n + 1;
            const len = @min(std.unicode.utf8ByteSequenceLength(line[at]) catch 1, line.len - at);
            const c = std.unicode.utf8Decode(line[at..][0..len]) catch line[at];
            at += len;
            self.nextTurn();
            var m: usize = 0;
            for (self.lists[now][0..n]) |s| if (self.takes(self.steps[s], c)) {
                m = self.reach(&self.lists[1 - now], m, s + 1, line, at);
            };
            if (self.hit) return true;
            now = 1 - now;
            n = m;
        }
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
const T = struct {
    var r: Regex = .{};
    fn has(pattern: []const u8, line: []const u8) !bool {
        try r.compile(pattern, false);
        var budget: u64 = 100_000_000;
        return r.matches(line, &budget);
    }
    fn yes(pattern: []const u8, line: []const u8) !void {
        if (!try has(pattern, line)) {
            std.debug.print("{s} should be in {s}\n", .{ pattern, line });
            return error.TestUnexpectedResult;
        }
    }
    fn no(pattern: []const u8, line: []const u8) !void {
        if (try has(pattern, line)) {
            std.debug.print("{s} should not be in {s}\n", .{ pattern, line });
            return error.TestUnexpectedResult;
        }
    }
};

test "regex: letters, classes and places" {
    try T.yes("bc", "abcd");
    try T.no("bc", "abdc");
    try T.yes("a.c", "xa\u{e4}cx");
    try T.no("a.c", "ac");
    try T.yes("^fn ", "fn main");
    try T.no("^fn ", " fn main");
    try T.yes("end$", "the end");
    try T.no("end$", "ended");
    try T.yes("^$", "");
    try T.no("^$", "x");
    try T.yes("\\d+", "a12");
    try T.no("\\d", "abc");
    try T.yes("^\\S+\\s\\S+$", "one two");
    try T.yes("\\bfoo\\b", "a foo.");
    try T.no("\\bfoo\\b", "afoo food");
    try T.yes("\\Bfoo", "afoo");
    try T.yes("[a-c]x", "bx");
    try T.no("[^a-c]x", "bx");
    try T.yes("[\\w-]+@", "a-b@");
    try T.yes("[]]", "]");
    try T.yes("[\\]x]", "]");
    try T.yes("[a-]", "-");
    try T.yes("\\W", "a b");
    try T.no("\\W", "a_b");
    try T.yes("\u{e4}[\u{e4}-\u{fc}]", "x\u{e4}\u{f6}");
    try T.yes("\\x41\\u0042", "AB");
    try T.yes("a\\.b\\(\\)", "a.b()");
    try T.yes("a{b", "a{b");
    try T.yes("{}", "{}");
    try T.yes("", "anything");
}

test "regex: groups, choices and repeats" {
    try T.yes("^(cat|dog)s?$", "dogs");
    try T.no("^(cat|dog)s?$", "cows");
    try T.yes("^(a|b|c|d)$", "c");
    try T.yes("^(?:ab)+$", "ababab");
    try T.no("^(?:ab)+$", "ababa");
    try T.yes("^a{2,3}$", "aaa");
    try T.no("^a{2,3}$", "aaaa");
    try T.no("^a{2,3}$", "a");
    try T.yes("^a{3}$", "aaa");
    try T.yes("^a{2,}$", "aaaaaa");
    try T.no("^a{2,}$", "a");
    try T.yes("^a{,2}b$", "aab");
    try T.no("^a{,2}b$", "aaab");
    try T.yes("^a{0}b$", "b");
    try T.yes("^(a|bc){2}$", "abc");
    try T.no("^(a|bc){2}$", "abcbc");
    try T.yes("^(x(a|b)*y)+$", "xabyxy");
    try T.yes("^((a|b)?c){2,4}$", "acbcc");
    try T.no("^((a|b)?c){2,4}$", "ac");
    try T.yes("a.*?b", "a--b");
    try T.yes("^(|x)y$", "y");
    try T.yes("^(a*)*$", "aaa");
    try T.yes("one|two|", "");
}

test "regex: any case" {
    try T.yes("(?i)Hello", "say HELLO");
    try T.no("Hello", "say HELLO");
    try T.r.compile("[a-f]+Z", true);
    var budget: u64 = 1000;
    try testing.expect(try T.r.matches("--DEz", &budget));
}

test "regex: what is wrong or unknown is said" {
    for ([_][]const u8{ "(", "a)", "(a", "[a", "*a", "a|*", "\\", "[b-a]", "a{3,2}", "\\x4" }) |p| try testing.expectError(error.BadRegex, T.r.compile(p, false));
    for ([_][]const u8{ "(a)\\1", "a(?=b)", "(?<n>a)", "\\p{L}" }) |p| try testing.expectError(error.NotSupported, T.r.compile(p, false));
    for ([_][]const u8{ "a{1999}b{1999}", "((a{50}){50}){50}", "(" ** 200, "a{99999999999999999999}" }) |p| try testing.expectError(error.TooLarge, T.r.compile(p, false));
    // It still works after a refusal.
    try T.yes("ok", "ok");
}

test "regex: a hostile pattern takes no time" {
    try T.no("^(a+)+$", "a" ** 5000 ++ "b");
    try T.no("(a|aa)+$", "a" ** 5000 ++ "b");
    try T.no("(a?){60}a{60}$", "a" ** 59 ++ "b");
    try T.r.compile("(x+x+)+y", false);
    var budget: u64 = 100;
    try testing.expectError(error.TooMuch, T.r.matches("x" ** 1000, &budget));
}
