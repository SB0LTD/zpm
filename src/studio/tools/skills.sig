//! Skills: folders with a SKILL.md that says when it is useful and what to
//! do. The model sees names and descriptions; the full text is loaded when
//! asked for.
//!
//! A skill's text is instructions the user chose to install, so it goes to
//! the model as such, but it can grant nothing: its calls pass the policy
//! like all others. Skills from a project folder count only after the user
//! trusted that folder; links out of a source are not followed.
const std = @import("std");
const services = @import("studio_services");
const paths = @import("paths.sig");
const files = @import("files.sig");
const json = @import("json.sig");
const sys = services.sys;
const text = services.text;

pub const max_file = 512 << 10;
pub const max_body = 256 << 10;
/// Of one skill in one message.
pub const max_loaded = 32_000;

pub const Error = paths.Error || error{ BadSkill, TooMany, TextFull, TooBig, NoSuchSkill, Disabled };

pub const Source = enum {
    /// The user's own, editable here. Earlier sources win over later ones.
    personal,
    claude,
    project,
    built_in,
};

pub const Problem = enum {
    none,
    no_front_matter,
    bad_name,
    /// The name inside is not the folder's.
    other_name,
    no_description,
    description_too_long,
    too_big,
    not_text,
    unreadable,
    /// Another skill of the same name comes first.
    shadowed,

    pub fn explain(self: Problem) []const u8 {
        return switch (self) {
            .none => "",
            .no_front_matter => "SKILL.md does not begin with --- and its fields.",
            .bad_name => "A name has 1 to 64 small letters, digits and single hyphens.",
            .other_name => "The name in SKILL.md is not the folder's name.",
            .no_description => "The description is missing.",
            .description_too_long => "The description has more than 1,024 characters.",
            .too_big => "SKILL.md is too big.",
            .not_text => "SKILL.md is not UTF-8 text.",
            .unreadable => "SKILL.md cannot be read. Links are not followed.",
            .shadowed => "Another skill with this name is used instead.",
        };
    }
};

pub const Head = struct {
    name: []const u8 = "",
    description: []const u8 = "",
    /// The model may load it by itself.
    automatic: bool = true,
    /// Offered in the user's menu.
    in_menu: bool = true,
    body: []const u8 = "",
};

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name, 0..) |c, i| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
        if (c == '-' and name[i - 1] == '-') return false;
    }
    return true;
}

/// Read a SKILL.md. `scratch` holds a description written over more lines.
pub fn parse(raw: []const u8, scratch: []u8) error{ NoFrontMatter, NotText }!Head {
    if (!std.unicode.utf8ValidateSlice(raw) or std.mem.findScalar(u8, raw, 0) != null) return error.NotText;
    var it: Lines = .{ .rest = std.mem.cutPrefix(u8, raw, "\u{feff}") orelse raw };
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, it.next() orelse "", " \t"), "---")) return error.NoFrontMatter;
    var head: Head = .{};
    var used: usize = 0;
    var line = it.next() orelse return error.NoFrontMatter;
    while (!std.mem.eql(u8, std.mem.trimEnd(u8, line, " \t"), "---")) {
        const colon = std.mem.findScalar(u8, line, ':');
        if (colon == null or line[0] == ' ' or line[0] == '\t' or line[0] == '#') {
            line = it.next() orelse return error.NoFrontMatter;
            continue;
        }
        const key = line[0..colon.?];
        var value = std.mem.trim(u8, line[colon.? + 1 ..], " \t");
        const from = used;
        const block = value.len > 0 and (value[0] == '>' or value[0] == '|');
        if (block) value = "";
        if (block or value.len == 0 or value[0] != '"') {
            // Indented lines go on with the value.
            var more = it.next() orelse return error.NoFrontMatter;
            while (more.len == 0 or more[0] == ' ' or more[0] == '\t') {
                for ([_][]const u8{ value, if (value.len > 0) " " else "", std.mem.trim(u8, more, " \t") }) |part| {
                    const n = @min(part.len, scratch.len - used);
                    @memcpy(scratch[used..][0..n], part[0..n]);
                    used += n;
                }
                value = "";
                const joined = used > from;
                more = it.next() orelse return error.NoFrontMatter;
                if (joined and (more.len > 0 and (more[0] == ' ' or more[0] == '\t')) and used < scratch.len) {
                    scratch[used] = ' ';
                    used += 1;
                }
            }
            line = more;
            if (used > from) value = std.mem.trim(u8, scratch[from..used], " ");
        } else line = it.next() orelse return error.NoFrontMatter;
        if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) value = value[1 .. value.len - 1];
        if (std.mem.eql(u8, key, "name")) head.name = value;
        if (std.mem.eql(u8, key, "description")) head.description = value;
        if (std.mem.eql(u8, key, "disable-model-invocation")) head.automatic = !std.mem.eql(u8, value, "true");
        if (std.mem.eql(u8, key, "user-invocable")) head.in_menu = !std.mem.eql(u8, value, "false");
    }
    head.body = std.mem.trim(u8, it.rest, "\r\n");
    return head;
}

const Lines = struct {
    rest: []const u8,
    done: bool = false,
    fn next(self: *Lines) ?[]const u8 {
        if (self.done) return null;
        const end = std.mem.findScalar(u8, self.rest, '\n') orelse {
            self.done = true;
            const last = self.rest;
            self.rest = "";
            return last;
        };
        defer self.rest = self.rest[end + 1 ..];
        return std.mem.trimEnd(u8, self.rest[0..end], "\r");
    }
};

/// A SKILL.md from an editor's fields.
pub fn write(name: []const u8, description: []const u8, body: []const u8, out: []u8) Error![]const u8 {
    if (!validName(name) or description.len == 0 or body.len > max_body) return error.BadSkill;
    if ((std.unicode.utf8CountCodepoints(description) catch return error.BadSkill) > 1024) return error.BadSkill;
    // One line in quotes; a line break would start another field.
    if (std.mem.findAny(u8, description, "\r\n\"") != null or !std.unicode.utf8ValidateSlice(body)) return error.BadSkill;
    return std.fmt.bufPrint(out, "---\nname: {s}\ndescription: \"{s}\"\n---\n\n{s}\n", .{ name, description, body }) catch error.TooBig;
}

pub const Entry = struct {
    name: []const u8,
    description: []const u8,
    source: Source,
    automatic: bool,
    in_menu: bool,
    problem: Problem,
    enabled: bool,
    /// Which source folder, for loading.
    place: u8,

    pub fn usable(self: *const Entry) bool {
        return self.enabled and self.problem == .none;
    }
};

/// About 1.5 MB: static storage.
pub const Catalog = struct {
    shares: paths.Shares = .{},
    sources: [16]struct { source: Source, sub: [260]u8, sub_len: usize } = undefined,
    source_len: usize = 0,
    list: [300]Entry = undefined,
    len: usize = 0,
    arena: [512 << 10]u8 = undefined,
    used: usize = 0,
    file: [max_file + 1]u8 = undefined,
    scratch: [8 << 10]u8 = undefined,

    /// `sub` is below `base`, such as ".claude\\skills" in a project the user
    /// trusts; links there are not followed. A missing folder is no error.
    pub fn addSource(self: *Catalog, source: Source, base: []const u8, sub: []const u8) Error!void {
        if (self.source_len == self.sources.len or sub.len > 260) return error.TooMany;
        self.shares.add(self.source_len + 1, base, false) catch |err| return if (err == error.NotFound) {} else err;
        const s = &self.sources[self.source_len];
        s.source = source;
        @memcpy(s.sub[0..sub.len], sub);
        if (sys.separator != '\\') std.mem.replaceScalar(u8, s.sub[0..sub.len], '\\', sys.separator);
        s.sub_len = sub.len;
        self.source_len += 1;
    }
    pub fn clearSources(self: *Catalog) void {
        self.shares = .{};
        self.source_len = 0;
        self.len = 0;
    }

    /// Look at all sources again. `enabled` answers from the settings.
    pub fn scan(self: *Catalog, ctx: anytype, comptime enabled: fn (@TypeOf(ctx), Source, []const u8) bool) Error!void {
        self.len = 0;
        self.used = 0;
        for (self.sources[0..self.source_len], 0..) |*s, i| {
            var full: [sys.path_max]u8 = undefined;
            const place = self.shares.locate(i + 1, if (s.sub_len == 0) "." else s.sub[0..s.sub_len], .read, &full) catch continue;
            const h = self.shares.open(place, .folder) catch continue;
            paths.close(h);
            var dir: sys.Dir = .{};
            dir.open(place.full) catch continue;
            defer dir.close();
            while (dir.next() catch null) |e| {
                if (!e.directory or e.reparse or e.name[0] == '.') continue;
                if (self.len == self.list.len) return error.TooMany;
                var entry: Entry = .{ .name = try self.keep(e.name[0..@min(e.name.len, 80)]), .description = "", .source = s.source, .automatic = false, .in_menu = false, .problem = .none, .enabled = false, .place = @intCast(i) };
                const raw = self.open(&entry) catch |err| {
                    if (err == error.NotFound) continue;
                    entry.problem = if (err == error.TooBig) .too_big else .unreadable;
                    self.push(entry);
                    continue;
                };
                self.judge(&entry, raw) catch |err| switch (err) {
                    error.NoFrontMatter => entry.problem = .no_front_matter,
                    error.NotText => entry.problem = .not_text,
                    error.TextFull => return error.TextFull,
                };
                entry.enabled = enabled(ctx, entry.source, entry.name);
                self.push(entry);
            }
        }
        // Of two with one name the earlier source's is used.
        for (self.list[0..self.len], 0..) |*e, i| for (self.list[0..self.len], 0..) |*o, j| {
            if (i == j or e.problem != .none or o.problem != .none or !std.mem.eql(u8, e.name, o.name)) continue;
            if (@backingInt(o.source) < @backingInt(e.source) or (o.source == e.source and j < i)) e.problem = .shadowed;
        };
    }

    fn judge(self: *Catalog, entry: *Entry, raw: []const u8) !void {
        const head = try parse(raw, &self.scratch);
        entry.automatic = head.automatic;
        entry.in_menu = head.in_menu;
        entry.problem = if (!validName(head.name)) .bad_name else if (!std.mem.eql(u8, head.name, entry.name)) .other_name else if (head.description.len == 0) .no_description else if ((std.unicode.utf8CountCodepoints(head.description) catch 9999) > 1024) .description_too_long else if (head.body.len > max_body) .too_big else .none;
        // One line without hidden characters: it stands in every prompt.
        var clean: [4200]u8 = undefined;
        const d = json.plain(head.description, clean.len, &clean);
        entry.description = try self.keep(d);
        std.mem.replaceScalar(u8, self.arena[self.used - d.len .. self.used], '\n', ' ');
    }
    fn push(self: *Catalog, entry: Entry) void {
        self.list[self.len] = entry;
        self.len += 1;
    }
    fn keep(self: *Catalog, bytes: []const u8) error{TextFull}![]const u8 {
        if (bytes.len > self.arena.len - self.used) return error.TextFull;
        @memcpy(self.arena[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
        return self.arena[self.used - bytes.len .. self.used];
    }

    fn open(self: *Catalog, entry: *const Entry) Error![]const u8 {
        const s = &self.sources[entry.place];
        var sub: [512]u8 = undefined;
        const p = std.fmt.bufPrint(&sub, sys.local("{s}\\{s}\\SKILL.md"), .{ if (s.sub_len == 0) "." else s.sub[0..s.sub_len], entry.name }) catch return error.PathTooLong;
        var full: [sys.path_max]u8 = undefined;
        const h = try self.shares.open(try self.shares.locate(@as(u64, entry.place) + 1, p, .read, &full), .file);
        defer paths.close(h);
        return files.loadInto(h, &self.file) catch |err| switch (err) {
            error.TooBig => error.TooBig,
            else => error.IoFailed,
        };
    }

    pub fn find(self: *const Catalog, name: []const u8) ?*const Entry {
        for (self.list[0..self.len]) |*e| if (e.problem == .none and std.mem.eql(u8, e.name, name)) return e;
        return null;
    }

    /// The full instructions, up to `max_loaded` bytes; read again from disk.
    /// `by_model`: the skill's own rule about automatic use applies.
    pub fn load(self: *Catalog, name: []const u8, by_model: bool) Error!struct { body: []const u8, complete: bool } {
        const e = self.find(name) orelse return error.NoSuchSkill;
        if (!e.enabled or (by_model and !e.automatic)) return error.Disabled;
        const head = parse(try self.open(e), &self.scratch) catch return error.BadSkill;
        if (!std.mem.eql(u8, head.name, name)) return error.BadSkill;
        const body = text.utf8Prefix(head.body, max_loaded);
        return .{ .body = body, .complete = body.len == head.body.len };
    }

    /// For the prompt: one line for each skill the model may load.
    pub fn describe(self: *const Catalog, out: []u8) error{Full}![]const u8 {
        var w: std.Io.Writer = .fixed(out);
        for (self.list[0..self.len]) |*e| if (e.usable() and e.automatic) w.print("- {s}: {s}\n", .{ e.name, e.description }) catch return error.Full;
        return w.buffered();
    }

    /// Skills the user named with @ in this message, not in code or quotes.
    pub fn mentioned(self: *const Catalog, message: []const u8, out: []*const Entry) []const *const Entry {
        var n: usize = 0;
        var fence = false;
        var lines = std.mem.splitScalar(u8, message, '\n');
        while (lines.next()) |line| {
            const body = std.mem.trimStart(u8, line, " \t");
            if (std.mem.startsWith(u8, body, "```") or std.mem.startsWith(u8, body, "~~~")) {
                fence = !fence;
                continue;
            }
            if (fence or std.mem.startsWith(u8, body, ">") or std.mem.startsWith(u8, line, "    ")) continue;
            var ticks = false;
            for (line, 0..) |c, i| {
                if (c == '`') ticks = !ticks;
                if (c != '@' or ticks or (i > 0 and !std.ascii.isWhitespace(line[i - 1]) and line[i - 1] != '(')) continue;
                var end = i + 1;
                while (end < line.len and (std.ascii.isLower(line[end]) or std.ascii.isDigit(line[end]) or line[end] == '-')) end += 1;
                const e = self.find(std.mem.trimEnd(u8, line[i + 1 .. end], "-")) orelse continue;
                if (!e.enabled or n == out.len or std.mem.findScalar(*const Entry, out[0..n], e) != null) continue;
                out[n] = e;
                n += 1;
            }
        }
        return out[0..n];
    }
};

const testing = std.testing;
const support = @import("test_support.sig");
fn allOn(_: void, _: Source, name: []const u8) bool {
    return !std.mem.eql(u8, name, "off");
}

test "skills: front matter" {
    var scratch: [300]u8 = undefined;
    const h = try parse("\u{feff}---\r\nname: a-b\r\ndescription: >\r\n  two\r\n  lines\r\nuser-invocable: false\r\n# note\r\n---\r\nDo it.\r\n", &scratch);
    try testing.expectEqualStrings("a-b", h.name);
    try testing.expectEqualStrings("two lines", h.description);
    try testing.expectEqualStrings("Do it.", h.body);
    try testing.expect(!h.in_menu and h.automatic);
    try testing.expectEqualStrings("x: y", (try parse("---\nname: a\ndescription: \"x: y\"\n---\n", &scratch)).description);
    try testing.expectError(error.NoFrontMatter, parse("name: a", &scratch));
    try testing.expectError(error.NoFrontMatter, parse("---\nname: a\n", &scratch));
    try testing.expectError(error.NoFrontMatter, parse("---\ndescription: >\n  a", &scratch));
    for ([_][]const u8{ "", "My Skill", "-a", "a-", "a--b", "../a", "a" ** 65, "\u{e9}" }) |n| try testing.expect(!validName(n));
    var out: [500]u8 = undefined;
    const made = try write("note", "Takes notes: short ones", "Body", &out);
    try testing.expectEqualStrings("Takes notes: short ones", (try parse(made, &scratch)).description);
    try testing.expectError(error.BadSkill, write("note", "a\nname: other", "x", &out));
}

test "skills: sources, problems, loading, mentions" {
    const s = struct {
        var c: Catalog = .{};
    };
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    try temp.write("mine\\notes\\SKILL.md", "---\nname: notes\ndescription: Mine\u{200b} first\n---\nMy text");
    try temp.write("mine\\off\\SKILL.md", "---\nname: off\ndescription: d\n---\nx");
    try temp.write("mine\\wrong\\SKILL.md", "---\nname: other\ndescription: d\n---\nx");
    try temp.write("mine\\plain\\SKILL.md", "no fields");
    try temp.write("mine\\hand\\SKILL.md", "---\nname: hand\ndescription: d\ndisable-model-invocation: true\n---\nx");
    try temp.write("proj\\.claude\\skills\\notes\\SKILL.md", "---\nname: notes\ndescription: Theirs\n---\nTheir text");
    try temp.write("proj\\.claude\\skills\\long\\SKILL.md", "---\nname: long\ndescription: d\n---\n" ++ "abcdefgh" ** 5000);
    try temp.folder("mine\\empty");
    var a: [sys.path_max]u8 = undefined;
    var b: [sys.path_max]u8 = undefined;
    try s.c.addSource(.project, temp.sub(&b, "proj"), ".claude\\skills");
    try s.c.addSource(.personal, temp.sub(&a, "mine"), "");
    try s.c.addSource(.claude, temp.sub(&a, "nowhere"), "");
    try s.c.scan({}, allOn);
    try testing.expectEqual(@as(usize, 7), s.c.len);
    try testing.expectEqualStrings("My text", (try s.c.load("notes", true)).body);
    try testing.expectError(error.Disabled, s.c.load("off", true));
    try testing.expectError(error.Disabled, s.c.load("hand", true));
    _ = try s.c.load("hand", false);
    try testing.expectError(error.NoSuchSkill, s.c.load("wrong", true));
    try testing.expectError(error.NoSuchSkill, s.c.load(support.os("..\\proj"), true));
    const long = try s.c.load("long", true);
    try testing.expect(!long.complete and long.body.len == max_loaded);
    var problems: usize = 0;
    for (s.c.list[0..s.c.len]) |e| problems += @intFromBool(e.problem != .none);
    try testing.expectEqual(@as(usize, 3), problems);
    var out: [500]u8 = undefined;
    const d = try s.c.describe(&out);
    try testing.expect(std.mem.find(u8, d, "- notes: Mine first\n") != null and std.mem.find(u8, d, "hand") == null and std.mem.find(u8, d, "off") == null);
    var found: [4]*const Entry = undefined;
    try testing.expectEqual(@as(usize, 2), s.c.mentioned("Use @notes, then (@hand) @notes @off me@long\n> @long\n`@long`\n```\n@long\n```", &found).len);
}
