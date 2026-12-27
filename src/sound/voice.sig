//! VoxCPM2 (Apache-2.0): text to rows of sound latents, without a step over
//! sound tokens. Papers "VoxCPM" (2509.24650) and its second version's report;
//! the order of the work is that of the model's own code (Apache-2.0,
//! model/voxcpm2.py).
//!
//!   base      a language model reads text and the sound so far
//!   residual  a smaller one goes over the same places again
//!   painter   makes the next frame's four rows of latents out of noise, led
//!             by what both say
//!   listener  makes one row for the language model out of a frame
//!
//! A frame is four rows of 64 latents, 160 ms.
const std = @import("std");
const gen = @import("image_gen");
const network = @import("network.sig");
const brain = @import("brain.sig");
const cards = @import("cards.sig");
const Sound = cards.Sound;
const Matrix = network.Matrix;
const Projection = network.Projection;
const Stack = network.Stack;
const Memory = network.Memory;
const width = gen.device.width;
const nn = gen.nn;
pub const Error = network.Error;

pub const latents = 64;
pub const rows = 4;
pub const frame_values = rows * latents;
pub const words_known = 73448;
/// Words and frames of one piece of work, read and made together.
pub const max_places = 4096;
/// Of these at most so many are read at the start.
pub const max_read = 2048;

const wide = 2048;
const small = 1024;
const steps_wide = 512;
/// What the language model says is rounded to so many steps on each side.
const levels = 9;
const heard_at_once = 64;

pub const Part = union(enum) {
    words: []const u32,
    /// Whole frames of latents.
    sound: []const f32,

    fn places(p: Part) u64 {
        return switch (p) {
            .words => |x| x.len,
            .sound => |x| x.len / frame_values,
        };
    }
};

pub const Voice = struct {
    s: *const Sound = undefined,
    words: network.Tensor = .{},
    base: Stack = .{},
    residual: Stack = .{},
    listener: Stack = .{},
    painter: Stack = .{},
    special: u64 = 0,
    hear_in: Projection = .{},
    hear_out: Projection = .{},
    round_in: Projection = .{},
    round_out: Projection = .{},
    fusion: Projection = .{},
    base_lead: Projection = .{},
    residual_lead: Projection = .{},
    stop_in: Projection = .{},
    stop_out: Matrix = .{},
    paint_in: Projection = .{},
    paint_before: Projection = .{},
    paint_out: Projection = .{},
    time_in: Projection = .{},
    time_out: Projection = .{},
    gap_in: Projection = .{},
    gap_out: Projection = .{},
    turns: u64 = 0,
    base_memory: Memory = .{},
    residual_memory: Memory = .{},
    /// Times of the steps for the painter, [step][small] f32.
    times: u64 = 0,
    steps: brain.Steps = .{ .n = 0, .silent = 0 },
    /// Side by side, in the products' kind: what the base said last, and the
    /// listener's row it said it to.
    state: u64 = 0,
    residual_said: u64 = 0,
    /// The frame before, in the products' kind.
    before: u64 = 0,
    eight: bool = false,

    var line: [64 * wide]f32 = undefined;

    /// The numbers of the file, which stays open: words are read from it.
    /// `factors`: what the turns' lengths are divided by, from config.json.
    pub fn load(self: *Voice, l: *network.Loader, eight: bool, places: u64, factors: *const [network.lanes / 2]f32) Error!void {
        const s = l.s;
        const d = s.d;
        self.* = .{ .s = s, .eight = eight };
        if (!l.count) self.words = try l.file.tensor("base_lm.embed_tokens.weight", &.{ words_known, wide });
        self.base = try l.stack("base_lm.", "base_lm.norm.weight", 28, wide, 6144, eight);
        self.residual = try l.stack("residual_lm.", "residual_lm.norm.weight", 8, wide, 6144, eight);
        self.listener = try l.stack("feat_encoder.encoder.", "feat_encoder.encoder.norm.weight", 12, small, 4096, false);
        self.painter = try l.stack("feat_decoder.estimator.decoder.", "feat_decoder.estimator.decoder.norm.weight", 12, small, 4096, false);
        self.special = try l.vector("feat_encoder.special_token", &.{ 1, 1, 1, small });
        self.hear_in = try l.projection("feat_encoder.in_proj", small, latents);
        self.hear_out = try l.projection("enc_to_lm_proj", wide, small);
        self.round_in = try l.projection("fsq_layer.in_proj", steps_wide, wide);
        self.round_out = try l.projection("fsq_layer.out_proj", wide, steps_wide);
        self.fusion = try l.projection("fusion_concat_proj", wide, 2 * wide);
        self.base_lead = try l.projection("lm_to_dit_proj", small, wide);
        self.residual_lead = try l.projection("res_to_dit_proj", small, wide);
        self.stop_in = try l.projection("stop_proj", wide, wide);
        self.stop_out = try l.matrix("", &.{"stop_head"}, &.{2}, wide, false);
        self.paint_in = try l.projection("feat_decoder.estimator.in_proj", small, latents);
        self.paint_before = try l.projection("feat_decoder.estimator.cond_proj", small, latents);
        self.paint_out = try l.projection("feat_decoder.estimator.out_proj", latents, small);
        self.time_in = try l.projection("feat_decoder.estimator.time_mlp.linear_1", small, small);
        self.time_out = try l.projection("feat_decoder.estimator.time_mlp.linear_2", small, small);
        self.gap_in = try l.projection("feat_decoder.estimator.delta_time_mlp.linear_1", small, small);
        self.gap_out = try l.projection("feat_decoder.estimator.delta_time_mlp.linear_2", small, small);

        const kind = width(d.operand);
        self.turns = try d.take(places * network.lanes * 4);
        self.base_memory = try .take(s, 28, places);
        self.residual_memory = try .take(s, 8, places);
        self.times = try d.take(brain.max_steps * small * 4);
        self.state = try d.take(2 * wide * kind);
        self.residual_said = try d.take(wide * kind);
        self.before = try d.take(frame_values * kind);
        if (l.count) return;
        var place: u64 = 0;
        while (place < places) {
            const some: u64 = @min(places - place, line.len / network.lanes);
            for (0..some) |t| for (0..network.lanes / 2) |k| {
                const angle = turn(place + t, k, factors);
                line[(t * network.lanes / 2 + k) * 2] = brain.r(@cos(angle));
                line[(t * network.lanes / 2 + k) * 2 + 1] = brain.r(@sin(angle));
            };
            try s.send(self.turns + place * network.lanes * 4, line[0..some * network.lanes]);
            place += some;
        }
        try d.breathe();
    }
    fn turn(place: u64, lane: usize, factors: *const [network.lanes / 2]f32) f32 {
        const power = @as(f32, @floatFromInt(2 * lane)) / network.lanes;
        const frequency = 1 / std.math.pow(f32, 10000, power);
        return @as(f32, @floatFromInt(place)) * (1 / factors[lane]) * frequency;
    }

    /// How a matrix is stored whose name (without ".weight") a file with
    /// changes speaks of: outputs, inputs. Null: no such matrix.
    pub fn shapeOf(name: []const u8) ?[2]u64 {
        const projections = [_]struct { []const u8, u64, u64 }{
            .{ "enc_to_lm_proj", wide, small },
            .{ "lm_to_dit_proj", small, wide },
            .{ "res_to_dit_proj", small, wide },
            .{ "fusion_concat_proj", wide, 2 * wide },
        };
        for (projections) |p| if (std.mem.eql(u8, name, p[0])) return .{ p[1], p[2] };
        const stacks = [_]struct { []const u8, u32, u64, u64 }{
            .{ "base_lm.layers.", 28, wide, 6144 },
            .{ "residual_lm.layers.", 8, wide, 6144 },
            .{ "feat_encoder.encoder.layers.", 12, small, 4096 },
            .{ "feat_decoder.estimator.decoder.layers.", 12, small, 4096 },
        };
        for (stacks) |x| if (std.mem.cutPrefix(u8, name, x[0])) |rest| {
            const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
            if ((std.fmt.parseInt(u32, rest[0..dot], 10) catch return null) >= x[1]) return null;
            const heads = network.heads * network.lanes;
            const keys = network.key_heads * network.lanes;
            const parts = [_]struct { []const u8, u64, u64 }{
                .{ "self_attn.q_proj", heads, x[2] },
                .{ "self_attn.k_proj", keys, x[2] },
                .{ "self_attn.v_proj", keys, x[2] },
                .{ "self_attn.o_proj", x[2], heads },
                .{ "mlp.gate_proj", x[3], x[2] },
                .{ "mlp.up_proj", x[3], x[2] },
                .{ "mlp.down_proj", x[2], x[3] },
            };
            for (parts) |p| if (std.mem.eql(u8, rest[dot + 1 ..], p[0])) return .{ p[1], p[2] };
            return null;
        };
        return null;
    }

    /// Memory for the work on the card: reading so many places at once.
    pub fn bytes(self: *const Voice, places: u64) u64 {
        return places * wide * 20 + self.base.bytes(places, max_places, self.eight) + (32 << 10);
    }

    /// The times for so many steps; kept until other ones are wanted.
    pub fn prepare(self: *Voice, steps: usize) Error!void {
        if (self.steps.n == steps) return;
        self.steps.n = 0;
        const s = self.s;
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const x = try d.take(small * 4);
        const h = try d.take(small * width(d.operand));
        const gap = try d.take(small * 4);
        const waves = line[0..brain.wide];
        // The gap between two times is always said to be none.
        brain.waves(0, waves);
        try s.send(x, waves);
        try s.narrow(x, h, small);
        try self.gap_in.apply(s, h, 1, x);
        try s.run(.soft, small, .{ .p = .{ x, h, 0, 0, 0, 0 }, .n = .{ nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        try self.gap_out.apply(s, h, 1, gap);
        const all = brain.Steps.of(steps);
        for (all.time[0..steps], 0..) |t, i| {
            const to = self.times + i * small * 4;
            brain.waves(t, waves);
            try s.send(x, waves);
            try s.narrow(x, h, small);
            try self.time_in.apply(s, h, 1, x);
            try s.run(.soft, small, .{ .p = .{ x, h, 0, 0, 0, 0 }, .n = .{ nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try self.time_out.apply(s, h, 1, to);
            try s.add(to, gap, small);
        }
        self.steps = all;
    }

    /// Frames of latents, [frame][rows][latents] f32 on the device, to rows
    /// for the language model.
    pub fn hear(self: *const Voice, frames: u64, x: u64, out: u64) Error!void {
        const s = self.s;
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const kind = width(d.operand);
        const most: u64 = @min(frames, heard_at_once);
        const sorted = try d.take(most * frame_values * 4);
        const h = try d.take(most * @max(frame_values, small) * kind);
        const all = try d.take((1 + rows) * most * small * 4);
        var at: u64 = 0;
        while (at < frames) : (at += most) {
            const n = @min(most, frames - at);
            // [frame][row] to [row][frame]: a frame is a line of its own.
            try s.run(.crossed, n * frame_values, .{ .p = .{ x + at * frame_values * 4, sorted, 0, 0, 0, 0 }, .n = .{ @intCast(n), rows, latents, 0, 0, 0, 0, 0, 0, 0 } });
            try s.narrow(sorted, h, n * frame_values);
            try s.run(.repeat, n * small, .{ .p = .{ self.special, all, 0, 0, 0, 0 }, .n = .{ small, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try self.hear_in.apply(s, h, n * rows, all + n * small * 4);
            try self.listener.run(s, all, .{ .tokens = 1 + rows, .lines = n, .turns = self.turns });
            try self.listener.finish(s, all, n, h);
            try self.hear_out.apply(s, h, n, out + at * wide * 4);
        }
    }

    fn round(self: *const Voice, h: u64, n: u64, out: u64) Error!void {
        const s = self.s;
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const a = try d.take(n * steps_wide * 4);
        const b = try d.take(n * steps_wide * width(d.operand));
        const c = try d.take(n * wide * 4);
        try self.round_in.apply(s, h, n, a);
        try s.run(.steps, n * steps_wide, .{ .p = .{ a, b, 0, 0, 0, 0 }, .n = .{ nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ levels, 0 } });
        try self.round_out.apply(s, b, n, c);
        try s.narrow(c, out, n * wide);
    }

    /// Everything there is before the first frame. Forgets what was before.
    pub fn read(self: *Voice, parts: []const Part) Error!void {
        const s = self.s;
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const kind = width(d.operand);
        var n: u64 = 0;
        for (parts) |p| n += p.places();
        std.debug.assert(n != 0);
        self.base_memory.used = 0;
        self.residual_memory.used = 0;
        const x = try d.take(n * wide * 4);
        const said = try d.take(n * wide * kind);
        const heard = try d.take(n * wide * kind);
        {
            const inside = d.used;
            defer d.used = inside;
            // Rows of the sound, zeros where the text is.
            const e = try d.take(n * wide * 4);
            try s.run(.clear, n * wide, .{ .p = .{ e, 0, 0, 0, 0, 0 } });
            var at: u64 = 0;
            for (parts) |p| {
                switch (p) {
                    .words => |ids| {
                        var i: usize = 0;
                        while (i < ids.len) {
                            const some: usize = @min(ids.len - i, line.len / wide);
                            for (ids[i..][0..some], 0..) |id, k| {
                                std.debug.assert(id < words_known);
                                self.words.read(@as(u64, id) * wide, line[k * wide ..][0..wide]);
                            }
                            try s.send(x + (at + i) * wide * 4, line[0 .. some * wide]);
                            i += some;
                        }
                    },
                    .sound => |rows_of| {
                        const count = p.places();
                        const raw = try d.take(rows_of.len * 4);
                        try s.send(raw, rows_of);
                        try self.hear(count, raw, e + at * wide * 4);
                        try s.copy(e + at * wide * 4, x + at * wide * 4, count * wide);
                    },
                }
                at += p.places();
            }
            try s.narrow(e, heard, n * wide);
        }
        try self.base.run(s, x, .{ .tokens = n, .causal = true, .memory = &self.base_memory, .turns = self.turns });
        try self.base.finish(s, x, n, said);
        var at: u64 = 0;
        for (parts) |p| {
            if (p == .sound) try self.round(said + at * wide * kind, p.places(), said + at * wide * kind);
            at += p.places();
        }
        // The rows of both lie apart: two products instead of one.
        {
            const inside = d.used;
            defer d.used = inside;
            const more = try d.take(n * wide * 4);
            try self.fusion.m.some(0, wide).apply(s, said, n, x);
            try self.fusion.m.some(wide, wide).apply(s, heard, n, more);
            try s.add(x, more, n * wide);
            try s.bias(x, self.fusion.bias, n, wide);
        }
        try self.move(said + (n - 1) * wide * kind, self.state, wide);
        try self.move(heard + (n - 1) * wide * kind, self.state + wide * kind, wide);
        try self.residual.run(s, x, .{ .tokens = n, .causal = true, .memory = &self.residual_memory });
        try self.residual.finish(s, x + (n - 1) * wide * 4, 1, self.residual_said);
        // The painter goes on from the last frame, or from nothing.
        const last = line[0..frame_values];
        switch (parts[parts.len - 1]) {
            .words => @memset(last, 0),
            .sound => |r| @memcpy(last, r[r.len - frame_values ..]),
        }
        const raw = try d.take(frame_values * 4);
        try s.send(raw, last);
        try s.narrow(raw, self.before, frame_values);
        try d.breathe();
    }
    fn move(self: *const Voice, from: u64, to: u64, values: u64) Error!void {
        const kind = nn.number(self.s.d.operand);
        return self.s.d.run(.convert, values, .{ .p = .{ from, to, 0, 0, 0, 0 }, .n = .{ kind, kind, 0, 0, 0, 0, 0, 0, 0, 0 } });
    }

    /// The next frame out of `noise`, after `prepare`. True: the model says
    /// that the text ends with it.
    pub fn paint(self: *const Voice, noise: *const [frame_values]f32, guidance: f32, out: *[frame_values]f32) Error!bool {
        const s = self.s;
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const kind = width(d.operand);
        // What leads the painter, 2 tokens; the time; the frame before; this one.
        const tokens = 3 + 2 * rows;
        const row = small * 4;
        const now = 3 + rows;
        const lead = try d.take(tokens * row);
        const pair = try d.take(tokens * 2 * row);
        // The frame, and behind it what is said about the end.
        const x = try d.take((frame_values + 2) * 4);
        const narrow = try d.take(frame_values * kind);
        const h = try d.take(2 * rows * small * kind);
        const said = try d.take(2 * frame_values * 4);
        try self.base_lead.apply(s, self.state, 1, lead);
        try self.residual_lead.apply(s, self.residual_said, 1, lead + row);
        try self.paint_before.apply(s, self.before, rows, lead + 3 * row);
        try s.send(x, noise);
        for (self.steps.silent..self.steps.n) |i| {
            try s.copy(self.times + i * row, lead + 2 * row, small);
            try s.narrow(x, narrow, frame_values);
            try self.paint_in.apply(s, narrow, rows, lead + now * row);
            // Beside it the same without a lead.
            try s.run(.pairs, 2 * 2 * small, .{ .p = .{ lead, pair, 0, 0, 0, 0 }, .n = .{ small, 1, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try s.run(.pairs, (tokens - 2) * 2 * small, .{ .p = .{ lead + 2 * row, pair + 2 * 2 * row, 0, 0, 0, 0 }, .n = .{ small, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try self.painter.run(s, pair, .{ .tokens = tokens, .lines = 2, .turns = self.turns });
            try self.painter.finish(s, pair + now * 2 * row, 2 * rows, h);
            try self.paint_out.apply(s, h, 2 * rows, said);
            try s.run(.guided, frame_values, .{ .p = .{ said, x, 0, 0, 0, 0 }, .n = .{ frame_values, latents, 0, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ guidance, self.steps.far[i] } });
        }
        try s.narrow(x, self.before, frame_values);
        const inside = d.used;
        defer d.used = inside;
        const a = try d.take(wide * 4);
        const b = try d.take(wide * kind);
        try self.stop_in.apply(s, self.state, 1, a);
        try s.run(.soft, wide, .{ .p = .{ a, b, 0, 0, 0, 0 }, .n = .{ nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        try self.stop_out.apply(s, b, 1, x + frame_values * 4);
        var all: [frame_values + 2]f32 = undefined;
        try d.get(std.mem.sliceAsBytes(&all), x);
        out.* = all[0..frame_values].*;
        // A broken number stands for a broken file or card.
        for (all) |v| if (!std.math.isFinite(v)) return network.wrong("the network gave a number that is none", .{});
        return all[frame_values + 1] > all[frame_values];
    }

    /// Tells the language models of the frame that was painted last.
    pub fn follow(self: *Voice) Error!void {
        const s = self.s;
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const kind = width(d.operand);
        const x = try d.take(wide * 4);
        const h = try d.take(wide * kind);
        const frame = try d.take(frame_values * 4);
        try d.run(.convert, frame_values, .{ .p = .{ self.before, frame, 0, 0, 0, 0 }, .n = .{ nn.number(d.operand), nn.number(.f32), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try self.hear(1, frame, x);
        try s.narrow(x, self.state + wide * kind, wide);
        try self.base.run(s, x, .{ .tokens = 1, .memory = &self.base_memory, .turns = self.turns + self.base_memory.used * network.lanes * 4 });
        try self.base.finish(s, x, 1, h);
        try self.round(h, 1, self.state);
        try self.fusion.apply(s, self.state, 1, x);
        try self.residual.run(s, x, .{ .tokens = 1, .memory = &self.residual_memory });
        try self.residual.finish(s, x, 1, self.residual_said);
    }
    /// Frames that still fit.
    pub fn left(self: *const Voice) u64 {
        return self.base_memory.room - self.base_memory.used;
    }
};
