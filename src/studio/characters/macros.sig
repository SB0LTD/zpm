//! Placeholders in cards: {{char}}, {{user}}, <BOT>, <USER>, dates, dice.
//! Names are put in as they are and not read again, so a name that looks
//! like a placeholder does nothing. Chance comes from a seed: the same reply
//! tried again meets the same choices. What is not known stays as written.
const std = @import("std");

/// The clock of the user; the caller knows the time zone.
pub const Clock = struct { year: u16 = 1970, month: u8 = 1, day: u8 = 1, hour: u8 = 0, minute: u8 = 0, second: u8 = 0 };

pub const Context = struct {
    char: []const u8 = "",
    user: []const u8 = "",
    /// Names in the group, "A, B, C"; the character's own name when alone.
    group: []const u8 = "",
    persona: []const u8 = "",
    scenario: []const u8 = "",
    description: []const u8 = "",
    personality: []const u8 = "",
    /// Stands for {{original}}: what a card's own text takes the place of.
    original: ?[]const u8 = null,
    model: []const u8 = "",
    language: []const u8 = "",
    clock: Clock = .{},
    /// For {{random}} and {{roll}}: the same for the same reply.
    seed: u64 = 0,
    /// For {{pick}}: the same through the whole chat.
    chat_seed: u64 = 0,
};

pub const Error = error{TextFull};

const max_depth = 8;

/// `out` must not overlap `text`.
pub fn expand(text: []const u8, c: *const Context, out: []u8) Error![]const u8 {
    var o: Out = .{ .buf = out };
    try run(text, c, &o, 0);
    return o.buf[0..o.len];
}

const Out = struct {
    buf: []u8,
    len: usize = 0,
    /// Counts the choices made, so that two of them differ.
    choices: u64 = 0,
    trimming: bool = false,

    fn put(o: *Out, s_: []const u8) Error!void {
        var s = s_;
        if (o.trimming) {
            s = std.mem.trimStart(u8, s, "\r\n");
            if (s.len == 0) return;
            o.trimming = false;
        }
        if (s.len > o.buf.len - o.len) return error.TextFull;
        @memcpy(o.buf[o.len..][0..s.len], s);
        o.len += s.len;
    }

    fn print(o: *Out, comptime f: []const u8, args: anytype) Error!void {
        var b: [64]u8 = undefined;
        try o.put(std.fmt.bufPrint(&b, f, args) catch unreachable);
    }

    fn draw(o: *Out, seed: u64) u64 {
        o.choices += 1;
        return std.hash.int(seed ^ std.hash.int(o.choices));
    }
};

fn run(text: []const u8, c: *const Context, o: *Out, depth: usize) Error!void {
    var i: usize = 0;
    var from: usize = 0;
    while (i < text.len) {
        if (text[i] == '{' and i + 1 < text.len and text[i + 1] == '{') {
            const end = closing(text, i) orelse {
                // Never closed: text, and so is what follows.
                break;
            };
            try o.put(text[from..i]);
            if (try one(text[i + 2 .. end - 2], c, o, depth)) {
                from = end;
            } else from = i;
            i = end;
        } else if (text[i] == '<') {
            const names = .{ .{ "<user>", c.user }, .{ "<bot>", c.char }, .{ "<char>", c.char }, .{ "<group>", c.group } };
            const hit = inline for (names) |n| {
                if (std.ascii.startsWithIgnoreCase(text[i..], n[0])) break .{ n[0].len, n[1] };
            } else null;
            if (hit) |h| {
                try o.put(text[from..i]);
                try o.put(h[1]);
                i += h[0];
                from = i;
            } else i += 1;
        } else i += 1;
    }
    try o.put(text[from..]);
}

/// Just past the "}}" that belongs to the "{{" at `at`.
fn closing(text: []const u8, at: usize) ?usize {
    var level: usize = 0;
    var i = at;
    // A placeholder is short; this also bounds the time.
    const end = @min(text.len, at + 16 * 1024);
    while (i + 1 < end) {
        if (text[i] == '{' and text[i + 1] == '{') {
            level += 1;
            i += 2;
        } else if (text[i] == '}' and text[i + 1] == '}') {
            level -= 1;
            i += 2;
            if (level == 0) return i;
        } else i += 1;
    }
    return null;
}

fn is(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn one(inner: []const u8, c: *const Context, o: *Out, depth: usize) Error!bool {
    const t = std.mem.trim(u8, inner, " \t\r\n");
    if (std.mem.startsWith(u8, t, "//")) return true;
    const values = .{
        .{ "char", c.char },               .{ "bot", c.char },            .{ "user", c.user },
        .{ "group", c.group },             .{ "persona", c.persona },     .{ "scenario", c.scenario },
        .{ "description", c.description }, .{ "model", c.model },         .{ "personality", c.personality },
        .{ "language", c.language },       .{ "lang", c.language },       .{ "newline", "\n" },
        .{ "noop", "" },                   .{ "groupNotMuted", c.group }, .{ "charIfNotGroup", c.char },
    };
    inline for (values) |v| if (is(t, v[0])) {
        try o.put(v[1]);
        return true;
    };
    const k = c.clock;
    const month = @max(1, @min(k.month, 12));
    if (is(t, "original")) {
        try o.put(c.original orelse return false);
    } else if (is(t, "trim")) {
        while (o.len > 0 and (o.buf[o.len - 1] == '\n' or o.buf[o.len - 1] == '\r')) o.len -= 1;
        o.trimming = true;
    } else if (is(t, "time")) {
        try o.print("{d:0>2}:{d:0>2}", .{ k.hour, k.minute });
    } else if (is(t, "isotime")) {
        try o.print("{d:0>2}:{d:0>2}", .{ k.hour, k.minute });
    } else if (is(t, "date")) {
        try o.print("{s} {d}, {d}", .{ months[month - 1], k.day, k.year });
    } else if (is(t, "isodate")) {
        try o.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ k.year, month, k.day });
    } else if (is(t, "weekday")) {
        try o.put(weekday(k.year, month, k.day));
    } else {
        const at = std.mem.findAny(u8, t, ": \t") orelse return false;
        const name = t[0..at];
        // {{random::a::b}}, {{random:a,b}}, {{roll:1d6}}, {{roll 1d6}}.
        const double = std.mem.startsWith(u8, t[at..], "::");
        const args = t[at + @as(usize, if (double) 2 else 1) ..];
        if (is(name, "random") or is(name, "pick")) {
            const draw = o.draw(if (is(name, "pick")) c.chat_seed else c.seed);
            const wide = double or std.mem.find(u8, args, "::") != null;
            const n = parts(args, wide, null).count;
            const s = std.mem.trim(u8, parts(args, wide, draw % n).text, " \t");
            if (depth < max_depth) try run(s, c, o, depth + 1) else try o.put(s);
        } else if (is(name, "roll") or is(name, "dice")) {
            const total = roll(std.mem.trim(u8, args, " \t"), o.draw(c.seed)) orelse return false;
            try o.print("{d}", .{total});
        } else if (is(name, "comment") or is(name, "hidden_key")) {
            // Says nothing.
        } else return false;
    }
    return true;
}

/// Counts the choices, or gives the one asked for. Commas inside another
/// placeholder do not divide; "\," is a comma.
fn parts(s: []const u8, wide: bool, want: ?u64) struct { count: u64, text: []const u8 } {
    var n: u64 = 0;
    var from: usize = 0;
    var i: usize = 0;
    var level: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "{{")) {
            level += 1;
            i += 2;
            continue;
        }
        if (std.mem.startsWith(u8, s[i..], "}}")) {
            level -|= 1;
            i += 2;
            continue;
        }
        const step: usize = if (level > 0) 0 else if (wide) (if (std.mem.startsWith(u8, s[i..], "::")) 2 else 0) else if (s[i] == ',' and (i == 0 or s[i - 1] != '\\')) 1 else 0;
        if (step == 0) {
            i += 1;
            continue;
        }
        if (want == n) return .{ .count = n, .text = s[from..i] };
        n += 1;
        i += step;
        from = i;
    }
    return .{ .count = n + 1, .text = s[from..] };
}

/// "20", "d20", "2d6+1".
fn roll(s: []const u8, seed: u64) ?i64 {
    var body = s;
    var add: i64 = 0;
    if (std.mem.findAny(u8, s, "+-")) |at| {
        add = std.fmt.parseInt(i32, s[at..], 10) catch return null;
        body = s[0..at];
    }
    const d = std.mem.findAny(u8, body, "dD");
    const count = if (d) |x| (if (x == 0) 1 else std.fmt.parseInt(u32, body[0..x], 10) catch return null) else 1;
    const sides = std.fmt.parseInt(u32, if (d) |x| body[x + 1 ..] else body, 10) catch return null;
    if (count == 0 or count > 100 or sides == 0 or sides > 1_000_000) return null;
    var total = add;
    var r = std.Random.DefaultPrng.init(seed);
    for (0..count) |_| total += 1 + r.random().uintLessThan(u32, sides);
    return total;
}

const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

pub fn weekday(year: u16, month: u8, day: u8) []const u8 {
    const shift = [_]u32{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
    const y: u32 = @as(u32, year) + 400 - @intFromBool(month < 3);
    const names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
    return names[(y + y / 4 - y / 100 + y / 400 + shift[month - 1] + day) % 7];
}

test "macros: names, time, chance, what stays" {
    const testing = std.testing;
    var buf: [512]u8 = undefined;
    const c: Context = .{ .char = "Noa {{user}}", .user = "Dan", .group = "A, B", .original = "ORIG", .clock = .{ .year = 2025, .month = 12, .day = 25, .hour = 7, .minute = 5 }, .seed = 7 };
    const T = struct { []const u8, []const u8 };
    for ([_]T{
        .{ "{{char}} and {{USER}}, <user> <BOT>.", "Noa {{user}} and Dan, Dan Noa {{user}}." },
        .{ "{{original}}! {{unknown}} {{ user }}", "ORIG! {{unknown}} Dan" },
        .{ "a\n\n{{trim}}\n\nb{{newline}}c", "ab\nc" },
        .{ "{{date}} {{isodate}} {{time}} {{weekday}}", "December 25, 2025 2025-12-25 07:05 Thursday" },
        .{ "x{{// a note {{char}} }}y{{comment: z}}", "xy" },
        .{ "{{random:only}} {{pick::{{user}}}}", "only Dan" },
        .{ "{{never closed {{user}}", "{{never closed {{user}}" },
        .{ "{{roll:0d6}} {{roll:1d1+4}} <b>", "{{roll:0d6}} 5 <b>" },
        .{ "{{group}}{{noop}}", "A, B" },
    }) |t| try testing.expectEqualStrings(t[1], try expand(t[0], &c, &buf));
    var b2: [512]u8 = undefined;
    const many = "{{random:a,b,c,d,{{user}}}}{{random:a,b,c,d,e}}{{roll 3d6}}{{pick:1,2,3}}" ** 4;
    const first = try expand(many, &c, &buf);
    try testing.expectEqualStrings(first, try expand(many, &c, &b2));
    var other = c;
    other.seed = 8;
    try testing.expect(!std.mem.eql(u8, first, try expand(many, &other, &b2)));
    try testing.expectError(error.TextFull, expand("{{char}}", &c, buf[0..3]));
    var random = std.Random.DefaultPrng.init(2);
    for (0..20_000) |_| {
        var t: [40]u8 = undefined;
        for (&t) |*x| x.* = "{}{}{}:,random:roll:d6+-<user>\\ \n"[random.random().uintLessThan(usize, 34)];
        _ = expand(&t, &c, &buf) catch {};
    }
}
