//! Matrices and layers of the speech model, on the card or the processor.
//!
//! All four networks of VoxCPM2 have the same layer (MiniCPM4's): RMS norm,
//! attention with 16 heads of queries and 2 of keys and values, RMS norm, a
//! gated feed-forward part. Rows lie [token][line][width]: lines are
//! independent of each other and share the work of one call.
const std = @import("std");
const gen = @import("image_gen");
const safetensors = @import("safetensors");
const cards = @import("cards.sig");
const Lora = @import("lora.sig").Lora;
const Sound = cards.Sound;
const nn = gen.nn;
const width = gen.device.width;
pub const Error = nn.Error;
pub const Tensor = gen.weights.Tensor;
pub const wrong = gen.weights.wrong;

pub const heads = 16;
pub const key_heads = 2;
pub const lanes = 128;
/// Queries, keys and values of a row, side by side.
const all_heads = (heads + 2 * key_heads) * lanes;
const epsilon = 1e-5;
/// Rows that go through a feed-forward part at once.
const forward_rows = 256;
/// Up to so many rows are multiplied without the tensor cores, which make
/// 128 rows at a time or none.
const few = 2;

/// A safetensors file in memory with room for this model's 577 names.
pub const File = struct {
    storage: [1024]safetensors.TensorInfo = undefined,
    index: safetensors.Index = undefined,

    pub fn open(self: *File, bytes: []const u8) Error!void {
        self.index = safetensors.Index.parse(bytes, &self.storage) catch |err| return wrong("the header: {t}", .{err});
    }
    pub fn tensor(self: *const File, name: []const u8, shape: []const u64) Error!Tensor {
        const t = self.index.view(name) orelse return wrong("{s} is not in the file", .{name});
        if (t.info.n_dims != shape.len or @intFromPtr(t.data.ptr) % t.info.dtype.bytes() != 0) return wrong("{s} has {d} dimensions, wanted {any}", .{ name, t.info.n_dims, shape });
        var values: u64 = 1;
        for (shape, t.info.shape[0..shape.len]) |a, b| {
            if (a != b) return wrong("{s} has the shape {any}, wanted {any}", .{ name, t.info.shape[0..shape.len], shape });
            values *= a;
        }
        const kind: gen.device.Type = switch (t.info.dtype) {
            .f32 => .f32,
            .f16 => .f16,
            .bf16 => .bf16,
            else => return wrong("{s} is of kind {t}, which is not known here", .{ name, t.info.dtype }),
        };
        if (t.data.len != values * width(kind)) return wrong("{s} lies outside the file", .{name});
        return .{ .bytes = t.data, .values = values, .kind = kind };
    }
};

/// Brings matrices to the device, or only counts the memory they take there.
pub const Loader = struct {
    s: *const Sound,
    file: *const File,
    lora: ?*const Lora = null,
    /// Nothing is read or sent.
    count: bool = false,
    /// Told after each matrix: how many of the file's values are there.
    context: ?*anyopaque = null,
    say: ?*const fn (*anyopaque, u64) error{Cancelled}!void = null,
    values: u64 = 0,

    /// Memory needed beside the matrices while they are brought in: the
    /// largest one twice in f32, and once as it is.
    pub const room = 2 * 6144 * 2048 * 4 + 6144 * 2048 * 2 + (6144 + 2048) * 256 * 4 + 4096;

    fn told(l: *Loader, values: u64) Error!void {
        l.values += values;
        if (l.say) |say| try say(l.context.?, l.values);
    }

    /// Matrices [outputs][inputs] with the same inputs, one below the other.
    /// `prefix` and a name of `names` make the tensor's name before ".weight".
    pub fn matrix(l: *Loader, prefix: []const u8, comptime names: []const []const u8, outputs: []const u64, inputs: u64, eight: bool) Error!Matrix {
        const d = l.s.d;
        var rows: u64 = 0;
        for (outputs) |o| rows += o;
        var m: Matrix = .{ .outputs = rows, .inputs = inputs, .line = inputs, .kind = if (eight) .eight else .bf16 };
        m.place = try d.take(rows * inputs * @as(u64, if (eight) 1 else 2));
        if (eight) m.factors = try d.take(rows * inputs / cards.group * 2);
        if (l.count) return m;
        var row: u64 = 0;
        inline for (names, 0..) |name, i| {
            var buf: gen.weights.Name = .{};
            const whole = try buf.of("{s}{s}.weight", .{ prefix, name });
            const t = try l.file.tensor(whole, &.{ outputs[i], inputs });
            try l.part(&m, row, t, whole[0 .. whole.len - ".weight".len], outputs[i]);
            row += outputs[i];
            try l.told(t.values);
            gen.device.Pages.done(t.bytes);
        }
        return m;
    }
    fn part(l: *Loader, m: *const Matrix, row: u64, t: Tensor, name: []const u8, outputs: u64) Error!void {
        const d = l.s.d;
        const mark = d.used;
        defer d.used = mark;
        const from = row * m.inputs;
        const to = m.place + from * 2;
        const changed = if (l.lora) |x| x.changes(name) else false;
        if (m.kind == .bf16 and !changed and t.kind == .bf16) return d.put(to, t.bytes);
        const raw = try d.take(t.bytes.len);
        try d.put(raw, t.bytes);
        var kind = t.kind;
        var place = raw;
        if (changed) {
            place = try d.take(t.values * 4);
            try d.run(.convert, t.values, .{ .p = .{ raw, place, 0, 0, 0, 0 }, .n = .{ nn.number(kind), nn.number(.f32), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try l.lora.?.add(l.s, name, place, outputs, m.inputs);
            kind = .f32;
        }
        if (m.kind == .eight) {
            try l.s.run(.squeeze, t.values / cards.group, .{ .p = .{ place, m.place + from, m.factors + from / cards.group * 2, 0, 0, 0 }, .n = .{ nn.number(kind), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        } else try d.run(.convert, t.values, .{ .p = .{ place, to, 0, 0, 0, 0 }, .n = .{ nn.number(kind), nn.number(.bf16), 0, 0, 0, 0, 0, 0, 0, 0 } });
        // The memory above the mark is used again at once.
        try d.breathe();
    }

    /// A row of numbers as f32.
    pub fn vector(l: *Loader, name: []const u8, shape: []const u64) Error!u64 {
        var values: u64 = 1;
        for (shape) |x| values *= x;
        const to = try l.s.d.take(values * 4);
        if (l.count) return to;
        const t = try l.file.tensor(name, shape);
        var some: [1024]f32 = undefined;
        var at: u64 = 0;
        while (at < values) : (at += some.len) {
            const n: usize = @intCast(@min(some.len, values - at));
            t.read(at, some[0..n]);
            try l.s.send(to + at * 4, some[0..n]);
        }
        try l.told(values);
        return to;
    }

    pub fn projection(l: *Loader, comptime name: []const u8, outputs: u64, inputs: u64) Error!Projection {
        const m = try l.matrix("", &.{name}, &.{outputs}, inputs, false);
        return .{ .m = m, .bias = try l.vector(name ++ ".bias", &.{outputs}) };
    }

    pub fn stack(l: *Loader, comptime prefix: []const u8, comptime last_norm: []const u8, layers: u64, wide: u64, hidden: u64, eight: bool) Error!Stack {
        var x: Stack = .{ .n = @intCast(layers), .width = wide, .hidden = hidden };
        const line = heads * lanes;
        for (x.layers[0..x.n], 0..) |*layer, i| {
            var buf: gen.weights.Name = .{};
            const own = try buf.of(prefix ++ "layers.{d}.", .{i});
            var other: gen.weights.Name = .{};
            layer.* = .{
                .first = try l.vector(try other.of("{s}input_layernorm.weight", .{own}), &.{wide}),
                .second = try l.vector(try other.of("{s}post_attention_layernorm.weight", .{own}), &.{wide}),
                .qkv = try l.matrix(own, &.{ "self_attn.q_proj", "self_attn.k_proj", "self_attn.v_proj" }, &.{ line, key_heads * lanes, key_heads * lanes }, wide, eight),
                .out = try l.matrix(own, &.{"self_attn.o_proj"}, &.{wide}, line, eight),
                .both = try l.matrix(own, &.{ "mlp.gate_proj", "mlp.up_proj" }, &.{ hidden, hidden }, wide, eight),
                .down = try l.matrix(own, &.{"mlp.down_proj"}, &.{wide}, hidden, eight),
            };
        }
        x.norm = try l.vector(last_norm, &.{wide});
        return x;
    }
};

pub const Matrix = struct {
    outputs: u64 = 0,
    inputs: u64 = 0,
    /// Length of a row in memory.
    line: u64 = 0,
    kind: cards.Kind = .bf16,
    place: u64 = 0,
    factors: u64 = 0,

    /// Only `inputs` of the inputs, from `first` on.
    pub fn some(m: *const Matrix, first: u64, inputs: u64) Matrix {
        std.debug.assert(m.kind == .bf16);
        var x = m.*;
        x.place += first * 2;
        x.inputs = inputs;
        return x;
    }

    /// out[row][output] = sum of x[row][k] * w[output][k], f32; x in the
    /// products' kind.
    pub fn apply(m: *const Matrix, s: *const Sound, x: u64, rows: u64, out: u64) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const values = m.outputs * m.line;
        if (d.operand == .bf16 and rows <= few) return s.run(.dot, rows * m.outputs, .{
            .p = .{ x, m.place, out, m.factors, 0, 0 },
            .n = .{ @intCast(rows), @intCast(m.outputs), @intCast(m.inputs), @intFromEnum(m.kind), @intCast(m.inputs), @intCast(m.line), @intCast(m.outputs), 0, 0, 0 },
        });
        var w = m.place;
        if (m.kind == .eight) {
            w = try d.take(values * width(d.operand));
            try s.run(.widen, values, .{ .p = .{ m.place, m.factors, w, 0, 0, 0 }, .n = .{ nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        } else if (d.operand != .bf16) {
            // (a part of the inputs ends before its last row's line does)
            const whole = values - m.line + m.inputs;
            w = try d.take(values * width(d.operand));
            try d.run(.convert, whole, .{ .p = .{ m.place, w, 0, 0, 0, 0 }, .n = .{ nn.number(.bf16), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
        return d.multiply(.{ .rows = rows, .inner = m.inputs, .columns = m.outputs, .x = x, .w = w, .out = out, .w_line = m.line });
    }
};

pub const Projection = struct {
    m: Matrix = .{},
    bias: u64 = 0,

    pub fn apply(p: *const Projection, s: *const Sound, x: u64, rows: u64, out: u64) Error!void {
        try p.m.apply(s, x, rows, out);
        try s.bias(out, p.bias, rows, p.m.outputs);
    }
};

/// Keys and values of the tokens so far: [layer][head][room][lanes].
pub const Memory = struct {
    keys: u64 = 0,
    values: u64 = 0,
    room: u64 = 0,
    used: u64 = 0,

    pub fn take(s: *const Sound, layers: u64, room: u64) Error!Memory {
        const bytes = layers * key_heads * room * lanes * width(s.d.operand);
        return .{ .keys = try s.d.take(bytes), .values = try s.d.take(bytes), .room = room };
    }
    fn layer(m: *const Memory, s: *const Sound, base: u64, i: u64) u64 {
        return base + i * key_heads * m.room * lanes * width(s.d.operand);
    }
};

pub const Stack = struct {
    layers: [28]Layer = undefined,
    n: usize = 0,
    width: u64 = 0,
    hidden: u64 = 0,
    norm: u64 = 0,

    const Layer = struct { first: u64, second: u64, qkv: Matrix, out: Matrix, both: Matrix, down: Matrix };

    pub const Call = struct {
        tokens: u64,
        lines: u64 = 1,
        /// turns[token][lanes / 2] = cosine, sine of the first token on;
        /// 0: places are not told apart.
        turns: u64 = 0,
        /// A token sees the ones before it and itself.
        causal: bool = false,
        /// The tokens are put behind the ones there. More than one token at a
        /// time only into an empty memory; one line only.
        memory: ?*Memory = null,
    };

    /// x[token][line][width], f32, in place, before the last norm.
    pub fn run(self: *const Stack, s: *const Sound, x: u64, c: Call) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const rows = c.tokens * c.lines;
        const kind = width(d.operand);
        const line = heads * lanes;
        std.debug.assert(c.memory == null or (c.lines == 1 and (c.tokens == 1 or c.memory.?.used == 0)));
        if (c.memory) |m| if (m.used + c.tokens > m.room) return error.OutOfMemory;
        const h = try d.take(rows * self.width * kind);
        const y = try d.take(rows * @max(all_heads, self.width) * 4);
        const q = try d.take(rows * line * kind);
        const k = try d.take(rows * key_heads * lanes * kind);
        const v = try d.take(rows * key_heads * lanes * kind);
        const mixed = try d.take(rows * line * 4);
        const inner: u64 = @min(rows, forward_rows);
        const wide = try d.take(inner * 2 * self.hidden * 4);
        const gated = try d.take(inner * self.hidden * kind);
        const keys = if (c.memory) |m| m.used + c.tokens else c.tokens;
        const step = c.memory != null and c.tokens == 1;
        const scores = if (step) try d.take(heads * keys * 4) else 0;
        for (self.layers[0..self.n], 0..) |*layer, i| {
            try nn.normed(d, x, rows, self.width, epsilon, layer.first, 0, h);
            try layer.qkv.apply(s, h, rows, y);
            try sort(s, y, c, c.turns, heads, 0, q, c.tokens, 0);
            if (c.memory) |m| {
                try sort(s, y, c, c.turns, key_heads, line, m.layer(s, m.keys, i), m.room, m.used);
                try sort(s, y, c, 0, key_heads, line + key_heads * lanes, m.layer(s, m.values, i), m.room, m.used);
            }
            if (step) {
                const m = c.memory.?;
                const share = heads / key_heads;
                try s.run(.scores, heads * keys, .{ .p = .{ q, m.layer(s, m.keys, i), scores, 0, 0, 0 }, .n = .{ @intCast(keys), lanes, share, @intCast(m.room), nn.number(d.operand), 0, 0, 0, 0, 0 }, .f = .{ 1 / @sqrt(@as(f32, lanes)), 0 } });
                try s.run(.shares, heads, .{ .p = .{ scores, 0, 0, 0, 0, 0 }, .n = .{ @intCast(keys), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
                try s.run(.mixed, line, .{ .p = .{ scores, m.layer(s, m.values, i), mixed, 0, 0, 0 }, .n = .{ @intCast(keys), lanes, share, @intCast(m.room), nn.number(d.operand), 0, 0, 0, 0, 0 } });
            } else {
                try sort(s, y, c, c.turns, key_heads, line, k, c.tokens, 0);
                try sort(s, y, c, 0, key_heads, line + key_heads * lanes, v, c.tokens, 0);
                try (nn.Attention{ .q = q, .k = k, .v = v, .heads = heads * c.lines, .share = heads / key_heads, .lanes = lanes, .queries = c.tokens, .keys = c.tokens, .causal = c.causal }).run(d, mixed);
            }
            // (the queries are done with)
            try s.narrow(mixed, q, rows * line);
            try layer.out.apply(s, q, rows, y);
            try s.add(x, y, rows * self.width);
            try nn.normed(d, x, rows, self.width, epsilon, layer.second, 0, h);
            var row: u64 = 0;
            while (row < rows) : (row += inner) {
                const some = @min(inner, rows - row);
                try layer.both.apply(s, h + row * self.width * kind, some, wide);
                try s.run(.gate, some * self.hidden, .{ .p = .{ wide, gated, 0, 0, 0, 0 }, .n = .{ @intCast(self.hidden), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
                try layer.down.apply(s, gated, some, y + row * self.width * 4);
            }
            try s.add(x, y, rows * self.width);
            // A long text's layer takes long enough to be asked in between.
            if (rows > 64) try d.breathe();
        }
        if (c.memory) |m| m.used += c.tokens;
    }
    /// Rows through the last norm, in the products' kind.
    pub fn finish(self: *const Stack, s: *const Sound, x: u64, rows: u64, out: u64) Error!void {
        return nn.normed(s.d, x, rows, self.width, epsilon, self.norm, 0, out);
    }

    fn sort(s: *const Sound, y: u64, c: Call, turns: u64, each: u64, first: u64, out: u64, room: u64, from: u64) Error!void {
        const all = each * c.lines;
        return s.run(.sorted, all * c.tokens * lanes, .{
            .p = .{ y, turns, out, 0, 0, 0 },
            .n = .{ lanes, @intCast(all), @intCast(first), all_heads, @intCast(c.tokens), nn.number(s.d.operand), @intCast(room), @intCast(from), @intCast(each), 0 },
        });
    }

    /// Memory `run` takes for so many rows, beside x, on the card.
    pub fn bytes(self: *const Stack, rows: u64, keys: u64, eight: bool) u64 {
        const line = heads * lanes;
        const inner: u64 = @min(rows, forward_rows);
        var n = rows * (self.width * 2 + @max(all_heads, self.width) * 4 + line * 6 + 2 * key_heads * lanes * 2);
        n += inner * self.hidden * 10 + heads * keys * 4 + rows * 4;
        if (eight) n += 2 * self.hidden * self.width * 2;
        return n + 12 * 256;
    }
};
