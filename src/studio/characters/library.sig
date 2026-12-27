//! The user's characters and personas on disk: what a list of them shows is
//! kept apart from the cards themselves, so that a thousand cards list at
//! once. One file (a `record_log`); pictures are files beside it, named by
//! `picturePath`, and belong to the caller.
const std = @import("std");
const services = @import("studio_services");
const know = @import("studio_knowledge");
const json = @import("json_pull");
const card_ = @import("card.sig");
const persona_ = @import("persona.sig");
const lorebook = @import("lorebook.sig");
const Card = card_.Card;
const values = know.json_value;
const sys = services.sys;

pub const max_cards = 2048;
pub const max_personas = 64;
/// Of a card in the library, as JSON with its lorebook.
pub const max_card = 2 << 20;
pub const max_about = 8000;

pub fn Text(comptime n: usize) type {
    return struct {
        buf: [n]u8 = undefined,
        len: u16 = 0,
        pub fn get(t: *const @This()) []const u8 {
            return t.buf[0..t.len];
        }
        /// Shortened at a character.
        pub fn cut(s: []const u8) @This() {
            var t: @This() = .{};
            const part = services.text.utf8Prefix(s, n);
            @memcpy(t.buf[0..part.len], part);
            t.len = @intCast(part.len);
            return t;
        }
    };
}

pub const Row = struct {
    id: u64 = 0,
    /// Changes with every new text or picture.
    rev: u32 = 0,
    name: Text(4 * card_.max_name) = .{},
    creator: Text(120) = .{},
    /// The beginning of the creator's notes, else of the description.
    summary: Text(240) = .{},
    /// One a line.
    tags: Text(400) = .{},
    favourite: bool = false,
    picture: bool = false,
    greetings: u16 = 0,
    lore: u16 = 0,
    /// About what the card takes of every prompt.
    tokens: u32 = 0,
    added_ms: i64 = 0,
    changed_ms: i64 = 0,
    used_ms: i64 = 0,
};

pub const Persona = struct {
    id: u64 = 0,
    name: Text(4 * card_.max_name) = .{},
    about: Text(max_about) = .{},
    is_default: bool = false,
};

pub const Error = services.record_log.Error || error{ LibraryFull, NoName, NoSuchCard };

pub fn explain(err: Error) []const u8 {
    return switch (err) {
        error.LibraryFull => "The library is full.",
        error.NoName => "A character needs a name.",
        error.NoSuchCard => "This character was deleted.",
        error.TooLarge => "The character with its lorebook is larger than 2 MB.",
        error.Busy => "The characters are open in another program.",
        error.Damaged => "This character is damaged on the disk.",
        else => "The disk could not be written or read.",
    };
}

const Kind = enum(u8) { row = 1, card, persona, mark };

pub const Library = struct {
    log: services.record_log.Log(8192) = .{},
    rows: [max_cards]Row = undefined,
    n: usize = 0,
    personas: [max_personas]Persona = undefined,
    personas_n: usize = 0,
    buf: [16 * 1024]u8 = undefined,
    text: [12 * 1024]u8 = undefined,

    pub fn open(l: *Library, path: []const u8) Error!void {
        l.log = .{};
        l.n = 0;
        l.personas_n = 0;
        try l.log.open(path);
        errdefer l.log.close();
        for (0..l.log.len) |i| {
            const e = l.log.entries[i];
            if (!e.live or (e.kind != @backingInt(Kind.row) and e.kind != @backingInt(Kind.persona))) continue;
            var kb: [services.record_log.max_key]u8 = undefined;
            const id = std.fmt.parseInt(u64, try l.log.readKey(&e, &kb), 16) catch continue;
            const raw = l.log.read(&e, &l.buf) catch |err| if (err == error.Damaged) "" else return err;
            if (e.kind == @backingInt(Kind.row)) {
                if (l.n == max_cards) return error.LibraryFull;
                l.rows[l.n] = l.decode(id, raw);
                l.n += 1;
            } else if (l.personas_n < max_personas) {
                const p = persona_.read(raw, &l.text) catch continue;
                l.personas[l.personas_n] = .{ .id = id, .name = .cut(p.name), .about = .cut(p.about), .is_default = p.is_default };
                l.personas_n += 1;
            }
        }
    }
    pub fn close(l: *Library) void {
        if (l.log.wantsCompaction()) l.log.compact() catch {};
        l.log.close();
    }

    pub fn find(l: *Library, id: u64) ?*Row {
        for (l.rows[0..l.n]) |*r| if (r.id == id) return r;
        return null;
    }

    /// Keep a card; `id` 0 for a new one. `raw` is `c` as JSON.
    pub fn put(l: *Library, id: u64, c: *const Card, raw: []const u8) Error!*Row {
        if (std.mem.trim(u8, c.get(.name), " \t\r\n").len == 0) return error.NoName;
        if (raw.len > max_card) return error.TooLarge;
        const now = sys.unixMs();
        const r = if (id != 0) l.find(id) orelse return error.NoSuchCard else blk: {
            if (l.n == max_cards) return error.LibraryFull;
            const r = &l.rows[l.n];
            r.* = .{ .added_ms = now };
            while (r.id == 0 or l.find(r.id) != null) r.id = sys.randomU64();
            break :blk r;
        };
        var new = r.*;
        describe(&new, c);
        new.rev +%= 1;
        new.changed_ms = now;
        var kb: [16]u8 = undefined;
        // The card first: a row without one would show and not open.
        try l.log.append(.{ .kind = @backingInt(Kind.card), .key = idText(new.id, &kb), .parts = &.{raw}, .sync = false });
        try l.save(&new, true);
        r.* = new;
        if (id == 0) l.n += 1;
        if (l.log.wantsCompaction()) l.log.compact() catch {};
        return r;
    }
    /// The card's JSON.
    pub fn load(l: *Library, id: u64, out: []u8) Error![]const u8 {
        var kb: [16]u8 = undefined;
        return l.log.read(l.log.find(@backingInt(Kind.card), idText(id, &kb)) orelse return error.NoSuchCard, out);
    }
    pub fn save(l: *Library, r: *const Row, sync: bool) Error!void {
        var w = json.Writer.init(&l.buf);
        w.beginObject();
        w.field("name", r.name.get());
        w.field("creator", r.creator.get());
        w.field("summary", r.summary.get());
        w.field("tags", r.tags.get());
        w.key("favourite");
        w.boolean(r.favourite);
        w.key("picture");
        w.boolean(r.picture);
        inline for (.{ "rev", "greetings", "lore", "tokens", "added_ms", "changed_ms", "used_ms" }) |f| {
            w.key(f);
            w.int(@intCast(@field(r, f)));
        }
        w.endObject();
        if (w.overflow) return error.TooLarge;
        var kb: [16]u8 = undefined;
        try l.log.append(.{ .kind = @backingInt(Kind.row), .key = idText(r.id, &kb), .parts = &.{w.bytes()}, .sync = sync });
    }
    pub fn remove(l: *Library, id: u64) Error!void {
        const i = for (l.rows[0..l.n], 0..) |*r, i| {
            if (r.id == id) break i;
        } else return;
        var kb: [16]u8 = undefined;
        const key = idText(id, &kb);
        try l.log.append(.{ .kind = @backingInt(Kind.row), .key = key, .delete = true });
        try l.log.append(.{ .kind = @backingInt(Kind.card), .key = key, .delete = true });
        std.mem.copyForwards(Row, l.rows[i .. l.n - 1], l.rows[i + 1 .. l.n]);
        l.n -= 1;
    }

    /// `id` 0 for a new one. At most one is the default.
    pub fn putPersona(l: *Library, id: u64, p: persona_.Persona) Error!u64 {
        if (std.mem.trim(u8, p.name, " \t\r\n").len == 0) return error.NoName;
        if (p.about.len > max_about or p.name.len > 4 * card_.max_name) return error.TooLarge;
        const at = for (l.personas[0..l.personas_n], 0..) |*x, i| {
            if (x.id == id and id != 0) break i;
        } else blk: {
            if (l.personas_n == max_personas) return error.LibraryFull;
            break :blk l.personas_n;
        };
        const new: Persona = .{ .id = if (at < l.personas_n) id else sys.randomU64() | 1, .name = .cut(p.name), .about = .cut(p.about), .is_default = p.is_default };
        try l.savePersona(&new);
        l.personas[at] = new;
        if (at == l.personas_n) l.personas_n += 1;
        if (new.is_default) for (l.personas[0..l.personas_n]) |*x| if (x.id != new.id and x.is_default) {
            x.is_default = false;
            try l.savePersona(x);
        };
        return new.id;
    }
    fn savePersona(l: *Library, p: *const Persona) Error!void {
        var w: std.Io.Writer = .fixed(&l.text);
        persona_.write(&.{ .name = p.name.get(), .about = p.about.get(), .is_default = p.is_default }, &w) catch return error.TooLarge;
        var kb: [16]u8 = undefined;
        try l.log.append(.{ .kind = @backingInt(Kind.persona), .key = idText(p.id, &kb), .parts = &.{w.buffered()} });
    }
    pub fn removePersona(l: *Library, id: u64) Error!void {
        const i = for (l.personas[0..l.personas_n], 0..) |*p, i| {
            if (p.id == id) break i;
        } else return;
        var kb: [16]u8 = undefined;
        try l.log.append(.{ .kind = @backingInt(Kind.persona), .key = idText(id, &kb), .delete = true });
        std.mem.copyForwards(Persona, l.personas[i .. l.personas_n - 1], l.personas[i + 1 .. l.personas_n]);
        l.personas_n -= 1;
    }

    /// Something that is done once in the life of a library.
    pub fn once(l: *Library, name: []const u8) Error!bool {
        if (l.log.find(@backingInt(Kind.mark), name) != null) return false;
        try l.log.append(.{ .kind = @backingInt(Kind.mark), .key = name, .parts = &.{"1"} });
        return true;
    }

    fn decode(l: *Library, id: u64, raw: []const u8) Row {
        const v = values.Value.of(if (values.valid(raw)) raw else "{}");
        var a: values.Arena = .{ .buf = &l.text };
        var r: Row = .{ .id = id };
        inline for (.{ "name", "creator", "summary", "tags" }) |f| @field(r, f) = .cut(a.string(v.get(f)) catch "");
        if (r.name.len == 0) r.name = .cut("Character");
        r.favourite = v.get("favourite").boolean() orelse false;
        r.picture = v.get("picture").boolean() orelse false;
        inline for (.{ "rev", "greetings", "lore", "tokens", "added_ms", "changed_ms", "used_ms" }) |f| @field(r, f) = v.get(f).int(@FieldType(Row, f)) orelse 0;
        return r;
    }
};

fn idText(id: u64, out: *[16]u8) []const u8 {
    return std.fmt.bufPrint(out, "{x:0>16}", .{id}) catch unreachable;
}

/// What a list shows of a card.
pub fn describe(r: *Row, c: *const Card) void {
    r.name = .cut(std.mem.trim(u8, c.get(.name), " \t\r\n"));
    r.creator = .cut(c.get(.creator));
    const notes = std.mem.trim(u8, c.get(.creator_notes), " \t\r\n");
    r.summary = .cut(if (notes.len != 0) notes else std.mem.trim(u8, c.get(.description), " \t\r\n"));
    for (r.summary.buf[0..r.summary.len]) |*x| if (x.* < ' ') {
        x.* = ' ';
    };
    r.tags = .{};
    for (c.list(.tags)) |t| {
        if (t.len == 0 or t.len + 1 > r.tags.buf.len - r.tags.len or std.mem.findScalar(u8, t, '\n') != null) continue;
        @memcpy(r.tags.buf[r.tags.len..][0..t.len], t);
        r.tags.buf[r.tags.len + t.len] = '\n';
        r.tags.len += @intCast(t.len + 1);
    }
    r.greetings = @intCast(@intFromBool(c.get(.first_mes).len != 0) + c.list(.alternate_greetings).len);
    r.lore = 0;
    var it = values.Value.of(c.book).get("entries").items();
    while (it.next()) |_| r.lore +|= 1;
    r.tokens = tokensOf(c);
}

/// About what a card adds to every prompt; examples and lore come and go.
pub fn tokensOf(c: *const Card) u32 {
    var n: u32 = 0;
    for ([_]card_.Field{ .name, .description, .personality, .scenario, .system_prompt, .post_history_instructions }) |f| n += lorebook.Counter.rough(null, c.get(f));
    return n + lorebook.Counter.rough(null, c.note.text);
}

test "library: cards, personas and marks come back" {
    const testing = std.testing;
    const S = struct {
        var l: Library = .{};
        var c: Card = .{};
        var mem: [64 << 10]u8 = undefined;
        var out: [64 << 10]u8 = undefined;
    };
    var buf: [sys.path_max]u8 = undefined;
    const t = try sys.tempDir(&buf);
    var pb: [sys.path_max]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, "{s}\\studio-cards-{x}.log", .{ t, sys.randomU64() });
    defer sys.removeFile(path) catch {};
    try S.l.open(path);
    const raw =
        \\{"spec":"chara_card_v2","data":{"name":"Mira","description":"A baker","first_mes":"Hi","alternate_greetings":["Yo"],"tags":["food","kind"],"creator":"me","character_book":{"entries":[{"keys":["x"],"content":"y"}]}}}
    ;
    _ = try card_.read(raw, &S.mem, &S.c);
    const id = (try S.l.put(0, &S.c, raw)).id;
    const two = (try S.l.put(0, &S.c, raw)).id;
    const rev = S.l.find(id).?.rev;
    const again = try S.l.put(id, &S.c, raw);
    try testing.expect(again.id == id and again.rev != rev and S.l.n == 2);
    again.favourite = true;
    try S.l.save(again, false);
    try S.l.remove(two);
    try testing.expectError(error.NoSuchCard, S.l.put(two, &S.c, raw));
    try testing.expectError(error.NoSuchCard, S.l.load(two, &S.out));
    const p = try S.l.putPersona(0, .{ .name = "Sam", .about = "Likes rain", .is_default = true });
    _ = try S.l.putPersona(0, .{ .name = "Kim", .is_default = true });
    try testing.expectError(error.NoName, S.l.putPersona(p, .{ .name = "  " }));
    try testing.expect(try S.l.once("starter"));
    S.l.close();
    try S.l.open(path);
    defer S.l.close();
    try testing.expect(!try S.l.once("starter"));
    try testing.expect(S.l.n == 1 and S.l.personas_n == 2);
    const r = S.l.find(id).?;
    try testing.expectEqualStrings("Mira", r.name.get());
    try testing.expectEqualStrings("food\nkind\n", r.tags.get());
    try testing.expect(r.favourite and r.greetings == 2 and r.lore == 1 and r.tokens > 2);
    try testing.expectEqualStrings(raw, try S.l.load(id, &S.out));
    for (S.l.personas[0..2]) |*x| try testing.expectEqual(x.id != p, x.is_default);
    try S.l.removePersona(p);
    try testing.expectEqual(@as(usize, 1), S.l.personas_n);
}
