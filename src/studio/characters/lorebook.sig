//! Lorebooks: background that joins the prompt when its keywords are said.
//! Reads the book of a card (version 2 and 3, with the `@@` instructions of
//! version 3) and the separate files of SillyTavern; writes the card form,
//! with everything it does not know kept.
//!
//! Books come from strangers: patterns run in linear time and share one
//! allowance of work; what was left out, and why, is in the result.
const std = @import("std");
const know = @import("studio_knowledge");
const unicode = @import("unicode");
const pattern = @import("pattern.sig");
const values = know.json_value;
const Value = values.Value;

pub const max_entries = 4096;
pub const max_keys = 64;

pub const Logic = enum { any, all, not_any, not_all };
pub const Place = enum { before, after, at_depth };
pub const Role = @import("card.sig").Role;

pub const Entry = struct {
    name: []const u8 = "",
    keys: []const []const u8 = &.{},
    second: []const []const u8 = &.{},
    /// How the second keys count; without any they do not.
    logic: Logic = .any,
    /// Never when one of these is found.
    exclude: []const []const u8 = &.{},
    content: []const u8 = "",
    enabled: bool = true,
    /// Without any keyword.
    constant: bool = false,
    place: Place = .before,
    depth: u32 = 4,
    role: Role = .system,
    /// Lower stands first.
    order: i32 = 100,
    /// Lower goes first when room lacks.
    priority: i32 = 0,
    /// Percent.
    probability: u8 = 100,
    case_sensitive: bool = false,
    whole_words: bool = false,
    use_regex: bool = false,
    scan_depth: ?u32 = null,
    /// Is not set off by other lore / sets off no other lore.
    keep_out: bool = false,
    quiet: bool = false,
    /// Assistant replies there must be before it can appear.
    after_replies: u32 = 0,
    every: u32 = 1,
    /// As it came.
    raw: Value = .{},
};

pub const Book = struct {
    name: []const u8 = "",
    description: []const u8 = "",
    /// Null: the user's defaults.
    scan_depth: ?u32 = null,
    token_budget: ?u32 = null,
    recursive: ?bool = null,
    entries: []Entry = &.{},
    raw: Value = .{},
};

pub const Error = error{ NotALorebook, TooManyEntries, TextFull, TooManyKeys };

pub const Memory = struct {
    entries: []Entry,
    /// Lists of keys.
    keys: [][]const u8,
    text: []u8,
};

const Loader = struct {
    a: values.Arena,
    keys: [][]const u8,
    n: usize = 0,

    /// A list of texts; also one text with commas, as some files have it.
    fn list(l: *Loader, v: Value) Error![]const []const u8 {
        const start = l.n;
        if (v.kind() == .string) {
            try l.split(try l.a.string(v));
        } else {
            var it = v.items();
            while (it.next()) |x| if (x.kind() == .string) try l.add(try l.a.string(x));
        }
        return l.keys[start..l.n];
    }

    fn split(l: *Loader, s: []const u8) Error!void {
        var it = std.mem.splitScalar(u8, s, ',');
        while (it.next()) |x| try l.add(x);
    }

    fn add(l: *Loader, s: []const u8) Error!void {
        const t = std.mem.trim(u8, s, " \t\r\n");
        // An empty key would be found everywhere.
        if (t.len == 0) return;
        if (l.n == l.keys.len) return error.TooManyKeys;
        l.keys[l.n] = t;
        l.n += 1;
    }
};

pub fn read(raw: []const u8, mem: Memory) Error!Book {
    if (!values.valid(raw)) return error.NotALorebook;
    var v = Value.of(raw);
    if (v.get("spec").is("lorebook_v3")) v = v.get("data");
    const entries = v.get("entries");
    if (entries.kind() != .list and entries.kind() != .object) return error.NotALorebook;
    var l: Loader = .{ .a = .{ .buf = mem.text }, .keys = mem.keys };
    var b: Book = .{
        .name = try l.a.string(v.get("name")),
        .description = try l.a.string(v.get("description")),
        .scan_depth = v.get("scan_depth").int(u32),
        .token_budget = v.get("token_budget").int(u32),
        .recursive = v.get("recursive_scanning").boolean(),
        .raw = v,
    };
    var n: usize = 0;
    var items = entries.items();
    var members = entries.members();
    while (true) {
        const e = if (entries.kind() == .list) items.next() orelse break else (members.next() orelse break).value;
        if (e.kind() != .object) continue;
        if (n == mem.entries.len or n == max_entries) return error.TooManyEntries;
        mem.entries[n] = try readEntry(&l, e, entries.kind() == .object);
        n += 1;
    }
    b.entries = mem.entries[0..n];
    return b;
}

fn readEntry(l: *Loader, v: Value, apart: bool) Error!Entry {
    // The program's own additions of a card entry are in `extensions`.
    const x = if (apart) v else v.get("extensions");
    var e: Entry = .{ .raw = v };
    e.name = try l.a.string(if (v.get("name").raw.len > 2) v.get("name") else v.get("comment"));
    e.keys = try l.list(v.get(if (apart) "key" else "keys"));
    e.second = try l.list(v.get(if (apart) "keysecondary" else "secondary_keys"));
    if (v.get("selective").boolean() == false) e.second = e.second[0..0];
    e.logic = switch (x.get("selectiveLogic").int(u8) orelse 0) {
        1 => .not_all,
        2 => .not_any,
        3 => .all,
        else => .any,
    };
    e.enabled = if (apart) !(v.get("disable").boolean() orelse false) else v.get("enabled").boolean() orelse true;
    e.constant = v.get("constant").boolean() orelse false;
    e.order = v.get(if (apart) "order" else "insertion_order").int(i32) orelse 100;
    e.priority = v.get("priority").int(i32) orelse 0;
    e.case_sensitive = v.get(if (apart) "caseSensitive" else "case_sensitive").boolean() orelse x.get("case_sensitive").boolean() orelse false;
    e.whole_words = x.get(if (apart) "matchWholeWords" else "match_whole_words").boolean() orelse false;
    e.use_regex = v.get("use_regex").boolean() orelse false;
    e.scan_depth = x.get(if (apart) "scanDepth" else "scan_depth").int(u32);
    e.keep_out = x.get(if (apart) "excludeRecursion" else "exclude_recursion").boolean() orelse false;
    e.quiet = x.get(if (apart) "preventRecursion" else "prevent_recursion").boolean() orelse false;
    if (x.get("useProbability").boolean() orelse true) e.probability = @min(100, x.get("probability").int(u8) orelse 100);
    e.depth = @min(100, x.get("depth").int(u32) orelse 4);
    e.role = switch (x.get("role").int(u8) orelse 0) {
        1 => .user,
        2 => .assistant,
        else => .system,
    };
    if (v.get("position").is("after_char")) e.place = .after;
    if (x.get("position").int(u8)) |p| e.place = switch (p) {
        0 => .before,
        4 => .at_depth,
        else => .after,
    };
    e.content = try decorators(l, &e, try l.a.string(v.get("content")));
    return e;
}

/// Lines at the top that begin with "@@". One that is not known is passed
/// over, and "@@@" below it is the second choice.
fn decorators(l: *Loader, e: *Entry, content: []const u8) Error![]const u8 {
    var rest = content;
    var understood = true;
    while (std.mem.startsWith(u8, std.mem.trimStart(u8, rest, " \t\r\n"), "@@")) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n");
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        var line = std.mem.trim(u8, rest[2..end], " \t\r");
        rest = rest[@min(end + 1, rest.len)..];
        if (std.mem.startsWith(u8, line, "@")) {
            if (understood) continue;
            line = line[1..];
        }
        const space = std.mem.findScalar(u8, line, ' ') orelse line.len;
        const name = line[0..space];
        const arg = std.mem.trim(u8, line[space..], " \t");
        const number = std.fmt.parseInt(u32, arg, 10) catch null;
        understood = true;
        if (std.mem.eql(u8, name, "depth") and number != null) {
            e.place = .at_depth;
            e.depth = @min(number.?, 100);
        } else if (std.mem.eql(u8, name, "role")) {
            if (std.meta.stringToEnum(Role, arg)) |r| e.role = r else understood = false;
        } else if (std.mem.eql(u8, name, "scan_depth") and number != null) {
            e.scan_depth = number;
        } else if (std.mem.eql(u8, name, "position")) {
            if (std.mem.eql(u8, arg, "before_desc")) e.place = .before else if (std.mem.eql(u8, arg, "after_desc")) e.place = .after else understood = false;
        } else if (std.mem.eql(u8, name, "constant") or std.mem.eql(u8, name, "activate")) {
            e.constant = true;
        } else if (std.mem.eql(u8, name, "dont_activate")) {
            e.enabled = false;
        } else if (std.mem.eql(u8, name, "additional_keys")) {
            const start = l.n;
            try l.split(arg);
            e.second = l.keys[start..l.n];
            e.logic = .any;
        } else if (std.mem.eql(u8, name, "exclude_keys")) {
            const start = l.n;
            try l.split(arg);
            e.exclude = l.keys[start..l.n];
        } else if (std.mem.eql(u8, name, "activate_only_after") and number != null) {
            e.after_replies = number.?;
        } else if (std.mem.eql(u8, name, "activate_only_every") and number != null and number.? > 0) {
            e.every = number.?;
        } else if (std.mem.eql(u8, name, "ignore_on_max_context")) {
            e.priority = std.math.minInt(i32);
        } else understood = false;
    }
    return rest;
}

/// The book in the form of a card. Entries keep what is not known here.
pub fn write(b: *const Book, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const string = know.chat_export.string;
    try w.writeAll("{\"name\":");
    try string(w, b.name);
    try w.writeAll(",\"description\":");
    try string(w, b.description);
    if (b.scan_depth) |n| try w.print(",\"scan_depth\":{d}", .{n});
    if (b.token_budget) |n| try w.print(",\"token_budget\":{d}", .{n});
    if (b.recursive) |x| try w.print(",\"recursive_scanning\":{}", .{x});
    try rest_(w, b.raw, &.{ "name", "description", "scan_depth", "token_budget", "recursive_scanning", "entries" });
    if (b.raw.get("extensions").kind() == .missing) try w.writeAll(",\"extensions\":{}");
    try w.writeAll(",\"entries\":[");
    for (b.entries, 0..) |*e, i| {
        try w.writeAll(if (i > 0) ",{" else "{");
        inline for (.{ .{ "keys", e.keys }, .{ "secondary_keys", e.second } }, 0..) |k, j| {
            try w.writeAll((if (j > 0) "," else "") ++ "\"" ++ k[0] ++ "\":[");
            for (k[1], 0..) |s, n| {
                if (n > 0) try w.writeAll(",");
                try string(w, s);
            }
            try w.writeAll("]");
        }
        try w.writeAll(",\"content\":");
        // What stood in instructions is written as such again.
        try w.writeAll("\"");
        if (e.exclude.len > 0) {
            try w.writeAll("@@exclude_keys ");
            for (e.exclude, 0..) |s, n| {
                if (n > 0) try w.writeAll(",");
                try know.chat_export.jsonText(w, s);
            }
            try w.writeAll("\\n");
        }
        if (e.after_replies > 0) try w.print("@@activate_only_after {d}\\n", .{e.after_replies});
        if (e.every > 1) try w.print("@@activate_only_every {d}\\n", .{e.every});
        try know.chat_export.jsonText(w, e.content);
        try w.writeAll("\",\"name\":");
        try string(w, e.name);
        try w.writeAll(",\"comment\":");
        try string(w, e.name);
        try w.print(",\"enabled\":{},\"constant\":{},\"selective\":{},\"insertion_order\":{d},\"priority\":{d},\"case_sensitive\":{},\"use_regex\":{},\"position\":\"{s}\"", .{
            e.enabled, e.constant, e.second.len > 0, e.order, e.priority, e.case_sensitive, e.use_regex, if (e.place == .before) "before_char" else "after_char",
        });
        try w.print(",\"extensions\":{{\"position\":{d},\"depth\":{d},\"role\":{d},\"probability\":{d},\"useProbability\":true,\"selectiveLogic\":{d},\"match_whole_words\":{},\"exclude_recursion\":{},\"prevent_recursion\":{}", .{
            @as(u8, switch (e.place) {
                .before => 0,
                .after => 1,
                .at_depth => 4,
            }),
            e.depth,
            @as(u8, switch (e.role) {
                .system => 0,
                .user => 1,
                .assistant => 2,
            }),
            e.probability,
            @as(u8, switch (e.logic) {
                .any => 0,
                .not_all => 1,
                .not_any => 2,
                .all => 3,
            }),
            e.whole_words,
            e.keep_out,
            e.quiet,
        });
        if (e.scan_depth) |n| try w.print(",\"scan_depth\":{d}", .{n});
        try rest_(w, e.raw.get("extensions"), &.{ "position", "depth", "role", "probability", "useProbability", "selectiveLogic", "match_whole_words", "exclude_recursion", "prevent_recursion", "scan_depth", "case_sensitive" });
        try w.writeAll("}");
        // The names of the separate files are said anew above.
        try rest_(w, e.raw, &.{ "keys", "secondary_keys", "content", "name", "comment", "enabled", "constant", "selective", "insertion_order", "priority", "case_sensitive", "use_regex", "position", "extensions", "key", "keysecondary", "disable", "order", "selectiveLogic", "probability", "useProbability", "depth", "role", "scanDepth", "caseSensitive", "matchWholeWords", "excludeRecursion", "preventRecursion" });
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

fn rest_(w: *std.Io.Writer, v: Value, known: []const []const u8) std.Io.Writer.Error!void {
    var it = v.members();
    outer: while (it.next()) |m| {
        for (known) |k| if (std.mem.eql(u8, k, m.key)) continue :outer;
        try w.print(",\"{s}\":", .{m.key});
        try w.writeAll(m.value.raw);
    }
}

// ── Use ──

pub const Counter = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, text: []const u8) u32 = rough,

    pub fn count(c: Counter, text: []const u8) u32 {
        return c.call(c.ctx, text);
    }

    /// Without a tokenizer: about four bytes each, two for other scripts.
    pub fn rough(_: ?*anyopaque, text: []const u8) u32 {
        var high: u32 = 0;
        for (text) |c| high += @intFromBool(c >= 0x80);
        return (@as(u32, @intCast(text.len)) - high + 3) / 4 + (high + 2) / 3;
    }
};

pub const Options = struct {
    scan_depth: u32 = 4,
    token_budget: u32 = 1024,
    recursive: bool = true,
    /// The same reply tried again draws the same.
    seed: u64 = 0,
    counter: Counter = .{},
};

pub const Why = enum {
    keyword,
    constant,
    /// Set off by another entry.
    lore,
};

pub const Pick = struct { book: u32, entry: u32, why: Why, tokens: u32 };

pub const Found = struct {
    /// In the order in which they are to stand.
    picks: []Pick,
    tokens: u32,
    /// Set off, but there was no room.
    left_out: u32 = 0,
    /// Patterns this program cannot read; the entries never appear by them.
    bad_patterns: u32 = 0,
    /// The patterns took too much work and were stopped.
    out_of_time: bool = false,
};

const fuel_per_reply = 60_000_000;
const max_rounds = 3;
/// Of one message, the end of it.
const max_scan = 64 * 1024;

/// `history`: what was said, oldest first. `state` needs a byte for every
/// entry of all books, `scan` room for folded text (twice `max_scan`).
pub fn activate(books: []const Book, history: []const []const u8, replies: u32, options: Options, state: []u8, scan: []u8, out: []Pick) error{TextFull}!Found {
    var total: usize = 0;
    for (books) |b| total += b.entries.len;
    if (total > state.len or scan.len < 2 * max_scan) return error.TextFull;
    @memset(state[0..total], 0);
    var s: Scanner = .{ .fuel = fuel_per_reply, .buf = scan };
    var found: Found = .{ .picks = out[0..0], .tokens = 0 };
    var n: usize = 0;
    var from: usize = 0;
    var round: usize = 0;
    while (round <= max_rounds) : (round += 1) {
        const first = n;
        var at: usize = 0;
        for (books, 0..) |b, bi| {
            const recursive = b.recursive orelse options.recursive;
            for (b.entries, 0..) |*e, ei| {
                defer at += 1;
                if (state[at] != 0 or !e.enabled or e.content.len == 0) continue;
                if (round > 0 and (e.keep_out or !recursive)) continue;
                if (replies < e.after_replies or replies % e.every != 0) continue;
                const why: Why = if (e.constant) .constant else blk: {
                    if (e.keys.len == 0) continue;
                    if (round == 0) {
                        const depth = @min(e.scan_depth orelse b.scan_depth orelse options.scan_depth, history.len);
                        if (!s.wanted(e, history[history.len - depth ..], &found)) continue;
                        break :blk .keyword;
                    }
                    // Only the lore that joined in the round before.
                    if (!s.wantedByLore(e, books, out[from..first], &found)) continue;
                    break :blk .lore;
                };
                state[at] = 1;
                if (e.probability < 100) {
                    var h = std.hash.Wyhash.init(options.seed);
                    h.update(e.content);
                    if (h.final() % 100 >= e.probability) continue;
                }
                if (n == out.len) return error.TextFull;
                out[n] = .{ .book = @intCast(bi), .entry = @intCast(ei), .why = why, .tokens = options.counter.count(e.content) };
                n += 1;
            }
        }
        if (n == first) break;
        from = first;
    }
    found.out_of_time = s.fuel == 0;
    // Each book has its allowance; the least important goes first.
    for (books, 0..) |b, bi| {
        const budget = b.token_budget orelse options.token_budget;
        while (true) {
            var sum: u64 = 0;
            var worst: ?usize = null;
            for (out[0..n], 0..) |p, i| {
                if (p.book != bi) continue;
                sum += p.tokens;
                if (worst == null or less(b, p, out[worst.?])) worst = i;
            }
            if (sum <= budget) break;
            std.mem.copyForwards(Pick, out[worst.? .. n - 1], out[worst.? + 1 .. n]);
            n -= 1;
            found.left_out += 1;
        }
    }
    const Order = struct {
        fn before(bs: []const Book, a: Pick, b: Pick) bool {
            return bs[a.book].entries[a.entry].order < bs[b.book].entries[b.entry].order;
        }
    };
    std.sort.insertion(Pick, out[0..n], books, Order.before);
    for (out[0..n]) |p| found.tokens += p.tokens;
    found.picks = out[0..n];
    return found;
}

/// Is `a` less important than `b`?
fn less(b: Book, a_: Pick, b_: Pick) bool {
    const x = &b.entries[a_.entry];
    const y = &b.entries[b_.entry];
    if (x.constant != y.constant) return !x.constant;
    if (x.priority != y.priority) return x.priority < y.priority;
    if ((a_.why == .lore) != (b_.why == .lore)) return a_.why == .lore;
    // Later in the prompt is nearer to the reply and weighs more.
    if (x.order != y.order) return x.order < y.order;
    return a_.entry > b_.entry;
}

const Scanner = struct {
    fuel: u64,
    buf: []u8,
    program: pattern.Pattern = .{},

    fn wanted(s: *Scanner, e: *const Entry, texts: []const []const u8, found: *Found) bool {
        return s.decide(e, Texts{ .list = texts }, found);
    }

    fn wantedByLore(s: *Scanner, e: *const Entry, books: []const Book, picks: []const Pick, found: *Found) bool {
        return s.decide(e, Texts{ .books = books, .picks = picks }, found);
    }

    const Texts = struct {
        list: []const []const u8 = &.{},
        books: []const Book = &.{},
        picks: []const Pick = &.{},

        fn get(t: Texts, i: usize) ?[]const u8 {
            if (i < t.list.len) return t.list[i];
            const k = i - t.list.len;
            if (k >= t.picks.len) return null;
            const e = &t.books[t.picks[k].book].entries[t.picks[k].entry];
            return if (e.quiet) "" else e.content;
        }
    };

    fn decide(s: *Scanner, e: *const Entry, t: Texts, found: *Found) bool {
        if (!s.any(e, e.keys, t, found)) return false;
        if (e.exclude.len > 0 and s.any(e, e.exclude, t, found)) return false;
        if (e.second.len == 0) return true;
        return switch (e.logic) {
            .any => s.any(e, e.second, t, found),
            .not_any => !s.any(e, e.second, t, found),
            .all => s.all(e, t, found),
            .not_all => !s.all(e, t, found),
        };
    }

    fn any(s: *Scanner, e: *const Entry, keys: []const []const u8, t: Texts, found: *Found) bool {
        for (keys) |k| if (s.said(e, k, t, found)) return true;
        return false;
    }
    fn all(s: *Scanner, e: *const Entry, t: Texts, found: *Found) bool {
        for (e.second) |k| if (!s.said(e, k, t, found)) return false;
        return true;
    }

    fn said(s: *Scanner, e: *const Entry, key: []const u8, t: Texts, found: *Found) bool {
        const regex = e.use_regex or pattern.delimited(key) != null;
        if (regex) s.program.compile(key, !e.case_sensitive) catch {
            found.bad_patterns += 1;
            return false;
        };
        var i: usize = 0;
        while (t.get(i)) |full| : (i += 1) {
            if (s.fuel == 0) return false;
            const text = tail(full);
            if (regex) {
                if (s.program.find(text, &s.fuel) orelse false) return true;
                continue;
            }
            s.fuel -|= text.len / 4 + 1;
            if (e.case_sensitive) {
                if (contains(text, key, e.whole_words)) return true;
                continue;
            }
            const a = fold(text, s.buf[0 .. s.buf.len - 4096]);
            const b = fold(key, s.buf[s.buf.len - 4096 ..]);
            if (contains(a, b, e.whole_words)) return true;
        }
        return false;
    }
};

fn tail(s: []const u8) []const u8 {
    if (s.len <= max_scan) return s;
    var i = s.len - max_scan;
    while (i < s.len and s[i] & 0xC0 == 0x80) i += 1;
    return s[i..];
}

fn fold(s: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and out.len - n >= 4) {
        const c = pattern.lower(unicode.decode(s, &i));
        n += unicode.encode(c, out[n..][0..4]);
    }
    return out[0..n];
}

fn contains(text: []const u8, key: []const u8, whole: bool) bool {
    if (key.len == 0) return false;
    var i: usize = 0;
    while (std.mem.findPos(u8, text, i, key)) |at| : (i = at + 1) {
        if (!whole) return true;
        var before: ?u21 = null;
        if (at > 0) {
            var k = at - 1;
            while (k > 0 and text[k] & 0xC0 == 0x80) k -= 1;
            before = unicode.decode(text, &k);
        }
        var k = at + key.len;
        const after: ?u21 = if (k < text.len) unicode.decode(text, &k) else null;
        if (!pattern.isWord(before) and !pattern.isWord(after)) return true;
    }
    return false;
}

test "lorebook: read, write, choose" {
    const testing = std.testing;
    const S = struct {
        var entries: [32]Entry = undefined;
        var keys: [64][]const u8 = undefined;
        var text: [8192]u8 = undefined;
        var entries2: [32]Entry = undefined;
        var keys2: [64][]const u8 = undefined;
        var text2: [8192]u8 = undefined;
        var scan: [2 * max_scan]u8 = undefined;
        var state: [64]u8 = undefined;
        var picks: [32]Pick = undefined;
        var out: [16384]u8 = undefined;

        fn names(books: []const Book, history: []const []const u8, replies: u32, o: Options, buf: []u8) ![]const u8 {
            const f = try activate(books, history, replies, o, &state, &scan, &picks);
            var n: usize = 0;
            for (f.picks) |p| {
                const s = books[p.book].entries[p.entry].name;
                @memcpy(buf[n..][0..s.len], s);
                n += s.len;
            }
            return buf[0..n];
        }
    };
    const raw =
        \\{"name":"B","odd":1,"scan_depth":2,"entries":[
        \\{"keys":["Dragon"],"content":"Dragons fear the moonstone.","name":"d","insertion_order":5,"odd":[2],"extensions":{"mine":3}},
        \\{"keys":["moonstone"],"content":"A blue stone from the caves.","name":"m","insertion_order":1},
        \\{"keys":["caves"],"content":"Deep.","name":"c","insertion_order":9,"extensions":{"exclude_recursion":true}},
        \\{"keys":["/\\bcat(s)?\\b/i"],"content":"Cats.","name":"k"},
        \\{"keys":["king"],"secondary_keys":["castle"],"selective":true,"content":"K","name":"g","extensions":{"selectiveLogic":2}},
        \\{"keys":[],"constant":true,"content":"@@depth 2\n@@role user\n@@nonsense 4\n@@@activate_only_after 3\nAlways","name":"a","insertion_order":0},
        \\{"keys":["שלום"],"content":"H","name":"h","enabled":true},
        \\{"keys":["(?=x)"],"use_regex":true,"content":"x","name":"x"},
        \\{"keys":["dragon"],"content":"off","name":"o","enabled":false}]}
    ;
    const b = try read(raw, .{ .entries = &S.entries, .keys = &S.keys, .text = &S.text });
    try testing.expectEqual(@as(usize, 9), b.entries.len);
    const a = &b.entries[5];
    try testing.expect(a.place == .at_depth and a.depth == 2 and a.role == .user and a.after_replies == 3);
    try testing.expectEqualStrings("Always", a.content);
    var w: std.Io.Writer = .fixed(&S.out);
    try write(&b, &w);
    try testing.expect(values.valid(w.buffered()));
    for ([_][]const u8{ "\"odd\":1", "\"odd\":[2]", "\"mine\":3" }) |s| try testing.expect(std.mem.find(u8, w.buffered(), s) != null);
    const again = try read(w.buffered(), .{ .entries = &S.entries2, .keys = &S.keys2, .text = &S.text2 });
    for ([_][]const Book{ &.{b}, &.{again} }) |books| {
        var buf: [64]u8 = undefined;
        const T = struct { []const []const u8, u32, Options, []const u8 };
        for ([_]T{
            .{ &.{"a DRAGON!"}, 0, .{}, "md" },
            .{ &.{"a DRAGON!"}, 3, .{}, "amd" },
            .{ &.{"a dragon"}, 0, .{ .recursive = false }, "d" },
            // Too far back.
            .{ &.{ "dragon", "x", "y" }, 0, .{}, "" },
            .{ &.{"my Cats sat"}, 0, .{}, "k" },
            .{ &.{"concatenate"}, 0, .{}, "" },
            .{ &.{"the king"}, 0, .{}, "g" },
            .{ &.{ "castle", "the king" }, 0, .{}, "" },
            .{ &.{"אמר שלום"}, 0, .{}, "h" },
            // Room for one only: the one set off by lore goes.
            .{ &.{"dragon"}, 0, .{ .token_budget = 8 }, "d" },
        }) |t| try testing.expectEqualStrings(t[3], try S.names(books, t[0], t[1], t[2], &buf));
        try testing.expectEqual(@as(u32, 1), (try activate(books, &.{"x"}, 0, .{}, &S.state, &S.scan, &S.picks)).bad_patterns);
    }
    const apart = try read(
        \\{"entries":{"0":{"uid":0,"key":["a"],"keysecondary":[],"comment":"n","content":"c","order":7,"position":4,"depth":1,"disable":true,"probability":50}}}
    , .{ .entries = &S.entries, .keys = &S.keys, .text = &S.text });
    try testing.expect(!apart.entries[0].enabled and apart.entries[0].order == 7 and apart.entries[0].depth == 1 and apart.entries[0].probability == 50);
    try testing.expectError(error.NotALorebook, read("{}", .{ .entries = &S.entries, .keys = &S.keys, .text = &S.text }));
}

test "lorebook: patterns made to take forever are stopped" {
    const testing = std.testing;
    const S = struct {
        var scan: [2 * max_scan]u8 = undefined;
        var state: [600]u8 = undefined;
        var picks: [600]Pick = undefined;
        var entries: [500]Entry = undefined;
    };
    for (&S.entries) |*e| e.* = .{ .keys = &.{"/(a{50}|b?){9}x/"}, .content = "c" };
    const long = "a" ** 60_000;
    const f = try activate(&.{.{ .entries = &S.entries }}, &.{ long, long, long }, 0, .{}, &S.state, &S.scan, &S.picks);
    try testing.expect(f.out_of_time and f.picks.len == 0);
}
