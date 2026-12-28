//! speech_prepare.sig for VoxCPM2: the same rows, and of each recording its
//! frames of latents and what the base hears of them. Both are worked out
//! once and kept on the disk, in a file with the name of all that went in:
//!
//!     "SBAIFLO1"  Head  [frame][values] f32  [frame][wide] f32
//!
//! The voice lies in the adapter. Part of the time a recording is learned with
//! another one of the same speaker in front, as VoxCPM's own trainer can do
//! it (`ref_audio`, scripts/train_voxcpm_finetune.py, Apache-2.0): so the
//! adapter also works with a recording to go by.
const std = @import("std");
const db = @import("db_file");
const disk = @import("model_export").disk;
const Sha256 = @import("sha256").Sha256;
const files = @import("files.sig");
const flow = @import("speech_flow.sig");
const prepare = @import("speech_prepare.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;
const frame = flow.frame;
pub const Error = prepare.Error;

const magic = "SBAIFLO1";
const Head = extern struct {
    magic: [8]u8 = magic.*,
    frames: u32,
    wide: u32,
    sum: u64,

    fn bytes(h: *const Head) usize {
        return @as(usize, h.frames) * (frame + h.wide) * 4;
    }
};
/// Frames of a voice that a recording is learned with, at most 8 seconds.
pub const most_voice = 50;

/// `coder` is a pointer to what turns sound and text into numbers:
///
///     mark: u64                        tells its networks from others
///     letters(text, language, out)     the tokens of a text, without marks
///     hear(path, out)                  [frame][values] of a recording
///
/// Both give one of `speech_prepare.Bad` when only this row cannot be used.
pub const Prepared = struct {
    pub const One = struct { key: prepare.Key, letters: []const u32, frames: u32, speaker: u32 };
    folder: []const u8 = "",
    n: *flow.Network = undefined,
    /// Those that are learned from, then those that are held out.
    list: []One = &.{},
    learned: usize = 0,
    /// The most places of the base, and the most frames.
    most: usize = 0,
    frames: usize = 0,
    found: prepare.Found = .{},

    fn path(p: *const Prepared, key: *const prepare.Key, end: []const u8, out: []u8) Error![]const u8 {
        var name: [64]u8 = undefined;
        @import("sha256").hexDigest(key, &name);
        return std.fmt.bufPrint(out, "{s}/{s}{s}", .{ p.folder, name[0..40], end }) catch error.PathTooLong;
    }
    const Open = struct { map: files.Map, head: Head, data: []const u8 };
    /// Null: not there, or not whole.
    fn open(p: *const Prepared, key: *const prepare.Key) Error!?Open {
        var b: [4096]u8 = undefined;
        const name = try p.path(key, "", &b);
        if (!files.exists(name)) return null;
        var map = try files.Map.open(name);
        if (map.bytes.len >= @sizeOf(Head)) {
            var head: Head = undefined;
            @memcpy(std.mem.asBytes(&head), map.bytes[0..@sizeOf(Head)]);
            const data = map.bytes[@sizeOf(Head)..];
            if (std.mem.eql(u8, &head.magic, magic) and head.wide == p.n.wide and head.frames > 0 and head.frames <= flow.most_frames and
                data.len == head.bytes() and std.hash.Wyhash.hash(0, data) == head.sum) return .{ .map = map, .head = head, .data = data };
        }
        map.close();
        return null;
    }
    fn write(p: *const Prepared, key: *const prepare.Key, sound: []const f32, heard: []const f32) Error!void {
        var head: Head = .{ .frames = @intCast(sound.len / frame), .wide = @intCast(p.n.wide), .sum = 0 };
        const pieces = [_][]const u8{ std.mem.sliceAsBytes(sound), std.mem.sliceAsBytes(heard) };
        var h: std.hash.Wyhash = .init(0);
        for (pieces) |x| h.update(x);
        head.sum = h.final();
        if (disk.freeSpace(p.folder)) |free| if (free < head.bytes() + (512 << 20)) return error.NotEnoughSpace;
        var a: [4096]u8 = undefined;
        var b: [4096]u8 = undefined;
        const part = try p.path(key, ".part", &a);
        if (files.exists(part)) try db.remove(part);
        {
            var out = try files.Out.make(part);
            defer out.close();
            try out.put(std.mem.asBytes(&head));
            for (pieces) |x| try out.put(x);
            try out.end();
        }
        try db.replaceAtomic(part, try p.path(key, "", &b));
    }

    /// `rows`, `how` and their texts stay where they are.
    pub fn make(p: *Prepared, memory: *Memory, n: *flow.Network, coder: anytype, rows: *const prepare.Rows, how: *const prepare.How, watch: prepare.Watch) !void {
        p.* = .{ .folder = how.folder, .n = n };
        if (!files.exists(how.folder) and !disk.makeFolder(how.folder)) return error.FolderProblem;
        p.list = try memory.take(One, rows.list.len);
        const letters = try memory.take(u32, flow.most_letters);
        const sound = try memory.take(f32, flow.most_frames * frame);
        const heard = try memory.take(f32, flow.most_frames * n.wide);
        var count: usize = 0;
        for (rows.list, 0..) |*row, i| {
            if (watch.step(watch.context, i, rows.list.len)) return error.Stopped;
            const got = p.one(coder, row, if (row.language.len > 0) row.language else how.language, letters, sound, heard) catch |e| {
                const reason = prepare.why(e) orelse return e;
                p.found.bad += 1;
                if (p.found.why.len == 0) {
                    p.found.why = reason;
                    p.found.first_bad = row.path;
                }
                continue;
            };
            const own = try memory.take(u32, got.letters.len);
            @memcpy(own, got.letters);
            p.list[count] = got;
            p.list[count].letters = own;
            p.found.numbers += got.frames;
            p.frames = @max(p.frames, got.frames);
            p.most = @max(p.most, flow.length(own.len, got.frames, 0));
            count += 1;
        }
        _ = watch.step(watch.context, rows.list.len, rows.list.len);
        if (count <= how.held) return error.NoRows;
        p.list = p.list[0..count];
        p.learned = count - how.held;
        if (how.held > 0) {
            const order = try memory.take(u32, count);
            const from = try memory.take(One, count);
            for (order, 0..) |*x, i| x.* = @intCast(i);
            random.shuffle(u32, random.keyOf(how.seed, &.{50}), order);
            std.mem.sort(u32, order[0..p.learned], {}, std.sort.asc(u32));
            std.mem.sort(u32, order[p.learned..], {}, std.sort.asc(u32));
            @memcpy(from, p.list);
            for (p.list, order) |*x, i| x.* = from[i];
        }
        for (p.list[0..p.learned], 0..) |*x, i| {
            if (p.others(i) == 0) p.found.alone += 1 else for (p.list[0..p.learned], 0..) |*y, k| if (k != i and y.speaker == x.speaker) {
                p.most = @max(p.most, flow.length(x.letters.len, x.frames, @min(y.frames, most_voice)));
            };
        }
    }
    fn one(p: *Prepared, coder: anytype, row: *const prepare.Row, language: []const u8, letters: []u32, sound: []f32, heard: []f32) !One {
        if (row.text.len == 0) return error.NoText;
        const said: []const u32 = try coder.letters(row.text, language, letters);
        // Words that the network does not know would be read beside its table.
        for (said) |id| if (id >= p.n.known) return error.NotText;
        var out: One = .{ .key = undefined, .letters = said, .frames = 0, .speaker = row.speaker };
        {
            var map = try files.Map.open(row.path);
            defer map.close();
            var h: Sha256 = .init();
            h.update("speech flow");
            h.update(std.mem.asBytes(&@as(u64, coder.mark)));
            h.update(map.bytes);
            out.key = h.final();
        }
        if (try p.open(&out.key)) |x| {
            var got = x;
            defer got.map.close();
            out.frames = got.head.frames;
            return out;
        }
        const got: []const f32 = try coder.hear(row.path, sound);
        const frames = got.len / frame;
        const rows = heard[0 .. frames * p.n.wide];
        try p.n.hear(got, rows);
        for ([_][]const f32{ got, rows }) |list| for (list) |x| if (!std.math.isFinite(x)) return error.NoNumber;
        try p.write(&out.key, got, rows);
        p.found.made += 1;
        out.frames = @intCast(frames);
        return out;
    }

    // ── For the steps ───────────────────────────────────────────────────

    /// Recordings to learn from by the same speaker, without `i` itself.
    fn others(p: *const Prepared, i: usize) usize {
        var count: usize = 0;
        for (p.list[0..p.learned], 0..) |*x, k| count += @intFromBool(k != i and x.speaker == p.list[i].speaker);
        return count;
    }
    /// The recording whose voice stands in front of `i`: with half of the
    /// keys, and only when the speaker has another one.
    pub fn voiceFor(p: *const Prepared, i: usize, key: u64) ?usize {
        const count = p.others(i);
        if (count == 0 or random.unit(key, 0) < 0.5) return null;
        var k: usize = @min(count - 1, @as(usize, @intFromFloat(random.unit(key, 1) * @as(f64, @floatFromInt(count)))));
        for (p.list[0..p.learned], 0..) |*x, at| if (at != i and x.speaker == p.list[i].speaker) {
            if (k == 0) return at;
            k -= 1;
        };
        unreachable;
    }
    /// Recording `i`: its frames, as the base hears them, and of a voice the
    /// first `most_voice` as the base hears those.
    pub fn read(p: *const Prepared, i: usize, sound: []f32, heard: []f32) Error!usize {
        var o = try p.open(&p.list[i].key) orelse return error.Damaged;
        defer o.map.close();
        const n: usize = o.head.frames;
        if (n != p.list[i].frames) return error.Damaged;
        const first = n * frame * 4;
        if (sound.len > 0) @memcpy(std.mem.sliceAsBytes(sound[0 .. n * frame]), o.data[0..first]);
        const some: usize = @min(n, heard.len / p.n.wide);
        @memcpy(std.mem.sliceAsBytes(heard[0 .. some * p.n.wide]), o.data[first..][0 .. some * p.n.wide * 4]);
        return some;
    }
    /// Tells these recordings, their order and what is held out from others.
    pub fn mark(p: *const Prepared) u64 {
        var h: std.hash.Wyhash = .init(p.learned);
        for (p.list) |*x| {
            h.update(&x.key);
            h.update(std.mem.sliceAsBytes(x.letters));
            h.update(std.mem.asBytes(&x.speaker));
        }
        return h.final();
    }
    /// After a run that went to its end.
    pub fn clear(p: *const Prepared) void {
        for (p.list) |*x| {
            var b: [4096]u8 = undefined;
            const name = p.path(&x.key, "", &b) catch continue;
            if (files.exists(name)) db.remove(name) catch {};
        }
        files.removeFolder(p.folder) catch {};
    }
};
