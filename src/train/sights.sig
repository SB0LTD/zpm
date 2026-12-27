//! The pictures that rows of a conversation name: found, measured, and made
//! ready for the part of the model that sees. Each is known once, however
//! many rows show it. A picture is a file, or lies in the row itself as a
//! `data:` text, as rows that come from Parquet have it.
const std = @import("std");
const picture = @import("picture");
const bicubic = @import("resize_bicubic");
const files = @import("files.sig");
const model = @import("model.sig");
const rows = @import("rows.sig");
const Json = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;

pub const Error = error{ NotEnoughMemory, Damaged } || files.Error;

/// Dots along one side of a token: two squares of 16.
pub const cell = 32;
pub const Limits = struct {
    /// Dots of the longest side at most; 0: the model's own way.
    side: usize = 0,
    /// Of the model's own way: dots of a whole picture.
    least: usize = 65536,
    most: usize = usual_most,

    /// What the model's own files say. Null: it takes the colours in another
    /// way than the eyes here do.
    pub fn read(folder: []const u8, side: usize) ?Limits {
        var out: Limits = .{ .side = side };
        var b: [4096]u8 = undefined;
        for ([_][]const u8{ "preprocessor_config.json", "processor_config.json" }) |name| {
            var map = files.Map.open(files.join(&b, folder, name) catch return out) catch continue;
            defer map.close();
            const all = Json.parse(map.bytes);
            const v = if (all.get("image_processor").isObject()) all.get("image_processor") else all;
            for ([_][]const u8{ "image_mean", "image_std" }) |x| {
                var it = v.get(x).items();
                while (it.next()) |one| if (one.float() != 0.5) return null;
            }
            const size = v.get("size");
            if (size.get("shortest_edge").int()) |x| {
                if (x >= 1024 and x <= usual_most) out.least = @intCast(x);
            }
            if (size.get("longest_edge").int()) |x| {
                if (x >= out.least and x < usual_most) out.most = @intCast(x);
            }
            break;
        }
        return out;
    }
};
/// The models allow 16 times as much, which few cards hold while they learn.
pub const usual_most = 1024 * 1024;

pub const Size = struct { wide: usize, high: usize };
/// Both sides in whole tokens. Null: nothing there, or far too thin.
///
/// Without a chosen side as transformers does it (`smart_resize`), which
/// enlarges very small pictures. With one, nothing is enlarged.
pub fn fit(width: usize, height: usize, l: *const Limits) ?Size {
    if (width == 0 or height == 0) return null;
    var w: f64 = @floatFromInt(width);
    var h: f64 = @floatFromInt(height);
    const long = @max(w, h);
    if (long / @min(w, h) > 200) return null;
    const f: f64 = cell;
    if (l.side > 0) {
        const by = @min(1, @as(f64, @floatFromInt(l.side)) / long);
        w = @max(1, halfEven(w * by / f)) * f;
        h = @max(1, halfEven(h * by / f)) * f;
        return .{ .wide = @intFromFloat(w), .high = @intFromFloat(h) };
    }
    var wide = halfEven(w / f) * f;
    var high = halfEven(h / f) * f;
    const top: f64 = @floatFromInt(l.most);
    const low: f64 = @floatFromInt(l.least);
    if (wide * high > top) {
        const by = @sqrt(w * h / top);
        wide = @max(f, @floor(w / by / f) * f);
        high = @max(f, @floor(h / by / f) * f);
    } else if (wide * high < low) {
        const by = @sqrt(low / (w * h));
        wide = @ceil(w * by / f) * f;
        high = @ceil(h * by / f) * f;
    }
    return .{ .wide = @intFromFloat(wide), .high = @intFromFloat(high) };
}
/// Python's round.
fn halfEven(x: f64) f64 {
    const low = @floor(x);
    if (x - low != 0.5) return @floor(x + 0.5);
    return if (@mod(low, 2) == 0) low else low + 1;
}

pub const One = struct {
    /// The file's path, or with `inside` its bytes in base64.
    from: []const u8,
    inside: bool,
    key: u64,
    /// In squares of 16 dots.
    high: u32,
    wide: u32,
    /// Squares of all before it.
    at: usize = 0,
    ready: bool = false,

    pub fn squares(o: *const One) usize {
        return @as(usize, o.high) * o.wide;
    }
};

pub const Sights = struct {
    memory: *Memory = undefined,
    /// Names of files begin here.
    folder: []const u8 = "",
    limits: Limits = .{},
    list: []One = &.{},
    count: usize = 0,
    /// The number of a picture and one.
    slots: []u32 = &.{},
    /// Pictures that cannot be used, the first of them, and why.
    bad: usize = 0,
    first_bad: []const u8 = "",
    why: []const u8 = "",
    /// Squares of the largest.
    largest: usize = 0,
    mark: std.hash.Wyhash = .init(0),

    learns: bool = false,
    /// All of them stay in memory once they were made.
    kept: bool = false,
    /// Numbers for each square: dots, or what the eyes give.
    dots_each: usize = 0,
    vectors_each: usize = 0,
    dots: []u8 = &.{},
    vectors: []f32 = &.{},

    /// `s` stays where it is, and so do the texts of the rows.
    pub fn finder(s: *Sights, sign: []const u8, pad: u32) rows.Finder {
        return .{ .context = s, .find = find, .sign = sign, .pad = pad };
    }
    fn find(raw: *anyopaque, v: Json) error{NotEnoughMemory}!?rows.Found {
        const s: *Sights = @ptrCast(@alignCast(raw));
        const which = s.look(v) catch |e| {
            if (e == error.NotEnoughMemory) return error.NotEnoughMemory;
            s.bad += 1;
            if (s.why.len == 0) {
                s.why = whyOf(e);
                const name = v.raw[0..@min(v.raw.len, 200)];
                const own = try s.memory.take(u8, name.len);
                @memcpy(own, name);
                s.first_bad = own;
            }
            return null;
        };
        const o = &s.list[which];
        return .{ .which = which, .high = o.high, .wide = o.wide };
    }
    fn look(s: *Sights, v: Json) !u32 {
        var own = v;
        var bytes = false;
        if (v.isObject()) own = for ([_][]const u8{ "bytes", "url", "path" }, 0..) |name, i| {
            bytes = i == 0;
            if (v.get(name).there()) break v.get(name);
        } else return error.NoPicture;
        if (!own.isString()) return error.NoPicture;
        var text = own.word();
        if (std.mem.indexOfScalar(u8, text, '\\') != null) text = own.text(try s.memory.take(u8, own.raw.len)) catch return error.NoPicture;
        var b: [4096]u8 = undefined;
        const data = std.mem.startsWith(u8, text, "data:");
        if (data) {
            const before = ";base64,";
            const at = std.mem.indexOf(u8, text[0..@min(text.len, 200)], before) orelse return error.NoPicture;
            text = text[at + before.len ..];
        } else if (!bytes) {
            if (std.ascii.startsWithIgnoreCase(text, "http://") or std.ascii.startsWithIgnoreCase(text, "https://")) return error.FarAway;
            if (!isSafe(text)) return error.NotAllowed;
            if (!std.fs.path.isAbsolute(text)) text = try files.join(&b, s.folder, text);
        }
        const inside = data or bytes;
        const key = std.hash.Wyhash.hash(@intFromBool(inside), text);
        if (s.count * 2 >= s.slots.len) try s.grow();
        var slot: usize = @intCast(key & (s.slots.len - 1));
        while (s.slots[slot] != 0) : (slot = (slot + 1) & (s.slots.len - 1)) {
            const o = &s.list[s.slots[slot] - 1];
            if (o.key == key and o.inside == inside and std.mem.eql(u8, o.from, text)) return s.slots[slot] - 1;
        }
        var f: File = .{};
        defer f.close();
        try f.open(text, inside);
        const seen = try picture.examine(f.bytes);
        const size = fit(seen.width(), seen.height(), &s.limits) orelse return error.TooThin;
        var from = text;
        if (!inside) {
            const to = try s.memory.take(u8, text.len);
            @memcpy(to, text);
            from = to;
        }
        const o = &s.list[s.count];
        o.* = .{ .from = from, .inside = inside, .key = key, .high = @intCast(size.high / 16), .wide = @intCast(size.wide / 16) };
        s.count += 1;
        s.slots[slot] = @intCast(s.count);
        s.largest = @max(s.largest, o.squares());
        for ([_]u64{ key, f.bytes.len, o.high, o.wide }) |x| s.mark.update(std.mem.asBytes(&x));
        return @intCast(s.count - 1);
    }
    fn grow(s: *Sights) error{NotEnoughMemory}!void {
        const n: usize = @max(256, 2 * s.list.len);
        const list = try s.memory.take(One, n);
        @memcpy(list[0..s.count], s.list[0..s.count]);
        s.list = list;
        s.slots = try s.memory.take(u32, 2 * n);
        for (list[0..s.count], 1..) |*o, number| {
            var slot: usize = @intCast(o.key & (s.slots.len - 1));
            while (s.slots[slot] != 0) slot = (slot + 1) & (s.slots.len - 1);
            s.slots[slot] = @intCast(number);
        }
    }
    /// Data from others may not lead to other computers or out of its folder.
    fn isSafe(name: []const u8) bool {
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return false;
        if (name[0] == '/' or name[0] == '\\') return false;
        var parts = std.mem.tokenizeAny(u8, name, "/\\");
        while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) return false;
        return true;
    }

    /// A picture's file, open or out of base64.
    const File = struct {
        map: files.Map = .{},
        work: Memory = .{},
        bytes: []const u8 = "",

        fn open(f: *File, from: []const u8, inside: bool) !void {
            if (!inside) {
                f.map = try files.Map.open(from);
                f.bytes = f.map.bytes;
                return;
            }
            const text = std.mem.trimEnd(u8, from, "=");
            const d = std.base64.standard_no_pad.Decoder;
            const to = try f.work.take(u8, d.calcSizeForSlice(text) catch return error.Damaged);
            d.decode(to, text) catch return error.Damaged;
            f.bytes = to;
        }
        fn close(f: *File) void {
            f.map.close();
            f.work.close();
        }
    };
    /// Its dots at the size it is learned in.
    pub fn draw(o: *const One, out: []u8) !void {
        var f: File = .{};
        defer f.close();
        try f.open(o.from, o.inside);
        const seen = try picture.examine(f.bytes);
        const rgb = try picture.decode(f.bytes, &seen, @alignCast(try f.work.take(u8, seen.work_bytes)));
        const wide = @as(usize, o.wide) * 16;
        const high = @as(usize, o.high) * 16;
        const room = try f.work.take(u8, bicubic.workBytes(seen.width(), seen.height(), wide, high));
        try bicubic.resize(rgb, seen.width(), seen.height(), out, wide, high, @alignCast(room));
    }

    /// Before the first `show`, when the eyes are prepared. `widest`: squares
    /// in one line at most.
    pub fn begin(s: *Sights, m: *const model.Model(f32), widest: usize) Error!void {
        const e = m.eyes.?;
        s.learns = e.learns;
        s.dots_each = e.shape.dots();
        // Four squares make a vector.
        s.vectors_each = e.shape.out / 4;
        var all: usize = 0;
        for (s.list[0..s.count]) |*o| {
            o.at = all;
            all += o.squares();
        }
        const bytes = all * if (s.learns) s.dots_each else s.vectors_each * 4;
        s.kept = bytes <= (s.memory.limit -| s.memory.used) / 4;
        s.dots = try s.memory.take(u8, s.dots_each * if (!s.learns) s.largest else if (s.kept) all else widest);
        if (!s.learns) s.vectors = try s.memory.take(f32, s.vectors_each * if (s.kept) all else widest);
    }
    /// Fills in what the model looks at: the dots, or, when the eyes do not
    /// learn, what they make of them.
    pub fn show(s: *Sights, m: *model.Model(f32), pictures: []model.Picture, which: []const u32) Error!void {
        var at: usize = 0;
        for (pictures, which) |*p, w| {
            const o = &s.list[w];
            const n = o.squares();
            const from = if (s.kept) o.at else at;
            at += n;
            const dots = s.dots[(if (s.learns) from else 0) * s.dots_each ..][0 .. n * s.dots_each];
            if (!o.ready) draw(o, dots) catch |e| {
                s.why = whyOf(e);
                s.first_bad = if (o.inside) "in a row" else o.from;
                return if (e == error.NotEnoughMemory) error.NotEnoughMemory else error.Damaged;
            };
            p.dots = dots;
            if (!s.learns) {
                const vectors = s.vectors[from * s.vectors_each ..][0 .. n * s.vectors_each];
                p.vectors = &.{};
                if (!o.ready) m.eyes.?.look(m, p, vectors);
                p.vectors = vectors;
            }
            o.ready = s.kept;
        }
    }
};

fn whyOf(e: anyerror) []const u8 {
    return switch (e) {
        error.FileMissing => "the file is not there",
        error.FileUnreadable => "the disk cannot read it",
        error.UnknownFormat => "it is no PNG, JPEG, WebP or BMP file",
        error.UnsupportedKind => "it is of a rare kind that cannot be read here",
        error.TooLarge => "it has too many pixels",
        error.TooThin => "it is more than 200 times as long as it is wide",
        error.FarAway => "it is on the internet, and a run does not go there",
        error.NotAllowed => "its name leads out of the folder",
        error.NoPicture => "the row does not say where it is",
        error.PathTooLong => "its name is too long",
        error.NotEnoughMemory => "there is not enough memory",
        else => "the file is damaged",
    };
}

test "sights: the size of a picture" {
    const t = std.testing;
    const Case = struct { usize, usize, usize, ?Size };
    for ([_]Case{
        // A chosen side: never larger, the shape stays.
        .{ 1000, 500, 512, .{ .wide = 512, .high = 256 } },
        .{ 500, 1000, 512, .{ .wide = 256, .high = 512 } },
        .{ 300, 200, 512, .{ .wide = 288, .high = 192 } },
        .{ 3000, 20, 256, .{ .wide = 256, .high = 32 } },
        // The model's own way.
        .{ 900, 420, 0, .{ .wide = 896, .high = 416 } },
        .{ 1280, 80, 0, .{ .wide = 1280, .high = 64 } },
        .{ 64, 64, 0, .{ .wide = 256, .high = 256 } },
        .{ 4000, 3000, 0, .{ .wide = 1152, .high = 864 } },
        .{ 4000, 19, 0, null },
        .{ 0, 5, 512, null },
    }) |c| try t.expectEqual(c[3], fit(c[0], c[1], &.{ .side = c[2] }));
}
test "sights: files and pictures in rows, each once, bad ones with a reason" {
    const t = std.testing;
    const png = @import("png_encode");
    const S = struct {
        var memory: Memory = .{};
        var s: Sights = .{};
        var file: [64 << 10]u8 = undefined;
        var row: [100 << 10]u8 = undefined;
        var dots: [64 * 32 * 3]u8 = undefined;
        var rgba: [64 * 32 * 4]u8 = undefined;
    };
    defer S.memory.close();
    // 64 wide, 32 high: its size stays, and so do its dots.
    for (0..64 * 32) |i| S.rgba[i * 4 ..][0..4].* = .{ @truncate(i), @truncate(i / 64 * 7), 9, 255 };
    const file = S.file[0..try png.encodeRGBA(&S.rgba, 64, 32, &S.file)];
    const dir = "train-sights-test";
    if (files.exists(dir)) try files.removeFolder(dir);
    defer files.removeFolder(dir) catch {};
    var f: files.Folder = .{};
    try f.begin(dir, 0);
    try f.file("a.png", file);
    try f.file("no.png", "nothing");
    try f.finish();

    S.s = .{ .memory = &S.memory, .folder = dir, .limits = .{ .side = 512 } };
    const by = S.s.finder("<p>", 10);
    const Try = struct {
        fn it(finder: *const rows.Finder, text: []const u8) !?rows.Found {
            return finder.find(finder.context, Json.parse(text));
        }
    };
    const first = (try Try.it(&by, "\"a.png\"")).?;
    try t.expect(first.which == 0 and first.high == 2 and first.wide == 4);
    try t.expectEqual(0, (try Try.it(&by, "{\"path\":\"a.png\",\"bytes\":null}")).?.which);
    var w: std.Io.Writer = .fixed(&S.row);
    try w.writeAll("\"data:image/png;base64,");
    const e = std.base64.standard.Encoder;
    w.end += e.encode(S.row[w.end..], file).len;
    try w.writeAll("\"");
    try t.expectEqual(1, (try Try.it(&by, w.buffered())).?.which);
    try t.expectEqual(1, (try Try.it(&by, w.buffered())).?.which);
    try t.expect(S.s.count == 2 and S.s.bad == 0 and S.s.largest == 8);
    for (S.s.list[0..2]) |*o| {
        @memset(&S.dots, 0);
        try Sights.draw(o, &S.dots);
        for (0..64 * 32) |i| try t.expectEqualSlices(u8, S.rgba[i * 4 ..][0..3], S.dots[i * 3 ..][0..3]);
    }
    for ([_][]const u8{ "\"no.png\"", "\"b.png\"", "\"../a.png\"", "\"https://a.b/c.png\"", "{\"x\":1}", "7", "\"data:image/png;base64,!!\"" }, 1..) |text, bad| {
        try t.expect(try Try.it(&by, text) == null);
        try t.expectEqual(bad, S.s.bad);
    }
    try t.expectEqualStrings("it is no PNG, JPEG, WebP or BMP file", S.s.why);
    // In a longer list the old ones are still found.
    try S.s.grow();
    try t.expectEqual(0, (try Try.it(&by, "\"a.png\"")).?.which);
    try t.expectEqual(1, (try Try.it(&by, w.buffered())).?.which);
}
