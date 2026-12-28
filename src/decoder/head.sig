//! A head that guesses ahead beside the model (train's ahead.sig: EAGLE-3 and
//! DSpark). It reads what some layers of the model were given for each token.
//! That is kept as it comes, and the head works on it only when a guess is
//! wanted: a long prompt costs next to nothing, and guesses that were wrong
//! are forgotten without having been read.
const std = @import("std");
const exported = @import("model_export");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const Model = @import("model.sig").Model;
const Decoder = @import("decoder.sig").Decoder;
const Row = @import("decoder.sig").Row;

const Net = train.ahead.Head(f32);
pub const Taps = train.model.Taps(f32);
const most_slots = 64;
/// Places of a conversation whose rows are kept until they are read. Of a
/// longer prompt the head sees the end.
const most_kept = 1024;
/// Places that it remembers; then the older half goes.
const most_places = 4096;
/// Rows that it reads at once.
const rows_at_once = 256;
/// Guesses that it holds less likely than this are not worth a place.
const least_share = 0.2;

pub const Head = struct {
    memory: train.memory.Memory = .{},
    net: Net = undefined,
    plan: train.ahead_file.Plan = undefined,
    d: *Decoder = undefined,
    slots: [most_slots]Slot = undefined,
    taps: Taps = .{ .last = &.{} },
    /// The next words of the rows that are read.
    next: [rows_at_once]u32 = undefined,

    const Slot = struct {
        inner: Net.Slot,
        /// Rows of the places from `begin` to `end`, `line` numbers each.
        kept: []f32,
        begin: usize = 0,
        end: usize = 0,
        /// The place behind the last that the head has read.
        read: usize = 0,
    };

    /// What it is of, or null: the folder holds a whole model or something
    /// else.
    pub fn kindAt(memory: *train.memory.Memory, path: []const u8) ?train.ahead.Kind {
        const text = configOf(memory, path) orelse return null;
        return train.ahead_file.kindOf(text);
    }
    fn configOf(memory: *train.memory.Memory, path: []const u8) ?[]const u8 {
        var b: [4096]u8 = undefined;
        var map = train.files.Map.open(train.files.join(&b, path, "config.json") catch return null) catch return null;
        defer map.close();
        const text = memory.take(u8, map.bytes.len) catch return null;
        @memcpy(text, map.bytes);
        return text;
    }

    /// `d` is open already, or will be before anything is read. `why` says
    /// what was wrong.
    pub fn open(h: *Head, d: *Decoder, m: *const Model, pool: *Pool, path: []const u8, slots: usize, context: usize, rows: usize, why: *[]const u8) error{HeadFailed}!void {
        why.* = "";
        h.d = d;
        h.begin(m, pool, path, slots, context, rows, why) catch |e| {
            if (why.len == 0) why.* = switch (e) {
                error.NotEnoughMemory => "there is not enough memory for it",
                error.FileMissing => "its files are not there",
                else => "its files are damaged or not complete",
            };
            h.memory.close();
            return error.HeadFailed;
        };
    }
    fn begin(h: *Head, m: *const Model, pool: *Pool, path: []const u8, slots: usize, context: usize, rows: usize, why: *[]const u8) (train.ahead_file.Error || error{FileMissing})!void {
        const memory = &h.memory;
        const text = configOf(memory, path) orelse return error.FileMissing;
        h.plan = try train.ahead_file.plan(text, .{ .width = m.width, .vocab = m.vocabulary, .layers = m.layers.len }, why);
        for (h.plan.taps()) |x| if (x >= m.layers.len) {
            why.* = "it reads what the last layer of the model makes, which this engine does not hand out";
            return error.HeadUnsupported;
        };
        const s = &h.plan.shape;
        const none = [_]f32{0};
        h.net = .{ .shape = s.*, .pool = pool, .table = .of(&none, 0), .big_out = .of(&none, 0), .turns = try h.plan.turns(memory, m.turns[0]), .outside = .{ .context = h, .word = word, .scores = scores } };
        try h.net.make(memory, null);
        try train.ahead_file.fill(&h.net, memory, path, why);
        const places = @min(most_places, context + 2 * train.ahead.most_ahead);
        try h.net.prepare(memory, @min(rows_at_once, places), places, context + 2 * train.ahead.most_ahead + 1, 1, false);
        const line = s.taps * m.width;
        const kept = @min(most_kept, context);
        for (h.slots[0..slots]) |*o| o.* = .{
            .inner = .over(s, places, try memory.take(f32, Net.Slot.bytes(s, places) / @sizeOf(f32))),
            .kept = try memory.take(f32, kept * line),
        };
        h.taps = .{ .from = h.plan.taps(), .out = try memory.take(f32, rows * line), .last = &.{}, .room = try memory.take(f32, rows * m.width) };
    }
    pub fn close(h: *Head) void {
        h.memory.close();
    }
    pub fn name(h: *const Head) []const u8 {
        return if (h.plan.shape.kind == .eagle3) "EAGLE-3" else "DSpark";
    }

    fn word(raw: *anyopaque, token: u32, out: []f32) void {
        const h: *Head = @ptrCast(@alignCast(raw));
        const m = h.d.m;
        // As the table has it: without the model's own factor.
        exported.quantize.decodeRow(m.words.type, m.words.row(@min(token, m.vocabulary - 1)), out) catch unreachable;
    }
    fn scores(raw: *anyopaque, rows: usize, x: []const f32, to: []f32) void {
        const h: *Head = @ptrCast(@alignCast(raw));
        h.d.wordsOf(rows, x, to) catch @memset(to[0 .. rows * h.d.m.vocabulary], 0);
    }

    /// The rows of a pass are in `taps.out`.
    pub fn saw(h: *Head, rows: []const Row) void {
        const line = h.taps.from.len * h.d.m.width;
        for (rows, 0..) |row, i| {
            const s = &h.slots[row.slot];
            const most = s.kept.len / line;
            const at: usize = row.place;
            // What was guessed there before did not come true, or another
            // conversation goes on from there; behind a gap it begins anew.
            if (at < s.begin or at > s.end) {
                s.begin = at;
                s.end = at;
            } else s.end = at;
            if (s.end - s.begin == most) {
                const drop = @max(1, most / 4);
                std.mem.copyForwards(f32, s.kept[0 .. (most - drop) * line], s.kept[drop * line .. most * line]);
                s.begin += drop;
            }
            @memcpy(s.kept[(at - s.begin) * line ..][0..line], h.taps.out[i * line ..][0..line]);
            s.end = at + 1;
            if (at < s.read) forget(s, at);
        }
    }
    /// The head has read the conversation only up to the place `at`.
    fn forget(s: *Slot, at: usize) void {
        if (at < s.inner.first) {
            s.inner.first = at;
            s.inner.known = 0;
        } else s.inner.known = @min(s.inner.known, at - s.inner.first);
        s.read = at;
    }
    /// Guesses what follows `tokens`, of which the model has read all but the
    /// last. Returns how many it guessed.
    pub fn guess(h: *Head, slot: usize, tokens: []const u32, out: []u32, shares: []f32) usize {
        const s = &h.slots[slot];
        const line = h.taps.from.len * h.d.m.width;
        const known = tokens.len - 1;
        if (s.end < known or s.begin >= known) return 0;
        s.end = known;
        // Rows that were not kept leave a gap: then what is there counts alone.
        if (s.read < s.begin or s.inner.known == 0) {
            s.inner.first = s.begin;
            s.inner.known = 0;
            s.read = s.begin;
        }
        // For its first round it needs the output for the last word again.
        if (s.read >= known) forget(s, known - 1);
        if (s.read < s.begin) return 0;
        while (s.read < known) {
            const n = @min(known - s.read, h.net.most_rows);
            for (h.next[0..n], tokens[s.read + 1 ..][0..n]) |*o, t| o.* = @min(t, h.d.m.vocabulary - 1);
            s.inner.makeRoom(&h.net.shape, n);
            h.net.read(&s.inner, s.kept[(s.read - s.begin) * line ..][0 .. n * line], h.next[0..n]);
            s.read += n;
        }
        return h.net.guess(&s.inner, tokens[known], least_share, out, shares);
    }
};

test "a head keeps rows as they come and forgets what did not come true" {
    const t = std.testing;
    const S = struct {
        var d: Decoder = undefined;
        var m: Model = undefined;
        var h: Head = .{};
        var out: [8 * 2]f32 = undefined;
        var kept: [8 * 2]f32 = undefined;
    };
    S.m.width = 2;
    S.d.m = &S.m;
    S.h.d = &S.d;
    S.h.taps = .{ .from = &.{1}, .out = &S.out, .last = &.{} };
    S.h.slots[0] = .{ .inner = .{ .places = 20 }, .kept = &S.kept };
    const s = &S.h.slots[0];
    const see = struct {
        fn all(from: usize, n: usize, mark: f32) void {
            var rows: [8]Row = undefined;
            for (rows[0..n], 0..) |*row, i| {
                row.* = .{ .slot = 0, .place = @intCast(from + i) };
                S.out[2 * i] = @floatFromInt(from + i);
                S.out[2 * i + 1] = mark;
            }
            S.h.saw(rows[0..n]);
        }
    }.all;
    see(0, 5, 1);
    s.read = 5;
    s.inner.known = 5;
    // Three guesses, of which the first came true.
    see(5, 3, 2);
    see(6, 2, 3);
    try t.expect(s.begin == 0 and s.end == 8 and s.read == 5);
    try t.expectEqualSlices(f32, &.{ 5, 2, 6, 3, 7, 3 }, s.kept[10..16]);
    // Full: the oldest go.
    see(8, 1, 3);
    try t.expect(s.begin == 2 and s.end == 9 and s.kept[0] == 2);
    // Another conversation from the fourth place on.
    see(4, 2, 4);
    try t.expect(s.begin == 2 and s.end == 6 and s.read == 4 and s.inner.known == 4);
    // Behind a gap it begins anew.
    see(12, 1, 5);
    try t.expect(s.begin == 12 and s.end == 13 and s.kept[0] == 12);
}
