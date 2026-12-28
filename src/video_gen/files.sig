//! The model's files in memory: matrices by name, and what a file with
//! changes (a LoRA) does to them.
//!
//! src/core/gguf.sig stops at four dimensions; the picture end of Wan has
//! five. So this has a reader of its own for the list of tensors.
const std = @import("std");
const gen = @import("image_gen");
const safetensors = @import("safetensors");
const device = gen.device;
const weights = gen.weights;
const kernels = gen.kernels;
const nn = gen.nn;
const Device = device.Device;
const Tensor = weights.Tensor;

pub const Error = nn.Error;
const wrong = weights.wrong;

/// The clip model that also hears has some 2,200.
pub const max_tensors = 2600;

pub const Gguf = struct {
    const Entry = struct {
        name: []const u8,
        /// Longest run last, as in the model's code.
        shape: [5]u64,
        dimensions: u8,
        kind: u32,
        offset: u64,
    };
    bytes: []const u8 = "",
    list: [max_tensors]Entry = undefined,
    count: usize = 0,
    data: usize = 0,

    const Reader = struct {
        bytes: []const u8,
        at: usize = 0,

        fn some(r: *Reader, n: u64) Error![]const u8 {
            if (n > r.bytes.len - r.at) return wrong("the header ends too early", .{});
            defer r.at += @intCast(n);
            return r.bytes[r.at..][0..@intCast(n)];
        }
        fn int(r: *Reader, comptime T: type) Error!T {
            return std.mem.readInt(T, (try r.some(@sizeOf(T)))[0..@sizeOf(T)], .little);
        }
        fn text(r: *Reader) Error![]const u8 {
            return r.some(try r.int(u64));
        }
        /// One value of the file's own notes; the number, if it is one.
        fn value(r: *Reader, kind: u32, deep: u8) Error!u64 {
            switch (kind) {
                0, 1, 7 => return try r.int(u8),
                2, 3 => return try r.int(u16),
                4, 5, 6 => return try r.int(u32),
                10, 11, 12 => return try r.int(u64),
                8 => _ = try r.text(),
                9 => {
                    if (deep == 4) return wrong("the header is nested too deep", .{});
                    const of = try r.int(u32);
                    const n = try r.int(u64);
                    if (n > r.bytes.len) return wrong("the header names an impossible list", .{});
                    for (0..@intCast(n)) |_| _ = try r.value(of, deep + 1);
                },
                else => return wrong("the header has a value of kind {d}", .{kind}),
            }
            return 0;
        }
    };

    /// The bytes stay where they are as long as this is used.
    pub fn open(self: *Gguf, bytes: []const u8) Error!void {
        self.bytes = bytes;
        self.count = 0;
        var r: Reader = .{ .bytes = bytes };
        if (!std.mem.eql(u8, try r.some(4), "GGUF")) return wrong("this is no GGUF file", .{});
        const version = try r.int(u32);
        if (version != 2 and version != 3) return wrong("GGUF version {d} is not known here", .{version});
        const tensors = try r.int(u64);
        const notes = try r.int(u64);
        if (tensors > max_tensors) return wrong("the file has {d} tensors", .{tensors});
        var alignment: u64 = 32;
        if (notes > 4096) return wrong("the header names an impossible list", .{});
        for (0..@intCast(notes)) |_| {
            const key = try r.text();
            const v = try r.value(try r.int(u32), 0);
            if (std.mem.eql(u8, key, "general.alignment")) alignment = v;
        }
        if (!std.math.isPowerOfTwo(alignment) or alignment > 1 << 20) return wrong("the header has an impossible alignment", .{});
        for (self.list[0..@intCast(tensors)]) |*e| {
            e.name = try r.text();
            const n = try r.int(u32);
            if (n == 0 or n > 5) return wrong("{s} has {d} dimensions", .{ e.name[0..@min(e.name.len, 64)], n });
            e.dimensions = @intCast(n);
            for (0..n) |i| e.shape[n - 1 - i] = try r.int(u64);
            e.kind = try r.int(u32);
            e.offset = try r.int(u64);
        }
        self.data = std.mem.alignForward(usize, r.at, @intCast(alignment));
        self.count = @intCast(tensors);
    }
    /// The tensors of a safetensors file under other names: `renamed` writes a
    /// name to the room it gets and gives it back, or null for a tensor that
    /// nobody wants. `room` holds the names as long as this is used.
    pub fn openOther(self: *Gguf, index: *const safetensors.Index, room: []u8, comptime renamed: fn ([]const u8, []u8) ?[]const u8) Error!void {
        self.count = 0;
        self.bytes = index.file.base[0..index.file.file_size];
        self.data = index.file.data_offset;
        var used: usize = 0;
        for (index.tensors) |*t| {
            const name = renamed(t.name, room[used..]) orelse continue;
            used += name.len;
            if (self.count == self.list.len) return wrong("the file has too many tensors", .{});
            if (t.n_dims == 0 or t.n_dims > 5) return wrong("{s} has {d} dimensions", .{ name, t.n_dims });
            const e = &self.list[self.count];
            e.* = .{ .name = name, .shape = @splat(1), .dimensions = t.n_dims, .offset = t.offset, .kind = switch (t.dtype) {
                .f32 => 0,
                .f16 => 1,
                .bf16 => 30,
                else => return wrong("{s} is of kind {t}, which is not known here", .{ name, t.dtype }),
            } };
            for (t.shape[0..t.n_dims], e.shape[0..t.n_dims]) |n, *to| to.* = n;
            if (@intFromPtr(self.bytes.ptr + self.data + t.offset) % t.dtype.bytes() != 0) return wrong("{s} does not lie on a whole number", .{name});
            self.count += 1;
        }
    }
    /// Some builds put something of their own before every name, such as
    /// "net.": it is what stands before `known` there, and goes away.
    pub fn bare(self: *Gguf, known: []const u8) void {
        if (self.find(known) != null) return;
        const before = for (self.list[0..self.count]) |*e| {
            if (!std.mem.endsWith(u8, e.name, known)) continue;
            const front = e.name[0 .. e.name.len - known.len];
            if (front[front.len - 1] == '.') break front;
        } else return;
        for (self.list[0..self.count]) |*e| if (std.mem.startsWith(u8, e.name, before)) {
            e.name = e.name[before.len..];
        };
    }
    fn find(self: *const Gguf, name: []const u8) ?*const Entry {
        for (self.list[0..self.count]) |*e| if (std.mem.eql(u8, e.name, name)) return e;
        return null;
    }
    fn at(self: *const Gguf, e: *const Entry) Error!Tensor {
        var values: u64 = 1;
        for (e.shape[0..e.dimensions]) |s| values = std.math.mul(u64, values, s) catch return wrong("{s} is of an impossible size", .{e.name});
        const kind: device.Type = switch (e.kind) {
            0 => .f32,
            1 => .f16,
            8 => .q8_0,
            14 => .q6_k,
            30 => .bf16,
            else => return wrong("{s} is of kind {d}, which is not known here", .{ e.name, e.kind }),
        };
        const line = e.shape[e.dimensions - 1];
        if (values > 1 << 40 or (kind == .q8_0 and line % 32 != 0) or (kind == .q6_k and line % 256 != 0)) return wrong("{s} is of an impossible size", .{e.name});
        const bytes = device.storedBytes(kind, values);
        if (self.data > self.bytes.len or e.offset > self.bytes.len - self.data or bytes > self.bytes.len - self.data - e.offset or e.offset % 2 != 0) return wrong("{s} lies outside the file", .{e.name});
        return .{ .bytes = self.bytes[@intCast(self.data + e.offset)..][0..@intCast(bytes)], .kind = kind, .values = values };
    }
    /// How long each dimension is.
    pub fn shape(self: *const Gguf, name: []const u8) Error![]const u64 {
        const e = self.find(name) orelse return wrong("{s} is not in the file", .{name});
        return e.shape[0..e.dimensions];
    }
    pub fn has(self: *const Gguf, name: []const u8) bool {
        return self.find(name) != null;
    }
    pub fn tensor(self: *const Gguf, name: []const u8, want: []const u64) Error!Tensor {
        const e = self.find(name) orelse return wrong("{s} is not in the file", .{name});
        // Ones in front do not count: writers leave them out.
        const got = stripped(e.shape[0..e.dimensions]);
        if (!std.mem.eql(u64, got, stripped(want))) return wrong("{s} has the shape {any}, wanted {any}", .{ name, got, want });
        return self.at(e);
    }
    /// Looks through all matrices for damage; see Tensor.check.
    pub fn check(self: *const Gguf, pool: anytype) Error!void {
        for (self.list[0..self.count]) |*e| {
            const t = try self.at(e);
            try t.check(pool, e.name);
            device.Pages.done(t.bytes);
        }
    }
};
fn stripped(s: []const u64) []const u64 {
    var from: usize = 0;
    while (from + 1 < s.len and s[from] == 1) from += 1;
    return s[from..];
}

/// A safetensors file with changes to a model. Its tensors are named as the
/// model's: `.lora_down.weight` and `.lora_up.weight` for a matrix, `.diff`
/// for a row of factors, `.diff_b` for a row that is added.
pub const Changes = struct {
    storage: [max_tensors]safetensors.TensorInfo = undefined,
    index: safetensors.Index = undefined,
    used: usize = 0,

    const prefix = "diffusion_model.";

    pub fn open(self: *Changes, bytes: []const u8) Error!void {
        self.used = 0;
        self.index = safetensors.Index.parse(bytes, &self.storage) catch |err| return wrong("the header: {t}", .{err});
    }
    /// What is said about `name` with this end; null: nothing.
    fn get(self: *Changes, name: []const u8, comptime end: []const u8, shape: []const u64) Error!?Tensor {
        var full: weights.Name = .{};
        const own = try full.of(prefix ++ "{s}" ++ end, .{name});
        const t = self.index.view(own) orelse return null;
        if (t.info.n_dims != shape.len or @intFromPtr(t.data.ptr) % t.info.dtype.bytes() != 0) return wrong("{s} has {d} dimensions, wanted {any}", .{ own, t.info.n_dims, shape });
        var values: u64 = 1;
        // 0: any length.
        for (shape, t.info.shape[0..shape.len]) |want, got| {
            if (want != 0 and want != got) return wrong("{s} has the shape {any}, wanted {any}", .{ own, t.info.shape[0..shape.len], shape });
            values *= got;
        }
        self.used += 1;
        return .{ .bytes = t.data, .values = values, .kind = switch (t.info.dtype) {
            .f32 => .f32,
            .f16 => .f16,
            .bf16 => .bf16,
            else => return wrong("{s} is of kind {t}, which is not known here", .{ own, t.info.dtype }),
        } };
    }
    pub fn count(self: *const Changes) usize {
        return self.index.tensors.len;
    }
    /// Looks through all numbers for damage; see Tensor.check.
    pub fn check(self: *Changes, pool: anytype) Error!void {
        for (self.index.tensors) |*t| {
            const v = self.index.view(t.name) orelse continue;
            const one: Tensor = .{ .bytes = v.data, .values = t.size, .kind = switch (t.dtype) {
                .f32 => .f32,
                .f16 => .f16,
                .bf16 => .bf16,
                else => return wrong("{s} is of kind {t}, which is not known here", .{ t.name, t.dtype }),
            } };
            try one.check(pool, t.name);
        }
    }
};

/// The longest row of numbers that is not a matrix.
pub const max_row = 6 * 5120;

/// A row of the file with its change, as f32.
pub fn row(file: *const Gguf, changes: ?*Changes, name: []const u8, comptime is_bias: bool, out: []f32) Error!void {
    var full: weights.Name = .{};
    const own = try full.of(if (is_bias) "{s}.bias" else "{s}.weight", .{name});
    (try file.tensor(own, &.{out.len})).read(0, out);
    const c = changes orelse return;
    const by = try c.get(name, if (is_bias) ".diff_b" else ".diff", &.{out.len}) orelse return;
    var some: [1024]f32 = undefined;
    var from: usize = 0;
    while (from < out.len) : (from += some.len) {
        const part = some[0..@min(some.len, out.len - from)];
        by.read(from, part);
        for (out[from..][0..part.len], part) |*x, d| x.* += d;
    }
}
/// The same on the device.
pub fn rowOn(d: *Device, file: *const Gguf, changes: ?*Changes, name: []const u8, comptime is_bias: bool, len: usize) Error!u64 {
    const S = struct {
        var room: [max_row]f32 = undefined;
    };
    if (len > S.room.len) return wrong("{s} is longer than any known model's", .{name});
    try row(file, changes, name, is_bias, S.room[0..len]);
    const to = try d.take(len * 4);
    try d.put(to, std.mem.sliceAsBytes(S.room[0..len]));
    return to;
}

/// What one of the user's files (lora.sig) makes of a matrix: its numbers in
/// main memory as the products read them, with their places counted from 0, and
/// the same as the file has it, for what this processor works out.
pub const More = struct {
    added: nn.Added,
    bytes: []const u8,
    use: gen.lora_part.Use,
};
pub const max_more = 8;

/// A matrix with a row that is added to its result, and what a file with
/// changes adds to it. The changes stay in the file, too: they are sent
/// along each time, which is little beside the matrix.
pub const Dense = struct {
    matrix: nn.Matrix = .{},
    /// On the device; 0: none.
    bias: u64 = 0,
    down: ?Tensor = null,
    up: ?Tensor = null,
    rank: u64 = 0,
    more: []const More = &.{},

    pub fn open(file: *const Gguf, changes: ?*Changes, name: []const u8, outputs: u64, inputs: u64) Error!Dense {
        var full: weights.Name = .{};
        var self: Dense = .{ .matrix = .{ .from = try file.tensor(try full.of("{s}.weight", .{name}), &.{ outputs, inputs }), .outputs = outputs, .inputs = inputs } };
        const c = changes orelse return self;
        self.down = try c.get(name, ".lora_down.weight", &.{ 0, inputs });
        self.up = try c.get(name, ".lora_up.weight", &.{ outputs, 0 });
        if ((self.down == null) != (self.up == null)) return wrong("half of the change to {s} is missing", .{name});
        if (self.down) |t| {
            self.rank = t.values / inputs;
            if (self.up.?.values != self.rank * outputs or self.rank == 0 or self.rank > 512) return wrong("the two halves of the change to {s} do not fit", .{name});
        }
        return self;
    }

    /// Room for `unpack` beside the matrix itself.
    pub fn extra(self: *const Dense, d: *const Device) u64 {
        const file = if (self.matrix.place == 0) std.mem.alignForward(u64, self.matrix.from.bytes.len, 256) else 0;
        if (self.down == null and self.more.len == 0) return file;
        const m = &self.matrix;
        var parts: u64 = 0;
        for (self.more) |x| parts += x.bytes.len + 256 + nn.addedMore(&.{x.added}, m.inputs);
        if (self.down != null) parts += (m.outputs + m.inputs) * (self.rank + 16) * 2 * device.width(d.operand);
        return file + parts + 2 * 1280 * m.inputs * 4 + 4096;
    }

    /// As numbers the products read, in memory that is taken for them.
    pub fn unpack(self: *const Dense, d: *Device) Error!u64 {
        const to = try d.take(self.matrix.outputs * self.matrix.inputs * device.width(d.operand));
        try self.unpackTo(d, to);
        return to;
    }
    pub fn unpackTo(self: *const Dense, d: *Device, to: u64) Error!void {
        const m = &self.matrix;
        const mark = d.used;
        defer d.used = mark;
        var changed = m.*;
        var added: [1 + max_more]nn.Added = undefined;
        var n: usize = 0;
        if (self.down) |down| {
            const line = std.mem.alignForward(u64, self.rank, 16);
            const a = try sent(d, &down, self.rank, m.inputs, line, true);
            const b = try sent(d, &self.up.?, m.outputs, self.rank, line, false);
            added[0] = .{ .block = 0, .matrix = 0, .first = 0, .outputs = m.outputs, .line = line, .up = b, .down = a };
            n = 1;
        }
        for (self.more) |x| {
            const at = try d.take(x.bytes.len);
            try d.put(at, x.bytes);
            added[n] = x.added.moved(at);
            n += 1;
        }
        changed.added = added[0..n];
        try changed.unpackTo(d, to);
    }
    /// A matrix of the file in the products' kind: its columns, or its rows,
    /// as lines of `line` numbers.
    fn sent(d: *Device, t: *const Tensor, rows: u64, columns: u64, line: u64, comptime turn: bool) Error!u64 {
        const to = try d.take((if (turn) columns else rows) * line * device.width(d.operand));
        if (!turn and line == columns and t.kind == d.operand) {
            try d.put(to, t.bytes);
            return to;
        }
        const mark = d.used;
        defer d.used = mark;
        const raw = try d.take(t.bytes.len);
        try d.put(raw, t.bytes);
        if (turn) {
            try d.run(.turned, columns * line, .{ .p = .{ raw, to, 0, 0, 0, 0 }, .n = .{ @intCast(rows), @intCast(columns), @intCast(line), nn.number(t.kind), nn.number(d.operand), 0, 0, 0, 0, 0 } });
        } else if (line == columns) {
            try d.run(.convert, rows * line, .{ .p = .{ raw, to, 0, 0, 0, 0 }, .n = .{ nn.number(t.kind), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        } else {
            // Turned twice, as only that leaves gaps.
            const over = try d.take(columns * rows * device.width(d.operand));
            try d.run(.turned, columns * rows, .{ .p = .{ raw, over, 0, 0, 0, 0 }, .n = .{ @intCast(rows), @intCast(columns), @intCast(rows), nn.number(t.kind), nn.number(d.operand), 0, 0, 0, 0, 0 } });
            try d.run(.turned, rows * line, .{ .p = .{ over, to, 0, 0, 0, 0 }, .n = .{ @intCast(columns), @intCast(rows), @intCast(line), nn.number(d.operand), nn.number(d.operand), 0, 0, 0, 0, 0 } });
        }
        return to;
    }

    /// out[row] = x[row] . matrix + bias, f32; x in the products' kind.
    pub fn apply(self: *const Dense, d: *Device, x: u64, rows: u64, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const w = try self.unpack(d);
        const m = &self.matrix;
        try d.multiply(.{ .rows = rows, .inner = m.inputs, .columns = m.outputs, .x = x, .w = w, .out = out });
        if (self.bias != 0) try d.run(.bias, rows * m.outputs, .{ .p = .{ out, self.bias, 0, 0, 0, 0 }, .n = .{ @intCast(m.outputs), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    }

    /// The same for one row on this processor, with the bias in `out` already.
    /// One at a time.
    pub fn applyHere(self: *const Dense, pool: anytype, in: []const f32, out: []f32) void {
        if (self.more.len == 0) return self.without(pool, in, out);
        const S = struct {
            var room: [max_row]f32 = undefined;
        };
        var uses: [max_more]gen.lora_part.Use = undefined;
        for (self.more, uses[0..self.more.len]) |*x, *u| u.* = x.use;
        const sum = S.room[0..out.len];
        gen.lora_part.apply(Own(@TypeOf(pool)){ .dense = self, .pool = pool }, uses[0..self.more.len], in, sum);
        for (out, sum) |*y, x| y.* += x;
    }
    /// The matrix before the user's files, for lora_part.
    pub fn Own(comptime P: type) type {
        return struct {
            dense: *const Dense,
            pool: P,
            pub fn onto(o: @This(), in: []const f32, out: []f32) void {
                o.dense.without(o.pool, in, out);
            }
            pub fn row(o: @This(), output: u64, out: []f32) void {
                const x = o.dense;
                x.matrix.from.read(output * out.len, out);
                const down = &(x.down orelse return);
                for (0..@intCast(x.rank)) |r| {
                    var by: [1]f32 = undefined;
                    x.up.?.read(output * x.rank + r, &by);
                    var some: [256]f32 = undefined;
                    var at: usize = 0;
                    while (at < out.len) : (at += some.len) {
                        const part = some[0..@min(some.len, out.len - at)];
                        down.read(r * out.len + at, part);
                        for (out[at..][0..part.len], part) |*y, v| y.* += by[0] * v;
                    }
                }
            }
        };
    }
    fn without(self: *const Dense, pool: anytype, in: []const f32, out: []f32) void {
        var middle: [512]f32 = undefined;
        const m = middle[0..@intCast(self.rank)];
        if (self.down) |down| for (m, 0..) |*x, i| {
            x.* = down.dot(i * in.len, in);
        };
        const Job = struct {
            self: *const Dense,
            in: []const f32,
            m: []const f32,
            out: []f32,
            const each = 64;
            pub fn run(j: *const @This(), part: usize) void {
                const from = part * each;
                for (j.out[from..@min(j.out.len, from + each)], from..) |*y, o| {
                    y.* += j.self.matrix.from.dot(o * j.in.len, j.in);
                    if (j.self.up) |up| y.* += up.dot(o * j.m.len, j.m);
                }
            }
        };
        pool.each((out.len + Job.each - 1) / Job.each, &Job{ .self = self, .in = in, .m = m, .out = out });
    }
};

/// The `count` numbers of a list in a model's config.json, by its name.
pub fn numbers(json: []const u8, comptime name: []const u8, out: []f32) Error!void {
    const start = std.mem.indexOf(u8, json, "\"" ++ name ++ "\"") orelse return wrong("{s} is not in the file", .{name});
    const open = std.mem.indexOfScalarPos(u8, json, start, '[') orelse return wrong("{s} is no list", .{name});
    const end = std.mem.indexOfScalarPos(u8, json, open, ']') orelse return wrong("{s} is no list", .{name});
    var list = std.mem.tokenizeAny(u8, json[open + 1 .. end], ", \r\n\t");
    for (out) |*x| {
        x.* = std.fmt.parseFloat(f32, list.next() orelse return wrong("{s} is too short", .{name})) catch return wrong("{s} holds something other than numbers", .{name});
        if (!std.math.isFinite(x.*)) return wrong("{s} holds broken numbers", .{name});
    }
    if (list.next() != null) return wrong("{s} is too long", .{name});
}

test "a header with five dimensions, and damaged ones" {
    const S = struct {
        var file: Gguf = .{};
    };
    var buf: [512]u8 align(8) = @splat(0);
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("GGUF");
    try w.writeInt(u32, 3, .little);
    try w.writeInt(u64, 1, .little);
    try w.writeInt(u64, 2, .little);
    try w.writeInt(u64, 1, .little);
    try w.writeAll("a");
    try w.writeInt(u32, 9, .little);
    try w.writeInt(u32, 8, .little);
    try w.writeInt(u64, 2, .little);
    for (0..2) |_| {
        try w.writeInt(u64, 2, .little);
        try w.writeAll("xy");
    }
    try w.writeInt(u64, 17, .little);
    try w.writeAll("general.alignment");
    try w.writeInt(u32, 4, .little);
    try w.writeInt(u32, 64, .little);
    try w.writeInt(u64, 1, .little);
    try w.writeAll("p");
    try w.writeInt(u32, 5, .little);
    for ([_]u64{ 2, 2, 1, 3, 4 }) |n| try w.writeInt(u64, n, .little);
    try w.writeInt(u32, 0, .little);
    try w.writeInt(u64, 0, .little);
    const head = w.end;
    const start = std.mem.alignForward(usize, head, 64);
    std.mem.writeInt(u32, buf[start + 47 * 4 ..][0..4], @bitCast(@as(f32, 2.5)), .little);
    const all = buf[0 .. start + 48 * 4];
    try S.file.open(all);
    const t = try S.file.tensor("p", &.{ 4, 3, 1, 2, 2 });
    var last: [1]f32 = undefined;
    t.read(47, &last);
    try std.testing.expectEqual(2.5, last[0]);
    try std.testing.expectError(error.WrongModel, S.file.tensor("p", &.{ 4, 3, 2, 2 }));
    try std.testing.expectError(error.WrongModel, S.file.tensor("q", &.{4}));
    for (0..head) |n| try std.testing.expectError(error.WrongModel, S.file.open(all[0..n]));
    try S.file.open(all[0 .. all.len - 1]);
    try std.testing.expectError(error.WrongModel, S.file.tensor("p", &.{ 4, 3, 1, 2, 2 }));
}

test "lists of a config" {
    var two: [2]f32 = undefined;
    try numbers("{\"a\": 1, \"m\": [ 0.5,\n -2e-1 ]}", "m", &two);
    try std.testing.expectEqual([2]f32{ 0.5, -0.2 }, two);
    try std.testing.expectError(error.WrongModel, numbers("{\"m\":[1]}", "m", &two));
    try std.testing.expectError(error.WrongModel, numbers("{\"m\":[1,2,3]}", "m", &two));
    try std.testing.expectError(error.WrongModel, numbers("{\"m\":[1,x]}", "m", &two));
}
test "what a file puts before every name goes away" {
    const S = struct {
        var file: Gguf = .{};
    };
    const f = &S.file;
    for ([_][]const u8{ "net.blocks.0.ffn.0.bias", "net.patch_embedding.weight", "about.me" }, 0..) |name, i| {
        f.list[i] = .{ .name = name, .shape = @splat(1), .dimensions = 1, .kind = 0, .offset = 0 };
    }
    f.count = 3;
    f.bare("head.weight");
    try std.testing.expect(f.has("net.patch_embedding.weight"));
    // The second time there is nothing left to do.
    for (0..2) |_| {
        f.bare("patch_embedding.weight");
        try std.testing.expect(f.has("patch_embedding.weight") and f.has("blocks.0.ffn.0.bias") and f.has("about.me") and f.count == 3);
    }
}
