//! What the text encoder and the picture transformer have in common: stored
//! matrices, attention and the gated feed-forward part.
const std = @import("std");
const device = @import("device.sig");
const weights = @import("weights.sig");
const Device = device.Device;
const Type = device.Type;
pub const Error = device.Error || weights.Error;

pub fn number(t: Type) u32 {
    return @intFromEnum(t);
}

/// What a file with changes adds to a matrix: up . down, on the device in
/// the products' kind, `line` numbers for each output or input.
pub const Added = struct {
    block: usize,
    matrix: usize,
    /// The matrix's outputs it changes.
    first: u64,
    outputs: u64,
    line: u64,
    up: u64,
    down: u64,
};
/// Numbers at a time when something is added.
const added_values = 1280 * 10240;
/// Memory for that, beside the matrix itself.
pub const added_room = 2 * added_values * 4 + 512;

/// A matrix [outputs][inputs] of a file, kept on the device or sent there
/// each time it is used.
pub const Matrix = struct {
    from: weights.Tensor = .{},
    /// Where the file has the outputs in three equal parts, the other two.
    rest: ?[2]weights.Tensor = null,
    outputs: u64 = 0,
    inputs: u64 = 0,
    /// 0: not on the device.
    place: u64 = 0,
    added: []const Added = &.{},
    /// Outputs of a larger matrix before those of this one, as `added` counts.
    above: u64 = 0,

    pub fn open(file: anytype, name: []const u8, outputs: u64, inputs: u64) Error!Matrix {
        return .{ .from = try file.tensor(name, &.{ outputs, inputs }), .outputs = outputs, .inputs = inputs };
    }
    /// The processor reads the file's own memory: nothing to keep.
    pub fn keep(self: *Matrix, d: *Device, place: u64) Error!void {
        if (d.card != null) {
            var at = place;
            for (0..3) |i| if (self.part(i)) |t| {
                try send(d, at, t);
                at += t.stored();
            };
        }
        self.place = place;
    }
    /// Its scales lie behind it.
    fn send(d: *Device, to: u64, t: *const weights.Tensor) Error!void {
        try d.put(to, t.bytes);
        if (t.scales.len != 0) try d.put(to + std.mem.alignForward(u64, t.bytes.len, 256), t.scales);
    }
    /// The tensors it is made of.
    fn part(self: *const Matrix, i: usize) ?*const weights.Tensor {
        if (i == 0) return &self.from;
        return if (self.rest) |*r| &r[i - 1] else null;
    }
    pub fn bytes(self: *const Matrix) u64 {
        var sum: u64 = 0;
        for (0..3) |i| if (self.part(i)) |t| {
            sum += t.stored();
        };
        return sum;
    }
    /// The most that is sent at a time when it does not stay on the device.
    pub fn mostSent(self: *const Matrix) u64 {
        return self.from.stored();
    }
    /// Looks for damage; see Tensor.check.
    pub fn check(self: *const Matrix, pool: anytype, name: []const u8) Error!void {
        for (0..3) |i| if (self.part(i)) |t| try t.check(pool, name);
    }
    /// The file's pages will be read, and will no longer be.
    pub fn soon(self: *const Matrix) void {
        for (0..3) |i| if (self.part(i)) |t| device.Pages.soon(t.bytes);
    }
    pub fn done(self: *const Matrix) void {
        for (0..3) |i| if (self.part(i)) |t| device.Pages.done(t.bytes);
    }
    /// As numbers the products read; memory is taken for them.
    pub fn unpack(self: *const Matrix, d: *Device) Error!u64 {
        const values = self.outputs * self.inputs;
        const to = try d.take(values * device.width(d.operand));
        try self.unpackTo(d, to);
        return to;
    }
    pub fn unpackTo(self: *const Matrix, d: *Device, to: u64) Error!void {
        if (self.rest) |rest| {
            const third = self.outputs / 3;
            const some = third * self.inputs * device.width(d.operand);
            var at = self.place;
            for ([_]weights.Tensor{ self.from, rest[0], rest[1] }, 0..) |t, i| {
                try (Matrix{ .from = t, .outputs = third, .inputs = self.inputs, .place = at, .added = self.added, .above = i * third }).unpackTo(d, to + i * some);
                if (at != 0) at += t.stored();
            }
            return;
        }
        const values = self.outputs * self.inputs;
        // As the products read it already.
        if (d.card != null and self.place == 0 and self.added.len == 0 and self.from.kind == d.operand) return d.put(to, self.from.bytes);
        const mark = d.used;
        defer d.used = mark;
        var raw = if (d.card == null) @intFromPtr(self.from.bytes.ptr) else self.place;
        if (raw == 0) {
            raw = try d.take(self.from.stored());
            try send(d, raw, &self.from);
        }
        const scales = if (self.from.scales.len == 0) 0 else if (d.card == null) @intFromPtr(self.from.scales.ptr) else raw + std.mem.alignForward(u64, self.from.bytes.len, 256);
        if (self.added.len != 0) return self.unpackAdded(d, raw, scales, to);
        try d.run(.unpack, values, .{ .p = .{ raw, to, scales, 0, 0, 0 }, .n = .{ number(self.from.kind), number(d.operand), @intCast(self.from.line), 0, 0, 0, 0, 0, 0, 0 } });
    }
    /// The sums are worked out in f32 and rounded once.
    fn unpackAdded(self: *const Matrix, d: *Device, raw: u64, scales: u64, to: u64) Error!void {
        const line = self.inputs;
        // Stored blocks are of 32 or 256 numbers, lines of a multiple of them.
        const added_rows: u64 = @max(1, @min(1280, added_values / line));
        const sum = try d.take(added_rows * line * 4);
        const more = try d.take(added_rows * line * 4);
        var row: u64 = 0;
        while (row < self.outputs) : (row += added_rows) {
            const end = @min(row + added_rows, self.outputs);
            const n = (end - row) * line;
            // A scale is for a row, or for the whole matrix.
            const scale = if (scales == 0) 0 else scales + row * line / self.from.line * 4;
            try d.run(.unpack, n, .{ .p = .{ raw + device.storedBytes(self.from.kind, row * line), sum, scale, 0, 0, 0 }, .n = .{ number(self.from.kind), number(.f32), @intCast(self.from.line), 0, 0, 0, 0, 0, 0, 0 } });
            for (self.added) |a| {
                const from = @max(self.above + row, a.first);
                const until = @min(self.above + end, a.first + a.outputs);
                if (from >= until) continue;
                const rows = until - from;
                try d.multiply(.{ .rows = rows, .inner = a.line, .columns = line, .x = a.up + (from - a.first) * a.line * device.width(d.operand), .w = a.down, .out = more });
                try d.run(.add, rows * line, .{ .p = .{ sum + (from - self.above - row) * line * 4, more, 0, 0, 0, 0 } });
            }
            try d.run(.convert, n, .{ .p = .{ sum, to + row * line * device.width(d.operand), 0, 0, 0, 0 }, .n = .{ number(.f32), number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
    }
    /// out = x . matrix, x in the products' kind.
    pub fn apply(self: *const Matrix, d: *Device, x: u64, rows: u64, out: u64, out_line: u64) Error!void {
        if (self.direct(d)) {
            const line = if (out_line == 0) self.outputs else out_line;
            const parts: u64 = if (self.rest == null) 1 else 3;
            const each = self.outputs / parts;
            for (0..@intCast(parts)) |i| {
                const t = self.part(i).?;
                try d.multiply(.{
                    .rows = rows,
                    .inner = self.inputs,
                    .columns = each,
                    .x = x,
                    .w = @intFromPtr(t.bytes.ptr),
                    .out = out + i * each * 4,
                    .out_line = line,
                    .stored = t.kind,
                    .scales = if (t.scales.len == 0) 0 else @intFromPtr(t.scales.ptr),
                    .scale_line = t.line,
                });
            }
            return;
        }
        const mark = d.used;
        defer d.used = mark;
        const w = try self.unpack(d);
        try d.multiply(.{ .rows = rows, .inner = self.inputs, .columns = self.outputs, .x = x, .w = w, .out = out, .out_line = out_line });
    }
    /// Whether it is multiplied as the file has it.
    pub fn direct(self: *const Matrix, d: *const Device) bool {
        return d.card == null and d.stored and self.added.len == 0;
    }
    /// For several products: unfolded once, where it has to be.
    pub fn ready(self: *const Matrix, d: *Device) Error!Ready {
        return .{ .matrix = self, .at = if (self.direct(d)) 0 else try self.unpack(d) };
    }
};
pub const Ready = struct {
    matrix: *const Matrix,
    /// 0: it is not unfolded.
    at: u64,

    /// out = x . matrix, x in the products' kind.
    pub fn times(r: Ready, d: *Device, x: u64, rows: u64, out: u64) Error!void {
        if (r.at == 0) return r.matrix.apply(d, x, rows, out, 0);
        try d.multiply(.{ .rows = rows, .inner = r.matrix.inputs, .columns = r.matrix.outputs, .x = x, .w = r.at, .out = out });
    }
};

/// A row of a file as f32 on the device.
pub fn vector(d: *Device, t: weights.Tensor) Error!u64 {
    const to = try d.take(t.values * 4);
    var some: [1024]f32 = undefined;
    var at: u64 = 0;
    while (at < t.values) : (at += some.len) {
        const part = some[0..@intCast(@min(some.len, t.values - at))];
        t.read(at, part);
        try d.put(to + at * 4, std.mem.sliceAsBytes(part));
    }
    return to;
}

/// Factor and shift for each channel of a picture x[high][wide][deep], from
/// the numbers of its group of 32: two f32 each, for kernels.around and
/// normed. What stands at `x` is `by` times the picture.
pub fn groupNorm(d: *Device, x: u64, size: [3]u64, kind: Type, by: f32, epsilon: f64, gain: weights.Tensor, offset: weights.Tensor) Error!u64 {
    const groups = 32;
    const most = 2560;
    const part_lines = 256;
    const high, const wide, const deep_ = size;
    const deep: usize = @intCast(deep_);
    std.debug.assert(deep <= most and deep % groups == 0);
    const to = try d.take(deep * 8);
    const mark = d.used;
    defer d.used = mark;
    var sums: [groups][2]f64 = @splat(.{ 0, 0 });
    var lines: [part_lines][groups][2]f32 = undefined;
    const out = try d.take(@sizeOf(@TypeOf(lines)));
    var line: u64 = 0;
    while (line < high) : (line += part_lines) {
        const some: usize = @intCast(@min(@as(u64, part_lines), high - line));
        try d.run(.group_sums, some * groups, .{ .p = .{ x, out, 0, 0, 0, 0 }, .n = .{ @intCast(wide), @intCast(deep), groups, number(kind), @intCast(line), 0, 0, 0, 0, 0 } });
        try d.get(std.mem.sliceAsBytes(lines[0..some]), out);
        for (lines[0..some]) |*l| for (&sums, l) |*s, v| {
            s[0] += v[0];
            s[1] += v[1];
        };
    }
    var g: [most]f32 = undefined;
    var o: [most]f32 = undefined;
    var both: [most][2]f32 = undefined;
    gain.read(0, g[0..deep]);
    offset.read(0, o[0..deep]);
    const each = deep / groups;
    const n: f64 = @floatFromInt(high * wide * each);
    for (0..deep) |c| {
        const s = sums[c / each];
        const mean = s[0] / n;
        const factor = @as(f64, g[c]) / @sqrt(@max(0, s[1] / n - mean * mean) + epsilon * @as(f64, by) * by);
        both[c] = .{ @floatCast(factor), @floatCast(@as(f64, o[c]) - mean * factor) };
    }
    try d.put(to, std.mem.sliceAsBytes(both[0..deep]));
    return to;
}

/// RMS norm with a gain, and a scale if there is one: x[rows][width] f32 to
/// the products' kind.
pub fn normed(d: *Device, x: u64, rows: u64, width: u64, epsilon: f32, gain: u64, scale: u64, out: u64) Error!void {
    const mark = d.used;
    defer d.used = mark;
    const rms = try d.take(rows * 4);
    try d.run(.row_rms, rows, .{ .p = .{ x, rms, 0, 0, 0, 0 }, .n = .{ @intCast(width), 1, @intCast(width), 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
    try d.run(.scaled, rows * width, .{ .p = .{ x, rms, gain, scale, out, 0 }, .n = .{ @intCast(width), number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
}

/// x += normed y (times a gate).
pub fn addNormed(d: *Device, x: u64, y: u64, rows: u64, width: u64, epsilon: f32, gain: u64, gate: u64) Error!void {
    const mark = d.used;
    defer d.used = mark;
    const rms = try d.take(rows * 4);
    try d.run(.row_rms, rows, .{ .p = .{ y, rms, 0, 0, 0, 0 }, .n = .{ @intCast(width), 1, @intCast(width), 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
    try d.run(.add_scaled, rows * width, .{ .p = .{ x, y, rms, gain, gate, 0 }, .n = .{ @intCast(width), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
}

/// Attention's second half, over keys and queries that are normed, turned
/// and sorted: [head][token][lanes] in the products' kind.
pub const Attention = struct {
    q: u64,
    k: u64,
    v: u64,
    heads: u64,
    /// Query heads that share a head of keys and values.
    share: u64 = 1,
    lanes: u64,
    queries: u64,
    keys: u64,
    causal: bool = false,
    /// Memory for scores at a time, on the processor.
    room: u64 = 256 << 20,

    /// out[query][heads * lanes], f32.
    pub fn run(a: Attention, d: *Device, out: u64) Error!void {
        const kind = device.width(d.operand);
        const line = a.heads * a.lanes;
        if (d.card != null) return d.attend(.{
            .p = .{ a.q, a.k, a.v, out, 0, 0 },
            .n = .{ @intCast(a.queries), @intCast(a.keys), @intCast(a.lanes), @intCast(a.heads), @intCast(a.share), @intCast(line), @intFromBool(a.causal), 0, 0, 0 },
            .f = .{ 1 / @sqrt(@as(f32, @floatFromInt(a.lanes))), 0 },
        }, d.operand);
        // Whole heads together while they fit, otherwise a part of the queries of one.
        const head_bytes = a.keys * a.queries * 4;
        const together = std.math.clamp(a.room / head_bytes, 1, a.heads);
        const some = if (head_bytes <= a.room) a.queries else std.math.clamp(a.room / (a.keys * 4), 1, a.queries);
        std.debug.assert(!a.causal or some == a.queries);
        const mark = d.used;
        defer d.used = mark;
        const scores = try d.take(together * a.keys * some * 4);
        const shares = try d.take(together * a.keys * some * kind);
        var head: u64 = 0;
        while (head < a.heads) : (head += together) {
            const heads = @min(together, a.heads - head);
            var first: u64 = 0;
            while (first < a.queries) : (first += some) {
                const queries = @min(some, a.queries - first);
                const size = a.keys * queries;
                for (0..heads) |h| {
                    const own = head + h;
                    try d.multiply(.{
                        .rows = a.keys,
                        .inner = a.lanes,
                        .columns = queries,
                        .x = a.k + own / a.share * a.keys * a.lanes * kind,
                        .w = a.q + (own * a.queries + first) * a.lanes * kind,
                        .out = scores + h * size * 4,
                    });
                }
                try d.run(.softmax, heads * queries, .{
                    .p = .{ scores, shares, 0, 0, 0, 0 },
                    .n = .{ @intCast(a.keys), @intCast(queries), number(d.operand), @intFromBool(a.causal), 0, 0, 0, 0, 0, 0 },
                    .f = .{ 1 / @sqrt(@as(f32, @floatFromInt(a.lanes))), 0 },
                });
                for (0..heads) |h| {
                    const own = head + h;
                    try d.multiplyDown(.{
                        .rows = queries,
                        .inner = a.keys,
                        .columns = a.lanes,
                        .x = shares + h * size * kind,
                        .w = a.v + own / a.share * a.keys * a.lanes * kind,
                        .out = out + (first * line + own * a.lanes) * 4,
                        .out_line = line,
                    });
                }
            }
        }
    }
};

/// down(silu(gate(x)) * up(x)), x in the products' kind. Matrices are ready.
pub fn feedForward(d: *Device, x: u64, rows: u64, hidden: u64, gate: Ready, up: Ready, down: Ready, out: u64) Error!void {
    const mark = d.used;
    defer d.used = mark;
    const a = try d.take(rows * hidden * 4);
    const b = try d.take(rows * hidden * 4);
    const both = try d.take(rows * hidden * device.width(d.operand));
    try gate.times(d, x, rows, a);
    try up.times(d, x, rows, b);
    try d.run(.gated, rows * hidden, .{ .p = .{ a, b, both, 0, 0, 0 }, .n = .{ number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    try down.times(d, both, rows, out);
}

/// Room feedForward needs for a row, its input and output included.
pub fn forwardBytes(d: *const Device, width: u64, hidden: u64) u64 {
    const kind = device.width(d.operand);
    return hidden * (8 + kind) + width * (4 + kind);
}
