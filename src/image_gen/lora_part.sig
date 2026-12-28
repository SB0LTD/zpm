//! One matrix's change in a LoRA file, in all forms the usual trainers write:
//!
//!   LoRA   up . down
//!   LoHa   (a1 . b1) times (a2 . b2), number by number
//!   LoKr   the Kronecker product of two matrices, each whole or up . down
//!   DoRA   any of them, and then a length for each output or each input
//!
//! Names and mathematics as in LyCORIS (KohakuBlueleaf/LyCORIS, Apache-2.0:
//! modules/loha.py, modules/lokr.py, functional/general.py `weight_decompose`)
//! and in PEFT (huggingface/peft, Apache-2.0: tuners/loha, tuners/lokr,
//! tuners/lora/dora.py). A strength m makes a DoRA matrix of W' = W + m times
//! the change: W' (m (length / |W'| - 1) + 1), so that 0 leaves W alone.
//!
//! The same parts are read in two ways: laid out for kernels on the device
//! (`lay`, then nn.Matrix), and straight from the file for what is worked out
//! on the processor (`apply`, `into`).
const std = @import("std");
const safetensors = @import("safetensors");
const device = @import("device.sig");
const weights = @import("weights.sig");
const kernels = @import("kernels.sig");
const nn = @import("nn.sig");
const Facts = @import("lora_facts.sig").Facts;
const Tensor = weights.Tensor;
const Type = device.Type;

pub const max_rank = 512;
/// Of a matrix that is worked out on the processor.
pub const most_inputs = 5120;
/// Numbers of a Kronecker product's first matrix, which is the small one.
const most_small = 64 << 10;

pub const Error = nn.Error || error{
    /// No LoRA, or its parts fit no matrix of this model.
    NotForThis,
    /// A kind that is not worked out here.
    OtherKind,
    /// A part is missing, or holds numbers that are none.
    Damaged,
};

/// What a tensor of the file is.
pub const What = enum { down, up, alpha, a1, b1, a2, b2, w1, w1_a, w1_b, w2, w2_a, w2_b, scale, magnitude };
pub const Split = struct { stem: []const u8, what: What };
const ends = [_]struct { []const u8, What }{
    .{ ".lora_A.weight", .down },         .{ ".lora_B.weight", .up },
    .{ ".lora_A.default.weight", .down }, .{ ".lora_B.default.weight", .up },
    .{ ".lora_down.weight", .down },      .{ ".lora_up.weight", .up },
    .{ ".lora.down.weight", .down },      .{ ".lora.up.weight", .up },
    .{ ".alpha", .alpha },                .{ ".dora_scale", .scale },
    .{ ".hada_w1_a", .a1 },               .{ ".hada_w1_b", .b1 },
    .{ ".hada_w2_a", .a2 },               .{ ".hada_w2_b", .b2 },
    .{ ".lokr_w1", .w1 },                 .{ ".lokr_w1_a", .w1_a },
    .{ ".lokr_w1_b", .w1_b },             .{ ".lokr_w2", .w2 },
    .{ ".lokr_w2_a", .w2_a },             .{ ".lokr_w2_b", .w2_b },
    .{ ".lora_magnitude_vector", .magnitude }, .{ ".lora_magnitude_vector.weight", .magnitude },
    .{ ".lora_magnitude_vector.default.weight", .magnitude },
};
pub fn split(name: []const u8) ?Split {
    for (ends) |e| if (std.mem.endsWith(u8, name, e[0])) return .{ .stem = name[0 .. name.len - e[0].len], .what = e[1] };
    return null;
}
/// Whether a tensor `split` does not know belongs to a kind of change that is
/// not worked out here: those with a core for the window of a convolution
/// (Tucker), turned ones (OFT, BOFT), and plain differences.
pub fn strange(name: []const u8) bool {
    return for ([_][]const u8{ "lokr", "hada", "dora", "magnitude_vector", "oft_", ".diff", "lora_mid", "glora", ".a1.", ".b1." }) |x| {
        if (std.mem.indexOf(u8, name, x) != null) break true;
    } else false;
}

/// A matrix, whole or as up . down.
const Pair = struct {
    /// up[high][rank], or the matrix itself if there is no `down`.
    up: ?Tensor = null,
    /// down[rank][wide].
    down: ?Tensor = null,
    whole: bool = false,
    rank: u32 = 0,
    down_rank: u32 = 0,
    high: u64 = 0,
    wide: u64 = 0,

    fn there(p: *const Pair) bool {
        return p.up != null or p.down != null;
    }
    fn good(p: *const Pair) bool {
        if (p.up == null or p.rank == 0) return false;
        return if (p.whole) p.down == null else p.down != null and p.rank == p.down_rank;
    }
    fn setUp(p: *Pair, info: *const safetensors.TensorInfo, t: Tensor) Error!void {
        if (info.n_dims < 2) return error.OtherKind;
        const rank = info.size / info.shape[0];
        if (rank == 0 or rank > max_rank) return error.OtherKind;
        p.up = t;
        p.high = info.shape[0];
        p.rank = @intCast(rank);
    }
    fn setDown(p: *Pair, info: *const safetensors.TensorInfo, t: Tensor) Error!void {
        if (info.n_dims < 2) return error.OtherKind;
        const rank = info.shape[0];
        if (rank == 0 or rank > max_rank) return error.OtherKind;
        p.down = t;
        p.wide = info.size / rank;
        p.down_rank = @intCast(rank);
    }
    fn setWhole(p: *Pair, info: *const safetensors.TensorInfo, t: Tensor) Error!void {
        if (info.n_dims < 2 or info.size == 0) return error.OtherKind;
        p.up = t;
        p.whole = true;
        p.high = info.shape[0];
        p.wide = info.size / info.shape[0];
        p.rank = 1;
    }
    /// The numbers of a row from column `from` on.
    fn row(p: *const Pair, high: u64, from: u64, out: []f32) void {
        if (p.whole) return p.up.?.read(high * p.wide + from, out);
        @memset(out, 0);
        var some: [256]f32 = undefined;
        for (0..p.rank) |r| {
            var by: [1]f32 = undefined;
            p.up.?.read(high * p.rank + r, &by);
            var at: usize = 0;
            while (at < out.len) : (at += some.len) {
                const part = some[0..@min(some.len, out.len - at)];
                p.down.?.read(r * p.wide + from + at, part);
                for (out[at..][0..part.len], part) |*y, x| y.* += by[0] * x;
            }
        }
    }
    fn one(p: *const Pair, high: u64, wide: u64) f32 {
        var x: [1]f32 = undefined;
        p.row(high, wide, &x);
        return x[0];
    }
    fn sound(p: *const Pair) bool {
        for ([_]*const ?Tensor{ &p.up, &p.down }) |t| if (t.*) |*x| if (!numbersIn(x)) return false;
        return true;
    }
    /// The products read lines of a multiple of 16.
    fn line(p: *const Pair) u64 {
        return if (p.whole) p.wide else std.mem.alignForward(u64, p.rank, 16);
    }
};

fn numbersIn(t: *const Tensor) bool {
    var some: [256]f32 = undefined;
    var at: u64 = 0;
    while (at < t.values) : (at += some.len) {
        const part = some[0..@intCast(@min(some.len, t.values - at))];
        t.read(at, part);
        for (part) |x| if (!std.math.isFinite(x)) return false;
    }
    return true;
}

pub const Part = struct {
    form: nn.Form = .product,
    /// The change; the first factor of LoHa and LoKr.
    first: Pair = .{},
    second: Pair = .{},
    /// DoRA's lengths, one for each output, or one for each `each` inputs.
    lengths: ?Tensor = null,
    by: nn.Lengths = .none,
    each: u32 = 1,
    alpha: ?f32 = null,
    /// What the numbers are times, before the user's strength.
    scale: f32 = 1,
    /// `finish` found all of it.
    used: bool = false,
    /// Its name in the file, without the end.
    stem: []const u8 = "",

    /// A tensor of the file, for a matrix [outputs][inputs].
    pub fn take(p: *Part, at: Split, info: *const safetensors.TensorInfo, data: []const u8, outputs: u64, inputs: u64) Error!void {
        if (at.what == .alpha and info.dtype == .i64) {
            if (info.size != 1) return error.Damaged;
            p.alpha = @floatFromInt(std.mem.readInt(i64, data[0..8], .little));
            return;
        }
        const kind: Type = switch (info.dtype) {
            .f32 => .f32,
            .f16 => .f16,
            .bf16 => .bf16,
            else => return error.OtherKind,
        };
        if (@intFromPtr(data.ptr) % info.dtype.bytes() != 0) return error.Damaged;
        const t: Tensor = .{ .bytes = data, .kind = kind, .values = info.size };
        switch (at.what) {
            .alpha => {
                if (info.size != 1) return error.Damaged;
                var x: [1]f32 = undefined;
                t.read(0, &x);
                if (!std.math.isFinite(x[0])) return error.Damaged;
                p.alpha = x[0];
                return;
            },
            .scale, .magnitude => {
                // PEFT's are for the outputs whatever their shape; LyCORIS' shape says it.
                const out = at.what == .magnitude or info.n_dims == 0 or info.shape[0] != 1 or outputs == 1;
                if (out) {
                    if (info.size != outputs) return error.NotForThis;
                    p.by = .rows;
                } else {
                    if (info.size == 0 or inputs % info.size != 0) return error.NotForThis;
                    p.by = .columns;
                    p.each = @intCast(inputs / info.size);
                }
                p.lengths = t;
                return;
            },
            .down, .up => {},
            .a1, .b1, .a2, .b2 => p.form = .each,
            else => p.form = .kron,
        }
        p.stem = at.stem;
        switch (at.what) {
            .up, .a1, .w1_a => try p.first.setUp(info, t),
            .down, .b1, .w1_b => try p.first.setDown(info, t),
            .a2, .w2_a => try p.second.setUp(info, t),
            .b2, .w2_b => try p.second.setDown(info, t),
            .w1 => try p.first.setWhole(info, t),
            .w2 => try p.second.setWhole(info, t),
            .alpha, .scale, .magnitude => unreachable,
        }
        // Said at once, so that a file for another model is told from a broken one.
        const a = &p.first;
        const b = &p.second;
        if (p.form != .kron) for ([_]*const Pair{ a, b }) |x| {
            if ((x.up != null and x.high != outputs) or (x.down != null and x.wide != inputs)) return error.NotForThis;
        };
    }
    /// After all tensors: false if the file has nothing for this matrix.
    pub fn finish(p: *Part, facts: *const Facts, outputs: u64, inputs: u64) Error!bool {
        const a = &p.first;
        const b = &p.second;
        if (!a.there() and !b.there()) return if (p.lengths != null) error.Damaged else false;
        if (!a.good() or (p.form == .product) == b.there() or (p.form != .product and !b.good())) return error.Damaged;
        if (p.form == .kron and (a.high * b.high != outputs or a.wide * b.wide != inputs)) return error.NotForThis;
        if (p.form == .kron and a.high * a.wide > most_small) return error.OtherKind;
        if (!a.sound() or !b.sound()) return error.Damaged;
        if (p.lengths) |*x| if (!numbersIn(x)) return error.Damaged;
        // A Kronecker product's rank is that of the matrix that was taken apart.
        const rank: u32 = if (p.form != .kron) a.rank else if (!b.whole) b.rank else if (!a.whole) a.rank else 0;
        if (p.alpha) |x| {
            // Two whole matrices are as they are, whatever the file says.
            p.scale = if (rank == 0) 1 else x / f(rank);
        } else if (try facts.of(p.stem)) |x| {
            const over = if (rank != 0) f(rank) else facts.rank orelse 1;
            p.scale = x / if (facts.root) @sqrt(over) else over;
        }
        if (!std.math.isFinite(p.scale)) return error.Damaged;
        p.used = true;
        return true;
    }

    // ── On the device ───────────────────────────────────────────────────────

    const Plan = struct { added: nn.Added, bytes: u64 };
    /// Where everything goes in one piece of memory from 0 on.
    fn plan(p: *const Part, kind: Type, outputs: u64, inputs: u64, strength: f32) Plan {
        const wide = device.width(kind);
        const S = struct {
            at: u64 = 0,
            fn next(s: *@This(), bytes_: u64) u64 {
                defer s.at += std.mem.alignForward(u64, bytes_, 256);
                return s.at;
            }
        };
        var s: S = .{};
        var out: nn.Added = .{ .first = 0, .outputs = outputs, .form = p.form, .lengths = p.by, .each = p.each, .strength = strength };
        const a = &p.first;
        const b = &p.second;
        if (p.form == .kron) {
            out.small = s.next(a.high * a.wide * 4);
            out.high = b.high;
            out.wide = b.wide;
            out.times = strength * p.scale;
        } else {
            out.line = a.line();
            out.up = s.next(outputs * a.line() * wide);
            out.down = s.next(inputs * a.line() * wide);
        }
        if (p.form != .product) {
            out.up2 = s.next(b.high * b.line() * wide);
            if (!b.whole) {
                out.line2 = b.line();
                out.down2 = s.next(b.wide * b.line() * wide);
            }
        }
        if (p.by != .none) out.length = s.next(p.lengths.?.values * 4);
        return .{ .added = out, .bytes = s.at };
    }
    pub fn bytesOn(p: *const Part, kind: Type, outputs: u64, inputs: u64) u64 {
        return p.plan(kind, outputs, inputs, 1).bytes;
    }
    /// Gives `sink.put(offset, bytes)` all numbers as the kernels read them,
    /// and says where they are, counted from the piece's begin.
    pub fn lay(p: *const Part, pool: anytype, kind: Type, outputs: u64, inputs: u64, strength: f32, sink: anytype) Error!nn.Added {
        const to = p.plan(kind, outputs, inputs, strength).added;
        const a = &p.first;
        const b = &p.second;
        if (p.form == .kron) {
            const n: usize = @intCast(a.high * a.wide);
            const small = room.floats[0..n];
            for (0..@intCast(a.high)) |o| a.row(o, 0, small[o * @as(usize, @intCast(a.wide)) ..][0..@intCast(a.wide)]);
            for (small) |x| if (!std.math.isFinite(x)) return error.Damaged;
            try sink.put(to.small, std.mem.sliceAsBytes(small));
        } else {
            try lines(pool, kind, &a.up.?, outputs, a.rank, a.line(), false, strength * p.scale, to.up, sink);
            try lines(pool, kind, &a.down.?, inputs, a.rank, a.line(), true, 1, to.down, sink);
        }
        if (p.form != .product) {
            try lines(pool, kind, &b.up.?, b.high, if (b.whole) b.wide else b.rank, b.line(), false, 1, to.up2, sink);
            if (!b.whole) try lines(pool, kind, &b.down.?, b.wide, b.rank, b.line(), true, 1, to.down2, sink);
        }
        if (p.lengths) |*t| {
            var from: u64 = 0;
            while (from < t.values) : (from += room.floats.len) {
                const some = room.floats[0..@intCast(@min(room.floats.len, t.values - from))];
                t.read(from, some);
                try sink.put(to.length + from * 4, std.mem.sliceAsBytes(some));
            }
        }
        return to;
    }

    // ── On the processor ────────────────────────────────────────────────────

    /// Adds its change, times `by_`, to a row of the matrix.
    pub fn addRow(p: *const Part, by_: f32, output: u64, out: []f32) void {
        const by = by_ * p.scale;
        var x: [256]f32 = undefined;
        var y: [256]f32 = undefined;
        if (p.form == .kron) {
            const wide: usize = @intCast(p.second.wide);
            for (0..@intCast(p.first.wide)) |c| {
                const some = by * p.first.one(output / p.second.high, c);
                const to = out[c * wide ..][0..wide];
                var at: usize = 0;
                while (at < wide) : (at += x.len) {
                    const part = x[0..@min(x.len, wide - at)];
                    p.second.row(output % p.second.high, at, part);
                    for (to[at..][0..part.len], part) |*o, v| o.* += some * v;
                }
            }
            return;
        }
        var at: usize = 0;
        while (at < out.len) : (at += x.len) {
            const to = out[at..@min(out.len, at + x.len)];
            p.first.row(output, at, x[0..to.len]);
            if (p.form == .each) {
                p.second.row(output, at, y[0..to.len]);
                for (x[0..to.len], y[0..to.len]) |*v, w| v.* *= w;
            }
            for (to, x[0..to.len]) |*o, v| o.* += by * v;
        }
    }
    /// out += its change . in, times `by_`.
    pub fn addTo(p: *const Part, by_: f32, in: []const f32, out: []f32) void {
        const by = by_ * p.scale;
        const a = &p.first;
        const b = &p.second;
        var middle: [max_rank]f32 = undefined;
        switch (p.form) {
            .product => {
                const m = middle[0..a.rank];
                for (m, 0..) |*x, r| x.* = a.down.?.dot(r * in.len, in) * by;
                for (out, 0..) |*y, o| y.* += a.up.?.dot(o * m.len, m);
            },
            .kron => {
                // The second matrix meets each piece of `in` once.
                const wide: usize = @intCast(b.wide);
                const high: usize = @intCast(b.high);
                for (0..@intCast(a.wide)) |c| {
                    const piece = in[c * wide ..][0..wide];
                    const m = middle[0..b.rank];
                    if (!b.whole) for (m, 0..) |*x, r| {
                        x.* = b.down.?.dot(r * wide, piece);
                    };
                    for (0..high) |o| {
                        const v = by * if (b.whole) b.up.?.dot(o * wide, piece) else b.up.?.dot(o * m.len, m);
                        for (0..@intCast(a.high)) |k| out[k * high + o] += v * a.one(k, c);
                    }
                }
            },
            .each => {
                var line: [most_inputs]f32 = undefined;
                for (out, 0..) |*y, o| {
                    @memset(line[0..in.len], 0);
                    p.addRow(by_, o, line[0..in.len]);
                    var sum: f32 = 0;
                    for (line[0..in.len], in) |v, x| sum += v * x;
                    y.* += sum;
                }
            },
        }
    }
    fn lengthOf(p: *const Part, i: u64) f32 {
        var x: [1]f32 = undefined;
        p.lengths.?.read(i, &x);
        return x[0];
    }
    /// Adds it to a whole matrix in memory.
    pub fn into(p: *const Part, pool: anytype, strength: f32, matrix: []f32, inputs: usize) void {
        const Job = struct {
            p: *const Part,
            strength: f32,
            matrix: []f32,
            inputs: usize,
            const some = 16;
            pub fn run(j: *const @This(), n: usize) void {
                const outputs = j.matrix.len / j.inputs;
                for (n * some..@min(outputs, (n + 1) * some)) |o| {
                    const line = j.matrix[o * j.inputs ..][0..j.inputs];
                    j.p.addRow(j.strength, o, line);
                    if (j.p.by != .rows) continue;
                    const g = kernels.lengthened(squares(line), j.p.lengthOf(o), j.strength);
                    for (line) |*x| x.* *= g;
                }
            }
        };
        pool.each((matrix.len / inputs + Job.some - 1) / Job.some, &Job{ .p = p, .strength = strength, .matrix = matrix, .inputs = inputs });
        if (p.by != .columns) return;
        const each: usize = p.each;
        for (0..inputs / each) |c| {
            var sum: f32 = 0;
            var at = c * each;
            while (at < matrix.len) : (at += inputs) sum += squares(matrix[at..][0..each]);
            const g = kernels.lengthened(sum, p.lengthOf(c), strength);
            at = c * each;
            while (at < matrix.len) : (at += inputs) for (matrix[at..][0..each]) |*x| {
                x.* *= g;
            };
        }
    }
};

/// The change of one matrix out of a whole file, by its name there.
pub fn ofFile(bytes: []const u8, stem: []const u8, outputs: u64, inputs: u64) Error!Part {
    const S = struct {
        var storage: [1024]safetensors.TensorInfo = undefined;
    };
    const index = safetensors.Index.parse(bytes, &S.storage) catch return error.Damaged;
    var p: Part = .{};
    for (index.tensors) |*info| {
        const at = split(info.name) orelse continue;
        if (!std.mem.eql(u8, at.stem, stem)) continue;
        const t = index.view(info.name) orelse return error.Damaged;
        try p.take(at, info, t.data, outputs, inputs);
    }
    const none: Facts = .{};
    if (!try p.finish(&none, outputs, inputs)) return error.NotForThis;
    return p;
}

fn f(x: u32) f32 {
    return @floatFromInt(x);
}
fn squares(x: []const f32) f32 {
    var sum: f32 = 0;
    for (x) |v| sum += v * v;
    return sum;
}

/// One file's part for a matrix that is worked out on the processor.
pub const Use = struct {
    part: *const Part,
    strength: f32,
    /// For DoRA, from `gains`: a factor for each output or each input.
    gain: []const f32 = &.{},
};

/// The matrix as the file has it.
pub const Plain = struct {
    w: *const Tensor,
    pub fn onto(p: Plain, in: []const f32, out: []f32) void {
        for (out, 0..) |*y, o| y.* += p.w.dot(o * in.len, in);
    }
    pub fn row(p: Plain, output: u64, out: []f32) void {
        p.w.read(output * out.len, out);
    }
};

/// out = the changed matrix . in. The files change the matrix one after the
/// other.
pub fn apply(base: anytype, uses: []const Use, in: []const f32, out: []f32) void {
    const S = struct {
        /// `in` as it meets what was there before the files' factors.
        fn seen(rest: []const Use, x: []const f32, to: *[most_inputs]f32) []const f32 {
            const some = for (rest) |u| {
                if (u.part.by == .columns) break true;
            } else false;
            if (!some) return x;
            @memcpy(to[0..x.len], x);
            for (rest) |u| if (u.part.by == .columns) for (to[0..x.len], u.gain) |*y, g| {
                y.* *= g;
            };
            return to[0..x.len];
        }
    };
    var line: [most_inputs]f32 = undefined;
    @memset(out, 0);
    base.onto(S.seen(uses, in, &line), out);
    for (uses, 0..) |u, i| {
        u.part.addTo(u.strength, S.seen(uses[i..], in, &line), out);
        if (u.part.by == .rows) for (out, u.gain) |*y, g| {
            y.* *= g;
        };
    }
}

/// Numbers `gains` takes for these.
pub fn gainRoom(uses: []const Use, outputs: usize, inputs: usize) usize {
    var n: usize = 0;
    for (uses) |u| n += switch (u.part.by) {
        .none => 0,
        .rows => outputs,
        .columns => inputs,
    };
    return n;
}
/// Works out DoRA's factors for `apply`, in `memory` of `gainRoom`.
pub fn gains(pool: anytype, base: anytype, uses: []Use, outputs: usize, inputs: usize, memory: []f32) void {
    const Job = struct {
        base: @TypeOf(base),
        uses: []const Use,
        out: []f32,
        outputs: usize,
        inputs: usize,
        taken: *std.atomic.Value(bool),
        const some = 32;
        pub fn run(j: *const @This(), n: usize) void {
            var line: [most_inputs]f32 = undefined;
            var sums: [most_inputs]f32 = @splat(0);
            const x = line[0..j.inputs];
            const last = &j.uses[j.uses.len - 1];
            for (n * some..@min(j.outputs, (n + 1) * some)) |o| {
                j.base.row(o, x);
                for (j.uses, 1..) |*u, k| {
                    u.part.addRow(u.strength, o, x);
                    if (k == j.uses.len) break;
                    switch (u.part.by) {
                        .none => {},
                        .rows => for (x) |*v| {
                            v.* *= u.gain[o];
                        },
                        .columns => for (x, u.gain) |*v, g| {
                            v.* *= g;
                        },
                    }
                }
                if (last.part.by == .rows) {
                    j.out[o] = kernels.lengthened(squares(x), last.part.lengthOf(o), last.strength);
                } else for (sums[0..x.len], x) |*s, v| {
                    s.* += v * v;
                }
            }
            if (last.part.by == .rows) return;
            while (j.taken.swap(true, .acquire)) std.atomic.spinLoopHint();
            defer j.taken.store(false, .release);
            for (j.out, sums[0..x.len]) |*y, s| y.* += s;
        }
    };
    var at: usize = 0;
    for (uses, 1..) |*u, k| {
        if (u.part.by == .none) continue;
        const own = memory[at..][0..if (u.part.by == .rows) outputs else inputs];
        at += own.len;
        @memset(own, 0);
        var taken: std.atomic.Value(bool) = .init(false);
        pool.each((outputs + Job.some - 1) / Job.some, &Job{ .base = base, .uses = uses[0..k], .out = own, .outputs = outputs, .inputs = inputs, .taken = &taken });
        if (u.part.by == .columns) {
            const each: usize = u.part.each;
            for (0..inputs / each) |c| {
                const group = own[c * each ..][0..each];
                var sum: f32 = 0;
                for (group) |s| sum += s;
                @memset(group, kernels.lengthened(sum, u.part.lengthOf(c), u.strength));
            }
        }
        u.gain = own;
    }
}

/// Memory of the device from an address on, as a sink for `lay`.
pub const On = struct {
    d: *device.Device,
    at: u64,
    pub fn put(o: On, offset: u64, bytes: []const u8) device.Error!void {
        return o.d.put(o.at + offset, bytes);
    }
};
/// Main memory, for the same.
pub const Here = struct {
    to: []u8,
    pub fn put(o: Here, offset: u64, bytes: []const u8) device.Error!void {
        @memcpy(o.to[@intCast(offset)..][0..bytes.len], bytes);
    }
};

const room = struct {
    var staging: [16 << 20]u8 align(64) = undefined;
    const floats: *[most_small]f32 = @ptrCast(&small);
    var small: [most_small]f32 = undefined;
};

/// A matrix as `count` lines of `line` numbers: its rows of `rank` numbers, or
/// (`across`) its columns. What is behind them is zero.
fn lines(pool: anytype, kind: Type, t: *const Tensor, count: u64, rank: u64, line: u64, comptime across: bool, scale: f32, to: u64, sink: anytype) Error!void {
    const wide = device.width(kind);
    const Job = struct {
        t: *const Tensor,
        kind: u32,
        from: u64,
        count: u64,
        all: u64,
        rank: u64,
        line: u64,
        scale: f32,
        bad: *std.atomic.Value(bool),
        const each = 128;
        pub fn run(j: *const @This(), n: usize) void {
            for (n * each..@min(j.count, (n + 1) * each)) |k| {
                const i = j.from + k;
                for (0..@intCast(j.line)) |r| {
                    const x = if (r >= j.rank) 0 else kernels.value(@intFromEnum(j.t.kind), @intFromPtr(j.t.bytes.ptr), @intCast(if (across) r * j.all + i else i * j.rank + r));
                    if (!std.math.isFinite(x)) j.bad.store(true, .monotonic);
                    kernels.store(j.kind, @intFromPtr(&room.staging), @intCast(k * j.line + r), x * j.scale);
                }
            }
        }
    };
    const together = room.staging.len / (line * wide);
    if (together == 0) return error.OtherKind;
    var bad: std.atomic.Value(bool) = .init(false);
    var from: u64 = 0;
    while (from < count) : (from += together) {
        const some: usize = @min(together, count - from);
        pool.each(@intCast((some + Job.each - 1) / Job.each), &Job{ .t = t, .kind = @intFromEnum(kind), .from = from, .count = some, .all = count, .rank = rank, .line = line, .scale = scale, .bad = &bad });
        if (bad.load(.monotonic)) return error.Damaged;
        try sink.put(to + from * line * wide, room.staging[0..@intCast(some * line * wide)]);
    }
}

test "names of the parts" {
    const t = std.testing;
    const Case = struct { []const u8, []const u8, What };
    for ([_]Case{
        .{ "a.lora_B.weight", "a", .up },
        .{ "a.to_k.lokr_w1", "a.to_k", .w1 },
        .{ "lora_unet_x.lokr_w2_a", "lora_unet_x", .w2_a },
        .{ "x.hada_w2_b", "x", .b2 },
        .{ "x.dora_scale", "x", .scale },
        .{ "lora_unet_attn1.to_k.lora_magnitude_vector", "lora_unet_attn1.to_k", .magnitude },
    }) |c| {
        const got = split(c[0]).?;
        try t.expectEqualStrings(c[1], got.stem);
        try t.expectEqual(c[2], got.what);
    }
    for ([_][]const u8{ "a.lokr_t2", "a.hada_t1", "a.oft_blocks", "a.diff_b", "a.lora_mid.weight" }) |name| try t.expect(split(name) == null and strange(name));
    try t.expect(split("a.weight") == null and !strange("a.weight"));
}

/// Six outputs, 32 inputs (two of 16 for the Kronecker product).
const Sample = struct {
    const outputs = 6;
    const inputs = 32;
    var a1: [outputs * 2]f32 = undefined;
    var b1: [2 * inputs]f32 = undefined;
    var a2: [outputs * 3]f32 = undefined;
    var b2: [3 * inputs]f32 = undefined;
    var base: [outputs * inputs]f32 = undefined;
    var by_rows: [outputs]f32 = undefined;
    var by_columns: [inputs]f32 = undefined;

    fn fill() void {
        var n: u32 = 1;
        for ([_][]f32{ &a1, &b1, &a2, &b2, &base, &by_rows, &by_columns }) |list| for (list) |*x| {
            n = n *% 1103515245 +% 12345;
            x.* = @as(f32, @floatFromInt((n >> 16) & 1023)) / 512 - 1;
        };
        for ([_][]f32{ &by_rows, &by_columns }) |list| for (list) |*x| {
            x.* = 1 + @abs(x.*);
        };
    }
    fn info(shape: []const usize) safetensors.TensorInfo {
        var out: safetensors.TensorInfo = .{ .dtype = .f32, .n_dims = @intCast(shape.len), .size = 1 };
        for (shape, 0..) |s, i| {
            out.shape[i] = s;
            out.size *= s;
        }
        return out;
    }
    fn give(p: *Part, what: What, x: []const f32, shape: []const usize) !void {
        const i = info(shape);
        try p.take(.{ .stem = "x", .what = what }, &i, std.mem.sliceAsBytes(x[0..i.size]), outputs, inputs);
    }
    fn part(form: nn.Form, by: nn.Lengths) !Part {
        var p: Part = .{};
        switch (form) {
            .product => {
                try give(&p, .up, &a1, &.{ outputs, 2 });
                try give(&p, .down, &b1, &.{ 2, inputs });
            },
            .each => {
                try give(&p, .a1, &a1, &.{ outputs, 2 });
                try give(&p, .b1, &b1, &.{ 2, inputs });
                try give(&p, .a2, &a2, &.{ outputs, 3 });
                try give(&p, .b2, &b2, &.{ 3, inputs });
            },
            .kron => {
                try give(&p, .w1, &a1, &.{ 2, 2 });
                try give(&p, .w2_a, &a2, &.{ 3, 3 });
                try give(&p, .w2_b, &b2, &.{ 3, 16 });
            },
        }
        p.alpha = 1.5;
        switch (by) {
            .none => {},
            .rows => try give(&p, .scale, &by_rows, &.{ outputs, 1 }),
            .columns => try give(&p, .scale, &by_columns, &.{ 1, inputs }),
        }
        const none: Facts = .{};
        try std.testing.expect(try p.finish(&none, outputs, inputs));
        return p;
    }
    /// One number of the change by its definition.
    fn change(form: nn.Form, o: usize, i: usize) f32 {
        var x: f32 = 0;
        var y: f32 = 0;
        switch (form) {
            .product => for (0..2) |r| {
                x += a1[o * 2 + r] * b1[r * inputs + i] * 1.5 / 2.0;
            },
            .each => {
                for (0..2) |r| x += a1[o * 2 + r] * b1[r * inputs + i];
                for (0..3) |r| y += a2[o * 3 + r] * b2[r * inputs + i];
                x *= y * 1.5 / 2.0;
            },
            .kron => {
                for (0..3) |r| y += a2[(o % 3) * 3 + r] * b2[r * 16 + i % 16];
                x = a1[o / 3 * 2 + i / 16] * y * 1.5 / 3.0;
            },
        }
        return x;
    }
    const Wish = struct { nn.Form, nn.Lengths, f32 };
    fn wanted(uses: []const Wish, m: *[outputs * inputs]f32) void {
        m.* = base;
        for (uses) |u| {
            for (0..outputs) |o| for (0..inputs) |i| {
                m[o * inputs + i] += u[2] * change(u[0], o, i);
            };
            if (u[1] == .rows) for (0..outputs) |o| {
                const g = u[2] * (by_rows[o] / @sqrt(squares(m[o * inputs ..][0..inputs])) - 1) + 1;
                for (m[o * inputs ..][0..inputs]) |*x| x.* *= g;
            };
            if (u[1] == .columns) for (0..inputs) |i| {
                var sum: f32 = 0;
                for (0..outputs) |o| sum += m[o * inputs + i] * m[o * inputs + i];
                const g = u[2] * (by_columns[i] / @sqrt(sum) - 1) + 1;
                for (0..outputs) |o| m[o * inputs + i] *= g;
            };
        }
    }
};

test "all forms, on the device's way and on the processor's" {
    const Pool = @import("task_pool").Pool;
    const t = std.testing;
    const outputs = Sample.outputs;
    const inputs = Sample.inputs;
    var pool: Pool = .{};
    try pool.start(1);
    defer pool.stop();
    const S = struct {
        var memory: [4 << 20]u8 align(4096) = undefined;
        var want: [outputs * inputs]f32 = undefined;
        var whole: [outputs * inputs]f32 = undefined;
        var gain: [256]f32 = undefined;
        var parts: [2]Part = undefined;
    };
    Sample.fill();
    const cases = [_][2]Sample.Wish{
        .{ .{ .product, .none, 1 }, .{ .kron, .none, 0.5 } },
        .{ .{ .each, .none, 0.8 }, .{ .product, .rows, 1 } },
        .{ .{ .kron, .rows, 0.7 }, .{ .each, .columns, 0.6 } },
        .{ .{ .product, .columns, 1 }, .{ .kron, .rows, 0.3 } },
    };
    for (cases) |case| {
        Sample.wanted(&case, &S.want);
        for (case, &S.parts) |c, *p| p.* = try Sample.part(c[0], c[1]);

        var d: device.Device = .onProcessor(&pool, &S.memory);
        var added: [2]nn.Added = undefined;
        for (case, &S.parts, &added) |c, *p, *a| {
            const at = try d.take(p.bytesOn(.f32, outputs, inputs));
            a.* = (try p.lay(&pool, .f32, outputs, inputs, c[2], On{ .d = &d, .at = at })).moved(at);
        }
        const m: nn.Matrix = .{ .from = .{ .bytes = std.mem.sliceAsBytes(&Sample.base), .kind = .f32, .values = outputs * inputs }, .outputs = outputs, .inputs = inputs, .added = &added };
        const got = @as([*]const f32, @ptrFromInt(try m.unpack(&d)))[0 .. outputs * inputs];
        for (S.want, got) |x, y| try t.expectApproxEqAbs(x, y, 1e-4);

        // Whole, in memory.
        S.whole = Sample.base;
        for (case, &S.parts) |c, *p| p.into(&pool, c[2], &S.whole, inputs);
        for (S.want, S.whole) |x, y| try t.expectApproxEqAbs(x, y, 1e-4);

        // And only its product with one row.
        var uses: [2]Use = undefined;
        for (case, &S.parts, &uses) |c, *p, *u| u.* = .{ .part = p, .strength = c[2] };
        const plain: Plain = .{ .w = &m.from };
        gains(&pool, plain, &uses, outputs, inputs, S.gain[0..gainRoom(&uses, outputs, inputs)]);
        var in: [inputs]f32 = undefined;
        for (&in, 0..) |*x, i| x.* = @as(f32, @floatFromInt(i % 5)) - 2;
        var out: [outputs]f32 = undefined;
        apply(plain, &uses, &in, &out);
        for (out, 0..) |y, o| {
            var sum: f32 = 0;
            for (in, S.want[o * inputs ..][0..inputs]) |x, w| sum += x * w;
            try t.expectApproxEqAbs(sum, y, 1e-3);
        }
    }
}

test "parts that do not fit" {
    const t = std.testing;
    Sample.fill();
    const none: Facts = .{};
    // Half of it.
    var half: Part = .{};
    try Sample.give(&half, .a1, &Sample.a1, &.{ 6, 2 });
    try Sample.give(&half, .b1, &Sample.b1, &.{ 2, 32 });
    try t.expectError(error.Damaged, half.finish(&none, 6, 32));
    // For another matrix.
    var other: Part = .{};
    try t.expectError(error.NotForThis, Sample.give(&other, .down, &Sample.b1, &.{ 2, 16 }));
    var kron: Part = .{};
    try Sample.give(&kron, .w1, &Sample.a1, &.{ 2, 2 });
    try Sample.give(&kron, .w2, &Sample.b1, &.{ 2, 16 });
    try t.expectError(error.NotForThis, kron.finish(&none, 6, 32));
    // Two whole matrices: the alpha says nothing.
    var whole: Part = .{ .alpha = 100 };
    try Sample.give(&whole, .w1, &Sample.a1, &.{ 2, 2 });
    try Sample.give(&whole, .w2, &Sample.b2, &.{ 3, 16 });
    try t.expect(try whole.finish(&none, 6, 32));
    try t.expectEqual(@as(f32, 1), whole.scale);
    var nothing: Part = .{};
    try t.expect(!try nothing.finish(&none, 6, 32));
}
