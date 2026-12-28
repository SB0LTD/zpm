//! A text said by a voice, with a given intensity: the files, the memory, and
//! the way through the networks of Chatterbox (MIT License, Copyright (c)
//! 2025 Resemble AI: tts.py and mtl_tts.py).
//!
//!   the voice   ears -> its rows, numbers and likeness (converter.learn);
//!               impression -> what the teller goes by
//!   a piece     letters -> teller -> painter -> throat (the last two are the
//!               converter's)
//!
//! Its own program puts a mark into the sound that nobody hears, with a
//! network of its own. That one is not here.
const std = @import("std");
const gen = @import("image_gen");
const pth = @import("../pth.sig");
const network = @import("../network.sig");
const Lora = @import("../lora.sig").Lora;
pub const converter = @import("converter.sig");
pub const teller = @import("teller.sig");
pub const letters = @import("letters.sig");
pub const impression = @import("impression.sig");
const Pool = @import("task_pool").Pool;
const Device = gen.device.Device;
const Card = gen.device.Card;
const flow = converter.flow;
const pitches = converter.ears.pitches;
pub const Error = converter.Error || letters.Error;
pub const rate = converter.rate;

/// Samples of a piece at most.
pub const max_samples = teller.max_said * converter.frame_out;

pub const Voice = struct {
    painted: converter.Voice = .{},
    told: teller.Voice = .{},
};

pub const Files = struct {
    /// s3gen.safetensors
    painter: []const u8,
    /// t3_cfg.safetensors, or t3_mtl23ls_v3.safetensors for 23 languages.
    teller: []const u8,
    /// ve.safetensors
    impression: []const u8,
    /// tokenizer.json, or grapheme_mtl_merged_expanded_v1.json.
    letters: []const u8,
    /// Cangjie5_TC.json; "": none, for English.
    chinese: []const u8 = "",
    /// `teller` is t3_mtl23ls_v2.safetensors.
    second: bool = false,
};

/// Keep it static: about 40 MB.
pub const Speech = struct {
    maker: converter.Converter,
    teller: teller.Teller,
    impression: impression.Impression,
    letters: letters.Letters,
    /// Taught voices, added to the teller while it is loaded: opened between
    /// `read`, which takes them all away, and `begin`.
    lora: Lora,
    many: bool,
    numbers: [teller.max_said]u16,
    rows: [teller.max_said * flow.rows_each * pitches]f32,
    hz: [teller.max_said * flow.rows_each]f32,

    /// Before all else. The bytes stay where they are while it is used.
    pub fn read(self: *Speech, f: Files) Error!void {
        self.many = f.chinese.len != 0;
        self.lora.n = 0;
        gen.weights.file_name = if (self.many) "grapheme_mtl_merged_expanded_v1.json" else "tokenizer.json";
        try self.letters.open(f.letters);
        if (self.many) {
            gen.weights.file_name = "Cangjie5_TC.json";
            try self.letters.openChinese(f.chinese);
        }
        try self.impression.open(f.impression);
        self.teller = .{};
        try self.teller.read(f.teller, self.many);
        self.teller.second = f.second;
        self.maker = .{};
        try self.maker.read(f.painter);
    }
    pub fn need(self: *Speech, pool: *Pool, on_card: bool) Error!u64 {
        self.maker.more = try self.teller.need(pool, on_card);
        self.maker.more_bytes = self.teller.bytes.len;
        return self.maker.need(pool, on_card);
    }
    /// Takes the memory and brings the networks there; as converter.begin.
    pub fn begin(self: *Speech, pool: *Pool, card: ?*Card, memory: []align(4096) u8, watch: ?converter.Watch, stop: @FieldType(Device, "stop")) Error!void {
        _ = try self.need(pool, card != null);
        try self.maker.begin(pool, card, memory, watch, stop);
        errdefer self.maker.end();
        gen.weights.file_name = if (self.many) "t3_mtl23ls" else "t3_cfg.safetensors";
        var tell: Loading = .{ .watch = watch, .before = self.maker.bytes.len / 4, .total = (self.maker.bytes.len + self.teller.bytes.len) / 4 };
        var l: network.Loader = .{ .s = &self.maker.hand.s, .file = &self.teller.file, .lora = if (self.lora.n > 0) &self.lora else null, .context = &tell, .say = &Loading.say };
        try self.teller.load(&l);
        try self.maker.device.breathe();
    }
    const Loading = struct {
        watch: ?converter.Watch,
        before: u64,
        total: u64,
        fn say(raw: *anyopaque, values: u64) error{Cancelled}!void {
            const t: *Loading = @ptrCast(@alignCast(raw));
            if (t.watch) |w| try w.say(w.context, .load, @min(t.before + values, t.total), t.total);
        }
    };
    /// Before the card is closed.
    pub fn end(self: *Speech) void {
        self.maker.end();
    }

    /// `high` and `low`: as converter.learn. `all`: up to 30 seconds of the
    /// recording at 16 kHz.
    pub fn learn(self: *Speech, high: []const f32, low: []const f32, all: []const f32, v: *Voice) Error!void {
        try self.maker.learn(high, low, &v.painted);
        // The teller goes by the first six seconds, listened to alone.
        const Whole = struct {
            x: []const f32,
            pub fn read(w: *@This(), start: usize, out: []f32) void {
                @memcpy(out, w.x[start..][0..out.len]);
            }
        };
        var source: Whole = .{ .x = low };
        var said: [converter.max_voice]u16 = undefined;
        const some: usize = @min(low.len, teller.max_prompt * converter.frame_in);
        const got = try self.maker.listen(&source, some, null, &said);
        var who: [impression.values]f32 = undefined;
        self.impression.of(self.maker.device.pool, all, &who);
        try self.teller.know(self.maker.device.pool, &who, got, &v.told);
    }
    /// The voice that comes with the model: conds.pt.
    pub fn own(self: *Speech, bytes: []const u8, v: *Voice) Error!void {
        const S = struct {
            var file: pth.File = undefined;
        };
        gen.weights.file_name = "conds.pt";
        S.file.open(bytes) catch |err| return network.wrong("{t}", .{err});
        const f = &S.file;
        const numbers = try find(f, "prompt_token", .i64);
        // The pitches of a row lie apart from each other in the file.
        const rows = f.findTurned("prompt_feat") orelse return network.wrong("prompt_feat is not in the file", .{});
        if (rows.kind != .f32) return network.wrong("prompt_feat is of another kind", .{});
        const likeness = try find(f, "embedding", .f32);
        const p = &v.painted;
        const n: usize = @intCast(numbers.values);
        if (n < converter.min_voice or n > converter.max_voice or rows.values != n * flow.rows_each * pitches or likeness.values != p.likeness.len) return network.wrong("a voice of another shape", .{});
        p.n = n;
        try whole(numbers, p.numbers[0..n]);
        const high: usize = n * flow.rows_each;
        if (rows.shape[rows.dims - 1] != pitches or rows.shape[rows.dims - 2] != high) return network.wrong("a voice of another shape", .{});
        for (0..high) |y| for (0..pitches) |x| {
            p.rows[y * pitches + x] = @bitCast(std.mem.readInt(u32, rows.bytes[(x * high + y) * 4 ..][0..4], .little));
        };
        plain(likeness, &p.likeness);
        self.maker.colour.of(&p.likeness, &p.colour);
        const who = try find(f, "speaker_emb", .f32);
        const said = try find(f, "cond_prompt_speech_tokens", .i64);
        if (who.values != impression.values or said.values > teller.max_prompt) return network.wrong("a voice of another shape", .{});
        var x: [impression.values]f32 = undefined;
        plain(who, &x);
        var ids: [teller.max_prompt]u16 = undefined;
        try whole(said, ids[0..@intCast(said.values)]);
        gen.weights.file_name = "t3";
        try self.teller.know(self.maker.device.pool, &x, ids[0..@intCast(said.values)], &v.told);
    }
    fn find(f: *const pth.File, name: []const u8, kind: pth.Kind) Error!*const pth.Tensor {
        const t = f.find(name) orelse return network.wrong("{s} is not in the file", .{name});
        if (t.kind != kind or t.bytes.len != t.values * @as(u64, if (kind == .i64) 8 else 4)) return network.wrong("{s} is of another kind", .{name});
        return t;
    }
    fn plain(t: *const pth.Tensor, out: []f32) void {
        for (out, 0..) |*x, i| x.* = @bitCast(std.mem.readInt(u32, t.bytes[i * 4 ..][0..4], .little));
    }
    fn whole(t: *const pth.Tensor, out: []u16) Error!void {
        for (out, 0..) |*x, i| {
            const y = std.mem.readInt(u64, t.bytes[i * 8 ..][0..8], .little);
            if (y >= teller.sounds) return network.wrong("a number too large", .{});
            x.* = @intCast(y);
        }
    }

    pub const Said = struct {
        sound: []f32,
        /// No end was found in 40 seconds, or the voice did not get on in
        /// the text.
        endless: bool,
    };
    /// One piece of a text. `language`: "" for the English model.
    pub fn say(self: *Speech, v: *const Voice, text: []const u8, language: []const u8, a: *const teller.Ask, watch: ?converter.Watch, out: []f32) Error!Said {
        var ids: [teller.max_text]u16 = undefined;
        const read_ = try self.letters.encode(text, language, &ids);
        var tell: Telling = .{ .watch = watch };
        const got = try self.teller.say(&self.maker.hand, &v.told, read_, a, .{ .context = &tell, .say = &Telling.say }, &self.numbers);
        const endless = self.teller.endless;
        // The last number is made just before the end is found, and is often
        // noise: the makers' newer program leaves it out.
        const n = got.len -| 1;
        if (n == 0) return .{ .sound = out[0..0], .endless = endless };
        const rows = self.rows[0 .. got.len * flow.rows_each * pitches];
        const hz = self.hz[0 .. got.len * flow.rows_each];
        try self.maker.paint(&v.painted, got, &.{ .seed = a.seed }, watch, rows);
        try self.maker.pitch(rows, hz);
        const all = out[0 .. got.len * converter.frame_out];
        try self.maker.speak(rows, hz, a.seed, watch, all);
        return .{ .sound = all[0 .. n * converter.frame_out], .endless = endless };
    }
    const Telling = struct {
        watch: ?converter.Watch,
        fn say(raw: *anyopaque, done: u64, total: u64) error{Cancelled}!void {
            const t: *Telling = @ptrCast(@alignCast(raw));
            if (t.watch) |w| try w.say(w.context, .tell, done, total);
        }
    };
};
