//! The files of Dasheng-AudioGen: GGUF, one of them with 1,309 names, and
//! the way of their numbers to the device.
//!
//! A matrix stays on the card as it lies in the file, in 8 bits, and is made
//! wider each time it is used: that takes little beside the products and saves
//! half the memory. The processor reads the file's own memory.
const std = @import("std");
const gen = @import("image_gen");
const gguf = @import("gguf");
const hand = @import("../voices/hand.sig");
const nn = gen.nn;
const weights = gen.weights;
const Type = gen.device.Type;
const Hand = hand.Hand;
const Filter = hand.Filter;
const bytesOf = gen.device.width;
const storedBytes = gen.device.storedBytes;
const wrong = weights.wrong;
pub const Error = hand.Error;
pub const Tensor = weights.Tensor;
pub const Name = weights.Name;

/// About 200 KB: keep it static.
pub const File = struct {
    pub const capacity = 1536;
    index: gguf.Index(capacity) = .{},
    bytes: []const u8 = "",

    fn readAt(context: *const anyopaque, offset: u64, to: []u8) bool {
        const self: *const File = @ptrCast(@alignCast(context));
        if (offset > self.bytes.len or to.len > self.bytes.len - offset) return false;
        @memcpy(to, self.bytes[@intCast(offset)..][0..to.len]);
        return true;
    }
    /// The bytes stay where they are as long as this is used.
    pub fn open(self: *File, bytes: []const u8) Error!void {
        self.bytes = bytes;
        gguf.parse(capacity, .{ .context = self, .size = bytes.len, .read_at = &readAt }, &self.index) catch |err| return wrong("the header: {t}", .{err});
    }
    /// `shape` with the longest run of numbers last, as in the model's code.
    pub fn tensor(self: *const File, name: []const u8, shape: []const u64) Error!Tensor {
        const t = self.index.find(name) orelse return wrong("{s} is not in the file", .{name});
        var values: u64 = 1;
        for (shape, 0..) |s, i| {
            const back = shape.len - 1 - i;
            if ((if (back < t.dimension_count) t.dimensions[back] else 1) != s) return wrong("{s} has the shape {any} (longest run first), wanted {any}", .{ name, t.dimensions[0..t.dimension_count], shape });
            values *= s;
        }
        for (shape.len..4) |i| if (i < t.dimension_count and t.dimensions[i] != 1) return wrong("{s} has more dimensions than {any}", .{ name, shape });
        const kind: Type = switch (t.ggml_type) {
            0 => .f32,
            1 => .f16,
            8 => .q8_0,
            14 => .q6_k,
            30 => .bf16,
            else => return wrong("{s} is of kind {d}, which is not known here", .{ name, t.ggml_type }),
        };
        const size = storedBytes(kind, values);
        if (t.byte_size != size or t.file_offset > self.bytes.len or size > self.bytes.len - t.file_offset) return wrong("{s} lies outside the file", .{name});
        return .{ .bytes = self.bytes[@intCast(t.file_offset)..][0..@intCast(size)], .kind = kind, .values = values };
    }
};

/// Some of a matrix's rows; `from` and `values` are whole rows.
pub fn piece(t: Tensor, from: u64, values: u64) Tensor {
    return .{ .bytes = t.bytes[@intCast(storedBytes(t.kind, from))..][0..@intCast(storedBytes(t.kind, values))], .kind = t.kind, .values = values };
}

/// A matrix [out][in] on the device in the kind it has there.
pub const Kept = struct {
    place: u64 = 0,
    kind: Type = .f32,
    out: u64 = 0,
    in: u64 = 0,
    /// 0: none.
    bias: u64 = 0,

    /// out[row][output], f32; x in the products' kind.
    pub fn apply(k: *const Kept, h: *const Hand, x: u64, rows: u64, out: u64) Error!void {
        try k.product(h, x, rows, out, 0);
        if (k.bias != 0) try h.s.bias(out, k.bias, rows, k.out);
    }
    /// Without the bias. `out_line` 0: no gaps.
    pub fn product(k: *const Kept, h: *const Hand, x: u64, rows: u64, out: u64, out_line: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const values = k.out * k.in;
        var w = k.place;
        if (k.kind != d.operand) {
            w = try d.take(values * bytesOf(d.operand));
            try d.run(.unpack, values, .{ .p = .{ k.place, w, 0, 0, 0, 0 }, .n = .{ nn.number(k.kind), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
        return d.multiply(.{ .rows = rows, .inner = k.in, .columns = k.out, .x = x, .w = w, .out = out, .out_line = out_line });
    }
};

/// Brings numbers to the device, or only counts the memory they take there.
pub const Loader = struct {
    h: *const Hand,
    file: *const File,
    /// For a card, also while only counting.
    on_card: bool,
    /// Nothing is read or sent.
    count: bool = false,
    /// Told after each matrix: how many of the file's values are there.
    context: ?*anyopaque = null,
    say: ?*const fn (*anyopaque, u64) error{Cancelled}!void = null,
    values: u64 = 0,

    /// Memory needed beside what stays while it is brought in.
    pub const room = 7 * 1280 * 1280 * 8 + (1 << 20);

    fn told(l: *Loader, t: *const Tensor) Error!void {
        l.values += t.values;
        if (l.say) |say| try say(l.context.?, l.values);
        gen.device.Pages.done(t.bytes);
    }
    /// A matrix as it is.
    pub fn hold(l: *Loader, t: Tensor, out: u64, in: u64) Error!Kept {
        const d = l.h.d;
        std.debug.assert(t.values == out * in);
        if (!l.on_card) return .{ .place = @intFromPtr(t.bytes.ptr), .kind = t.kind, .out = out, .in = in };
        const k: Kept = .{ .place = try d.take(t.bytes.len), .kind = t.kind, .out = out, .in = in };
        if (l.count) return k;
        try d.put(k.place, t.bytes);
        try l.told(&t);
        return k;
    }
    /// `prefix` and `name` make the tensor's name before ".weight".
    pub fn matrix(l: *Loader, prefix: []const u8, comptime name: []const u8, biased: bool, out: u64, in: u64) Error!Kept {
        var buf: Name = .{};
        var k = try l.hold(try l.file.tensor(try buf.of("{s}{s}.weight", .{ prefix, name }), &.{ out, in }), out, in);
        if (biased) k.bias = try l.vector(prefix, name ++ ".bias", &.{out});
        return k;
    }
    /// Numbers as f32.
    pub fn vector(l: *Loader, prefix: []const u8, comptime name: []const u8, shape: []const u64) Error!u64 {
        var buf: Name = .{};
        return l.floats(try l.file.tensor(try buf.of("{s}{s}", .{ prefix, name }), shape));
    }
    pub fn floats(l: *Loader, t: Tensor) Error!u64 {
        return if (l.count) l.h.d.take(t.values * 4) else nn.vector(l.h.d, t);
    }
    /// Shift and scale of a layer norm, one after the other.
    pub fn affine(l: *Loader, prefix: []const u8, comptime name: []const u8, wide: u64) Error!u64 {
        var buf: Name = .{};
        const to = try l.h.d.take(wide * 8);
        const shift = try l.file.tensor(try buf.of("{s}{s}.bias", .{ prefix, name }), &.{wide});
        const scale = try l.file.tensor(try buf.of("{s}{s}.weight", .{ prefix, name }), &.{wide});
        if (l.count) return to;
        var some: [1024]f32 = undefined;
        for ([_]Tensor{ shift, scale }, [_]u64{ to, to + wide * 4 }) |t, place| {
            var from: u64 = 0;
            while (from < wide) : (from += some.len) {
                const x = some[0..@intCast(@min(some.len, wide - from))];
                t.read(from, x);
                try l.h.s.send(place + from * 4, x);
            }
        }
        return to;
    }
    /// A convolution along time; the file has [out][in][place].
    pub fn filter(l: *Loader, prefix: []const u8, comptime name: []const u8, out: u64, in: u64, places: u64) Error!Filter {
        const d = l.h.d;
        const kind = l.h.kind();
        const n = out * in * places;
        var buf: Name = .{};
        const t = try l.file.tensor(try buf.of("{s}{s}.weight", .{ prefix, name }), &.{ out, in, places });
        const f: Filter = .{ .w = try d.take(n * bytesOf(kind)), .bias = try l.vector(prefix, name ++ ".bias", &.{out}), .in = in, .out = out, .places = places, .kind = kind };
        if (l.count) return f;
        const mark = d.used;
        defer d.used = mark;
        const raw = try d.take(t.bytes.len);
        try d.put(raw, t.bytes);
        try d.run(.filter, n, .{ .p = .{ raw, f.w, 0, 0, 0, 0 }, .n = .{ @intCast(in), @intCast(places), nn.number(t.kind), nn.number(kind), 0, 0, 0, 0, 0, 0 } });
        try d.breathe();
        try l.told(&t);
        return f;
    }
    /// A transposed convolution whose places are as many as its stride, as a
    /// product: output u * out + o of row r is the place r * stride + u. The
    /// file has [in][out][place].
    pub fn spread(l: *Loader, comptime name: []const u8, out: u64, in: u64, stride: u64) Error!Filter {
        const d = l.h.d;
        const kind = l.h.kind();
        const n = out * in * stride;
        const t = try l.file.tensor(name ++ ".weight", &.{ in, out, stride });
        const bias = try l.file.tensor(name ++ ".bias", &.{out});
        // (a bias for each output of the product)
        const f: Filter = .{ .w = try d.take(n * bytesOf(kind)), .bias = try d.take(stride * out * 4), .in = in, .out = stride * out, .kind = kind };
        if (l.count) return f;
        const mark = d.used;
        defer d.used = mark;
        const one = try nn.vector(d, bias);
        for (0..@intCast(stride)) |u| try l.h.s.copy(one, f.bias + u * out * 4, out);
        const raw = try d.take(t.bytes.len);
        try d.put(raw, t.bytes);
        // [in][place][out], then [place][out][in]
        const between = try d.take(n * bytesOf(kind));
        try d.run(.filter, n, .{ .p = .{ raw, between, 0, 0, 0, 0 }, .n = .{ @intCast(out), @intCast(stride), nn.number(t.kind), nn.number(kind), 0, 0, 0, 0, 0, 0 } });
        try d.run(.turned, n, .{ .p = .{ between, f.w, 0, 0, 0, 0 }, .n = .{ @intCast(in), @intCast(stride * out), @intCast(in), nn.number(kind), nn.number(kind), 0, 0, 0, 0, 0 } });
        try d.breathe();
        try l.told(&t);
        return f;
    }
};
