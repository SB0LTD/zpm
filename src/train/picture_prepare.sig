//! What a run on pictures needs before its first step: each picture, cut to a
//! size of its shape, as latents, and each caption as the numbers of the
//! text model. Worked out once and kept on the disk, so that neither model is
//! in memory while the picture model learns, and a run that starts again
//! finds them.
//!
//! A file has the name of all that went into it, so nothing that changed is
//! ever taken for what it was:
//!
//!     "SBAIPIC1"  Head  the numbers (latents f16, words f32)
const std = @import("std");
const picture = @import("picture");
const bicubic = @import("resize_bicubic");
const db = @import("db_file");
const disk = @import("model_export").disk;
const Sha256 = @import("sha256").Sha256;
const files = @import("files.sig");
const random = @import("random.sig");
const picture_rows = @import("picture_rows.sig");
const Memory = @import("memory.sig").Memory;
const Size = picture_rows.Size;

pub const Error = error{ NoRows, NotEnoughMemory, Stopped, Damaged } || files.Error;

pub const Key = [32]u8;
const magic = "SBAIPIC1";
pub const Kind = enum(u32) { latents, words };
const Head = extern struct {
    magic: [8]u8 = magic.*,
    kind: u32,
    /// Of latents: high, wide, channels. Of words: words, 1, numbers of each.
    shape: [3]u32,
    sum: u64,

    fn count(h: *const Head) usize {
        return @as(usize, h.shape[0]) * h.shape[1] * h.shape[2];
    }
    fn bytes(h: *const Head) usize {
        return h.count() * @as(usize, if (h.kind == @backingInt(Kind.latents)) 2 else 4);
    }
};

/// The files of prepared numbers.
pub const Store = struct {
    folder: []const u8,

    fn path(s: *const Store, key: *const Key, end: []const u8, out: []u8) Error![]const u8 {
        var name: [64]u8 = undefined;
        @import("sha256").hexDigest(key, &name);
        return std.fmt.bufPrint(out, "{s}/{s}{s}", .{ s.folder, name[0..40], end }) catch error.PathTooLong;
    }
    const Open = struct { map: files.Map, head: Head, data: []const u8 };
    /// Null: not there, or not whole.
    fn open(s: *const Store, key: *const Key, kind: Kind) Error!?Open {
        var b: [4096]u8 = undefined;
        const name = try s.path(key, "", &b);
        if (!files.exists(name)) return null;
        var map = try files.Map.open(name);
        if (map.bytes.len >= @sizeOf(Head)) {
            var head: Head = undefined;
            @memcpy(std.mem.asBytes(&head), map.bytes[0..@sizeOf(Head)]);
            const data = map.bytes[@sizeOf(Head)..];
            if (std.mem.eql(u8, &head.magic, magic) and head.kind == @backingInt(kind) and head.shape[0] <= 4096 and head.shape[1] <= 4096 and head.shape[2] <= 1 << 16 and
                data.len == head.bytes() and std.hash.Wyhash.hash(0, data) == head.sum) return .{ .map = map, .head = head, .data = data };
        }
        map.close();
        return null;
    }
    fn remove(s: *const Store, key: *const Key) void {
        var b: [4096]u8 = undefined;
        const name = s.path(key, "", &b) catch return;
        if (files.exists(name)) db.remove(name) catch {};
    }
    pub fn shapeOf(s: *const Store, key: *const Key, kind: Kind) Error!?[3]u32 {
        var o = try s.open(key, kind) orelse return null;
        defer o.map.close();
        return o.head.shape;
    }
    pub fn write(s: *const Store, key: *const Key, kind: Kind, shape: [3]u32, data: []const u8) Error!void {
        const head: Head = .{ .kind = @backingInt(kind), .shape = shape, .sum = std.hash.Wyhash.hash(0, data) };
        std.debug.assert(data.len == head.bytes());
        // Room for the system and the studio's own files stays free.
        if (disk.freeSpace(s.folder)) |free| if (free < data.len + (512 << 20)) return error.NotEnoughSpace;
        var a: [4096]u8 = undefined;
        var b: [4096]u8 = undefined;
        const part = try s.path(key, ".part", &a);
        if (files.exists(part)) try db.remove(part);
        {
            var out = try files.Out.make(part);
            defer out.close();
            try out.put(std.mem.asBytes(&head));
            try out.put(data);
            try out.end();
        }
        try db.replaceAtomic(part, try s.path(key, "", &b));
    }
};

/// Asked before each picture and each caption: how many are done of how many.
/// True stops the work; what was made stays.
pub const Watch = struct {
    context: *anyopaque,
    step: *const fn (*anyopaque, part: Part, done: usize, all: usize) bool,
    pub const Part = enum { pictures, captions };
};

pub const How = struct {
    /// Where the prepared numbers are kept.
    folder: []const u8,
    /// Side of a square with as many pixels as a picture gets.
    side: usize = 1024,
    /// Pictures keep their shape, more or less; otherwise all are squares.
    shapes: bool = true,
    /// Half of the time a picture is seen in a mirror.
    mirror: bool = false,
    /// So often a picture is seen without its caption, 0 to 1. Teaches what
    /// is needed to be guided by a prompt.
    silent: f64 = 0,
    /// Captions without pictures, to draw samples; and one that says nothing,
    /// to draw them away from.
    prompts: []const []const u8 = &.{},
    silence: bool = false,
};

/// What was found on the way, for the log.
pub const Found = struct {
    /// Pictures that cannot be read, the first of them, and why.
    bad: usize = 0,
    first_bad: []const u8 = "",
    why: []const u8 = "",
    /// Pictures that had to be enlarged.
    small: usize = 0,
    /// Captions that were too long.
    cut: usize = 0,
    /// Worked out now, not found on the disk.
    made: usize = 0,
};

/// `Coder` is a pointer to what turns pixels and words into numbers:
///
///     channels, factor, word_width, most_words
///     marks: [2]u64           tell its two models from others
///     picture(rgb -1 to 1 [high][wide][3], high, wide, out)
///     words(text, out) -> .{ .count, .cut }
pub const Prepared = struct {
    pub const Picture = struct { latents: Key, mirrored: Key, words: u32, size: u8, row: u32 };

    store: Store = .{ .folder = "" },
    sizes: picture_rows.Sizes = .{},
    pictures: []Picture = &.{},
    /// The number of the size of each, for `Order`.
    size_of: []u8 = &.{},
    /// Captions, each once, and which of them says nothing.
    words: []Key = &.{},
    silence: u32 = 0,
    /// Those of `How.prompts`.
    asked: []u32 = &.{},
    how: How = undefined,
    channels: usize = 0,
    factor: usize = 0,
    word_width: usize = 0,
    /// The longest caption.
    most_words: usize = 0,
    found: Found = .{},

    /// `rows`, `how` and their texts stay where they are.
    pub fn make(p: *Prepared, memory: *Memory, coder: anytype, rows: []const picture_rows.Row, how: *const How, watch: Watch) !void {
        p.* = .{
            .store = .{ .folder = how.folder },
            .how = how.*,
            .sizes = picture_rows.Sizes.of(how.side, how.shapes) orelse return error.NoSuchSize,
            .channels = coder.channels,
            .factor = coder.factor,
            .word_width = coder.word_width,
        };
        if (!files.exists(how.folder) and !disk.makeFolder(how.folder)) return error.FolderProblem;
        p.pictures = try memory.take(Picture, rows.len);
        p.size_of = try memory.take(u8, rows.len);
        const said = try memory.take([]const u8, rows.len);

        // What decoding needs is given back after each.
        var most: usize = 0;
        for (p.sizes.all()) |s| most = @max(most, s.pixels());
        const small = try memory.take(u8, most * 3);
        const reals = try memory.take(f32, most * 3);
        const latents = try memory.take(f32, most / (p.factor * p.factor) * p.channels);
        const halves = try memory.take(f16, latents.len);
        var n: usize = 0;
        for (rows, 0..) |*row, i| {
            if (watch.step(watch.context, .pictures, i, rows.len)) return error.Stopped;
            const got = p.one(coder, row.path, small, reals, latents, halves) catch |e| {
                const why: []const u8 = switch (e) {
                    error.FileMissing => "the file is not there",
                    error.FileUnreadable => "the disk cannot read it",
                    error.UnknownFormat => "it is no PNG, JPEG, WebP or BMP file",
                    error.UnsupportedKind => "it is of a rare kind that cannot be read here",
                    error.Damaged => "the file is damaged",
                    error.TooLarge => "it has too many pixels",
                    else => return e,
                };
                p.found.bad += 1;
                if (p.found.why.len == 0) {
                    p.found.why = why;
                    p.found.first_bad = row.path;
                }
                continue;
            };
            p.pictures[n] = got;
            p.pictures[n].row = @intCast(i);
            p.size_of[n] = got.size;
            said[n] = row.caption;
            n += 1;
        }
        _ = watch.step(watch.context, .pictures, rows.len, rows.len);
        if (n == 0) return error.NoRows;
        p.pictures = p.pictures[0..n];
        p.size_of = p.size_of[0..n];
        return p.captions(memory, coder, said, watch);
    }

    /// The numbers of all captions; `said` has that of each of the pictures,
    /// which are known by now. Also for clips: film_prepare.sig.
    pub fn captions(p: *Prepared, memory: *Memory, coder: anytype, said: []const []const u8, watch: Watch) !void {
        const n = p.pictures.len;
        const how = &p.how;
        const most_texts = n + 1 + how.prompts.len;
        const texts = try memory.take([]const u8, most_texts);
        p.words = try memory.take(Key, most_texts);
        p.asked = try memory.take(u32, how.prompts.len);
        const slots = try memory.take(u32, std.math.ceilPowerOfTwo(usize, 2 * most_texts) catch return error.NotEnoughMemory);
        var count: usize = 0;
        for (0..most_texts) |i| {
            if (i == n and how.silent == 0 and !how.silence) continue;
            const text = if (i < n) said[i] else if (i == n) "" else how.prompts[i - n - 1];
            const key = keyOf("words", &.{coder.marks[1]}, text);
            var slot: usize = @intCast(std.mem.readInt(u64, key[0..8], .little) & (slots.len - 1));
            // A slot holds the number of a caption and one.
            while (slots[slot] != 0 and !std.mem.eql(u8, &p.words[slots[slot] - 1], &key)) slot = (slot + 1) & (slots.len - 1);
            if (slots[slot] == 0) {
                p.words[count] = key;
                texts[count] = text;
                count += 1;
                slots[slot] = @intCast(count);
            }
            const which = slots[slot] - 1;
            if (i < n) p.pictures[i].words = which else if (i == n) p.silence = which else p.asked[i - n - 1] = which;
        }
        p.words = p.words[0..count];
        const numbers = try memory.take(f32, coder.most_words * p.word_width);
        for (p.words, texts[0..count], 0..) |*key, text, i| {
            if (watch.step(watch.context, .captions, i, count)) return error.Stopped;
            if (try p.store.shapeOf(key, .words)) |shape| if (shape[2] == p.word_width and shape[0] <= coder.most_words) {
                p.most_words = @max(p.most_words, shape[0]);
                continue;
            };
            const got = try coder.words(text, numbers);
            p.found.cut += @intFromBool(got.cut);
            p.found.made += 1;
            const own = numbers[0 .. got.count * p.word_width];
            for (own) |x| if (!std.math.isFinite(x)) return error.NoNumber;
            try p.store.write(key, .words, .{ @intCast(got.count), 1, @intCast(p.word_width) }, std.mem.sliceAsBytes(own));
            p.most_words = @max(p.most_words, got.count);
        }
        _ = watch.step(watch.context, .captions, count, count);
    }

    fn one(p: *Prepared, coder: anytype, path: []const u8, small: []u8, reals: []f32, latents: []f32, halves: []f16) !Picture {
        var map = try files.Map.open(path);
        defer map.close();
        const seen = try picture.examine(map.bytes);
        const size = p.sizes.nearest(seen.width(), seen.height());
        const to = p.sizes.list[size];
        const cut: picture_rows.Cut = .of(seen.width(), seen.height(), to);
        var out: Picture = .{ .latents = undefined, .mirrored = undefined, .words = 0, .size = @intCast(size), .row = 0 };
        const parts = [_]u64{ coder.marks[0], to.wide, to.high };
        out.latents = keyOf("picture", &parts, map.bytes);
        out.mirrored = keyOf("mirrored", &parts, map.bytes);
        const shape = [3]u32{ @intCast(to.high / p.factor), @intCast(to.wide / p.factor), @intCast(p.channels) };
        var pixels: []u8 = &.{};
        var work: Memory = .{};
        defer work.close();
        for ([_]*const Key{ &out.latents, &out.mirrored }, 0..) |key, turned| {
            if (turned == 1 and !p.how.mirror) break;
            if (try p.store.shapeOf(key, .latents)) |is| if (std.mem.eql(u32, &is, &shape)) continue;
            if (pixels.len == 0) {
                pixels = small[0 .. to.pixels() * 3];
                try cutOut(&work, map.bytes, &seen, &cut, to, pixels);
            }
            for (0..to.high) |y| for (0..to.wide) |x| {
                const from = pixels[(y * to.wide + (if (turned == 1) to.wide - 1 - x else x)) * 3 ..][0..3];
                for (reals[(y * to.wide + x) * 3 ..][0..3], from) |*o, v| o.* = @as(f32, @floatFromInt(v)) / 127.5 - 1;
            };
            const numbers = latents[0 .. @as(usize, shape[0]) * shape[1] * shape[2]];
            try coder.picture(reals[0 .. to.pixels() * 3], to.high, to.wide, numbers);
            for (halves[0..numbers.len], numbers) |*o, v| {
                o.* = @floatCast(v);
                // The model that made them is broken, not this picture.
                if (!std.math.isFinite(o.*)) return error.NoNumber;
            }
            try p.store.write(key, .latents, shape, std.mem.sliceAsBytes(halves[0..numbers.len]));
            p.found.made += 1;
        }
        p.found.small += @intFromBool(cut.small);
        return out;
    }

    /// A picture's file to RGB of the size `to`.
    pub fn cutOut(work: *Memory, bytes: []const u8, seen: *const picture.Picture, cut: *const picture_rows.Cut, to: Size, out: []u8) !void {
        const rgb = try picture.decode(bytes, seen, @alignCast(try work.take(u8, seen.work_bytes)));
        const own = cut.take(rgb, seen.width());
        try bicubic.resize(own, cut.wide, cut.high, out, to.wide, to.high, @alignCast(try work.take(u8, bicubic.workBytes(cut.wide, cut.high, to.wide, to.high))));
    }

    // ── For the steps ───────────────────────────────────────────────────────

    /// Latents of a picture, [high][wide][channel]. The key decides whether it
    /// is seen in a mirror.
    pub fn latentsOf(p: *const Prepared, i: usize, key: u64, out: []f32) Error!void {
        const own = &p.pictures[i];
        const turned = p.how.mirror and random.unit(key, 0) < 0.5;
        var o = try p.store.open(if (turned) &own.mirrored else &own.latents, .latents) orelse return error.Damaged;
        defer o.map.close();
        if (o.head.count() != out.len) return error.Damaged;
        const from = std.mem.bytesAsSlice(f16, o.data);
        for (out, from) |*x, v| x.* = v;
    }
    /// The numbers of its caption, or now and then of none. How many words.
    pub fn wordsOf(p: *const Prepared, i: usize, key: u64, out: []f32) Error!usize {
        return p.numbersOf(if (random.unit(key, 1) < p.how.silent) p.silence else p.pictures[i].words, out);
    }
    /// The numbers of a caption.
    pub fn numbersOf(p: *const Prepared, which: u32, out: []f32) Error!usize {
        var o = try p.store.open(&p.words[which], .words) orelse return error.Damaged;
        defer o.map.close();
        const n = o.head.count();
        if (n > out.len or o.head.shape[2] != p.word_width) return error.Damaged;
        @memcpy(std.mem.sliceAsBytes(out[0..n]), o.data);
        return o.head.shape[0];
    }
    pub fn sizeOf(p: *const Prepared, i: usize) Size {
        return p.sizes.list[p.size_of[i]];
    }
    /// Tells these pictures and captions from all others.
    pub fn mark(p: *const Prepared) u64 {
        var h: std.hash.Wyhash = .init(0);
        for (p.pictures) |*x| {
            h.update(&x.latents);
            h.update(&p.words[x.words]);
        }
        return h.final();
    }
    /// Deletes the numbers from the disk, when no run needs them any more.
    pub fn clear(p: *const Prepared) void {
        for (p.pictures) |*x| {
            p.store.remove(&x.latents);
            if (p.how.mirror) p.store.remove(&x.mirrored);
        }
        for (p.words) |*x| p.store.remove(x);
        files.removeFolder(p.store.folder) catch {};
    }
};

pub fn keyOf(what: []const u8, parts: []const u64, data: []const u8) Key {
    var h: Sha256 = .init();
    h.update(what);
    for (parts) |x| h.update(std.mem.asBytes(&x));
    h.update(data);
    return h.final();
}

const Fake = struct {
    channels: usize = 16,
    factor: usize = 8,
    word_width: usize = 5,
    most_words: usize = 12,
    marks: [2]u64 = .{ 1, 2 },
    pictures: usize = 0,
    texts: usize = 0,

    /// The mean of each place's reds, greens and blues, over and over.
    fn picture(f: *Fake, rgb: []const f32, high: usize, wide: usize, out: []f32) !void {
        f.pictures += 1;
        @memset(out, 0);
        for (0..high) |y| for (0..wide) |x| for (0..16) |c| {
            out[(y / 8 * (wide / 8) + x / 8) * 16 + c] += rgb[(y * wide + x) * 3 + c % 3] / 64;
        };
    }
    fn words(f: *Fake, text: []const u8, out: []f32) !struct { count: usize, cut: bool } {
        f.texts += 1;
        const n: usize = @min(f.most_words, text.len + 1);
        for (out[0 .. n * f.word_width], 0..) |*x, i| x.* = @floatFromInt(text.len * 100 + i);
        return .{ .count = n, .cut = n < text.len + 1 };
    }
};

test "pictures are prepared once, and come back" {
    const png = @import("png_encode");
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var p: Prepared = .{};
        var asked: usize = 0;
        var stop_at: usize = std.math.maxInt(usize);
        fn step(_: *anyopaque, _: Watch.Part, _: usize, _: usize) bool {
            asked += 1;
            return asked > stop_at;
        }
        fn clean() void {
            files.removeFolder(set) catch {};
            files.removeFolder(set ++ "-kept") catch {};
        }
        const set = "train-pictures-test";
    };
    defer S.memory.close();
    S.clean();
    defer S.clean();
    // Left half red, right half blue, longer than wide.
    var rgba: [96 * 60 * 4]u8 = undefined;
    for (0..60) |y| for (0..96) |x| {
        rgba[(y * 96 + x) * 4 ..][0..4].* = if (x < 48) .{ 255, 0, 0, 255 } else .{ 0, 0, 255, 255 };
    };
    var file: [64 << 10]u8 = undefined;
    const len = try png.encodeRGBA(&rgba, 96, 60, &file);
    const square = try S.memory.take(u8, 64 << 10);
    const square_len = try png.encodeRGBA(rgba[0 .. 40 * 40 * 4], 40, 40, square);
    {
        var f: files.Folder = .{};
        try f.begin(S.set, 0);
        try f.file("a.png", file[0..len]);
        try f.file("b.png", square[0..square_len]);
        try f.file("c.png", "no picture");
        try f.finish();
    }
    const rows = [_]picture_rows.Row{
        .{ .path = S.set ++ "/a.png", .caption = "one" },
        .{ .path = S.set ++ "/c.png", .caption = "bad" },
        .{ .path = S.set ++ "/none.png", .caption = "bad" },
        .{ .path = S.set ++ "/b.png", .caption = "a longer caption" },
        .{ .path = S.set ++ "/a.png", .caption = "a longer caption" },
    };
    const how: How = .{ .folder = S.set ++ "-kept", .side = 64, .mirror = true, .silent = 0.5 };
    var coder: Fake = .{};
    const watch: Watch = .{ .context = &coder, .step = S.step };

    // Stopped after the first picture, which stays.
    S.stop_at = 1;
    try t.expectError(error.Stopped, S.p.make(&S.memory, &coder, &rows, &how, watch));
    try t.expectEqual(2, coder.pictures);
    S.stop_at = std.math.maxInt(usize);
    try S.p.make(&S.memory, &coder, &rows, &how, watch);
    const p = &S.p;
    try t.expect(coder.pictures == 4 and coder.texts == 3);
    try t.expect(p.pictures.len == 3 and p.words.len == 3 and p.found.bad == 2 and p.found.small == 1 and p.found.cut == 1 and p.found.made == 5);
    try t.expectEqualStrings("it is no PNG, JPEG, WebP or BMP file", p.found.why);
    try t.expectEqualStrings(S.set ++ "/c.png", p.found.first_bad);
    try t.expectEqual(Size{ .wide = 80, .high = 48 }, p.sizeOf(0));
    try t.expectEqual(Size{ .wide = 64, .high = 64 }, p.sizeOf(1));
    try t.expectEqual(12, p.most_words);
    // Red is on the left, or in a mirror on the right.
    var latents: [6 * 10 * 16]f32 = undefined;
    var sides = [2]usize{ 0, 0 };
    for (0..40) |key| {
        try p.latentsOf(0, key, &latents);
        const red = latents[0] > 0;
        sides[@intFromBool(red)] += 1;
        try t.expectApproxEqAbs(@as(f32, if (red) 1 else -1), latents[0], 1e-2);
        try t.expectApproxEqAbs(@as(f32, if (red) -1 else 1), latents[9 * 16], 1e-2);
    }
    try t.expect(sides[0] > 8 and sides[1] > 8);
    var words: [12 * 5]f32 = undefined;
    var none: usize = 0;
    for (0..40) |key| {
        const n = try p.wordsOf(0, key, &words);
        try t.expect((n == 4 and words[0] == 300) or (n == 1 and words[0] == 0));
        none += @intFromBool(n == 1);
    }
    try t.expect(none > 8 and none < 32);

    // Again: nothing is worked out. With one file spoilt, that one.
    try S.p.make(&S.memory, &coder, &rows, &how, watch);
    try t.expect(coder.pictures == 4 and coder.texts == 3 and p.found.made == 0 and p.found.small == 1);
    var b: [300]u8 = undefined;
    {
        const path = try p.store.path(&p.words[0], "", &b);
        try db.remove(path);
        var out = try files.Out.make(path);
        try out.put("SBAIPIC1 and nothing");
        out.close();
    }
    try S.p.make(&S.memory, &coder, &rows, &how, watch);
    try t.expect(coder.pictures == 4 and coder.texts == 4 and p.found.made == 1);
    // Another model makes other numbers.
    coder.marks[0] = 9;
    try S.p.make(&S.memory, &coder, &rows, &how, watch);
    try t.expect(coder.pictures == 8 and coder.texts == 4);
    // Prompts for samples join the captions, and all of it can be deleted.
    var asks = how;
    asks.prompts = &.{ "one", "a new prompt" };
    asks.silent = 0;
    asks.silence = true;
    try S.p.make(&S.memory, &coder, &rows, &asks, watch);
    try t.expect(coder.texts == 5 and p.words.len == 4 and p.asked[0] == p.pictures[0].words);
    try t.expectEqual(12, try p.numbersOf(p.asked[1], &words));
    try t.expectEqual(1, try p.numbersOf(p.silence, &words));
    const before = p.mark();
    p.clear();
    try t.expect(!files.exists(try p.store.path(&p.words[0], "", &b)));
    try S.p.make(&S.memory, &coder, rows[0..4], &asks, watch);
    try t.expect(p.mark() != before);
}
