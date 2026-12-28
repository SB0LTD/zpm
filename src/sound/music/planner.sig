//! What a song is to be: ACE-Step 1.5's language model reads a description
//! and lyrics, settles tempo, key, metre and language, writes a fuller
//! description, and then writes the song itself as sounds, five a second,
//! which the painter (painter.sig) follows.
//!
//! After ACE-Step 1.5 (MIT License, Copyright (c) 2026 ACEStep):
//! acestep/llm_inference.py and constrained_logits_processor.py. Its walk
//! through the fields is written anew here: a field's possible lines are
//! turned into tokens once, and the model chooses between them.
const std = @import("std");
const gen = @import("image_gen");
const cards = @import("../cards.sig");
const network = @import("../network.sig");
const qwen = @import("qwen.sig");
const words = @import("words.sig");
const Sound = cards.Sound;
const Words = words.Words;
const width = gen.device.width;
pub const Error = network.Error || Words.EncodeError || error{Empty};

pub const layers = 28;
pub const wide = 1024;
pub const hidden = 3072;
/// Rows of the model's table of words.
const table_rows = 217_204;
/// Of its 65,535 sounds only so many mean something to the painter.
pub const sounds = 64_000;
pub const per_second = 5;
pub const max_seconds = 600;
pub const max_prompt = 8192;
const max_caption_tokens = 512;
/// Beside the prompt: the fields and the caption, twice at most, and marks.
const more_tokens = 2 * max_caption_tokens + 256;

pub const min_bpm = 30;
pub const max_bpm = 300;
pub const min_seconds = 10;
pub const metres = [_]u8{ 2, 3, 4, 6 };
pub const languages = [_][]const u8{
    "ar", "az", "bg", "bn", "ca", "cs", "da", "de", "el", "en", "es", "fa", "fi", "fr", "he", "hi", "hr",
    "ht", "hu", "id", "is", "it", "ja", "ko", "la", "lt", "ms", "ne", "nl", "no", "pa", "pl", "pt", "ro",
    "ru", "sa", "sk", "sr", "sv", "sw", "ta", "te", "th", "tl", "tr", "uk", "ur", "vi", "yue", "zh", "unknown",
};
const signs = [_][]const u8{ "", "#", "b", "\u{266f}", "\u{266d}" };
const modes = [_][]const u8{ "major", "minor" };
const key_count = 7 * signs.len * modes.len;
fn keyText(i: usize, out: []u8) []const u8 {
    return std.fmt.bufPrint(out, "{c}{s} {s}", .{ "ABCDEFG"[i / (signs.len * modes.len)], signs[(i / modes.len) % signs.len], modes[i % modes.len] }) catch unreachable;
}
/// "C# minor", as the model knows it.
pub fn isKey(text: []const u8) bool {
    var buf: [16]u8 = undefined;
    for (0..key_count) |i| if (std.mem.eql(u8, text, keyText(i, &buf))) return true;
    return false;
}

pub fn Text(comptime n: usize) type {
    return struct {
        buf: [n]u8 = undefined,
        len: usize = 0,
        const Self = @This();
        pub fn get(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }
        /// As much of it as fits, ending with a whole letter.
        pub fn set(self: *Self, text: []const u8) void {
            var len = @min(text.len, n);
            while (len != 0 and len < text.len and text[len] & 0xc0 == 0x80) len -= 1;
            std.mem.copyForwards(u8, self.buf[0..len], text[0..len]);
            self.len = len;
        }
    };
}
/// Fields that are null or "" are left to the model.
pub const Plan = struct {
    seconds: u32,
    bpm: ?u32 = null,
    metre: ?u8 = null,
    key: Text(16) = .{},
    language: Text(8) = .{},
    caption: Text(4096) = .{},
};
pub const Wish = struct {
    caption: []const u8,
    lyrics: []const u8,
    plan: Plan,
    /// The model may write the description anew.
    describe: bool = true,
    /// How closely the sounds follow the description.
    guidance: f32 = 2,
    temperature: f32 = 0.85,
    top_p: f32 = 0.9,
    seed: u64 = 0,
};
/// Told how many of all tokens are made.
pub const Watch = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, done: u64, total: u64) error{Cancelled}!void,
};

/// A row of tokens, of texts and of marks between them.
pub const Line = struct {
    words: *Words,
    ids: []u32,
    n: usize = 0,

    pub fn mark(l: *Line, id: u32) Error!void {
        if (l.n == l.ids.len) return error.TooLong;
        l.ids[l.n] = id;
        l.n += 1;
    }
    pub fn text(l: *Line, comptime fmt: []const u8, args: anytype) Error!void {
        const S = struct {
            var buf: [words.max_text]u8 = undefined;
        };
        l.n = try l.words.encode(std.fmt.bufPrint(&S.buf, fmt, args) catch return error.TooLong, l.ids, l.n);
    }
    pub fn get(l: *const Line) []const u32 {
        return l.ids[0..l.n];
    }
};

pub const Planner = struct {
    stack: qwen.Stack = .{},
    /// Rows of words and, behind them, of sounds: both what a token is and
    /// what the last state is compared with.
    head: network.Matrix = .{},
    table: gen.weights.Tensor = undefined,
    turns: u64 = 0,
    places: u64 = 0,
    /// The last token's state of both lines, before the last norm.
    last: u64 = 0,
    h: u64 = 0,
    out: u64 = 0,
    memory: qwen.Memory = undefined,
    words: *Words = undefined,

    // Beside the device's.
    ids: [2][max_prompt + more_tokens]u32 = undefined,
    logits: [2][words.count]f32 = undefined,
    order: [words.count]u32 = undefined,
    lines: Lines = .{},
    made: [512 + max_caption_tokens * 24]u8 = undefined,

    /// Places in the memory for a song of so many seconds.
    pub fn placesFor(read_: u64, seconds: u64) u64 {
        return read_ + more_tokens + seconds * per_second;
    }
    /// `places`: tokens a line may have in all.
    pub fn load(self: *Planner, l: *network.Loader, w: *Words, places: u64) Error!void {
        const s = l.s;
        self.words = w;
        self.places = places;
        self.head = try l.matrix("", &.{"model.embed_tokens"}, &.{table_rows}, wide, false);
        if (!l.count) self.table = try l.file.tensor("model.embed_tokens.weight", &.{ table_rows, wide });
        self.stack = try .load(l, "model.", layers, wide, hidden, false);
        self.memory = try .take(s, layers, 2, places);
        self.last = try s.d.take(2 * wide * 4);
        self.h = try s.d.take(2 * wide * 4);
        self.out = try s.d.take(2 * words.count * 4);
        // (counting takes the memory only)
        self.turns = if (l.count) try s.d.take(places * qwen.lanes / 2 * 8) else try qwen.turns(s, places);
    }
    /// Memory a prompt of so many tokens takes beside.
    pub fn bytes(self: *const Planner, read_: u64) u64 {
        return @max(self.stack.bytes(read_, false, 0), self.stack.bytes(2, false, self.places)) + read_ * wide * 4 + 1024;
    }

    // ── Tokens in, states out ───────────────────────────────────────────

    fn embed(self: *const Planner, s: *const Sound, ids: []const u32, to: u64) Error!void {
        const S = struct {
            var rows: [64][wide]f32 = undefined;
        };
        var at: usize = 0;
        while (at < ids.len) : (at += S.rows.len) {
            const some = ids[at..@min(ids.len, at + S.rows.len)];
            for (some, S.rows[0..some.len]) |id, *row| self.table.read(@as(u64, id) * wide, row);
            try s.send(to + at * wide * 4, std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(S.rows[0..some.len])));
        }
    }
    /// A line from its beginning.
    pub fn read(self: *Planner, s: *const Sound, m: *qwen.Memory, which: usize, ids: []const u32) Error!void {
        const mark = s.d.used;
        defer s.d.used = mark;
        const x = try s.d.take(ids.len * wide * 4);
        try self.embed(s, ids, x);
        try self.stack.run(s, x, .{ .tokens = ids.len, .turns = self.turns, .causal = true, .memory = m, .which = which });
        try s.copy(x + (ids.len - 1) * wide * 4, self.last + which * wide * 4, wide);
    }
    /// The same token behind each line.
    pub fn follow(self: *Planner, s: *const Sound, m: *qwen.Memory, id: u32) Error!void {
        for (0..@intCast(m.lines)) |i| try self.embed(s, &.{id}, self.last + i * wide * 4);
        try self.stack.run(s, self.last, .{ .tokens = 1, .lines = m.lines, .turns = self.turns, .causal = true, .memory = m, .step = true });
    }
    /// How well each of `n` tokens from `first` on would come next.
    pub fn ask(self: *Planner, s: *const Sound, lines: u64, first: u64, n: u64) Error!void {
        try self.stack.finish(s, self.last, lines, self.h);
        var some = self.head;
        some.place += first * wide * 2;
        some.outputs = n;
        try some.apply(s, self.h, lines, self.out);
        for (0..@intCast(lines)) |i| try s.d.get(std.mem.sliceAsBytes(self.logits[i][0..@intCast(n)]), self.out + i * n * 4);
    }

    /// The beginning of a prompt, up to where the model writes.
    fn prompt(self: *Planner, which: usize, caption: []const u8, lyrics: []const u8) Error!Line {
        var l: Line = .{ .words = self.words, .ids = &self.ids[which] };
        try l.mark(words.turn_start);
        try l.text("system\n# Instruction\nGenerate audio semantic tokens based on the given conditions:\n\n", .{});
        try l.mark(words.turn_end);
        try l.text("\n", .{});
        try l.mark(words.turn_start);
        if (which == 0) {
            try l.text("user\n# Caption\n{s}\n\n# Lyric\n{s}\n", .{ caption, lyrics });
        } else try l.text("user\nNO USER INPUT", .{});
        try l.mark(words.turn_end);
        try l.text("\n", .{});
        try l.mark(words.turn_start);
        try l.text("assistant\n", .{});
        return l;
    }
    /// Tokens of the prompt, to know what memory a song needs.
    pub fn count(self: *Planner, w: *Words, caption: []const u8, lyrics: []const u8) Error!u64 {
        self.words = w;
        const l = try self.prompt(0, caption, lyrics);
        return if (l.n > max_prompt) error.TooLong else l.n;
    }

    // ── The fields ──────────────────────────────────────────────────────

    /// Settles what `wish.plan` leaves open.
    pub fn settle(self: *Planner, s: *const Sound, wish: *const Wish, watch: Watch) Error!Plan {
        var plan = wish.plan;
        var random = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(wish.seed, "plan"));
        const r = random.random();
        // One line, in the memory for two.
        var m = self.memory;
        m.lines = 1;
        try m.clear(s, layers);
        var l = try self.prompt(0, wish.caption, wish.lyrics);
        try l.mark(words.think);
        try l.text("\n", .{});
        try self.read(s, &m, 0, l.get());

        const list = &self.lines;
        list.clear();
        if (plan.bpm) |x| try list.add(self.words, "bpm: {d}\n", .{x}) else for (min_bpm..max_bpm + 1) |x| try list.add(self.words, "bpm: {d}\n", .{x});
        const bpm = try self.choose(s, &m, wish, r, false);
        if (plan.bpm == null) plan.bpm = @intCast(min_bpm + bpm);

        if (wish.describe) try self.describe(s, &m, wish, r, &plan.caption, watch);

        list.clear();
        try list.add(self.words, "duration: {d}\n", .{plan.seconds});
        _ = try self.choose(s, &m, wish, r, false);

        list.clear();
        var buf: [16]u8 = undefined;
        if (plan.key.len != 0) try list.add(self.words, "keyscale: {s}\n", .{plan.key.get()}) else for (0..key_count) |i| try list.add(self.words, "keyscale: {s}\n", .{keyText(i, &buf)});
        const key = try self.choose(s, &m, wish, r, false);
        if (plan.key.len == 0) plan.key.set(keyText(key, &buf));

        list.clear();
        if (plan.language.len != 0) try list.add(self.words, "language: {s}\n", .{plan.language.get()}) else for (languages) |x| try list.add(self.words, "language: {s}\n", .{x});
        // (the most likely one: a language is no matter of taste)
        const language = try self.choose(s, &m, wish, r, true);
        if (plan.language.len == 0) plan.language.set(languages[language]);

        if (plan.metre == null) {
            list.clear();
            for (metres) |x| try list.add(self.words, "timesignature: {d}\n", .{x});
            plan.metre = metres[try self.choose(s, &m, wish, r, false)];
        }
        return plan;
    }

    /// One of the lines, token by token while there is a choice.
    fn choose(self: *Planner, s: *const Sound, m: *qwen.Memory, wish: *const Wish, r: std.Random, surest: bool) Error!usize {
        const list = &self.lines;
        var alive: [Lines.most]bool = @splat(true);
        var at: usize = 0;
        while (true) : (at += 1) {
            var first: usize = Lines.most;
            var others = false;
            for (alive[0..list.n], 0..) |yes, i| if (yes) {
                if (first == Lines.most) first = i else others = true;
            };
            if (!others) {
                for (list.of(first)[at..]) |id| try self.follow(s, m, id);
                return first;
            }
            var n: usize = 0;
            for (alive[0..list.n], 0..) |yes, i| if (yes) {
                const id = list.of(i)[at];
                if (std.mem.indexOfScalar(u32, self.order[0..n], id) == null) {
                    self.order[n] = id;
                    n += 1;
                }
            };
            var id = self.order[0];
            if (n > 1) {
                try self.ask(s, 1, 0, words.count);
                if (surest) {
                    for (self.order[1..n]) |x| if (self.logits[0][x] > self.logits[0][id]) {
                        id = x;
                    };
                } else {
                    var some: [Lines.most]f32 = undefined;
                    var places: [Lines.most]u32 = undefined;
                    var ids: [Lines.most]u32 = undefined;
                    @memcpy(ids[0..n], self.order[0..n]);
                    for (ids[0..n], some[0..n]) |x, *y| y.* = self.logits[0][x];
                    id = ids[draw(some[0..n], places[0..n], wish.top_p, wish.temperature, r)];
                }
            }
            for (alive[0..list.n], 0..) |*yes, i| {
                if (yes.* and list.of(i)[at] != id) yes.* = false;
            }
            try self.follow(s, m, id);
        }
    }

    /// "caption: ..." in free words, on one or more lines; further lines
    /// begin with blanks. Ends before the field that comes next.
    fn describe(self: *Planner, s: *const Sound, m: *qwen.Memory, wish: *const Wish, r: std.Random, to: *Text(4096), watch: Watch) Error!void {
        const list = &self.lines;
        list.clear();
        try list.add(self.words, "caption:", .{});
        for (list.of(0)) |id| try self.follow(s, m, id);
        list.clear();
        try list.add(self.words, "duration:", .{});
        const next = list.of(0)[0];
        const tick = self.words.find("`");
        const newline = self.words.find("\n") orelse return error.Empty;
        const x = &self.logits[0];
        var len: usize = 0;
        var fresh = false;
        for (0..max_caption_tokens + 1) |i| {
            var id: u32 = newline;
            if (i < max_caption_tokens or fresh) {
                try self.ask(s, 1, 0, words.count);
                if (tick) |no| x[no] = -std.math.inf(f32);
                if (fresh) for (x, 0..) |*y, k| {
                    const c = self.words.textOf(@intCast(k))[0];
                    if (c != ' ' and c != '\t' and k != next) y.* = -std.math.inf(f32);
                };
                // (at the end nothing but the next field is left to say)
                id = if (i < max_caption_tokens) @intCast(draw(x, &self.order, wish.top_p, wish.temperature, r)) else next;
                if (fresh and id == next) break;
            }
            const text = self.words.textOf(id);
            if (text.len > self.made.len - len) break;
            @memcpy(self.made[len..][0..text.len], text);
            len += text.len;
            fresh = std.mem.indexOfScalar(u8, text, '\n') != null;
            try self.follow(s, m, id);
            try watch.say(watch.context, i + 1, max_caption_tokens);
            try s.d.breathe();
        }
        var flat: [4096]u8 = undefined;
        const said = joinLines(self.made[0..len], &flat);
        if (said.len != 0 and std.unicode.utf8ValidateSlice(said)) to.set(said);
    }

    // ── The sounds ──────────────────────────────────────────────────────

    /// out: five a second.
    pub fn compose(self: *Planner, s: *const Sound, wish: *const Wish, plan: *const Plan, out: []u32, watch: Watch) Error!void {
        std.debug.assert(out.len == plan.seconds * per_second);
        var random = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(wish.seed, "sounds"));
        const r = random.random();
        const m = &self.memory;
        try m.clear(s, layers);
        var room: [2 * 4096 * 2 + 512]u8 = undefined;
        for (0..2) |which| {
            var l = try self.prompt(which, wish.caption, wish.lyrics);
            try l.mark(words.think);
            try l.text("\n{s}\n", .{if (which == 0) try writeFields(plan, &room) else ""});
            try l.mark(words.thought);
            try l.text("\n\n", .{});
            if (l.n + out.len > self.places) return error.TooLong;
            try self.read(s, m, which, l.get());
        }
        const a = self.logits[0][0..sounds];
        const b = self.logits[1][0..sounds];
        for (out, 0..) |*sound, i| {
            try self.ask(s, 2, words.first_sound, sounds);
            for (a, b) |*x, y| x.* = y + wish.guidance * (x.* - y);
            const k = draw(a, self.order[0..sounds], wish.top_p, wish.temperature, r);
            sound.* = @intCast(k);
            try watch.say(watch.context, i + 1, out.len);
            try s.d.breathe();
            if (i + 1 < out.len) try self.follow(s, m, words.first_sound + sound.*);
        }
    }
};

const Lines = struct {
    const most = 640;
    const longest = 24;
    ids: [most][longest]u32 = undefined,
    len: [most]u8 = undefined,
    n: usize = 0,

    fn clear(l: *Lines) void {
        l.n = 0;
    }
    fn add(l: *Lines, w: *Words, comptime fmt: []const u8, args: anytype) Error!void {
        if (l.n == most) return error.TooLong;
        var one: Line = .{ .words = w, .ids = &l.ids[l.n] };
        try one.text(fmt, args);
        l.len[l.n] = @intCast(one.n);
        l.n += 1;
    }
    fn of(l: *const Lines, i: usize) []const u32 {
        return l.ids[i][0..l.len[i]];
    }
};

/// One of the values at random. Only the likeliest that make up `top_p`
/// together count (at least one); then a low temperature favours the likelier
/// ones among them. `order` is room.
pub fn draw(logits: []const f32, order: []u32, top_p: f32, temperature: f32, r: std.Random) usize {
    var most: f32 = -std.math.inf(f32);
    var best: usize = 0;
    for (logits, 0..) |x, i| if (x > most) {
        most = x;
        best = i;
    };
    var sum: f64 = 0;
    for (logits) |x| sum += @exp(x - most);
    // All below this together are less than what is left out anyway.
    const n: f64 = @floatFromInt(logits.len);
    const least: f32 = if (top_p >= 1) -std.math.inf(f32) else most + @as(f32, @floatCast(@log(@max(1e-30, (1 - @as(f64, top_p)) / n * sum))));
    var kept: usize = 0;
    for (logits, 0..) |x, i| if (x >= least and x > -std.math.inf(f32)) {
        order[kept] = @intCast(i);
        kept += 1;
    };
    // (rounding must not leave nothing)
    if (kept == 0) return best;
    std.sort.pdq(u32, order[0..kept], logits, struct {
        fn before(x: []const f32, a: u32, b: u32) bool {
            return if (x[a] == x[b]) a < b else x[a] > x[b];
        }
    }.before);
    var there: f64 = 0;
    var used: usize = 0;
    for (order[0..kept]) |i| {
        if (used != 0 and there > top_p) break;
        there += @exp(logits[i] - most) / sum;
        used += 1;
    }
    if (temperature <= 0) return order[0];
    var all: f64 = 0;
    for (order[0..used]) |i| all += @exp((logits[i] - most) / temperature);
    var left = r.float(f64) * all;
    for (order[0..used]) |i| {
        left -= @exp((logits[i] - most) / temperature);
        if (left < 0) return i;
    }
    return order[used - 1];
}

/// Lines of a field to one, without the marks of a quoted text.
fn joinLines(text: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0) continue;
        if (n == 0) {
            const marks = [_][]const u8{ "|", "|-", ">", ">-" };
            const mark = for (marks) |x| {
                if (std.mem.eql(u8, x, l)) break true;
            } else false;
            if (mark) continue;
        }
        if (n + l.len + 1 > out.len) break;
        if (n != 0) {
            out[n] = ' ';
            n += 1;
        }
        @memcpy(out[n..][0..l.len], l);
        n += l.len;
    }
    const all = out[0..n];
    if (n < 2 or all[0] != all[n - 1] or (all[0] != '\'' and all[0] != '"')) return all;
    const inner = all[1 .. n - 1];
    if (all[0] == '"') return inner;
    // Two quotes mean one.
    var k: usize = 0;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        all[k] = inner[i];
        k += 1;
        if (inner[i] == '\'' and i + 1 < inner.len and inner[i + 1] == '\'') i += 1;
    }
    return all[0..k];
}

/// The fields as the model was taught them: YAML as PyYAML writes it, in
/// order of the names, lines folded behind the 80th letter.
pub fn writeFields(plan: *const Plan, out: []u8) Error![]const u8 {
    var y: Yaml = .{ .out = out };
    if (plan.bpm) |x| try y.print("bpm: {d}\n", .{x});
    if (plan.caption.len != 0) try y.field("caption", plan.caption.get());
    try y.print("duration: {d}\n", .{plan.seconds});
    if (plan.key.len != 0) try y.field("keyscale", plan.key.get());
    if (plan.language.len != 0) try y.field("language", plan.language.get());
    if (plan.metre) |x| try y.print("timesignature: {d}\n", .{x});
    return y.out[0 .. y.n - 1];
}
const Yaml = struct {
    out: []u8,
    n: usize = 0,
    fn print(y: *Yaml, comptime fmt: []const u8, args: anytype) Error!void {
        y.n += (std.fmt.bufPrint(y.out[y.n..], fmt, args) catch return error.TooLong).len;
    }
    fn field(y: *Yaml, name: []const u8, text: []const u8) Error!void {
        const quoted = needsQuotes(text);
        try y.print("{s}: {s}", .{ name, if (quoted) "'" else "" });
        var column = name.len + 2 + @intFromBool(quoted);
        var i: usize = 0;
        while (i < text.len) {
            // A run of blanks, or of anything else.
            const blank = text[i] == ' ';
            var end = i + 1;
            while (end < text.len and (text[end] == ' ') == blank) end += 1;
            if (blank and end - i == 1 and column > 80 and i != 0 and end != text.len) {
                try y.print("\n  ", .{});
                column = 2;
            } else for (text[i..end]) |c| {
                if (c == '\'' and quoted) {
                    try y.print("''", .{});
                    column += 2;
                    continue;
                }
                try y.print("{c}", .{c});
                // Letters are counted, not bytes.
                if (c & 0xc0 != 0x80) column += 1;
            }
            i = end;
        }
        try y.print("{s}\n", .{if (quoted) "'" else ""});
    }
    fn needsQuotes(x: []const u8) bool {
        if (x.len == 0 or x[0] == ' ' or x[x.len - 1] == ' ' or x[x.len - 1] == ':') return true;
        if (std.mem.indexOfScalar(u8, "#,[]{}&*!|>'\"%@`", x[0]) != null) return true;
        if ((x[0] == '-' or x[0] == '?' or x[0] == ':') and (x.len == 1 or x[1] == ' ')) return true;
        if (std.mem.startsWith(u8, x, "---") or std.mem.startsWith(u8, x, "...")) return true;
        if (std.mem.indexOf(u8, x, ": ") != null or std.mem.indexOf(u8, x, " #") != null) return true;
        // What would be read as something else than a text.
        for ([_][]const u8{ "yes", "no", "on", "off", "true", "false", "null", "~", "=", "<<" }) |w| if (std.ascii.eqlIgnoreCase(x, w)) return true;
        for (x) |c| {
            if (!std.ascii.isDigit(c) and std.mem.indexOfScalar(u8, "+-.:_eE", c) == null) return false;
        }
        return true;
    }
};

test "music planner: fields as PyYAML writes them" {
    const t = std.testing;
    var out: [4096]u8 = undefined;
    var plan: Plan = .{ .seconds = 60, .bpm = 120, .metre = 4 };
    plan.key.set("C# minor");
    plan.language.set("no");
    plan.caption.set("Warm piano: slow and soft, it's a song that begins with a long and lonely chord, then strings rise");
    // yaml.dump({...}, allow_unicode=True, sort_keys=True), PyYAML 6
    try t.expectEqualStrings(
        \\bpm: 120
        \\caption: 'Warm piano: slow and soft, it''s a song that begins with a long and lonely
        \\  chord, then strings rise'
        \\duration: 60
        \\keyscale: C# minor
        \\language: 'no'
        \\timesignature: 4
    , try writeFields(&plan, &out));
    plan = .{ .seconds = 10 };
    plan.caption.set("An energetic rock track with loud guitars and a driving beat under a voice that shouts, wild");
    try t.expectEqualStrings(
        \\caption: An energetic rock track with loud guitars and a driving beat under a voice
        \\  that shouts, wild
        \\duration: 10
    , try writeFields(&plan, &out));
}
test "music planner: a description on several lines" {
    var out: [200]u8 = undefined;
    const t = std.testing;
    try t.expectEqualStrings("It's one. And two.", joinLines(" 'It''s one.\n  And two.'\n", &out));
    try t.expectEqualStrings("A \"loud\" song", joinLines(" A \"loud\"\n  song\n", &out));
    try t.expectEqualStrings("Text", joinLines(" |-\n  Text\n", &out));
}
test "music planner: only the likely ones are drawn" {
    const t = std.testing;
    var random = std.Random.DefaultPrng.init(1);
    // 0.5, 0.3, 0.15, 0.05: of these 0.9 takes the first three.
    var x = [_]f32{ @log(0.05), @log(0.5), @log(0.15), @log(0.3) };
    var order: [4]u32 = undefined;
    var seen: [4]u32 = @splat(0);
    for (0..20_000) |_| seen[draw(&x, &order, 0.9, 1, random.random())] += 1;
    try t.expectEqual(@as(u32, 0), seen[0]);
    try t.expectApproxEqAbs(@as(f64, 0.5 / 0.95), @as(f64, @floatFromInt(seen[1])) / 20_000, 0.015);
    try t.expectApproxEqAbs(@as(f64, 0.15 / 0.95), @as(f64, @floatFromInt(seen[2])) / 20_000, 0.015);
    for (0..100) |_| try t.expectEqual(@as(usize, 1), draw(&x, &order, 0.4, 1, random.random()));
    try t.expectEqual(@as(usize, 1), draw(&x, &order, 1, 0, random.random()));
    try t.expect(isKey("F# minor") and isKey("Bb major") and !isKey("H major") and !isKey("C"));
}
