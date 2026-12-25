//! The list of knowledge bases: what they are called, how they cut their
//! documents, and what was in them when they were open last, so that a list
//! can be shown without opening any. Also what could not be read, and why.
//! One small file (a `record_log`); the bases are files of their own.
const std = @import("std");
const services = @import("studio_services");
const json = @import("json_pull");
const chunk = @import("chunk.sig");
const values = @import("json_value.sig");

pub const max_bases = 256;
pub const max_name = 200;
pub const max_about = 1000;
pub const max_failures = 256;

pub const Error = services.record_log.Error;

pub const Row = struct {
    id: u64 = 0,
    name_buf: [max_name]u8 = undefined,
    name_len: u16 = 0,
    about_buf: [max_about]u8 = undefined,
    about_len: u16 = 0,
    /// Not 0: the files of one chat, not in the user's list. 1 while the
    /// chat has no lasting number.
    chat: u64 = 0,
    chunk: chunk.Options = .{},
    documents: u32 = 0,
    passages: u32 = 0,
    folders: u32 = 0,
    failed: u32 = 0,
    /// Of the base's file.
    bytes: u64 = 0,
    created_ms: i64 = 0,
    updated_ms: i64 = 0,

    pub fn name(r: *const Row) []const u8 {
        return r.name_buf[0..r.name_len];
    }
    pub fn about(r: *const Row) []const u8 {
        return r.about_buf[0..r.about_len];
    }
    /// False when one of them is too long; then nothing changes.
    pub fn setTexts(r: *Row, name_: []const u8, about_: []const u8) bool {
        if (name_.len > max_name or about_.len > max_about) return false;
        std.mem.copyForwards(u8, r.name_buf[0..name_.len], name_);
        r.name_len = @intCast(name_.len);
        std.mem.copyForwards(u8, r.about_buf[0..about_.len], about_);
        r.about_len = @intCast(about_.len);
        return true;
    }
};

const Kind = enum(u8) { base = 1, failures = 2 };

pub const Catalog = struct {
    log: services.record_log.Log(2048) = .{},
    rows: [max_bases]Row = undefined,
    n: usize = 0,
    buf: [8 * 1024]u8 = undefined,

    pub fn open(c: *Catalog, path: []const u8) Error!void {
        c.log = .{};
        c.n = 0;
        try c.log.open(path);
        errdefer c.log.close();
        for (0..c.log.len) |i| {
            const e = c.log.entries[i];
            if (!e.live or e.kind != @backingInt(Kind.base)) continue;
            if (c.n == max_bases) return error.Full;
            var kb: [services.record_log.max_key]u8 = undefined;
            const id = std.fmt.parseInt(u64, try c.log.readKey(&e, &kb), 16) catch continue;
            // A damaged description costs the name, not the base.
            const raw = c.log.read(&e, &c.buf) catch |err| if (err == error.Damaged) "" else return err;
            c.rows[c.n] = decode(id, raw);
            c.n += 1;
        }
    }
    pub fn close(c: *Catalog) void {
        if (c.log.wantsCompaction()) c.log.compact() catch {};
        c.log.close();
    }

    pub fn all(c: *Catalog) []Row {
        return c.rows[0..c.n];
    }
    pub fn find(c: *Catalog, id: u64) ?*Row {
        for (c.all()) |*r| if (r.id == id) return r;
        return null;
    }

    /// A new one. The row is kept even when it could not be written.
    pub fn add(c: *Catalog, name: []const u8, about: []const u8, chat: u64) (Error || error{TooLong})!*Row {
        if (c.n == max_bases) return error.Full;
        const r = &c.rows[c.n];
        const now = services.sys.unixMs();
        r.* = .{ .chat = chat, .created_ms = now, .updated_ms = now };
        if (!r.setTexts(name, about)) return error.TooLong;
        while (r.id == 0 or c.find(r.id) != null) r.id = services.sys.randomU64();
        try c.save(r);
        c.n += 1;
        return r;
    }

    /// Keep a changed row. Counts may be saved without waiting for the disk.
    pub fn save(c: *Catalog, r: *const Row) Error!void {
        return c.write(r, true);
    }
    pub fn saveLater(c: *Catalog, r: *const Row) Error!void {
        return c.write(r, false);
    }
    fn write(c: *Catalog, r: *const Row, sync: bool) Error!void {
        var w = json.Writer.init(&c.buf);
        w.beginObject();
        w.field("name", r.name());
        w.field("about", r.about());
        var idb: [16]u8 = undefined;
        w.field("chat", idText(r.chat, &idb));
        const numbers = .{
            .{ "max", r.chunk.max },       .{ "min", r.chunk.min },         .{ "overlap", r.chunk.overlap },
            .{ "documents", r.documents }, .{ "passages", r.passages },     .{ "folders", r.folders },
            .{ "failed", r.failed },       .{ "bytes", r.bytes },           .{ "created_ms", r.created_ms },
            .{ "updated_ms", r.updated_ms },
        };
        inline for (numbers) |x| {
            w.key(x[0]);
            w.int(@intCast(x[1]));
        }
        w.endObject();
        if (w.overflow) return error.TooLarge;
        var kb: [16]u8 = undefined;
        try c.log.append(.{ .kind = @backingInt(Kind.base), .key = idText(r.id, &kb), .parts = &.{w.bytes()}, .sync = sync });
    }

    pub fn remove(c: *Catalog, id: u64) Error!void {
        const i = for (c.all(), 0..) |*r, i| {
            if (r.id == id) break i;
        } else return;
        var kb: [16]u8 = undefined;
        const key = idText(id, &kb);
        try c.log.append(.{ .kind = @backingInt(Kind.base), .key = key, .delete = true });
        if (c.log.find(@backingInt(Kind.failures), key) != null) try c.log.append(.{ .kind = @backingInt(Kind.failures), .key = key, .delete = true });
        std.mem.copyForwards(Row, c.rows[i .. c.n - 1], c.rows[i + 1 .. c.n]);
        c.n -= 1;
    }

    /// What could not be read, as the caller wrote it.
    pub fn saveFailures(c: *Catalog, id: u64, text: []const u8) Error!void {
        var kb: [16]u8 = undefined;
        const key = idText(id, &kb);
        const known = c.log.find(@backingInt(Kind.failures), key) != null;
        if (text.len == 0 and !known) return;
        try c.log.append(.{ .kind = @backingInt(Kind.failures), .key = key, .parts = &.{text}, .delete = text.len == 0, .sync = false });
    }
    pub fn failures(c: *Catalog, id: u64, out: []u8) Error![]const u8 {
        var kb: [16]u8 = undefined;
        return c.log.read(c.log.find(@backingInt(Kind.failures), idText(id, &kb)) orelse return "", out);
    }
};

fn idText(id: u64, out: *[16]u8) []const u8 {
    return std.fmt.bufPrint(out, "{x:0>16}", .{id}) catch unreachable;
}

fn decode(id: u64, raw: []const u8) Row {
    const v = values.Value.of(if (values.valid(raw)) raw else "{}");
    var r: Row = .{ .id = id };
    var tb: [max_name + max_about]u8 = undefined;
    var a: values.Arena = .{ .buf = &tb };
    const name = a.string(v.get("name")) catch "";
    const about = a.string(v.get("about")) catch "";
    if (!r.setTexts(if (name.len == 0) "Knowledge base" else name, about)) _ = r.setTexts("Knowledge base", "");
    r.chat = std.fmt.parseInt(u64, v.get("chat").escaped() orelse "0", 16) catch 0;
    r.chunk = .{ .max = v.get("max").int(u32) orelse 2000, .min = v.get("min").int(u32) orelse 500, .overlap = v.get("overlap").int(u32) orelse 240 };
    inline for (.{ "documents", "passages", "folders", "failed" }) |f| @field(r, f) = v.get(f).int(u32) orelse 0;
    r.bytes = v.get("bytes").int(u64) orelse 0;
    r.created_ms = v.get("created_ms").int(i64) orelse 0;
    r.updated_ms = v.get("updated_ms").int(i64) orelse 0;
    return r;
}

test "catalog: names, counts and failures come back" {
    const testing = std.testing;
    const T = struct {
        var c: Catalog = .{};
        var out: [256]u8 = undefined;
    };
    var temp: @import("test_support.sig").Temp = .{};
    try temp.init();
    defer temp.deinit();
    var pb: [services.sys.path_max]u8 = undefined;
    const path = temp.sub(&pb, "list.log");
    try T.c.open(path);
    const id = (try T.c.add("Fruit \"and\" \u{5e4}\u{5e8}\u{5d9}", "all\nof it", 0)).id;
    const gone = (try T.c.add("Gone", "", 7)).id;
    const r = T.c.find(id).?;
    r.documents = 12;
    r.chunk.max = 900;
    try T.c.save(r);
    try T.c.saveFailures(id, "a\tb");
    try T.c.saveFailures(gone, "x");
    try T.c.remove(gone);
    try testing.expectError(error.TooLong, T.c.add("x" ** 201, "", 0));
    T.c.close();
    try T.c.open(path);
    defer T.c.close();
    try testing.expectEqual(@as(usize, 1), T.c.n);
    const again = T.c.find(id).?;
    try testing.expectEqualStrings("Fruit \"and\" \u{5e4}\u{5e8}\u{5d9}", again.name());
    try testing.expectEqualStrings("all\nof it", again.about());
    try testing.expect(again.documents == 12 and again.chunk.max == 900 and again.chunk.min == 500);
    try testing.expectEqualStrings("a\tb", try T.c.failures(id, &T.out));
    try testing.expectEqualStrings("", try T.c.failures(gone, &T.out));
}
