//! What an answer is worth, by rules that need no code from the user.
const std = @import("std");
const unicode = @import("unicode");
const js = @import("js");

pub const Kind = enum {
    number,
    exact,
    tags,
    pattern,
    length,
    /// A model says it, through the studio.
    judge,
    /// Of its curve.
    pub fn name(k: Kind) []const u8 {
        return switch (k) {
            .number => "Right number",
            .exact => "Right text",
            .tags => "Thinks, then answers",
            .pattern => "Matches the pattern",
            .length => "Not too long",
            .judge => "Judge",
        };
    }
};
/// Where the answer is taken from before it is compared.
pub const From = enum { automatic, whole, xml, boxed, hashes, last_line, last_number };
/// Bytes of a reply that are looked at.
pub const most_text = 64 << 10;
/// Bytes of the name of the answer's tags.
pub const most_tag = 40;

/// Patterns as JavaScript has them, in one engine for the whole run. It stays
/// where it is, on one thread.
pub const Patterns = struct {
    vm: js.Vm = undefined,
    open: bool = false,
    counting: bool = false,
    count: u8 = 0,
    said: [400]u8 = undefined,

    pub fn close(p: *Patterns) void {
        if (p.open) p.vm.deinit();
        p.open = false;
    }
    /// The engine asks this when its count is used up.
    fn over(raw: ?*anyopaque) bool {
        const p: *Patterns = @ptrCast(@alignCast(raw.?));
        return p.counting;
    }
    /// What is wrong with the pattern of a rule, or null.
    fn read(p: *Patterns, r: *Rule) error{NotEnoughMemory}!?[]const u8 {
        const vm = &p.vm;
        if (!p.open) {
            vm.init(.{ .memory = 64 << 20, .native_stack = 1 << 20, .host = .{ .ctx = p, .poll = over } }) catch return error.NotEnoughMemory;
            p.open = true;
        }
        vm.enter();
        vm.heap.hold += 1;
        defer vm.heap.hold -= 1;
        p.make(r) catch |e| {
            if (e == error.Stop) return error.NotEnoughMemory;
            const why = vm.getName(vm.exception, "message") catch return "it is wrong";
            const told: []const u8 = vm.utf8(why, &p.said) catch return "it is wrong";
            return told;
        };
        return null;
    }
    fn make(p: *Patterns, r: *Rule) js.Error!void {
        const vm = &p.vm;
        // With "u" an unknown escape is an error and not a plain letter.
        const one = try vm.call(try vm.getName(js.Value.obj(vm.global), "RegExp"), js.Value.undef, &.{ try vm.str(r.text), try vm.str("u") });
        // What a global name holds is kept.
        try vm.setName(vm.global, &.{ 'p', '0' + p.count }, one);
        p.count += 1;
        r.pattern = one;
        r.patterns = p;
    }
    /// Null: it took more than `patience` steps, or too much memory.
    fn fits(p: *Patterns, pattern: js.Value, text: []const u8, patience: i32) ?bool {
        const vm = &p.vm;
        vm.enter();
        defer vm.stopped = false;
        const s = vm.str(text) catch return null;
        // No collection, which would ask `over`, too.
        vm.heap.hold += 1;
        defer vm.heap.hold -= 1;
        p.counting = true;
        defer p.counting = false;
        vm.ticks = patience;
        return (vm.invoke(pattern, "test", &.{s}) catch return null).truthy();
    }
};

pub const Rule = struct {
    kind: Kind,
    weight: f64 = 1,
    /// Allowed difference, or wanted length.
    value: f64 = 0,
    /// The pattern, or what the judge is to look at.
    text: []const u8 = "",
    pattern: js.Value = js.Value.undef,
    patterns: *Patterns = undefined,
    /// A pattern may go back so often in one answer. A count and not a time,
    /// so that a run gives the same each time.
    patience: i32 = 20_000_000,
    /// Of `exact`: capital letters count.
    strict: bool = false,
    /// Of `exact`: it is enough that the right answer stands in it.
    part: bool = false,
    /// Where `xml` looks. Empty: "answer".
    tag: []const u8 = "",

    /// What is wrong with it, or null.
    pub fn ready(r: *Rule, patterns: *Patterns) error{NotEnoughMemory}!?[]const u8 {
        return if (r.kind == .pattern) patterns.read(r) else null;
    }
    /// 0 to 1, or null when a pattern took too long. Not for `judge`.
    pub fn worth(r: *const Rule, from: From, reply: []const u8, right: []const u8) ?f64 {
        switch (r.kind) {
            .number => {
                const got = number(answer(from, r.tag, reply) orelse return 0) orelse return 0;
                const want = number(answer(from, r.tag, right) orelse right) orelse return 0;
                return yes(@abs(got - want) <= r.value + 1e-9 * @max(1, @abs(want)));
            },
            .exact => {
                const got = answer(from, r.tag, reply) orelse return 0;
                const want = answer(from, r.tag, right) orelse right;
                return yes(if (r.part) holds(got, want, r.strict) else same(got, want, r.strict));
            },
            .tags => return yes(thinks(reply)),
            .pattern => return yes(r.patterns.fits(r.pattern, reply[0..@min(reply.len, most_text)], r.patience) orelse return null),
            .length => {
                const n: f64 = @floatFromInt(std.unicode.utf8CountCodepoints(reply) catch reply.len);
                return if (n <= r.value) 1 else r.value / n;
            },
            .judge => unreachable,
        }
    }
};
fn yes(x: bool) f64 {
    return if (x) 1 else 0;
}

const space = " \t\r\n";
const thoughts = [_][]const u8{ "</think>", "</thinking>", "</thought>", "</reasoning>" };
/// What stands after the thinking.
fn afterThinking(reply: []const u8) []const u8 {
    var rest = reply;
    for (thoughts) |end| if (std.mem.lastIndexOf(u8, rest, end)) |i| {
        rest = rest[i + end.len ..];
    };
    return rest;
}
/// It thinks between tags, once, and says something after it.
fn thinks(reply: []const u8) bool {
    const s = std.mem.trim(u8, reply, space);
    for (thoughts) |end| {
        if (s.len < end.len or s[0] != '<' or !std.mem.startsWith(u8, s[1..], end[2..])) continue;
        const inside = s[end.len - 1 ..];
        const i = std.mem.indexOf(u8, inside, end) orelse return false;
        const after = inside[i + end.len ..];
        return std.mem.trim(u8, inside[0..i], space).len > 0 and std.mem.trim(u8, after, space).len > 0 and std.mem.indexOf(u8, after, end) == null;
    }
    return false;
}
/// The answer in a text, or null when it is not where it should be.
pub fn answer(from: From, tag: []const u8, text: []const u8) ?[]const u8 {
    const s = afterThinking(text);
    switch (from) {
        .automatic => return answer(.xml, tag, text) orelse answer(.boxed, tag, text) orelse answer(.hashes, tag, text) orelse answer(.whole, tag, text),
        .whole => return std.mem.trim(u8, s, space),
        .xml => {
            var one: [most_tag + 3]u8 = undefined;
            const name = if (tag.len == 0) "answer" else tag;
            const open = std.fmt.bufPrint(&one, "<{s}>", .{name}) catch return null;
            const rest = s[(std.mem.lastIndexOf(u8, s, open) orelse return null) + open.len ..];
            const end = std.fmt.bufPrint(&one, "</{s}>", .{name}) catch return null;
            return std.mem.trim(u8, rest[0 .. std.mem.indexOf(u8, rest, end) orelse return null], space);
        },
        .boxed => {
            const rest = s[(std.mem.lastIndexOf(u8, s, "\\boxed{") orelse return null) + 7 ..];
            var open: usize = 1;
            for (rest, 0..) |c, i| {
                if (c == '{') open += 1;
                if (c == '}') open -= 1;
                if (open == 0) return std.mem.trim(u8, rest[0..i], space);
            }
            return null;
        },
        .hashes => {
            const rest = s[(std.mem.lastIndexOf(u8, s, "####") orelse return null) + 4 ..];
            return std.mem.trim(u8, rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len], space);
        },
        .last_line => {
            const t = std.mem.trim(u8, s, space);
            return std.mem.trim(u8, t[if (std.mem.lastIndexOfScalar(u8, t, '\n')) |i| i + 1 else 0..], space);
        },
        .last_number => {
            const n = lastNumber(s) orelse return null;
            return s[n[0]..n[1]];
        },
    }
}
/// Where the last number of a text begins and ends: 1,234.5, -3 or 1/2.
fn lastNumber(s: []const u8) ?[2]usize {
    var end = s.len;
    while (end > 0 and !std.ascii.isDigit(s[end - 1])) end -= 1;
    if (end == 0) return null;
    var at = end;
    while (at > 0) : (at -= 1) {
        const c = s[at - 1];
        if (std.ascii.isDigit(c)) continue;
        const digit_before = at > 1 and std.ascii.isDigit(s[at - 2]);
        if ((c == '.' or c == '/') and digit_before) continue;
        // A comma belongs to a number only before three digits.
        if (c == ',' and digit_before and at + 3 <= end and digits(s[at..][0..3]) and (at + 3 == end or !std.ascii.isDigit(s[at + 3]))) continue;
        break;
    }
    if (at > 0 and s[at - 1] == '.') at -= 1;
    // A sign, not a dash between two things.
    if (at > 0 and s[at - 1] == '-' and (at == 1 or !std.ascii.isAlphanumeric(s[at - 2]))) at -= 1;
    return .{ at, end };
}
fn digits(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}
fn number(text: []const u8) ?f64 {
    const at = lastNumber(text) orelse return null;
    var b: [64]u8 = undefined;
    var n: usize = 0;
    var top: ?f64 = null;
    for (text[at[0]..at[1]]) |c| switch (c) {
        ',' => {},
        '/' => {
            if (top != null) return null;
            top = std.fmt.parseFloat(f64, b[0..n]) catch return null;
            n = 0;
        },
        else => {
            if (n == b.len) return null;
            b[n] = c;
            n += 1;
        },
    };
    const x = std.fmt.parseFloat(f64, b[0..n]) catch return null;
    const t = top orelse return x;
    return if (x == 0) null else t / x;
}
/// The same but for spaces, and for case unless `strict`.
fn same(a: []const u8, b: []const u8, strict: bool) bool {
    var x: Letters = .{ .text = a, .strict = strict };
    var y: Letters = .{ .text = b, .strict = strict };
    while (true) {
        const p = x.next();
        const q = y.next();
        if (p == null or q == null) return p == null and q == null;
        if (p.? != q.?) return false;
    }
}
/// `b` stands in `a` as whole words: 4 is not in 42.
fn holds(a: []const u8, b: []const u8, strict: bool) bool {
    const want = std.mem.trim(u8, b, space);
    if (want.len == 0) return false;
    var at: usize = 0;
    var before: u21 = ' ';
    while (at < a.len) {
        const start = at;
        const c = unicode.decode(a, &at);
        const joined = isWord(before);
        before = c;
        if (unicode.isWhiteSpace(c)) continue;
        var first: usize = 0;
        if (joined and isWord(unicode.decode(want, &first))) continue;
        var x: Letters = .{ .text = a[start..], .strict = strict };
        var y: Letters = .{ .text = want, .strict = strict };
        const all = while (y.next()) |q| {
            if ((x.next() orelse break false) != q) break false;
        } else true;
        if (!all or x.given != x.n) continue;
        // What comes right after it.
        var after = start + x.at;
        if (after == a.len or !isWord(lastOf(want)) or !isWord(unicode.decode(a, &after))) return true;
    }
    return false;
}
fn lastOf(s: []const u8) u21 {
    var at: usize = 0;
    var c: u21 = ' ';
    while (at < s.len) c = unicode.decode(s, &at);
    return c;
}
/// Letters outside ASCII count as letters; punctuation there does not matter.
fn isWord(c: u21) bool {
    return if (c < 0x80) std.ascii.isAlphanumeric(@intCast(c)) or c == '_' else c >= 0xc0 and !(c >= 0x2000 and c < 0x2070) and !(c >= 0x3000 and c < 0xd800);
}
const Letters = struct {
    text: []const u8,
    strict: bool = false,
    at: usize = 0,
    room: [unicode.longest_case_mapping]u21 = undefined,
    n: usize = 0,
    given: usize = 0,
    fn next(l: *Letters) ?u21 {
        while (l.given == l.n) {
            if (l.at == l.text.len) return null;
            const c = unicode.decode(l.text, &l.at);
            if (unicode.isWhiteSpace(c)) continue;
            if (l.strict) return c;
            var one: [unicode.longest_case_mapping]u21 = undefined;
            const list = unicode.caseMapping(c, .lower, &one);
            for (l.room[0..list.len], list) |*o, x| o.* = x;
            l.n = list.len;
            l.given = 0;
        }
        l.given += 1;
        return l.room[l.given - 1];
    }
};

test "rewards: where answers are found, and what they are worth" {
    const t = std.testing;
    const Case = struct { From, []const u8, []const u8, f64 };
    for ([_]Case{
        .{ .automatic, "So 12 + 30 is <answer>42</answer>.", "42", 1 },
        .{ .automatic, "The total is $1,234.50.", "1234.5", 1 },
        .{ .automatic, "It is 7, or 8.", "She sold 48/2 = 24.\n#### 7", 0 },
        .{ .automatic, "<think>maybe 3</think>It is \\boxed{\\frac{1}{2} = 1/2}", "0.5", 1 },
        .{ .automatic, "Between 10-12 and -3", "-3", 1 },
        .{ .automatic, "10-12", "12", 1 },
        .{ .xml, "42", "42", 0 },
        .{ .hashes, "x\n#### 72\nBye 9", "#### 72", 1 },
        .{ .last_line, "7\n8 things\n", "8", 1 },
        .{ .last_number, "They are 1,2,3", "3", 1 },
        .{ .last_number, "none", "3", 0 },
        .{ .boxed, "\\boxed{5", "5", 0 },
    }) |c| {
        const r: Rule = .{ .kind = .number };
        t.expectEqual(c[3], r.worth(c[0], c[1], c[2]).?) catch |e| {
            std.debug.print("{s}\n", .{c[1]});
            return e;
        };
    }
    const near: Rule = .{ .kind = .number, .value = 0.1 };
    try t.expect(near.worth(.automatic, "3.1", "3.14").? == 1 and near.worth(.automatic, "3.0", "3.14").? == 0);
    const exact: Rule = .{ .kind = .exact };
    try t.expect(exact.worth(.whole, " Die \u{dc}bung\n", "die\u{fc}bung").? == 1 and exact.worth(.whole, "Paris!", "Paris").? == 0);
    const strict: Rule = .{ .kind = .exact, .strict = true };
    try t.expect(strict.worth(.whole, "Paris", "paris").? == 0 and strict.worth(.whole, " New  York", "New York").? == 1);
    const part: Rule = .{ .kind = .exact, .part = true };
    try t.expect(part.worth(.whole, "It is paris, I think.", "Paris").? == 1 and part.worth(.whole, "It is 42.", "4").? == 0);
    try t.expect(part.worth(.whole, "It is 42.", "42").? == 1 and part.worth(.whole, "anything", "").? == 0);
    const own: Rule = .{ .kind = .exact, .tag = "solution" };
    try t.expect(own.worth(.xml, "<answer>7</answer><solution>8</solution>", "8").? == 1 and own.worth(.xml, "<answer>8</answer>", "8").? == 0);
    const tags: Rule = .{ .kind = .tags };
    const Tagged = struct { []const u8, f64 };
    for ([_]Tagged{ .{ "<think>a</think> b", 1 }, .{ "<reasoning>\na\n</reasoning>\nb", 1 }, .{ "<think>a</think>", 0 }, .{ "<think></think>b", 0 }, .{ "b <think>a</think> b", 0 }, .{ "<think>a", 0 }, .{ "", 0 } }) |c| try t.expectEqual(c[1], tags.worth(.automatic, c[0], "").?);
    const length: Rule = .{ .kind = .length, .value = 4 };
    try t.expect(length.worth(.automatic, "\u{fc}\u{fc}\u{fc}\u{fc}", "").? == 1 and length.worth(.automatic, "12345678", "").? == 0.5);

    const S = struct {
        var patterns: Patterns = .{};
        var long: [most_text]u8 = undefined;
    };
    defer S.patterns.close();
    var p: Rule = .{ .kind = .pattern, .text = "\\bc\\w+\\b.*\\d{2}$" };
    try t.expect(try p.ready(&S.patterns) == null);
    try t.expect(p.worth(.automatic, "a cat of 12", "").? == 1 and p.worth(.automatic, "a scat of 12", "").? == 0);
    p.patience = 3;
    for (0..2) |_| try t.expect(p.worth(.automatic, "a cat of 12", "") == null);
    p.patience = 1000;
    try t.expect(p.worth(.automatic, "a cat of 12", "").? == 1);
    var slow: Rule = .{ .kind = .pattern, .text = "^(a+)+$", .patience = 100_000 };
    try t.expect(try slow.ready(&S.patterns) == null);
    try t.expect(slow.worth(.automatic, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab", "") == null and slow.worth(.automatic, "aaaa", "").? == 1);
    // An end of the text as Python writes it is refused, not read as a letter.
    for ([_][]const u8{ "(a", "a\\Z", "(?P<n>a)" }) |text| {
        var bad: Rule = .{ .kind = .pattern, .text = text };
        const why = (try bad.ready(&S.patterns)).?;
        try t.expect(std.mem.startsWith(u8, why, "Invalid regular expression"));
    }
    // After many answers the pattern is still there.
    @memset(&S.long, 'x');
    p.patience = 1_000_000;
    for (0..500) |_| try t.expect(p.worth(.automatic, &S.long, "") != null);
    try t.expect(p.worth(.automatic, "a cat of 12", "").? == 1);
}
