//! The studio's recipes and their runs, kept in one file (`record_log`).
//!
//! Each saving names the revision it began from. When another editor saved
//! in between, nothing is written and the answer is `Changed`, so that the
//! user can choose which one to keep.
//!
//! One thread at a time. A run is a line here; its rows are in its folder,
//! which this file never touches.
const std = @import("std");
const json = @import("json_pull");
const services = @import("studio_services");
const rows = @import("rows.sig");
const Log = services.record_log.Log;
const sys = services.sys;
const Value = rows.Value;

pub const Error = services.record_log.Error || error{
    NotFound,
    /// Somebody else saved it since it was opened.
    Changed,
    /// Not a recipe, or not a run.
    BadFile,
};
pub const Id = [16]u8;

pub const Recipe = struct {
    id: Id,
    revision: u64,
    changed_ms: i64,
    steps: u32,
    name_len: u8,
    name_buf: [120]u8,
    pub fn name(r: *const Recipe) []const u8 {
        return r.name_buf[0..r.name_len];
    }
};
pub const Run = struct {
    id: Id,
    recipe: Id,
    started_ms: i64,
    ended_ms: i64 = 0,
    rows: u64 = 0,
    asked: u64 = 0,
    preview: bool = false,
    /// A `runner.Status`, by name; one that was running when the app ended
    /// can be opened again.
    status: []const u8,
    folder: []const u8,
};

const kind_recipe = 1;
const kind_run = 2;

/// `capacity` recipes and runs together, a power of two; `text` bytes for
/// the largest recipe. Static storage.
pub fn Library(comptime capacity: usize, comptime text: usize) type {
    return struct {
        const Self = @This();
        log: Log(capacity) = .{},
        buf: [text + 1024]u8 = undefined,

        pub fn open(s: *Self, path: []const u8) Error!void {
            try s.log.open(path);
        }
        pub fn close(s: *Self) void {
            s.log.close();
        }

        fn newId() Id {
            var out: Id = undefined;
            _ = std.fmt.bufPrint(&out, "{x:0>16}", .{sys.randomU64()}) catch unreachable;
            return out;
        }

        /// A new recipe out of what `Recipe.save` wrote.
        pub fn create(s: *Self, file: []const u8) Error!Id {
            const id = newId();
            _ = try s.put(id, 1, file);
            return id;
        }
        /// `from`: the revision that was opened or saved last. Returns the
        /// new one.
        pub fn save(s: *Self, id: Id, from: u64, file: []const u8) Error!u64 {
            const now = (try s.load(id, &.{})).revision;
            if (now != from) return error.Changed;
            return s.put(id, from + 1, file);
        }
        fn put(s: *Self, id: Id, revision: u64, file: []const u8) Error!u64 {
            if (!rows.valid(file) or !rows.get(file, "format").is("sbai-recipe")) return error.BadFile;
            if (file.len > text) return error.TooLarge;
            var count: usize = 0;
            var it = rows.get(file, "steps").items();
            while (it.next()) |_| count += 1;
            // What the list shows comes first, so that it is read alone.
            var head: [1000]u8 = undefined;
            var w = json.Writer.init(&head);
            w.beginObject();
            w.key("revision");
            w.int(@intCast(revision));
            w.key("steps");
            w.int(@intCast(count));
            w.key("name");
            const name = rows.get(file, "name");
            w.raw(if (name.kind() == .string and name.raw.len < 800) name.raw else "\"\"");
            w.endObject();
            if (w.overflow) return error.TooLarge;
            var len: [4]u8 = undefined;
            std.mem.writeInt(u32, &len, @intCast(w.len), .little);
            try s.log.append(.{ .kind = kind_recipe, .key = &id, .parts = &.{ &len, w.bytes(), file } });
            s.tidy();
            return revision;
        }
        fn tidy(s: *Self) void {
            // Failing leaves the longer file as it was.
            if (s.log.wantsCompaction()) s.log.compact() catch {};
        }

        pub const Loaded = struct { revision: u64, file: []const u8 };
        /// Into `out`; an empty `out`: only the revision.
        pub fn load(s: *Self, id: Id, out: []u8) Error!Loaded {
            const e = s.log.find(kind_recipe, &id) orelse return error.NotFound;
            const all = try s.log.read(e, &s.buf);
            const h = try split(all);
            const file = all[4 + h.len ..];
            const revision = rows.get(h, "revision").int(u64) orelse return error.Damaged;
            if (out.len == 0) return .{ .revision = revision, .file = "" };
            if (out.len < file.len) return error.BufferTooSmall;
            @memcpy(out[0..file.len], file);
            return .{ .revision = revision, .file = out[0..file.len] };
        }
        fn split(all: []const u8) error{Damaged}![]const u8 {
            if (all.len < 4) return error.Damaged;
            const n = std.mem.readInt(u32, all[0..4], .little);
            if (n > all.len - 4 or !rows.valid(all[4..][0..n])) return error.Damaged;
            return all[4..][0..n];
        }

        /// Newest first; as many as fit. Returns how many there are.
        pub fn recipes(s: *Self, out: []Recipe) Error!usize {
            var n: usize = 0;
            var total: usize = 0;
            for (s.log.entries[0..s.log.len]) |*e| {
                if (!e.live or e.kind != kind_recipe or e.key_len != 16) continue;
                total += 1;
                var key: [services.record_log.max_key]u8 = undefined;
                var room: [1004]u8 = undefined;
                const h = split(try s.log.readPart(e, 0, room[0..@min(room.len, e.value_len)])) catch continue;
                var x: Recipe = .{
                    .id = (try s.log.readKey(e, &key))[0..16].*,
                    .revision = rows.get(h, "revision").int(u64) orelse 0,
                    .changed_ms = e.time_ms,
                    .steps = rows.get(h, "steps").int(u32) orelse 0,
                    .name_len = 0,
                    .name_buf = undefined,
                };
                var full: [800]u8 = undefined;
                var a: rows.Arena = .{ .buf = &full };
                const name = rows.cut(a.string(rows.get(h, "name")) catch "", x.name_buf.len);
                @memcpy(x.name_buf[0..name.len], name);
                x.name_len = @intCast(name.len);
                insert(Recipe, "changed_ms", out, &n, x);
            }
            return total;
        }
        fn insert(comptime X: type, comptime by: []const u8, out: []X, n: *usize, x: X) void {
            var at = n.*;
            while (at > 0 and @field(out[at - 1], by) <= @field(x, by)) at -= 1;
            if (at == out.len) return;
            if (n.* < out.len) n.* += 1;
            std.mem.copyBackwards(X, out[at + 1 .. n.*], out[at .. n.* - 1]);
            out[at] = x;
        }

        /// The recipe goes; its runs stay on the list of runs.
        pub fn remove(s: *Self, id: Id) Error!void {
            if (s.log.find(kind_recipe, &id) == null) return error.NotFound;
            try s.log.append(.{ .kind = kind_recipe, .key = &id, .delete = true });
            s.tidy();
        }

        /// A new run, or its newest state (the same id).
        pub fn putRun(s: *Self, run: *const Run) Error!void {
            var b: [2048]u8 = undefined;
            var w = json.Writer.init(&b);
            w.beginObject();
            w.field("recipe", &run.recipe);
            inline for (.{ "started_ms", "ended_ms", "rows", "asked" }) |k| {
                w.key(k);
                w.int(@intCast(@field(run, k)));
            }
            w.key("preview");
            w.boolean(run.preview);
            w.field("status", run.status);
            w.field("folder", run.folder);
            w.endObject();
            if (w.overflow) return error.TooLarge;
            try s.log.append(.{ .kind = kind_run, .key = &run.id, .parts = &.{w.bytes()} });
            s.tidy();
        }
        pub fn runId() Id {
            return newId();
        }
        /// Newest first, of one recipe or of all. Their texts are in `arena`.
        /// Returns how many there are.
        pub fn runs(s: *Self, of: ?Id, out: []Run, arena: *rows.Arena) (Error || error{TextFull})!usize {
            var n: usize = 0;
            var total: usize = 0;
            for (s.log.entries[0..s.log.len]) |*e| {
                if (!e.live or e.kind != kind_run or e.key_len != 16) continue;
                const v: Value = .{ .raw = s.log.read(e, s.buf[0..@min(s.buf.len, 2048)]) catch |err| if (err == error.Damaged) continue else return err };
                const from = v.get("recipe").escaped() orelse continue;
                if (from.len != 16 or (of != null and !std.mem.eql(u8, &of.?, from))) continue;
                total += 1;
                const started = v.get("started_ms").int(i64) orelse 0;
                if (n == out.len and (n == 0 or out[n - 1].started_ms > started)) continue;
                var key: [services.record_log.max_key]u8 = undefined;
                insert(Run, "started_ms", out, &n, .{
                    .id = (try s.log.readKey(e, &key))[0..16].*,
                    .recipe = from[0..16].*,
                    .started_ms = started,
                    .ended_ms = v.get("ended_ms").int(i64) orelse 0,
                    .rows = v.get("rows").int(u64) orelse 0,
                    .asked = v.get("asked").int(u64) orelse 0,
                    .preview = v.get("preview").boolean() orelse false,
                    .status = try arena.string(v.get("status")),
                    .folder = try arena.string(v.get("folder")),
                });
            }
            return total;
        }
        /// Off the list. The folder with the rows stays where it is.
        pub fn removeRun(s: *Self, id: Id) Error!void {
            if (s.log.find(kind_run, &id) == null) return error.NotFound;
            try s.log.append(.{ .kind = kind_run, .key = &id, .delete = true });
        }
    };
}

const T = struct {
    var a: Library(64, 1 << 14) = .{};
    var out: [1 << 14]u8 = undefined;
};

test "library: two editors, the lists, and what is left after closing" {
    const t = std.testing;
    var b: [sys.path_max]u8 = undefined;
    var d: [sys.path_max]u8 = undefined;
    const path = try std.fmt.bufPrint(&d, "{s}\\recipe-library-{x}", .{ sys.env("STUDIO_TOOLS_TMP", &b) orelse try sys.tempDir(&b), sys.randomU64() });
    try T.a.open(path);
    defer sys.removeFile(path) catch {};
    const one = "{\"format\":\"sbai-recipe\",\"version\":1,\"name\":\"A \\\"b\\\"\",\"steps\":[{},{}]}";
    const two = "{\"format\":\"sbai-recipe\",\"version\":1,\"name\":\"C\",\"steps\":[]}";
    const id = try T.a.create(one);
    try t.expectError(error.BadFile, T.a.create("{}"));
    const other = try T.a.create(two);
    try t.expectEqual(2, try T.a.save(id, 1, two));
    try t.expectError(error.Changed, T.a.save(id, 1, one));
    try t.expectEqualStrings(two, (try T.a.load(id, &T.out)).file);
    try t.expectEqual(3, try T.a.save(id, 2, one));
    try T.a.remove(other);
    try t.expectError(error.NotFound, T.a.load(other, &T.out));
    const r = @TypeOf(T.a).runId();
    try T.a.putRun(&.{ .id = r, .recipe = id, .started_ms = 5, .status = "running", .folder = "C:\\runs\\5" });
    try T.a.putRun(&.{ .id = @TypeOf(T.a).runId(), .recipe = other, .started_ms = 9, .status = "done", .folder = "C:\\runs\\9" });
    try T.a.putRun(&.{ .id = r, .recipe = id, .started_ms = 5, .ended_ms = 8, .rows = 7, .status = "stopped", .folder = "C:\\runs\\5" });
    T.a.close();
    try T.a.open(path);
    defer T.a.close();
    var list: [4]Recipe = undefined;
    try t.expectEqual(1, try T.a.recipes(&list));
    try t.expectEqualStrings("A \"b\"", list[0].name());
    try t.expect(list[0].steps == 2 and list[0].revision == 3);
    var found: [4]Run = undefined;
    var arena: rows.Arena = .{ .buf = &T.out };
    try t.expectEqual(2, try T.a.runs(null, &found, &arena));
    try t.expectEqual(9, found[0].started_ms);
    try t.expectEqual(1, try T.a.runs(id, &found, &arena));
    try t.expect(found[0].rows == 7 and std.mem.eql(u8, found[0].status, "stopped") and std.mem.eql(u8, found[0].folder, "C:\\runs\\5"));
    try T.a.removeRun(r);
    try t.expectEqual(0, try T.a.runs(id, &found, &arena));
}
