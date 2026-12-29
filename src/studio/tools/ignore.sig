//! Names with wildcards, and what a .gitignore says.
//!
//! `Glob` is the pattern of `find_files`: `*` and `?` stay within a name,
//! `**` goes through folders, `[a-z]` is one of a set and `{a,b}` one of
//! several. `Rules` reads .gitignore files the way git documents them:
//! nested files, `!`, a `/` at the end for folders only, and patterns with a
//! `/` in them that begin at the file's own folder. Any case, as on Windows.
//!
//! A pattern is turned into a list of steps, and the places it can be at are
//! moved along the name together. So no pattern takes longer than its length
//! times the name's.
const std = @import("std");
const eql = std.ascii.eqlIgnoreCase;

pub const max_pattern = 400;

const Step = union(enum) {
    letter: u21,
    separator,
    /// `?`
    one,
    /// `*`
    star,
    /// `[...]`: where its inside is in the pattern.
    set: struct { at: u16, len: u16 },
    /// `**/`: at the start of a name, and within one that is passed over.
    folders,
    folders_within,
    /// `**` at the end: whatever is there, but something.
    rest,
    /// Goes on here and at the other place.
    fork: u16,
    jump: u16,
};

pub const Error = error{ TooLong, BadPattern };

pub const Glob = struct {
    text: [max_pattern]u8 = undefined,
    len: usize = 0,
    /// A choice adds two steps for each `,`.
    steps: [2 * max_pattern + 8]Step = undefined,
    n: usize = 0,
    braces: bool = false,
    /// With a `/` in it: compared with the whole path, else with the name.
    whole: bool = false,

    /// For `find_files`: either slash separates.
    pub fn init(self: *Glob, pattern: []const u8) Error!void {
        var p = pattern;
        while (std.mem.startsWith(u8, p, "./") or std.mem.startsWith(u8, p, ".\\")) p = p[2..];
        if (p.len == 0) return error.BadPattern;
        if (p.len > max_pattern) return error.TooLong;
        @memcpy(self.text[0..p.len], p);
        std.mem.replaceScalar(u8, self.text[0..p.len], '\\', '/');
        self.len = p.len;
        var from: usize = 0;
        while (from < self.len and self.text[from] == '/') from += 1;
        if (from == self.len) return error.BadPattern;
        // `src/` means what is in it.
        if (self.text[self.len - 1] == '/') {
            if (self.len + 2 > max_pattern) return error.TooLong;
            @memcpy(self.text[self.len..][0..2], "**");
            self.len += 2;
        }
        self.braces = true;
        self.whole = std.mem.findScalar(u8, self.text[0..self.len], '/') != null;
        self.n = 0;
        _ = try self.compile(from, self.len, 0);
    }
    /// One line of a .gitignore, without its `!` and outer slashes. `\` is
    /// an escape there, and braces are letters.
    fn line(self: *Glob, pattern: []const u8) Error!void {
        if (pattern.len == 0) return error.BadPattern;
        if (pattern.len > max_pattern) return error.TooLong;
        @memcpy(self.text[0..pattern.len], pattern);
        self.len = pattern.len;
        self.braces = false;
        self.n = 0;
        _ = try self.compile(0, self.len, 0);
    }

    fn add(self: *Glob, step: Step) Error!void {
        if (self.n == self.steps.len) return error.TooLong;
        self.steps[self.n] = step;
        self.n += 1;
    }

    /// The steps for `text[from..to]`; within a choice up to its `,` or `}`,
    /// whose place is returned.
    fn compile(self: *Glob, from: usize, to: usize, depth: usize) Error!usize {
        const p = self.text[0..to];
        var i = from;
        while (i < to) {
            const c = p[i];
            if (depth > 0 and (c == ',' or c == '}')) return i;
            switch (c) {
                '/' => {
                    try self.add(.separator);
                    i += 1;
                },
                '?' => {
                    try self.add(.one);
                    i += 1;
                },
                '*' => {
                    var end = i;
                    while (end < to and p[end] == '*') end += 1;
                    const first = i == 0 or p[i - 1] == '/' or (self.braces and (p[i - 1] == '{' or p[i - 1] == ','));
                    if (end - i >= 2 and first and end < to and p[end] == '/') {
                        try self.add(.folders);
                        try self.add(.folders_within);
                        i = end + 1;
                    } else {
                        try self.add(if (end - i >= 2 and first and end == to) .rest else .star);
                        i = end;
                    }
                },
                '[' => {
                    // A `]` right at the start belongs to the set.
                    var begin = i + 1;
                    if (begin < to and (p[begin] == '!' or p[begin] == '^')) begin += 1;
                    const close = std.mem.findScalarPos(u8, p, @min(begin + 1, to), ']') orelse {
                        try self.add(.{ .letter = '[' });
                        i += 1;
                        continue;
                    };
                    try self.add(.{ .set = .{ .at = @intCast(i + 1), .len = @intCast(close - i - 1) } });
                    i = close + 1;
                },
                '{' => {
                    if (!self.braces or !closes(p, i)) {
                        try self.add(.{ .letter = '{' });
                        i += 1;
                        continue;
                    }
                    if (depth == 8) return error.BadPattern;
                    // Each choice but the last: fork, its steps, a jump to
                    // the end. The jumps are chained until that is known.
                    var chain: usize = 0;
                    i += 1;
                    while (true) {
                        const fork = self.n;
                        try self.add(.{ .fork = 0 });
                        i = try self.compile(i, to, depth + 1);
                        if (i >= to) return error.BadPattern;
                        try self.add(.{ .jump = @intCast(chain) });
                        chain = self.n - 1;
                        const last = p[i] == '}';
                        i += 1;
                        // The last choice has no other place to go on at.
                        self.steps[fork] = if (last) .{ .jump = @intCast(fork + 1) } else .{ .fork = @intCast(self.n) };
                        if (last) break;
                    }
                    while (chain != 0) {
                        const before = self.steps[chain].jump;
                        self.steps[chain] = .{ .jump = @intCast(self.n) };
                        chain = before;
                    }
                },
                else => {
                    if (c == '\\' and !self.braces) {
                        // (a lone one at the end matches nothing in git)
                        if (i + 1 == to) return error.BadPattern;
                        i += 1;
                    }
                    const n = @min(std.unicode.utf8ByteSequenceLength(p[i]) catch 1, to - i);
                    try self.add(.{ .letter = fold(std.unicode.utf8Decode(p[i..][0..n]) catch p[i]) });
                    i += n;
                },
            }
        }
        return i;
    }

    /// There is a `}` for the `{` at `at`.
    fn closes(p: []const u8, at: usize) bool {
        var open: usize = 0;
        for (p[at..]) |c| switch (c) {
            '{' => open += 1,
            '}' => {
                open -= 1;
                if (open == 0) return true;
            },
            else => {},
        };
        return false;
    }

    /// `path` as it is below the folder of the search, with either slash.
    pub fn matches(self: *const Glob, path: []const u8) bool {
        return self.run(if (self.whole) path else nameOf(path));
    }

    const Places = [2 * max_pattern + 9]bool;
    fn run(self: *const Glob, subject: []const u8) bool {
        var one: Places = undefined;
        var two: Places = undefined;
        var now = &one;
        var then = &two;
        @memset(now[0 .. self.n + 1], false);
        self.reach(now, 0);
        var i: usize = 0;
        while (i < subject.len) {
            const n = @min(std.unicode.utf8ByteSequenceLength(subject[i]) catch 1, subject.len - i);
            const c: u21 = fold(if (subject[i] == '\\') '/' else std.unicode.utf8Decode(subject[i..][0..n]) catch subject[i]);
            i += n;
            @memset(then[0 .. self.n + 1], false);
            var any = false;
            for (self.steps[0..self.n], 0..) |step, at| {
                if (!now[at]) continue;
                const to: usize = switch (step) {
                    .letter => |l| if (l == c) at + 1 else continue,
                    .separator => if (c == '/') at + 1 else continue,
                    .one => if (c != '/') at + 1 else continue,
                    .star => if (c != '/') at else continue,
                    .set => |s| if (c != '/' and inSet(self.text[s.at..][0..s.len], c)) at + 1 else continue,
                    .folders => if (c != '/') at + 1 else continue,
                    .folders_within => if (c == '/') at - 1 else at,
                    .rest => blk: {
                        self.reach(then, at);
                        break :blk at + 1;
                    },
                    .fork, .jump => continue,
                };
                self.reach(then, to);
                any = true;
            }
            if (!any) return false;
            std.mem.swap(*Places, &now, &then);
        }
        return now[self.n];
    }
    /// Mark a place and those it leads to without a letter.
    fn reach(self: *const Glob, places: *Places, at_: usize) void {
        var at = at_;
        while (!places[at]) {
            places[at] = true;
            if (at == self.n) return;
            at = switch (self.steps[at]) {
                .star => at + 1,
                .folders => at + 2,
                .jump => |to| to,
                .fork => |to| blk: {
                    // Forks nest as deep as braces do.
                    self.reach(places, to);
                    break :blk at + 1;
                },
                else => return,
            };
        }
    }
};

fn fold(c: u21) u21 {
    return if (c < 128) std.ascii.toLower(@intCast(c)) else c;
}
fn inSet(body: []const u8, c: u21) bool {
    var set = body;
    const not = set.len > 1 and (set[0] == '!' or set[0] == '^');
    if (not) set = set[1..];
    var found = false;
    var i: usize = 0;
    var before: ?u21 = null;
    while (i < set.len) {
        if (set[i] == '-' and before != null and i + 1 < set.len) {
            const to = letter(set, i + 1);
            if (c >= before.? and c <= fold(to.c)) found = true;
            i = to.end;
            before = null;
            continue;
        }
        const l = letter(set, i);
        before = fold(l.c);
        if (before.? == c) found = true;
        i = l.end;
    }
    return found != not;
}
fn letter(set: []const u8, at: usize) struct { c: u21, end: usize } {
    const i = if (set[at] == '\\' and at + 1 < set.len) at + 1 else at;
    const n = @min(std.unicode.utf8ByteSequenceLength(set[i]) catch 1, set.len - i);
    return .{ .c = std.unicode.utf8Decode(set[i..][0..n]) catch set[i], .end = i + n };
}
fn nameOf(path: []const u8) []const u8 {
    return if (std.mem.findLastAny(u8, path, "/\\")) |at| path[at + 1 ..] else path;
}

/// Folders that programs fill by themselves. Only names that mean nothing
/// else: `build`, `dist` and `target` are left to the .gitignore.
const built = [_][]const u8{
    "node_modules", "bower_components", "__pycache__", ".venv",   "venv",      ".tox",       ".mypy_cache", ".pytest_cache", ".ruff_cache",
    "zig-out",      "zig-cache",        ".zig-cache",  "sig-out", "sig-cache", ".sig-cache", ".gradle",     ".next",         "$recycle.bin",
};
pub fn isBuilt(name: []const u8) bool {
    for (built) |b| if (eql(b, name)) return true;
    return false;
}

/// The rules that hold where a walk is: one level for each folder on the
/// way. Static storage, about 90 KB.
pub const Rules = struct {
    text: [64 << 10]u8 = undefined,
    used: usize = 0,
    list: [2000]Rule = undefined,
    n: usize = 0,
    levels: [96]Level = undefined,
    depth: usize = 0,
    /// A file with rules, or a line of one, was not followed.
    missed: bool = false,
    glob: Glob = .{},

    const Level = struct { base: usize, rules: usize, text: usize };
    const Rule = struct {
        at: u32,
        len: u16,
        keep: bool,
        folder: bool,
        whole: bool,
        kind: enum { same, ends, glob },
    };

    pub fn reset(self: *Rules) void {
        self.used = 0;
        self.n = 0;
        self.depth = 0;
        self.missed = false;
    }
    /// Where the next file is read into.
    pub fn room(self: *Rules) []u8 {
        return self.text[self.used..];
    }
    /// Go into a folder. `base` is where paths in it begin, as `ignored`
    /// gets them; its .gitignore is the first `len` bytes of `room`.
    pub fn enter(self: *Rules, base: usize, len: usize) void {
        if (self.depth < self.levels.len) self.levels[self.depth] = .{ .base = base, .rules = self.n, .text = self.used } else if (len > 0) self.missed = true;
        self.depth += 1;
        if (len == 0 or self.depth > self.levels.len) return;
        const body = self.text[self.used..][0..len];
        var lines = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, body, "\xEF\xBB\xBF")) body[3..] else body, '\n');
        while (lines.next()) |l| if (parse(l)) |r| {
            if (r.len > max_pattern or self.n == self.list.len) {
                self.missed = true;
                continue;
            }
            self.list[self.n] = r.rule;
            self.list[self.n].at = @intCast(@intFromPtr(r.text.ptr) - @intFromPtr(&self.text));
            self.list[self.n].len = @intCast(r.len);
            self.n += 1;
        };
        self.used += len;
    }
    pub fn leave(self: *Rules) void {
        self.depth -= 1;
        if (self.depth >= self.levels.len) return;
        self.n = self.levels[self.depth].rules;
        self.used = self.levels[self.depth].text;
    }

    const Parsed = struct { rule: Rule, text: []const u8, len: usize };
    fn parse(line_: []const u8) ?Parsed {
        var l = std.mem.trimEnd(u8, line_, "\r");
        // Spaces at the end count only behind a `\`.
        while (l.len > 0 and l[l.len - 1] == ' ') {
            var slashes: usize = 0;
            while (slashes + 1 < l.len and l[l.len - 2 - slashes] == '\\') slashes += 1;
            if (slashes % 2 == 1) break;
            l = l[0 .. l.len - 1];
        }
        if (l.len == 0 or l[0] == '#') return null;
        var r: Rule = .{ .at = 0, .len = 0, .keep = l[0] == '!', .folder = false, .whole = false, .kind = .same };
        if (r.keep) l = l[1..];
        if (std.mem.endsWith(u8, l, "/")) {
            r.folder = true;
            l = l[0 .. l.len - 1];
        }
        r.whole = std.mem.findScalar(u8, l, '/') != null;
        if (std.mem.startsWith(u8, l, "/")) l = l[1..];
        if (l.len == 0) return null;
        // Most lines are a name or an ending: those need no steps.
        if (std.mem.findAny(u8, l, "*?[\\") != null) {
            r.kind = .glob;
            if (!r.whole and l[0] == '*' and l.len > 1 and std.mem.findAny(u8, l[1..], "*?[\\") == null) {
                r.kind = .ends;
                l = l[1..];
            }
        }
        return .{ .rule = r, .text = l, .len = l.len };
    }

    /// The last line that fits a path decides, and a deeper file comes after
    /// the ones above it. A folder that is ignored is not entered, so what
    /// is in it can not be taken back.
    pub fn ignored(self: *Rules, path: []const u8, folder: bool) bool {
        var depth = @min(self.depth, self.levels.len);
        var end = self.n;
        while (depth > 0) {
            depth -= 1;
            const level = self.levels[depth];
            defer end = level.rules;
            if (level.base > path.len) continue;
            const inner = path[level.base..];
            const name = nameOf(inner);
            var i = end;
            while (i > level.rules) {
                i -= 1;
                const r = &self.list[i];
                if (r.folder and !folder) continue;
                const pattern = self.text[r.at..][0..r.len];
                const subject = if (r.whole) inner else name;
                const hit = switch (r.kind) {
                    .same => same(subject, pattern),
                    .ends => std.ascii.endsWithIgnoreCase(subject, pattern),
                    .glob => if (cannot(pattern, subject)) false else if (self.glob.line(pattern)) |_| self.glob.run(subject) else |_| false,
                };
                if (hit) return !r.keep;
            }
        }
        return false;
    }
    /// Told by the first or the last letter alone, for most names: making
    /// the steps of every pattern for every file took longer than the rest.
    fn cannot(pattern: []const u8, subject: []const u8) bool {
        if (subject.len == 0) return false;
        const first = pattern[0];
        if (std.mem.findScalar(u8, "*?[\\/", first) == null and !same(subject[0..1], pattern[0..1])) return true;
        const last = pattern[pattern.len - 1];
        return std.mem.findScalar(u8, "*?]\\/", last) == null and !same(subject[subject.len - 1 ..], pattern[pattern.len - 1 ..]);
    }
    fn same(path: []const u8, pattern: []const u8) bool {
        if (path.len != pattern.len) return false;
        for (path, pattern) |a, b| if ((if (a == '\\') '/' else std.ascii.toLower(a)) != std.ascii.toLower(b)) return false;
        return true;
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

fn fits(pattern: []const u8, path: []const u8) !bool {
    var g: Glob = .{};
    try g.init(pattern);
    return g.matches(path);
}
fn yes(pattern: []const u8, path: []const u8) !void {
    if (!try fits(pattern, path)) {
        std.debug.print("{s} should match {s}\n", .{ pattern, path });
        return error.TestUnexpectedResult;
    }
}
fn no(pattern: []const u8, path: []const u8) !void {
    if (try fits(pattern, path)) {
        std.debug.print("{s} should not match {s}\n", .{ pattern, path });
        return error.TestUnexpectedResult;
    }
}

test "ignore: wildcards" {
    try yes("*.sig", "main.sig");
    try yes("*.sig", "src\\deep\\MAIN.SIG"); // without a slash: the name
    try no("*.sig", "main.sig.bak");
    try yes("m??n.*", "main.sig");
    try no("a?c", "a/c");
    try yes("src/*.sig", "src\\a.sig");
    try no("src/*.sig", "src\\b\\a.sig");
    try no("src/*.sig", "x\\src\\a.sig");
    try yes("src\\*.sig", "src\\a.sig");
    try yes("./src/*.sig", "src\\a.sig");
    try yes("src/**/*.sig", "src\\a.sig");
    try yes("src/**/*.sig", "src\\b\\c\\a.sig");
    try no("src/**/*.sig", "srcs\\b\\a.sig");
    try yes("**/test/*.py", "test\\a.py");
    try yes("**/test/*.py", "a\\b\\test\\a.py");
    try no("**/test/*.py", "a\\mytest\\a.py");
    try yes("src/**", "src\\a\\b");
    try no("src/**", "src");
    try yes("src/", "src\\a\\b");
    try yes("**", "a\\b\\c");
    try yes("a/**/b/**/c", "a\\b\\x\\y\\c");
    try yes("a/**/b/**/c", "a\\b\\b\\c");
    try no("a/**/b/**/c", "a\\x\\c");
    // One letter, not one byte.
    try yes("?.md", "\u{e4}.md");
    try yes("\u{e4}*", "\u{e4}bc");
    try yes("[a-c]1", "B1");
    try no("[!a-c]1", "b1");
    try yes("[]x]", "]");
    try yes("[abc", "[abc");
}

test "ignore: choices" {
    try yes("*.{js,ts}", "a.ts");
    try yes("*.{js,ts}", "a.js");
    try no("*.{js,ts}", "a.jsx");
    try no("*.{js,ts}", "a.");
    try yes("{src,test}/**/*.{c,h}", "test\\x\\y.h");
    try no("{src,test}/**/*.{c,h}", "docs\\y.h");
    try yes("a{b,c{d,e}f,}g", "acefg");
    try yes("a{b,c{d,e}f,}g", "ag");
    try yes("a{b,c{d,e}f,}g", "abg");
    try no("a{b,c{d,e}f,}g", "acdg");
    try yes("{only}", "only");
    try yes("a{b", "a{b");
    try yes("{**/x,y}.c", "p\\q\\x.c");
    try testing.expectError(error.BadPattern, fits("", "a"));
    try testing.expectError(error.BadPattern, fits("/", "a"));
    try testing.expectError(error.TooLong, fits("a" ** 401, "a"));
    try testing.expectError(error.BadPattern, fits("{" ** 9 ++ "a" ++ "}" ** 9, "a"));
}

test "ignore: a hostile pattern takes no time" {
    try no("*a" ** 150 ++ "b", "a" ** 1000);
    try no("**/" ** 100 ++ "b", "a/" ** 400 ++ "a");
}

const R = struct {
    var rules: Rules = .{};
    fn enter(base: []const u8, body: []const u8) void {
        @memcpy(rules.room()[0..body.len], body);
        rules.enter(if (base.len == 0) 0 else base.len + 1, body.len);
    }
};

test "ignore: a file of rules" {
    const r = &R.rules;
    r.reset();
    R.enter("", "\xEF\xBB\xBF# a comment\r\n\r\n*.o\r\nbuild/\r\n/root.txt\r\ndocs/*.html\n!keep.o\n\\#odd\n\\!odd\ntrail   \nspace\\ \n" ++
        "foo/**/bar\nlogs/**\n**/deep/x\n*~\ntemp[0-9]\n!/a/b/again.o\n");
    try testing.expect(r.ignored("a.o", false) and r.ignored("x\\y\\a.O", false));
    try testing.expect(!r.ignored("keep.o", false) and !r.ignored("x\\keep.o", false));
    // Only the folder, not a file of this name.
    try testing.expect(r.ignored("build", true) and r.ignored("x\\build", true) and !r.ignored("build", false));
    try testing.expect(r.ignored("root.txt", false) and !r.ignored("x\\root.txt", false));
    try testing.expect(r.ignored("docs\\a.html", false) and !r.ignored("docs\\x\\a.html", false) and !r.ignored("x\\docs\\a.html", false));
    try testing.expect(r.ignored("#odd", false) and r.ignored("!odd", false) and !r.ignored("# a comment", false));
    try testing.expect(r.ignored("trail", false) and r.ignored("space ", false) and !r.ignored("space", false));
    try testing.expect(r.ignored("foo\\bar", false) and r.ignored("foo\\1\\2\\bar", true) and !r.ignored("foo\\1\\bars", false));
    try testing.expect(r.ignored("logs\\a", false) and !r.ignored("logs", true));
    try testing.expect(r.ignored("deep\\x", false) and r.ignored("1\\2\\deep\\x", false));
    try testing.expect(r.ignored("note.txt~", false) and r.ignored("temp7", true) and !r.ignored("tempx", true));
    try testing.expect(!r.ignored("a\\b\\again.o", false) and r.ignored("a\\again.o", false));
    try testing.expect(!r.missed);
}

test "ignore: nested files, the deeper one decides" {
    const r = &R.rules;
    r.reset();
    R.enter("", "*.log\n/out\n");
    R.enter("sub", "!wanted.log\n/only-here\nlib/a.c\n");
    try testing.expect(r.ignored("sub\\x.log", false) and !r.ignored("sub\\wanted.log", false) and !r.ignored("sub\\deep\\wanted.log", false));
    try testing.expect(r.ignored("sub\\only-here", true) and !r.ignored("sub\\x\\only-here", true));
    try testing.expect(r.ignored("sub\\lib\\a.c", false) and !r.ignored("sub\\x\\lib\\a.c", false));
    try testing.expect(!r.ignored("sub\\out", true));
    // A folder without a file of rules.
    r.enter("sub\\deep".len + 1, 0);
    try testing.expect(r.ignored("sub\\deep\\x.log", false));
    r.leave();
    r.leave();
    // Out of the folder its rules are gone.
    try testing.expect(r.ignored("wanted.log", false) and !r.ignored("only-here", true) and r.ignored("out", true));
    r.leave();
    try testing.expect(r.used == 0 and r.n == 0 and !r.ignored("a.log", false));
}

test "ignore: more rules than fit are said" {
    const r = &R.rules;
    r.reset();
    R.enter("", "a\n" ** 2001);
    try testing.expect(r.missed and r.ignored("a", false));
    for (0..200) |_| r.enter(0, 0);
    for (0..201) |_| r.leave();
    try testing.expect(r.n == 0);
    try testing.expect(isBuilt("Node_Modules") and !isBuilt("target"));
}
