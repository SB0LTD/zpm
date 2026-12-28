//! Wan's transformer (2.2 TI2V 5B): a noisy clip, a time and an encoded
//! prompt to the direction in which the clip lies. Written after the
//! reference in Hugging Face's diffusers (transformer_wan.py, Apache-2.0);
//! the names in the file are those of Wan's own code.
//!
//! VACE (of Wan 2.1; transformer_wan_vace.py) has a second row of layers
//! beside the first: they read a film that says where things are, and
//! pictures of what they look like, and add what they make of it to every
//! second layer or so. They run between the others, so that only one of
//! their results is in memory at a time.
//!
//! UniVerse-1 has a second row of layers beside Wan 2.1's that makes the
//! sound; joint.sig works on it, and in each layer the two say something to
//! each other.
//!
//! Sizes are read from the file, so that small models work, too.
const std = @import("std");
const gen = @import("image_gen");
const files = @import("files.sig");
const joint = @import("joint.sig");
const processor = @import("here.sig");
const convert = @import("convert.sig");
const device = gen.device;
const nn = gen.nn;
const weights = gen.weights;
const Device = device.Device;
const Dense = files.Dense;
const Cache = gen.step_cache.Cache;
pub const Error = files.Error;

pub const lanes = 128;
pub const max_width = 5120;
pub const max_layers = 40;
/// Of the second row.
pub const max_guides = 20;
/// What it reads for each place of the latents: what stays of a film, what
/// is to be made after it, and 64 numbers that say which pixels are which.
pub const guide_deep = 2 * guide_latents + 64;
pub const guide_latents = 16;
/// Tokens the prompt is filled up to; all of them are looked at.
pub const words = 512;
/// Places a side for one token.
pub const side = 2;
const time_width = 256;
const epsilon = 1e-6;
/// Rows of the feed-forward part at a time.
const forward_rows = 4096;
/// Products of numbers in one look around, so that the screen, which may
/// hang on the same card, never waits long.
const most_at_once = 1 << 40;

/// Six rows for each block, or two for the end: shift, scale and gate, for
/// the look around and for the feed-forward part.
const Six = [6 * max_width]f32;

const Look = struct {
    q: Dense,
    k: Dense,
    v: Dense,
    out: Dense,
    q_gain: u64 = 0,
    k_gain: u64 = 0,

    fn open(file: *const files.Gguf, changes: ?*files.Changes, name: []const u8, width: u64) Error!Look {
        var n: weights.Name = .{};
        return .{
            .q = try .open(file, changes, try n.of("{s}.q", .{name}), width, width),
            .k = try .open(file, changes, try n.of("{s}.k", .{name}), width, width),
            .v = try .open(file, changes, try n.of("{s}.v", .{name}), width, width),
            .out = try .open(file, changes, try n.of("{s}.o", .{name}), width, width),
        };
    }
    fn place(self: *Look, d: *Device, file: *const files.Gguf, changes: ?*files.Changes, name: []const u8, width: usize) Error!void {
        var n: weights.Name = .{};
        self.q.bias = try files.rowOn(d, file, changes, try n.of("{s}.q", .{name}), true, width);
        self.k.bias = try files.rowOn(d, file, changes, try n.of("{s}.k", .{name}), true, width);
        self.v.bias = try files.rowOn(d, file, changes, try n.of("{s}.v", .{name}), true, width);
        self.out.bias = try files.rowOn(d, file, changes, try n.of("{s}.o", .{name}), true, width);
        self.q_gain = try files.rowOn(d, file, changes, try n.of("{s}.norm_q", .{name}), false, width);
        self.k_gain = try files.rowOn(d, file, changes, try n.of("{s}.norm_k", .{name}), false, width);
    }

    /// What comes from the sound.
    const Heard = struct {
        /// [frame][width] f32 on the device: added to what each of a frame's
        /// `each` tokens found.
        onto: u64 = 0,
        frames: u64 = 0,
        each: u64 = 0,
        /// [frame][width] on this processor: more to look at, ready to use,
        /// and how the tokens are turned for it.
        keys: []const f32 = &.{},
        values: []const f32 = &.{},
        turned: u64 = 0,
    };

    /// x (in the products' kind) looks at `seen`; out[n][width] f32.
    fn run(self: *const Look, d: *Device, x: u64, n: u64, seen: u64, own_keys: u64, turned: u64, heard: Heard, out: u64) Error!void {
        const width = self.q.matrix.outputs;
        const keys = own_keys + heard.keys.len / width;
        const heads = width / lanes;
        const kind = device.width(d.operand);
        const mark = d.used;
        defer d.used = mark;
        const q = try d.take(n * width * kind);
        const k = try d.take(keys * width * kind);
        const v = try d.take(keys * width * kind);
        try sorted(d, &self.q, x, n, self.q_gain, if (heard.turned != 0) heard.turned else turned, &.{}, q);
        try sorted(d, &self.k, seen, own_keys, self.k_gain, turned, heard.keys, k);
        try sorted(d, &self.v, seen, own_keys, 0, 0, heard.values, v);
        if (d.card != null) {
            const some = std.math.clamp(most_at_once / (n * keys * lanes * 2), 1, heads);
            var head: u64 = 0;
            while (head < heads) : (head += some) try d.attend(.{
                .p = .{ q + head * n * lanes * kind, k + head * keys * lanes * kind, v + head * keys * lanes * kind, out + head * lanes * 4, 0, 0 },
                .n = .{ @intCast(n), @intCast(keys), lanes, @intCast(@min(some, heads - head)), 1, @intCast(width), 0, 0, 0, 0 },
                .f = .{ 1 / @sqrt(@as(f32, lanes)), 0 },
            }, d.operand);
        } else try (nn.Attention{ .q = q, .k = k, .v = v, .heads = heads, .lanes = lanes, .queries = n, .keys = keys }).run(d, out);
        if (heard.onto != 0) for (0..@intCast(heard.frames)) |f| {
            try d.run(.bias, heard.each * width, .{ .p = .{ out + f * heard.each * width * 4, heard.onto + f * width * 4, 0, 0, 0, 0 }, .n = .{ @intCast(width), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        };
        try d.run(.convert, n * width, .{ .p = .{ out, q, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try self.out.apply(d, q, n, out);
    }
    /// `more`: rows that are ready already, behind the others.
    fn sorted(d: *Device, m: *const Dense, x: u64, n: u64, gain: u64, turned: u64, more: []const f32, out: u64) Error!void {
        const width = m.matrix.outputs;
        const mark = d.used;
        defer d.used = mark;
        const all = n + more.len / width;
        std.debug.assert(more.len == 0 or turned == 0);
        const y = try d.take(all * width * 4);
        try m.apply(d, x, n, y);
        if (gain != 0) {
            const rms = try d.take(n * 4);
            try d.run(.row_rms, n, .{ .p = .{ y, rms, 0, 0, 0, 0 }, .n = .{ @intCast(width), 1, @intCast(width), 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
            try d.run(.scaled, n * width, .{ .p = .{ y, rms, gain, 0, y, 0 }, .n = .{ @intCast(width), nn.number(.f32), 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
        if (more.len != 0) try d.put(y + n * width * 4, std.mem.sliceAsBytes(more));
        try d.run(.sort_heads, all * width, .{ .p = .{ y, 0, 0, turned, out, 0 }, .n = .{ lanes, @intCast(width / lanes), 0, @intCast(width), @intCast(all), nn.number(d.operand), 0, 0, 0, 0 } });
    }
};

const Block = struct {
    own: Look,
    prompt: Look,
    up: Dense,
    down: Dense,
    /// Shift and scale before the look at the prompt.
    norm: u64 = 0,

    fn matrices(self: *Block) [10]*nn.Matrix {
        var all: [10]*nn.Matrix = undefined;
        for (&all, self.denses()) |*m, x| m.* = &x.matrix;
        return all;
    }
    fn denses(self: *Block) [10]*Dense {
        return .{ &self.own.q, &self.own.k, &self.own.v, &self.own.out, &self.prompt.q, &self.prompt.k, &self.prompt.v, &self.prompt.out, &self.up, &self.down };
    }

    /// x[n][width] f32, changed in place. `now` and `start` are six rows on
    /// the device each; the first `still` rows go by `start`.
    fn run(self: *const Block, d: *Device, x: u64, n: u64, still: u64, turned: u64, text: u64, now: u64, start: u64) Error!void {
        const width = self.up.matrix.inputs;
        const kind = device.width(d.operand);
        const row = width * 4;
        const mark = d.used;
        defer d.used = mark;
        {
            const inside = d.used;
            defer d.used = inside;
            const y = try d.take(n * width * 4);
            const in = try d.take(n * width * kind);
            try shifted(d, x, n, width, still, now, start, in);
            try self.own.run(d, in, n, in, n, turned, .{}, y);
            try d.run(.add_gated, n * width, .{ .p = .{ x, y, now + 2 * row, start + 2 * row, 0, 0 }, .n = .{ @intCast(width), @intCast(still), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try shifted(d, x, n, width, 0, self.norm, 0, in);
            try self.prompt.run(d, in, n, text, words, 0, .{}, y);
            try d.run(.add, n * width, .{ .p = .{ x, y, 0, 0, 0, 0 } });
        }
        try self.forward(d, x, n, still, now, start);
    }

    /// What a step lays out once for `runHeard`.
    const Hearing = struct {
        sound: *joint.Turned,
        shape: Shape,
        /// The turns of the tokens by their frame alone.
        turned: u64,
        /// As many ones as a picture has tokens, filled up to `line`.
        ones: u64,
        line: u64,
    };
    /// The same in a model that makes sound, too. While the card works on the
    /// second half of the layer, this processor does so for the sound.
    /// `six` are the six rows of `now` on this processor.
    fn runHeard(self: *const Block, d: *Device, x: u64, turned: u64, text: u64, now: u64, six: []const f32, i: usize, h: *const Hearing) Error!void {
        const width = self.up.matrix.inputs;
        const n = h.shape.tokens();
        const each: u64 = h.shape.picture();
        const frames: u64 = h.shape.frames;
        const kind = device.width(d.operand);
        const row = width * 4;
        const mark = d.used;
        defer d.used = mark;
        const w = h.sound.w;
        const work = w.used;
        defer w.used = work;
        try h.sound.before(i, six);
        const seen = try w.map(1, h.shape.frames, @intCast(width));
        {
            const inside = d.used;
            defer d.used = inside;
            const y = try d.take(n * width * 4);
            const in = try d.take(n * width * kind);
            const onto = try d.take(frames * row);
            try d.put(onto, std.mem.sliceAsBytes(h.sound.own.x));
            try shifted(d, x, n, width, 0, now, 0, in);
            try self.own.run(d, in, n, in, n, turned, .{ .onto = onto, .frames = frames, .each = each }, y);
            try d.run(.add_gated, n * width, .{ .p = .{ x, y, now + 2 * row, now + 2 * row, 0, 0 }, .n = .{ @intCast(width), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try shifted(d, x, n, width, 0, self.norm, 0, in);
            {
                // The mean of each frame's tokens.
                const deeper = d.used;
                defer d.used = deeper;
                const sums = try d.take(frames * row);
                const lying = try d.take(width * h.line * kind);
                for (0..h.shape.frames) |f| {
                    try d.run(.turned, width * h.line, .{ .p = .{ in + f * each * width * kind, lying, 0, 0, 0, 0 }, .n = .{ @intCast(each), @intCast(width), @intCast(h.line), nn.number(d.operand), nn.number(d.operand), 0, 0, 0, 0, 0 } });
                    try d.multiply(.{ .rows = 1, .inner = h.line, .columns = width, .x = h.ones, .w = lying, .out = sums + f * row });
                }
                try d.get(std.mem.sliceAsBytes(seen.x), sums);
                const by = 1 / @as(f32, @floatFromInt(each));
                for (seen.x) |*v| v.* *= by;
            }
            try self.prompt.run(d, in, n, text, words, 0, .{ .keys = h.sound.offered.x, .values = h.sound.given.x, .turned = h.turned }, y);
            try d.run(.add, n * width, .{ .p = .{ x, y, 0, 0, 0, 0 } });
        }
        try self.forward(d, x, n, 0, now, now);
        try h.sound.after(i, seen);
    }

    /// The feed-forward part.
    fn forward(self: *const Block, d: *Device, x: u64, n: u64, still: u64, now: u64, start: u64) Error!void {
        const width = self.up.matrix.inputs;
        const hidden = self.up.matrix.outputs;
        const kind = device.width(d.operand);
        const row = width * 4;
        const mark = d.used;
        defer d.used = mark;
        const up = try self.up.unpack(d);
        const down = try self.down.unpack(d);
        const some: u64 = @min(n, forward_rows);
        const in = try d.take(some * width * kind);
        const wide = try d.take(some * hidden * 4);
        const bent = try d.take(some * hidden * kind);
        const y = try d.take(some * width * 4);
        var from: u64 = 0;
        while (from < n) : (from += some) {
            const rows = @min(some, n - from);
            const here = x + from * width * 4;
            const left: u32 = @intCast(@min(rows, still -| from));
            try shifted(d, here, rows, width, left, now + 3 * row, start + 3 * row, in);
            try d.multiply(.{ .rows = rows, .inner = width, .columns = hidden, .x = in, .w = up, .out = wide });
            try d.run(.gelu, rows * hidden, .{ .p = .{ wide, self.up.bias, 0, bent, 0, 0 }, .n = .{ @intCast(hidden), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try d.multiply(.{ .rows = rows, .inner = hidden, .columns = width, .x = bent, .w = down, .out = y });
            try d.run(.bias, rows * width, .{ .p = .{ y, self.down.bias, 0, 0, 0, 0 }, .n = .{ @intCast(width), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try d.run(.add_gated, rows * width, .{ .p = .{ here, y, now + 5 * row, start + 5 * row, 0, 0 }, .n = .{ @intCast(width), left, 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
    }
};

/// Normed rows times a scale and plus a shift.
fn shifted(d: *Device, x: u64, n: u64, width: u64, still: u64, by: u64, first: u64, out: u64) Error!void {
    const mark = d.used;
    defer d.used = mark;
    const moments = try d.take(n * 8);
    try d.run(.row_moments, n, .{ .p = .{ x, moments, 0, 0, 0, 0 }, .n = .{ @intCast(width), 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
    try d.run(.shifted, n * width, .{ .p = .{ x, moments, by, out, first, 0 }, .n = .{ @intCast(width), nn.number(d.operand), @intCast(still), 0, 0, 0, 0, 0, 0, 0 } });
}

/// A clip in tokens.
pub const Shape = struct {
    frames: usize,
    high: usize,
    wide: usize,

    pub fn picture(s: Shape) usize {
        return s.high * s.wide;
    }
    pub fn tokens(s: Shape) usize {
        return s.frames * s.picture();
    }
    /// Places of the latents.
    pub fn places(s: Shape) usize {
        return s.tokens() * side * side;
    }
};

/// What a time does to the model.
pub const Time = struct {
    /// NaN: nothing worked out yet.
    t: f32 = std.math.nan(f32),
    embedded: [max_width]f32 = undefined,
    six: Six = undefined,
};

pub const Transformer = struct {
    file: files.Gguf = .{},
    /// For a file that is no GGUF.
    other: weights.SafetensorsOf(files.max_tensors) = .{},
    other_names: [files.max_tensors * 64]u8 = undefined,
    changes: ?*files.Changes = null,
    width: usize = 0,
    hidden: usize = 0,
    layers: usize = 0,
    text_width: usize = 0,
    /// Channels of the latents.
    deep: usize = 0,
    /// The layers, then those of the second row.
    blocks: [max_layers + max_guides]Block = undefined,
    tables: [max_layers + max_guides]Six = undefined,
    guides: usize = 0,
    /// It makes sound, too: `Told.beside` is wanted.
    hears: bool = false,
    /// What leaves each layer of the second row, and what enters its first.
    leave: [max_guides]Dense = undefined,
    leave_weight: [max_guides]u64 = undefined,
    enter: Dense = .{},
    guide_weight: u64 = 0,
    guide_bias: u64 = 0,
    last_table: [2 * max_width]f32 = undefined,
    time0: Dense = .{},
    time2: Dense = .{},
    time_six: Dense = .{},
    time0_bias: [max_width]f32 = undefined,
    time2_bias: [max_width]f32 = undefined,
    time_six_bias: Six = undefined,
    text0: Dense = .{},
    text2: Dense = .{},
    in_weight: u64 = 0,
    in_bias: u64 = 0,
    last: Dense = .{},
    last_weight: u64 = 0,
    /// Where the matrices of the blocks start on the device, how many blocks
    /// stay there and how many are there now.
    first: u64 = 0,
    kept: usize = 0,
    loaded: usize = 0,

    pub fn open(self: *Transformer, bytes: []const u8, changes: ?*files.Changes) Error!void {
        self.changes = changes;
        self.loaded = 0;
        self.kept = 0;
        const f = &self.file;
        if (std.mem.startsWith(u8, bytes, "GGUF")) try f.open(bytes) else {
            try self.other.open(bytes);
            try f.openOther(&self.other.index, &self.other_names, convert.wanName);
        }
        f.bare("patch_embedding.weight");
        const in = try f.shape("patch_embedding.weight");
        if (in.len != 5) return weights.wrong("patch_embedding.weight has {d} dimensions", .{in.len});
        self.width = @intCast(in[0]);
        self.deep = @intCast(in[1]);
        self.hidden = @intCast((try f.shape("blocks.0.ffn.0.weight"))[0]);
        self.text_width = @intCast((try f.shape("text_embedding.0.weight"))[1]);
        if (self.width == 0 or self.width % lanes != 0 or self.width > max_width or self.hidden % 16 != 0 or self.hidden > files.max_row or self.text_width % 16 != 0 or self.deep > max_deep or self.deep % 4 != 0) return weights.wrong("a model of {d} by {d} numbers is not known here", .{ self.width, self.hidden });
        self.layers = 0;
        self.guides = 0;
        while (self.layers < max_layers and try self.openBlock("blocks.{d}", self.layers, self.layers)) self.layers += 1;
        if (self.layers == 0) return weights.wrong("the file has no layers", .{});
        while (self.guides < max_guides and try self.openBlock("vace_blocks.{d}", self.guides, self.layers + self.guides)) self.guides += 1;
        if (self.guides != 0) {
            if (self.layers % self.guides != 0 or self.deep != guide_latents) return weights.wrong("{d} layers beside {d} are not known here", .{ self.guides, self.layers });
            _ = try f.tensor("vace_patch_embedding.weight", &.{ self.width, guide_deep, 1, side, side });
            self.enter = try .open(f, changes, "vace_blocks.0.before_proj", self.width, self.width);
            for (self.leave[0..self.guides], 0..) |*m, i| {
                var name: weights.Name = .{};
                m.* = try .open(f, changes, try name.of("vace_blocks.{d}.after_proj", .{i}), self.width, self.width);
            }
        }
        (try f.tensor("head.modulation", &.{ 2, self.width })).read(0, self.last_table[0 .. 2 * self.width]);
        self.time0 = try .open(f, changes, "time_embedding.0", self.width, time_width);
        self.time2 = try .open(f, changes, "time_embedding.2", self.width, self.width);
        self.time_six = try .open(f, changes, "time_projection.1", 6 * self.width, self.width);
        try files.row(f, changes, "time_embedding.0", true, self.time0_bias[0..self.width]);
        try files.row(f, changes, "time_embedding.2", true, self.time2_bias[0..self.width]);
        try files.row(f, changes, "time_projection.1", true, self.time_six_bias[0 .. 6 * self.width]);
        self.text0 = try .open(f, changes, "text_embedding.0", self.width, self.text_width);
        self.text2 = try .open(f, changes, "text_embedding.2", self.width, self.width);
        self.last = try .open(f, changes, "head.head", self.patch(), self.width);
        self.hears = joint.Tower.there(f);
        if (self.hears and self.guides != 0) return weights.wrong("a model with three rows of layers is not known here", .{});
    }
    /// False: the file has no such layer.
    fn openBlock(self: *Transformer, comptime form: []const u8, i: usize, to: usize) Error!bool {
        const f = &self.file;
        const changes = self.changes;
        var prefix: weights.Name = .{};
        var name: weights.Name = .{};
        const at = try prefix.of(form, .{i});
        if (!f.has(try name.of("{s}.modulation", .{at}))) return false;
        self.blocks[to] = .{
            .own = try .open(f, changes, try name.of("{s}.self_attn", .{at}), self.width),
            .prompt = try .open(f, changes, try name.of("{s}.cross_attn", .{at}), self.width),
            .up = try .open(f, changes, try name.of("{s}.ffn.0", .{at}), self.hidden, self.width),
            .down = try .open(f, changes, try name.of("{s}.ffn.2", .{at}), self.width, self.hidden),
        };
        (try f.tensor(try name.of("{s}.modulation", .{at}), &.{ 6, self.width })).read(0, self.tables[to][0 .. 6 * self.width]);
        return true;
    }
    /// Layers of both rows.
    pub fn together(self: *const Transformer) usize {
        return self.layers + self.guides;
    }
    pub const max_deep = 64;
    pub const block_slots = 10;
    pub const slots = max_layers * block_slots + 6;
    /// Every matrix that may be changed, by its number; null: this model has
    /// no such layer.
    pub fn dense(self: *Transformer, slot: usize) ?*Dense {
        if (slot < max_layers * block_slots) return if (slot / block_slots < self.layers) self.blocks[slot / block_slots].denses()[slot % block_slots] else null;
        return switch (slot - max_layers * block_slots) {
            0 => &self.text0,
            1 => &self.text2,
            2 => &self.time0,
            3 => &self.time2,
            4 => &self.time_six,
            else => &self.last,
        };
    }
    /// Numbers of a token.
    pub fn patch(self: *const Transformer) usize {
        return self.deep * side * side;
    }

    pub fn matrixBytes(self: *Transformer) u64 {
        var sum: u64 = 0;
        for (self.blocks[0..self.together()]) |*b| for (b.matrices()) |m| {
            sum += m.bytes();
        };
        return sum;
    }
    /// Everything but the matrices of the blocks; then `keep`, then `load`.
    pub fn place(self: *Transformer, d: *Device) Error!void {
        const f = &self.file;
        const c = self.changes;
        const w = self.width;
        for (self.blocks[0..self.together()], 0..) |*b, i| {
            var prefix: weights.Name = .{};
            var name: weights.Name = .{};
            const at = if (i < self.layers) try prefix.of("blocks.{d}", .{i}) else try prefix.of("vace_blocks.{d}", .{i - self.layers});
            try b.own.place(d, f, c, try name.of("{s}.self_attn", .{at}), w);
            try b.prompt.place(d, f, c, try name.of("{s}.cross_attn", .{at}), w);
            b.up.bias = try files.rowOn(d, f, c, try name.of("{s}.ffn.0", .{at}), true, self.hidden);
            b.down.bias = try files.rowOn(d, f, c, try name.of("{s}.ffn.2", .{at}), true, w);
            // Together: a multiple of 256 bytes each.
            b.norm = try files.rowOn(d, f, c, try name.of("{s}.norm3", .{at}), true, w);
            if (try files.rowOn(d, f, c, try name.of("{s}.norm3", .{at}), false, w) != b.norm + w * 4) unreachable;
        }
        self.in_weight = try self.placePatch(d, "patch_embedding.weight", self.deep);
        self.in_bias = try files.rowOn(d, f, c, "patch_embedding", true, w);
        if (self.guides != 0) {
            self.guide_weight = try self.placePatch(d, "vace_patch_embedding.weight", guide_deep);
            self.guide_bias = try files.rowOn(d, f, c, "vace_patch_embedding", true, w);
            // Small beside the layers: these always stay.
            self.enter.bias = try files.rowOn(d, f, c, "vace_blocks.0.before_proj", true, w);
            for (self.leave[0..self.guides], self.leave_weight[0..self.guides], 0..) |*m, *to, i| {
                var name: weights.Name = .{};
                m.bias = try files.rowOn(d, f, c, try name.of("vace_blocks.{d}.after_proj", .{i}), true, w);
                to.* = try m.unpack(d);
                try d.breathe();
            }
        }
        self.text0.bias = try files.rowOn(d, f, c, "text_embedding.0", true, w);
        self.text2.bias = try files.rowOn(d, f, c, "text_embedding.2", true, w);
        self.last.bias = try files.rowOn(d, f, c, "head.head", true, self.patch());
        self.last_weight = try self.last.unpack(d);
        self.first = d.base + d.used;
        self.loaded = 0;
    }
    fn placePatch(self: *const Transformer, d: *Device, name: []const u8, deep: u64) Error!u64 {
        const from = try self.file.tensor(name, &.{ self.width, deep, 1, side, side });
        const to = try d.take(from.values * device.width(d.operand));
        const mark = d.used;
        defer d.used = mark;
        const raw = try d.take(from.bytes.len);
        try d.put(raw, from.bytes);
        try d.run(.unpack, from.values, .{ .p = .{ raw, to, 0, 0, 0, 0 }, .n = .{ nn.number(from.kind), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        return to;
    }
    /// Keeps as many blocks as leave `room` free, at most `most`, and gives
    /// back where the free part starts.
    pub fn keep(self: *Transformer, d: *const Device, most: usize, room: u64) u64 {
        // The processor uses the file itself.
        if (d.card == null) return self.first - d.base;
        var at = self.first - d.base;
        const wanted = @min(most, self.together());
        self.kept = for (self.blocks[0..wanted], 0..) |*b, i| {
            var bytes: u64 = 0;
            for (b.matrices()) |m| bytes += m.bytes();
            if (at + bytes + room > d.size) break i;
            at += bytes;
        } else wanted;
        self.loaded = @min(self.loaded, self.kept);
        for (self.blocks[self.kept..self.together()]) |*b| for (b.matrices()) |m| {
            m.place = 0;
        };
        return at;
    }
    /// Puts the matrices of the next block on the device. False: all are there.
    pub fn load(self: *Transformer, d: *Device) Error!bool {
        if (self.loaded >= self.kept) return false;
        var at = self.first;
        for (self.blocks[0..self.loaded]) |*b| for (b.matrices()) |m| {
            at += m.bytes();
        };
        // The disk works ahead by two blocks.
        for (self.blocks[self.loaded..@min(self.kept, self.loaded + 3)], 0..) |*b, i| {
            if (i == 2 or self.loaded == 0) for (b.matrices()) |m| device.Pages.soon(m.from.bytes);
        }
        for (self.blocks[self.loaded].matrices()) |m| {
            try m.keep(d, at);
            device.Pages.done(m.from.bytes);
            at += m.bytes();
        }
        self.loaded += 1;
        return true;
    }
    pub fn part(self: *const Transformer) f32 {
        return if (self.kept == 0) 1 else @as(f32, @floatFromInt(self.loaded)) / @as(f32, @floatFromInt(self.kept));
    }
    /// The memory from `from` on is used for something else: `load` brings
    /// back what lay there.
    pub fn yield(self: *Transformer, d: *const Device, from: u64) void {
        if (d.card == null) return;
        var at = self.first;
        for (self.blocks[0..self.loaded], 0..) |*b, i| {
            for (b.matrices()) |m| at += m.bytes();
            if (at > from) {
                self.loaded = i;
                return;
            }
        }
    }

    /// Memory that `step` needs at most, beside what stays.
    pub fn stepBytes(self: *const Transformer, d: *const Device, s: Shape) u64 {
        const n: u64 = s.tokens();
        const w: u64 = self.width;
        const kind = device.width(d.operand);
        var extra: u64 = 0;
        var forward_extra: u64 = 0;
        for (self.blocks[0..self.together()], 0..) |b, i| {
            var copy = b;
            // As if sent each time, when it is.
            const sent = d.card != null and i >= self.kept;
            for (copy.denses(), 0..) |m, k| {
                if (!sent) m.matrix.place = 1;
                if (k < 8) extra = @max(extra, m.extra(d)) else forward_extra = @max(forward_extra, m.extra(d));
            }
        }
        const looking = n * w * (4 + 4 * kind + 4) + @as(u64, words) * w * (2 * kind + 4) + w * w * kind + extra;
        const forward = 2 * w * self.hidden * kind + forward_extra + @min(n, forward_rows) * (w * (4 + kind) + self.hidden * (4 + kind) + 8);
        // The second row's own numbers, and what it adds to a layer.
        const beside: u64 = if (self.guides == 0) 0 else 2 * n * w * 4 + w * 4 + self.enter.extra(d) + w * w * kind + n * guide_deep * side * side * (4 + kind) + 4096;
        // The sound's: turns, a row for each frame, and a frame lying on its side.
        const heard: u64 = if (!self.hears) 0 else n * lanes * 4 + @as(u64, s.frames) * w * (3 * 4 + 2 * kind) + (s.picture() + 16) * (w * kind + 8) + 4096;
        return n * w * 4 + beside + heard + 12 * w * 4 + n * 8 + @max(looking, forward) + n * lanes * 4 + (2 << 20);
    }

    /// The turn of each token by its place in time and in the picture.
    pub fn turns(d: *Device, s: Shape) Error!u64 {
        const Line = [lanes / 2][2]f32;
        const to = try d.take(s.tokens() * @sizeOf(Line));
        const across = lanes / 6 * 2;
        const axes = [3]usize{ lanes - 2 * across, across, across };
        var lines: [128]Line = undefined;
        for (0..s.tokens()) |i| {
            const p = [3]usize{ i / s.picture(), (i / s.wide) % s.high, i % s.wide };
            const line = &lines[i % lines.len];
            var at: usize = 0;
            for (p, axes) |where, axis| for (0..axis / 2) |k| {
                const angle: f64 = @as(f64, @floatFromInt(where)) / std.math.pow(f64, 10000, @as(f64, @floatFromInt(2 * k)) / @as(f64, @floatFromInt(axis)));
                line[at] = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
                at += 1;
            };
            const n = i % lines.len + 1;
            if (n == lines.len or i + 1 == s.tokens()) try d.put(to + (i + 1 - n) * @sizeOf(Line), std.mem.sliceAsBytes(lines[0..n]));
        }
        return to;
    }

    /// The turn of each token by its frame alone, all lanes of it.
    fn frameTurns(d: *Device, s: Shape) Error!u64 {
        const Line = [lanes / 2][2]f32;
        const to = try d.take(s.tokens() * @sizeOf(Line));
        var lines: [128]Line = undefined;
        for (0..s.frames) |f| {
            const turn: processor.Turn = .paired(f, 10000);
            for (&lines) |*line| for (line, 0..) |*pair, k| {
                pair.* = .{ turn.cos[2 * k], turn.sin[2 * k] };
            };
            var at: usize = 0;
            while (at < s.picture()) : (at += lines.len) {
                const n: usize = @min(lines.len, s.picture() - at);
                try d.put(to + (f * s.picture() + at) * @sizeOf(Line), std.mem.sliceAsBytes(lines[0..n]));
            }
        }
        return to;
    }

    /// `t`: 1000 for noise, 0 for the finished clip.
    pub fn time(self: *const Transformer, pool: anytype, t: f32, out: *Time) void {
        if (out.t == t) return;
        var waves: [time_width]f32 = undefined;
        for (0..time_width / 2) |i| {
            // As the reference does it, in f32.
            const power: f32 = -@as(f32, @floatCast(@log(@as(f64, 10000)))) * @as(f32, @floatFromInt(i)) / (time_width / 2);
            const angle = t * @exp(power);
            waves[i] = @cos(angle);
            waves[time_width / 2 + i] = @sin(angle);
        }
        const w = self.width;
        var between: [max_width]f32 = undefined;
        @memcpy(between[0..w], self.time0_bias[0..w]);
        self.time0.applyHere(pool, &waves, between[0..w]);
        silu(between[0..w]);
        @memcpy(out.embedded[0..w], self.time2_bias[0..w]);
        self.time2.applyHere(pool, between[0..w], out.embedded[0..w]);
        @memcpy(between[0..w], out.embedded[0..w]);
        silu(between[0..w]);
        @memcpy(out.six[0 .. 6 * w], self.time_six_bias[0 .. 6 * w]);
        self.time_six.applyHere(pool, between[0..w], out.six[0 .. 6 * w]);
        out.t = t;
    }
    fn silu(x: []f32) void {
        for (x) |*v| v.* = v.* / (1 + @exp(-v.*));
    }

    pub fn promptBytes(self: *const Transformer, d: *const Device) u64 {
        return words * self.width * device.width(d.operand);
    }
    /// The encoded prompt, made ready once for all steps: from[count][text
    /// width] on this processor to out[words][width] in the products' kind.
    pub fn prompt(self: *const Transformer, d: *Device, from: []const f32, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const kind = device.width(d.operand);
        const all = words * self.text_width;
        const raw = try d.take(all * 4);
        const in = try d.take(words * @max(self.text_width, self.width) * kind);
        const y = try d.take(words * self.width * 4);
        try d.put(raw, std.mem.sliceAsBytes(from));
        const zeros: [4096]u8 = @splat(0);
        var at = from.len * 4;
        while (at < all * 4) : (at += zeros.len) try d.put(raw + at, zeros[0..@min(zeros.len, all * 4 - at)]);
        try d.run(.convert, all, .{ .p = .{ raw, in, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try self.text0.apply(d, in, words, y);
        try d.run(.gelu, words * self.width, .{ .p = .{ y, 0, 0, in, 0, 0 }, .n = .{ @intCast(self.width), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try self.text2.apply(d, in, words, y);
        try d.run(.convert, words * self.width, .{ .p = .{ y, out, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try d.breathe();
    }

    /// Called after each block; with a `cache` the last number may follow the
    /// first.
    pub const Told = struct {
        /// Only for models with a second row of layers, and then always.
        guide: ?Guide = null,
        /// Only for models that hear, and then always: the sound in this look.
        beside: ?*joint.Turned = null,
        cache: ?*Cache = null,
        context: ?*anyopaque = null,
        done: ?*const fn (?*anyopaque, block: usize, blocks: usize) void = null,
    };

    /// What the second row reads.
    pub const Guide = struct {
        /// [frame][y][x][32]: the latents of what stays, then of what is only
        /// followed.
        latents: []const f32,
        /// So many frames in front are pictures of what things look like: no
        /// pixel of them is to be made.
        looks: usize = 0,
        strength: f32 = 1,
    };

    /// The second row's numbers before its first layer: out[n][width] f32.
    /// `x` is the clip before the first.
    fn guided(self: *const Transformer, d: *Device, g: *const Guide, s: Shape, x: u64, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const n = s.tokens();
        const w = self.width;
        const p = guide_deep * side * side;
        const kind = device.width(d.operand);
        const raw = try d.take(n * p * 4);
        const in = try d.take(n * @max(p, w) * kind);
        var some: [64][p]f32 = undefined;
        var from: usize = 0;
        while (from < n) : (from += some.len) {
            const count: usize = @min(some.len, n - from);
            for (some[0..count], from..) |*to, i| {
                const places = 2 * guide_latents * side * side;
                gather(s, i, g.latents, 2 * guide_latents, to[0..places]);
                @memset(to[places..], if (i < g.looks * s.picture()) 0 else 1);
            }
            try d.put(raw + from * p * 4, std.mem.sliceAsBytes(some[0..count]));
        }
        try d.run(.convert, n * p, .{ .p = .{ raw, in, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try d.multiply(.{ .rows = n, .inner = p, .columns = w, .x = in, .w = self.guide_weight, .out = out });
        try d.run(.bias, n * w, .{ .p = .{ out, self.guide_bias, 0, 0, 0, 0 }, .n = .{ @intCast(w), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        try d.run(.convert, n * w, .{ .p = .{ out, in, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try self.enter.apply(d, in, n, out);
        try d.run(.add, n * w, .{ .p = .{ out, x, 0, 0, 0, 0 } });
        try d.breathe();
    }
    /// What layer `i` of the second row says: out[n][width] f32.
    fn said(self: *const Transformer, d: *Device, i: usize, y: u64, n: u64, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const w = self.width;
        const in = try d.take(n * w * device.width(d.operand));
        try d.run(.convert, n * w, .{ .p = .{ y, in, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try d.multiply(.{ .rows = n, .inner = w, .columns = w, .x = in, .w = self.leave_weight[i], .out = out });
        try d.run(.bias, n * w, .{ .p = .{ out, self.leave[i].bias, 0, 0, 0, 0 }, .n = .{ @intCast(w), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    }

    /// One look at the clip: latents[frame][y][x][channel] on this processor
    /// to the way from the clip to the noise, in the same order. The first
    /// `still` tokens have the time `start`, as they are finished already.
    pub fn step(self: *const Transformer, d: *Device, latents: []const f32, s: Shape, now: *const Time, start: *const Time, still: usize, turned: u64, text: u64, told: Told, out: []f32) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const n = s.tokens();
        const w = self.width;
        const p = self.patch();
        const kind = device.width(d.operand);
        const x = try d.take(n * w * 4);
        {
            const inside = d.used;
            defer d.used = inside;
            const raw = try d.take(n * p * 4);
            const in = try d.take(n * p * kind);
            var some: [64][max_deep * side * side]f32 = undefined;
            const room: []f32 = @as([*]f32, @ptrCast(&some))[0 .. some.len * p];
            var from: usize = 0;
            while (from < n) : (from += some.len) {
                const count = @min(some.len, n - from);
                for (0..count) |i| gather(s, from + i, latents, self.deep, room[i * p ..][0..p]);
                try d.put(raw + from * p * 4, std.mem.sliceAsBytes(room[0 .. count * p]));
            }
            try d.run(.convert, n * p, .{ .p = .{ raw, in, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try d.multiply(.{ .rows = n, .inner = p, .columns = w, .x = in, .w = self.in_weight, .out = x });
            try d.run(.bias, n * w, .{ .p = .{ x, self.in_bias, 0, 0, 0, 0 }, .n = .{ @intCast(w), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
        const six = try d.take(6 * w * 4);
        const start_six = try d.take(6 * w * 4);
        var rows: [6 * max_width]f32 = undefined;
        const every: usize = n * w;
        if (told.cache) |c| try c.before(d, x, every);
        std.debug.assert((told.guide != null) == (self.guides != 0));
        std.debug.assert((told.beside != null) == self.hears and (told.beside == null or (still == 0 and told.cache == null)));
        var hearing: Block.Hearing = undefined;
        const work = if (told.beside) |b| b.w.used else 0;
        defer if (told.beside) |b| {
            b.w.used = work;
        };
        if (told.beside) |b| {
            const line = std.mem.alignForward(u64, s.picture(), 16);
            hearing = .{ .sound = b, .shape = s, .turned = try frameTurns(d, s), .ones = try d.take(line * kind), .line = line };
            const whole = try d.take(line * 4);
            const one: [64]f32 = @splat(1);
            var from: usize = 0;
            while (from < line) : (from += one.len) try d.put(whole + from * 4, std.mem.sliceAsBytes(one[0..@min(one.len, line - from)]));
            try d.run(.convert, line, .{ .p = .{ whole, hearing.ones, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try b.begin();
        }
        const second = if (told.guide != null) try d.take(n * w * 4) else 0;
        const adds = if (told.guide != null) try d.take(n * w * 4) else 0;
        const strength = if (told.guide != null) try d.take(w * 4) else 0;
        if (told.guide) |*g| {
            @memset(rows[0..w], g.strength);
            try d.put(strength, std.mem.sliceAsBytes(rows[0..w]));
            try self.guided(d, g, s, x, second);
        }
        const apart = if (self.guides == 0) 1 else self.layers / self.guides;
        const skipped = for (self.blocks[0..self.layers], self.tables[0..self.layers], 0..) |*b, *table, i| {
            const helped = self.guides != 0 and i % apart == 0;
            if (helped) {
                const g = self.layers + i / apart;
                try self.sixes(d, &self.tables[g], now, start, six, start_six, &rows);
                try self.blocks[g].run(d, second, n, still, turned, text, six, start_six);
                try self.said(d, i / apart, second, n, adds);
                try d.breathe();
            }
            try self.sixes(d, table, now, start, six, start_six, &rows);
            if (told.beside != null) {
                // The last rows that were sent are those of `now`.
                std.debug.assert(start == now);
                try b.runHeard(d, x, turned, text, six, rows[0 .. 6 * w], i, &hearing);
            } else try b.run(d, x, n, still, turned, text, six, start_six);
            if (helped) try d.run(.add_gated, n * w, .{ .p = .{ x, adds, strength, strength, 0, 0 }, .n = .{ @intCast(w), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try d.breathe();
            const enough = i == 0 and self.layers > 1 and if (told.cache) |c| try c.enough(d, x, every) else false;
            if (told.done) |f| f(told.context, if (enough) self.layers else i + 1, self.layers);
            if (enough) break true;
        } else false;
        if (told.beside) |b| try b.done();
        if (told.cache) |c| if (!skipped and self.layers > 1) try c.after(d, x, every);
        for ([_]*const Time{ now, start }, [_]u64{ six, start_six }) |t, to| {
            for (0..2) |k| for (rows[k * w ..][0..w], self.last_table[k * w ..][0..w], t.embedded[0..w]) |*r, a, c| {
                r.* = a + c + @as(f32, @floatFromInt(k));
            };
            try d.put(to, std.mem.sliceAsBytes(rows[0 .. 2 * w]));
        }
        const in = try d.take(n * w * kind);
        try shifted(d, x, n, w, still, six, start_six, in);
        const y = try d.take(n * p * 4);
        try d.multiply(.{ .rows = n, .inner = w, .columns = p, .x = in, .w = self.last_weight, .out = y });
        try d.run(.bias, n * p, .{ .p = .{ y, self.last.bias, 0, 0, 0, 0 }, .n = .{ @intCast(p), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        var some: [64][max_deep * side * side]f32 = undefined;
        const room: []f32 = @as([*]f32, @ptrCast(&some))[0 .. some.len * p];
        var from: usize = 0;
        while (from < n) : (from += some.len) {
            const count = @min(some.len, n - from);
            try d.get(std.mem.sliceAsBytes(room[0 .. count * p]), y + from * p * 4);
            for (0..count) |i| self.untoken(s, from + i, room[i * p ..][0..p], out);
        }
    }
    /// A layer's six rows at both times, sent to the device.
    fn sixes(self: *const Transformer, d: *Device, table: *const Six, now: *const Time, start: *const Time, six: u64, start_six: u64, rows: *Six) Error!void {
        const w = self.width;
        for ([_]*const Time{ now, start }, [_]u64{ six, start_six }) |t, to| {
            for (rows[0 .. 6 * w], table[0 .. 6 * w], t.six[0 .. 6 * w]) |*r, a, c| r.* = a + c;
            for ([_]usize{ 1, 4 }) |k| for (rows[k * w ..][0..w]) |*r| {
                r.* += 1;
            };
            try d.put(to, std.mem.sliceAsBytes(rows[0 .. 6 * w]));
        }
    }
    /// A token of the model's input: [channel][y][x], from latents of `deep`
    /// channels.
    fn gather(s: Shape, i: usize, latents: []const f32, deep: usize, to: []f32) void {
        const t = i / s.picture();
        const y = ((i / s.wide) % s.high) * side;
        const x = (i % s.wide) * side;
        for (0..side) |v| for (0..side) |u| {
            const from = latents[((t * s.high * side + y + v) * s.wide * side + x + u) * deep ..][0..deep];
            for (from, 0..) |value, c| to[(c * side + v) * side + u] = value;
        };
    }
    /// One of its output: [y][x][channel].
    fn untoken(self: *const Transformer, s: Shape, i: usize, from: []const f32, out: []f32) void {
        const t = i / s.picture();
        const y = ((i / s.wide) % s.high) * side;
        const x = (i % s.wide) * side;
        for (0..side) |v| for (0..side) |u| {
            @memcpy(out[((t * s.high * side + y + v) * s.wide * side + x + u) * self.deep ..][0..self.deep], from[(v * side + u) * self.deep ..][0..self.deep]);
        };
    }
};
