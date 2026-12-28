//! What a run on speech needs before its first step: rows
//! {"audio": file, "text": what is said in it, "speaker": who, "language": code},
//! each recording as its numbers of sound and as a voice, and each text as
//! numbers of letters. What the recordings give is worked out once and kept
//! on the disk, so that the networks for it are not in memory while the other
//! one learns, and a run that starts again finds it.
//!
//! A file has the name of all that went into it, so nothing that changed is
//! ever taken for what it was:
//!
//!     "SBAISPE1"  Head  the numbers (u16)  the rows of the voice (f32)
//!
//! A recording is learned with the voice of another one of the same speaker:
//! with its own the network could read from the voice what it is to say, which
//! it cannot when a new text is spoken.
const std = @import("std");
const db = @import("db_file");
const disk = @import("model_export").disk;
const Sha256 = @import("sha256").Sha256;
const files = @import("files.sig");
const random = @import("random.sig");
const speech_model = @import("speech_model.sig");
const Json = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;

pub const Error = error{ NoRows, NotEnoughMemory, Stopped, Damaged, NoNumber } || files.Error;
/// What can be wrong with one recording or its text, and not with the run.
pub const Bad = error{ NotASound, OtherSound, Silent, TooShort, TooLong, NoText, NotText, LongText, NoLanguage };

/// For people.
pub fn why(e: anyerror) ?[]const u8 {
    return switch (e) {
        error.FileMissing => "the file is not there",
        error.FileUnreadable => "the disk cannot read it",
        error.NotASound => "it is not a WAV file",
        error.OtherSound => "it is a WAV file of a kind that cannot be read here",
        error.Silent => "there is no sound in it",
        error.TooShort => "it is shorter than one second",
        error.TooLong => "it is longer than 40 seconds: cut it into pieces",
        error.NoText => "nothing says what is spoken in it",
        error.NotText => "its text has letters that cannot be read",
        error.LongText => "its text is too long: cut the recording into pieces",
        error.NoLanguage => "the model does not speak its language",
        else => null,
    };
}

pub const Row = struct {
    /// With its folder.
    path: []const u8,
    text: []const u8,
    /// The same number: the same person.
    speaker: u32,
    /// "": what the run says.
    language: []const u8,
};

pub const Rows = struct {
    list: []Row = &.{},
    speakers: usize = 0,
    /// Lines that name no recording.
    skipped: usize = 0,

    /// Names of files count from `folder`.
    pub fn read(r: *Rows, memory: *Memory, text: []const u8, folder: []const u8) error{ NoRows, NotEnoughMemory }!void {
        var count: usize = 0;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |_| count += 1;
        r.list = try memory.take(Row, count);
        const names = try memory.take([]const u8, count);
        lines.reset();
        var n: usize = 0;
        while (lines.next()) |l| {
            const v = Json.parse(l);
            const audio = if (v.get("audio").there()) v.get("audio") else v.get("file_name");
            const room = try memory.take(u8, audio.raw.len + folder.len + 1);
            const name = audio.text(room[folder.len + 1 ..]) catch "";
            if (!safe(name)) {
                r.skipped += 1;
                continue;
            }
            const path = if (std.fs.path.isAbsolute(name)) name else blk: {
                @memcpy(room[0..folder.len], folder);
                room[folder.len] = '/';
                std.mem.copyForwards(u8, room[folder.len + 1 ..][0..name.len], name);
                break :blk room[0 .. folder.len + 1 + name.len];
            };
            const who = try textOf(memory, v.get("speaker"));
            const speaker = for (names[0..r.speakers], 0..) |x, i| {
                if (std.mem.eql(u8, x, who)) break i;
            } else blk: {
                names[r.speakers] = who;
                r.speakers += 1;
                break :blk r.speakers - 1;
            };
            r.list[n] = .{ .path = path, .text = try textOf(memory, v.get("text")), .speaker = @intCast(speaker), .language = try textOf(memory, v.get("language")) };
            n += 1;
        }
        r.list = r.list[0..n];
        if (n == 0) return error.NoRows;
    }
    fn textOf(memory: *Memory, v: Json) error{NotEnoughMemory}![]const u8 {
        return std.mem.trim(u8, v.text(try memory.take(u8, v.raw.len)) catch "", " \t\r\n");
    }
    /// Data from others may not lead to other computers or out of its folder.
    fn safe(name: []const u8) bool {
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return false;
        if (name[0] == '/' or name[0] == '\\') return false;
        var parts = std.mem.tokenizeAny(u8, name, "/\\");
        while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) return false;
        return true;
    }
};

/// The steps of a run that names none. A voice is picked up fast: each
/// recording some ten times, and not more than 2000 in all, before the
/// network says them by heart.
pub fn usualSteps(recordings: usize, lines: u64) u64 {
    return @max(1, std.math.clamp(@as(u64, recordings) * 10, 200, 2000) / @max(1, lines));
}

// ── The files ───────────────────────────────────────────────────────────────

pub const Key = [32]u8;
const magic = "SBAISPE1";
const Head = extern struct {
    magic: [8]u8 = magic.*,
    numbers: u32,
    width: u32,
    sum: u64,

    /// The numbers take whole fours of bytes.
    fn voiceAt(h: *const Head) usize {
        return std.mem.alignForward(usize, @as(usize, h.numbers) * 2, 4);
    }
    fn bytes(h: *const Head) usize {
        return h.voiceAt() + @as(usize, h.width) * speech_model.voice_rows * 4;
    }
};
const Store = struct {
    folder: []const u8,

    fn path(s: *const Store, key: *const Key, end: []const u8, out: []u8) Error![]const u8 {
        var name: [64]u8 = undefined;
        @import("sha256").hexDigest(key, &name);
        return std.fmt.bufPrint(out, "{s}/{s}{s}", .{ s.folder, name[0..40], end }) catch error.PathTooLong;
    }
    const Open = struct { map: files.Map, head: Head, data: []const u8 };
    /// Null: not there, or not whole.
    fn open(s: *const Store, key: *const Key, width: usize) Error!?Open {
        var b: [4096]u8 = undefined;
        const name = try s.path(key, "", &b);
        if (!files.exists(name)) return null;
        var map = try files.Map.open(name);
        if (map.bytes.len >= @sizeOf(Head)) {
            var head: Head = undefined;
            @memcpy(std.mem.asBytes(&head), map.bytes[0..@sizeOf(Head)]);
            const data = map.bytes[@sizeOf(Head)..];
            if (std.mem.eql(u8, &head.magic, magic) and head.width == width and head.numbers > 0 and head.numbers <= speech_model.most_numbers and
                data.len == head.bytes() and std.hash.Wyhash.hash(0, data) == head.sum) return .{ .map = map, .head = head, .data = data };
        }
        map.close();
        return null;
    }
    fn write(s: *const Store, key: *const Key, numbers: []const u16, voice: []const f32) Error!void {
        var head: Head = .{ .numbers = @intCast(numbers.len), .width = @intCast(voice.len / speech_model.voice_rows), .sum = 0 };
        const gap: [2]u8 = @splat(0);
        const pieces = [_][]const u8{ std.mem.sliceAsBytes(numbers), gap[0 .. head.voiceAt() - numbers.len * 2], std.mem.sliceAsBytes(voice) };
        var h: std.hash.Wyhash = .init(0);
        for (pieces) |p| h.update(p);
        head.sum = h.final();
        // Room for the system and the studio's own files stays free.
        if (disk.freeSpace(s.folder)) |free| if (free < head.bytes() + (512 << 20)) return error.NotEnoughSpace;
        var a: [4096]u8 = undefined;
        var b: [4096]u8 = undefined;
        const part = try s.path(key, ".part", &a);
        if (files.exists(part)) try db.remove(part);
        {
            var out = try files.Out.make(part);
            defer out.close();
            try out.put(std.mem.asBytes(&head));
            for (pieces) |p| try out.put(p);
            try out.end();
        }
        try db.replaceAtomic(part, try s.path(key, "", &b));
    }
    fn remove(s: *const Store, key: *const Key) void {
        var b: [4096]u8 = undefined;
        const name = s.path(key, "", &b) catch return;
        if (files.exists(name)) db.remove(name) catch {};
    }
};

/// Asked before each recording: how many are done of how many. True stops the
/// work; what was made stays.
pub const Watch = struct {
    context: *anyopaque,
    step: *const fn (*anyopaque, done: usize, all: usize) bool,
};
pub const How = struct {
    /// Where the prepared numbers are kept.
    folder: []const u8,
    /// Of rows that name none.
    language: []const u8 = "",
    /// So many recordings are not learned from.
    held: usize = 0,
    seed: u64 = 0,
};
/// What was found on the way, for the log.
pub const Found = struct {
    /// Rows that cannot be used, the first of them, and why.
    bad: usize = 0,
    first_bad: []const u8 = "",
    why: []const u8 = "",
    /// Worked out now, not found on the disk.
    made: usize = 0,
    /// Recordings whose speaker has no other one.
    alone: usize = 0,
    /// Of sound, in all.
    numbers: usize = 0,
};

/// `coder` is a pointer to what turns sound and text into numbers:
///
///     width                               of a voice's rows
///     mark: u64                           tells its networks from others
///     letters(text, language, out) -> numbers of letters, with their marks
///     hear(path, numbers, voice) -> the numbers of the recording
///
/// Both give one of `Bad` when only this row cannot be used.
pub const Prepared = struct {
    pub const One = struct {
        key: Key,
        letters: []const u16,
        numbers: u32,
        speaker: u32,
        row: u32,
        /// Its place in `by`, when it is learned from.
        at: u32 = 0,
    };
    store: Store = .{ .folder = "" },
    width: usize = 0,
    /// Those that are learned from, then those that are held out.
    list: []One = &.{},
    learned: usize = 0,
    /// The learned ones, those of a speaker one after the other, and where
    /// each speaker's begin and end.
    by: []u32 = &.{},
    ranges: [][2]u32 = &.{},
    /// The longest line, in tokens.
    most: usize = 0,
    found: Found = .{},

    /// `rows`, `how` and their texts stay where they are.
    pub fn make(p: *Prepared, memory: *Memory, coder: anytype, rows: *const Rows, how: *const How, watch: Watch) !void {
        p.* = .{ .store = .{ .folder = how.folder }, .width = coder.width };
        if (!files.exists(how.folder) and !disk.makeFolder(how.folder)) return error.FolderProblem;
        p.list = try memory.take(One, rows.list.len);
        const numbers = try memory.take(u16, speech_model.most_numbers);
        const letters = try memory.take(u16, speech_model.most_letters);
        const voice = try memory.take(f32, speech_model.voice_rows * p.width);
        var n: usize = 0;
        for (rows.list, 0..) |*row, i| {
            if (watch.step(watch.context, i, rows.list.len)) return error.Stopped;
            const got = p.one(coder, row, if (row.language.len > 0) row.language else how.language, letters, numbers, voice) catch |e| {
                const reason = why(e) orelse return e;
                p.found.bad += 1;
                if (p.found.why.len == 0) {
                    p.found.why = reason;
                    p.found.first_bad = row.path;
                }
                continue;
            };
            const own = try memory.take(u16, got.letters.len);
            @memcpy(own, got.letters);
            p.list[n] = got;
            p.list[n].letters = own;
            p.list[n].row = @intCast(i);
            p.found.numbers += got.numbers;
            p.most = @max(p.most, speech_model.length(own.len, got.numbers));
            n += 1;
        }
        _ = watch.step(watch.context, rows.list.len, rows.list.len);
        if (n <= how.held) return error.NoRows;
        p.list = p.list[0..n];
        try p.part(memory, rows.speakers, how);
    }
    fn one(p: *Prepared, coder: anytype, row: *const Row, language: []const u8, letters: []u16, numbers: []u16, voice: []f32) !One {
        if (row.text.len == 0) return error.NoText;
        const said: []const u16 = try coder.letters(row.text, language, letters);
        var out: One = .{ .key = undefined, .letters = said, .numbers = 0, .speaker = row.speaker, .row = 0 };
        {
            var map = try files.Map.open(row.path);
            defer map.close();
            var h: Sha256 = .init();
            h.update("speech");
            h.update(std.mem.asBytes(&@as(u64, coder.mark)));
            h.update(map.bytes);
            out.key = h.final();
        }
        if (try p.store.open(&out.key, p.width)) |x| {
            var got = x;
            defer got.map.close();
            out.numbers = got.head.numbers;
            return out;
        }
        const got: []const u16 = try coder.hear(row.path, numbers, voice);
        // The network that made them is broken, not this recording.
        for (voice) |x| if (!std.math.isFinite(x)) return error.NoNumber;
        try p.store.write(&out.key, got, voice);
        p.found.made += 1;
        out.numbers = @intCast(got.len);
        return out;
    }
    /// Who is held out, and which recordings are of the same speaker.
    fn part(p: *Prepared, memory: *Memory, speakers: usize, how: *const How) error{NotEnoughMemory}!void {
        const n = p.list.len;
        p.learned = n - how.held;
        const order = try memory.take(u32, n);
        const from = try memory.take(One, n);
        for (order, 0..) |*x, i| x.* = @intCast(i);
        if (how.held > 0) random.shuffle(u32, random.keyOf(how.seed, &.{50}), order);
        // Within both parts they stay in the order of the rows.
        std.mem.sort(u32, order[0..p.learned], {}, std.sort.asc(u32));
        std.mem.sort(u32, order[p.learned..], {}, std.sort.asc(u32));
        @memcpy(from, p.list);
        for (p.list, order) |*x, i| x.* = from[i];
        p.by = try memory.take(u32, p.learned);
        p.ranges = try memory.take([2]u32, speakers);
        for (p.list[0..p.learned]) |*x| p.ranges[x.speaker][1] += 1;
        var at: u32 = 0;
        for (p.ranges) |*r| {
            const count = r[1];
            r.* = .{ at, at };
            at += count;
        }
        for (p.list[0..p.learned], 0..) |*x, i| {
            const end = &p.ranges[x.speaker][1];
            p.by[end.*] = @intCast(i);
            x.at = end.*;
            end.* += 1;
        }
        for (p.ranges) |r| p.found.alone += @intFromBool(r[1] - r[0] == 1);
    }

    // ── For the steps ───────────────────────────────────────────────────────

    /// Whose voice recording `i` is learned with: the key takes another one
    /// of the same speaker; its own when there is none.
    pub fn voiceFor(p: *const Prepared, i: usize, key: u64) usize {
        const x = &p.list[i];
        const r = p.ranges[x.speaker];
        const own = i < p.learned;
        const count = r[1] - r[0] - @intFromBool(own);
        if (count == 0) return i;
        const k: u32 = @min(count - 1, @as(u32, @intFromFloat(random.unit(key, 0) * @as(f64, @floatFromInt(count)))));
        const at = r[0] + k;
        return p.by[if (own and at >= x.at) at + 1 else at];
    }
    /// The numbers of recording `i`, in `out`.
    pub fn numbersOf(p: *const Prepared, i: usize, out: []u16) Error![]const u16 {
        var o = try p.store.open(&p.list[i].key, p.width) orelse return error.Damaged;
        defer o.map.close();
        const n = o.head.numbers;
        if (n != p.list[i].numbers or n > out.len) return error.Damaged;
        @memcpy(std.mem.sliceAsBytes(out[0..n]), o.data[0 .. n * 2]);
        // Those that the network does not know would be read beside its table.
        for (out[0..n]) |x| if (x >= speech_model.sounds) return error.Damaged;
        return out[0..n];
    }
    /// The rows of recording `i` as a voice.
    pub fn rowsOf(p: *const Prepared, i: usize, out: []f32) Error!void {
        var o = try p.store.open(&p.list[i].key, p.width) orelse return error.Damaged;
        defer o.map.close();
        if (out.len != p.width * speech_model.voice_rows) return error.Damaged;
        @memcpy(std.mem.sliceAsBytes(out), o.data[o.head.voiceAt()..]);
    }
    /// Tells these recordings and texts from all others.
    pub fn mark(p: *const Prepared) u64 {
        var h: std.hash.Wyhash = .init(p.learned);
        for (p.list) |*x| {
            h.update(&x.key);
            h.update(std.mem.asBytes(&x.speaker));
            h.update(std.mem.sliceAsBytes(x.letters));
        }
        return h.final();
    }
    /// Deletes the numbers from the disk, when no run needs them any more.
    pub fn clear(p: *const Prepared) void {
        for (p.list) |*x| p.store.remove(&x.key);
        files.removeFolder(p.store.folder) catch {};
    }
};

test "speech: rows, who speaks, names that lead away" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
    };
    defer S.memory.close();
    var r: Rows = .{};
    try r.read(&S.memory,
        \\{"audio":"a.wav","text":" Hello \"you\" ","speaker":"Ann"}
        \\{"audio":"b\\c.wav","text":"One.","speaker":"Ben","language":"de"}
        \\{"audio":"../d.wav","text":"x"}
        \\{"audio":"e.wav","speaker":"Ann"}
        \\{"text":"x"}
    , "C:/set");
    try t.expect(r.list.len == 3 and r.skipped == 2 and r.speakers == 2);
    try t.expectEqualStrings("C:/set/a.wav", r.list[0].path);
    try t.expectEqualStrings("Hello \"you\"", r.list[0].text);
    try t.expectEqualStrings("C:/set/b\\c.wav", r.list[1].path);
    try t.expect(r.list[0].speaker == r.list[2].speaker and r.list[1].speaker != 0 and r.list[2].text.len == 0);
    try t.expectEqualStrings("de", r.list[1].language);
    r = .{};
    try t.expectError(error.NoRows, r.read(&S.memory, "{}\n", "C:/set"));
    try t.expect(usualSteps(3, 1) == 200 and usualSteps(50, 1) == 500 and usualSteps(50, 4) == 125 and usualSteps(5000, 1) == 2000);
}

/// Hears in a text file: a number for each byte.
const Fake = struct {
    width: usize = 8,
    mark: u64 = 3,
    heard: usize = 0,

    pub fn letters(_: *Fake, text: []const u8, language: []const u8, out: []u16) Bad![]const u16 {
        if (std.mem.eql(u8, language, "xx")) return error.NoLanguage;
        for (out[0..text.len], text) |*o, c| o.* = c;
        return out[0..text.len];
    }
    pub fn hear(f: *Fake, path: []const u8, numbers: []u16, voice: []f32) (Bad || files.Error)![]const u16 {
        f.heard += 1;
        var map = try files.Map.open(path);
        defer map.close();
        if (map.bytes.len < 2) return error.TooShort;
        for (numbers[0..map.bytes.len], map.bytes) |*o, c| o.* = c;
        for (voice, 0..) |*o, i| o.* = @floatFromInt(map.bytes[0] + i);
        return numbers[0..map.bytes.len];
    }
};

test "speech: recordings are prepared once, and learned with another one's voice" {
    const t = std.testing;
    const S = struct {
        const set = "train-speech-test";
        var memory: Memory = .{};
        var p: Prepared = .{};
        fn step(_: *anyopaque, _: usize, _: usize) bool {
            return false;
        }
        fn clean() void {
            files.removeFolder(set) catch {};
            files.removeFolder(set ++ "-kept") catch {};
        }
    };
    defer S.memory.close();
    S.clean();
    defer S.clean();
    {
        var f: files.Folder = .{};
        try f.begin(S.set, 0);
        for ([_][2][]const u8{ .{ "a", "aaa" }, .{ "b", "bbbbb" }, .{ "c", "cc" }, .{ "d", "dddd" }, .{ "e", "e" } }) |x| try f.file(x[0], x[1]);
        try f.finish();
    }
    var r: Rows = .{};
    try r.read(&S.memory,
        \\{"audio":"a","text":"1","speaker":"x"}
        \\{"audio":"b","text":"22","speaker":"x"}
        \\{"audio":"c","text":"333","speaker":"y"}
        \\{"audio":"d","text":"4444","speaker":"x"}
        \\{"audio":"e","text":"5","speaker":"x"}
        \\{"audio":"gone","text":"5","speaker":"x"}
        \\{"audio":"a","speaker":"x"}
    , S.set);
    var coder: Fake = .{};
    const p = &S.p;
    const how: How = .{ .folder = S.set ++ "-kept" };
    const watch: Watch = .{ .context = &coder, .step = S.step };
    try p.make(&S.memory, &coder, &r, &how, watch);
    try t.expect(p.list.len == 4 and p.learned == 4 and p.found.bad == 3 and p.found.made == 4 and p.found.alone == 1);
    try t.expectEqualStrings("it is shorter than one second", p.found.why);
    try t.expectEqual(speech_model.length(4, 4), p.most);
    const first = p.mark();
    var numbers: [10]u16 = undefined;
    try t.expectEqualSlices(u16, &.{ 'b', 'b', 'b', 'b', 'b' }, try p.numbersOf(1, &numbers));
    var rows: [8 * 33]f32 = undefined;
    try p.rowsOf(1, &rows);
    try t.expectEqual('b' + 263, rows[263]);
    // Never its own voice while there is another, and each of the others.
    var seen: [4]usize = @splat(0);
    for (0..60) |k| seen[p.voiceFor(1, k)] += 1;
    try t.expect(seen[0] > 10 and seen[1] == 0 and seen[2] == 0 and seen[3] > 10);
    try t.expectEqual(2, p.voiceFor(2, 5));
    // Again: nothing is heard but what was bad before. One is held out, and
    // borrows a voice from those that are learned.
    coder.heard = 0;
    try p.make(&S.memory, &coder, &r, &.{ .folder = how.folder, .held = 1, .seed = 2 }, watch);
    try t.expect(coder.heard == 1 and p.found.made == 0 and p.learned == 3 and p.list.len == 4 and p.mark() != first);
    if (p.list[3].speaker == 0) try t.expect(p.voiceFor(3, 1) < 3 and p.list[p.voiceFor(3, 1)].speaker == 0) else try t.expectEqual(3, p.voiceFor(3, 1));
    // Another network makes others.
    coder.mark = 4;
    try p.make(&S.memory, &coder, &r, &how, watch);
    try t.expect(p.found.made == 4);
    r.list[0].language = "xx";
    try p.make(&S.memory, &coder, &r, &how, watch);
    try t.expect(p.found.bad == 4);
}
