//! Finds faces in a picture: YuNet (Wu et al., "YuNet: A Tiny Millisecond-
//! level Face Detector"; the model of OpenCV's zoo, MIT licence, a file of a
//! few hundred KB), read from its ONNX file and worked out on the processor.
//! Input and output as in OpenCV's objdetect/src/face_detect.cpp.
//!
//! Only what this net needs of ONNX: convolutions with or without groups,
//! the largest of a square, doubling, sums and the bending functions.
const std = @import("std");
const protobuf = @import("protobuf");
const Reader = protobuf.Reader;

pub const Error = error{ OtherKind, Damaged, OutOfMemory };

/// In pixels of the picture; may reach over its border.
pub const Face = struct { x: f32, y: f32, wide: f32, high: f32, sure: f32 };
pub const max_faces = 32;

const Kind = enum { Conv, Relu, Sigmoid, MaxPool, Resize, Upsample, Add, Transpose, Reshape, Flatten, Identity, Constant };
const Node = struct {
    kind: Kind,
    in: [4][]const u8 = @splat(""),
    in_count: usize = 0,
    out: []const u8 = "",
    kernel: u32 = 1,
    stride: u32 = 1,
    pad: u32 = 0,
    group: u32 = 1,
    /// Transpose: channels last.
    last: bool = false,

    fn side(n: *const Node, in: u32) Error!u32 {
        if (n.stride == 0 or n.kernel == 0 or in + 2 * n.pad < n.kernel) return error.OtherKind;
        return (in + 2 * n.pad - n.kernel) / n.stride + 1;
    }
};
/// Of the file: numbers that do not change.
const Fixed = struct { name: []const u8, dims: [4]u32, values: []const f32 };
/// [c][h][w], or [h][w][c] when `last`.
const Value = struct { name: []const u8 = "", c: u32 = 0, h: u32 = 0, w: u32 = 0, last: bool = false, data: []f32 = &.{}, until: usize = 0 };

pub const Net = struct {
    nodes: [256]Node = undefined,
    node_count: usize = 0,
    fixed: [256]Fixed = undefined,
    fixed_count: usize = 0,
    numbers: [512 << 10]f32 = undefined,
    used: usize = 0,
    input: []const u8 = "",

    /// The bytes stay as long as this is used.
    pub fn open(self: *Net, bytes: []const u8) Error!void {
        self.node_count = 0;
        self.fixed_count = 0;
        self.used = 0;
        self.input = "";
        self.read(bytes) catch |err| return switch (err) {
            error.OtherKind, error.OutOfMemory => |e| e,
            else => error.Damaged,
        };
        if (self.node_count == 0) return error.OtherKind;
        // The first thing nobody makes and the file does not hold.
        self.input = self.nodes[0].in[0];
        if (self.input.len == 0 or self.fixedOf(self.input) != null) return error.OtherKind;
    }
    fn fixedOf(self: *const Net, name: []const u8) ?*const Fixed {
        return for (self.fixed[0..self.fixed_count]) |*x| {
            if (std.mem.eql(u8, x.name, name)) break x;
        } else null;
    }

    const Trouble = protobuf.Error || Error;
    fn read(self: *Net, bytes: []const u8) Trouble!void {
        var model: Reader = .init(bytes);
        while (!model.atEnd()) {
            const tag = try model.readTag();
            if (tag.field != 7 or tag.wire != .len) {
                try model.skipField(tag.wire);
                continue;
            }
            var graph: Reader = .init(try model.readLenDelim());
            while (!graph.atEnd()) {
                const part = try graph.readTag();
                if (part.wire != .len) {
                    try graph.skipField(part.wire);
                    continue;
                }
                const inner = try graph.readLenDelim();
                if (part.field == 1) try self.node(inner);
                if (part.field == 5) try self.tensor(inner, "");
            }
        }
    }
    fn node(self: *Net, bytes: []const u8) Trouble!void {
        var n: Node = .{ .kind = .Identity };
        var kind: []const u8 = "";
        var constant: []const u8 = "";
        var r: Reader = .init(bytes);
        while (!r.atEnd()) {
            const tag = try r.readTag();
            if (tag.wire != .len) {
                try r.skipField(tag.wire);
                continue;
            }
            const inner = try r.readLenDelim();
            switch (tag.field) {
                1 => {
                    if (n.in_count == n.in.len) return error.OtherKind;
                    n.in[n.in_count] = inner;
                    n.in_count += 1;
                },
                2 => {
                    if (n.out.len != 0) return error.OtherKind;
                    n.out = inner;
                },
                4 => kind = inner,
                5 => try attribute(inner, &n, &constant),
                else => {},
            }
        }
        n.kind = std.meta.stringToEnum(Kind, kind) orelse return error.OtherKind;
        if (n.kind == .Constant) return if (constant.len == 0) {} else self.tensor(constant, n.out);
        if (n.in_count == 0 or n.out.len == 0) return error.OtherKind;
        if (self.node_count == self.nodes.len) return error.OtherKind;
        self.nodes[self.node_count] = n;
        self.node_count += 1;
    }
    fn attribute(bytes: []const u8, n: *Node, constant: *[]const u8) Trouble!void {
        var name: []const u8 = "";
        var ints: [8]u64 = undefined;
        var count: usize = 0;
        var one: ?u64 = null;
        var words: []const u8 = "";
        var r: Reader = .init(bytes);
        while (!r.atEnd()) {
            const tag = try r.readTag();
            switch (tag.field) {
                1 => name = try r.readLenDelim(),
                3 => one = try r.readVarint(),
                4 => words = try r.readLenDelim(),
                5 => constant.* = try r.readLenDelim(),
                8 => {
                    var some = r;
                    if (tag.wire == .len) some = .init(try r.readLenDelim());
                    while (true) {
                        if (count == ints.len) return error.OtherKind;
                        ints[count] = try some.readVarint();
                        count += 1;
                        if (tag.wire != .len or some.atEnd()) break;
                    }
                    if (tag.wire != .len) r = some;
                },
                else => try r.skipField(tag.wire),
            }
        }
        const Set = struct {
            /// All the same, or it is a kind not known here.
            fn same(x: []const u64, most: u64) Trouble!u32 {
                if (x.len == 0) return error.Damaged;
                for (x) |v| if (v != x[0] or v > most) return error.OtherKind;
                return @intCast(x[0]);
            }
        };
        const all = ints[0..count];
        if (std.mem.eql(u8, name, "kernel_shape")) n.kernel = try Set.same(all, 7);
        if (std.mem.eql(u8, name, "strides")) n.stride = try Set.same(all, 4);
        if (std.mem.eql(u8, name, "pads")) n.pad = try Set.same(all, 3);
        if (std.mem.eql(u8, name, "dilations") and try Set.same(all, 7) != 1) return error.OtherKind;
        if (std.mem.eql(u8, name, "ceil_mode") and (one orelse 0) != 0) return error.OtherKind;
        if (std.mem.eql(u8, name, "auto_pad") and words.len != 0 and !std.mem.eql(u8, words, "NOTSET")) return error.OtherKind;
        if (std.mem.eql(u8, name, "mode") and words.len != 0 and !std.mem.eql(u8, words, "nearest")) return error.OtherKind;
        if (std.mem.eql(u8, name, "group")) n.group = std.math.cast(u32, one orelse 1) orelse return error.Damaged;
        if (std.mem.eql(u8, name, "perm")) {
            if (!std.mem.eql(u64, all, &.{ 0, 2, 3, 1 })) return error.OtherKind;
            n.last = true;
        }
    }
    fn tensor(self: *Net, bytes: []const u8, own: []const u8) Trouble!void {
        var x: Fixed = .{ .name = own, .dims = @splat(1), .values = &.{} };
        var dims: usize = 0;
        var kind: u64 = 0;
        var raw: []const u8 = "";
        var r: Reader = .init(bytes);
        while (!r.atEnd()) {
            const tag = try r.readTag();
            switch (tag.field) {
                1 => {
                    var some = r;
                    if (tag.wire == .len) some = .init(try r.readLenDelim());
                    while (true) {
                        const v = std.math.cast(u32, try some.readVarint()) orelse return error.OtherKind;
                        if (dims == 4) return error.OtherKind;
                        x.dims[dims] = v;
                        dims += 1;
                        if (tag.wire != .len or some.atEnd()) break;
                    }
                    if (tag.wire != .len) r = some;
                },
                2 => kind = try r.readVarint(),
                // Little-endian numbers either way.
                4, 9 => {
                    if (tag.wire != .len) return error.OtherKind;
                    raw = try r.readLenDelim();
                },
                8 => {
                    const name = try r.readLenDelim();
                    if (own.len == 0) x.name = name;
                },
                else => try r.skipField(tag.wire),
            }
        }
        if (self.fixed_count == self.fixed.len) return error.OtherKind;
        // Shapes are whole numbers; what they would say is known here.
        if (kind == 1) {
            const n = raw.len / 4;
            var want: u64 = 1;
            for (x.dims) |d| want = std.math.mul(u64, want, d) catch return error.Damaged;
            if (want != n) return error.Damaged;
            if (n > self.numbers.len - self.used) return error.OtherKind;
            const to = self.numbers[self.used..][0..n];
            self.used += n;
            for (to, 0..) |*v, i| {
                v.* = @bitCast(std.mem.readInt(u32, raw[i * 4 ..][0..4], .little));
                if (!std.math.isFinite(v.*)) return error.Damaged;
            }
            x.values = to;
        }
        self.fixed[self.fixed_count] = x;
        self.fixed_count += 1;
    }

    /// `rgb` [high][wide][3]; `memory` holds `workBytes`. The surest first.
    pub fn find(self: *const Net, rgb: []const u8, wide: usize, high: usize, sure: f32, memory: []align(4096) u8, out: *[max_faces]Face) Error![]Face {
        var values: [280]Value = undefined;
        var count: usize = 1;
        var room: Room = .{ .all = std.mem.bytesAsSlice(f32, memory[0 .. memory.len / 64 * 64]) };
        const w: u32 = @intCast(std.mem.alignForward(usize, wide, 32));
        const h: u32 = @intCast(std.mem.alignForward(usize, high, 32));
        values[0] = .{ .name = self.input, .c = 3, .h = h, .w = w, .data = try room.take(3 * @as(usize, h) * w, values[0..0], 0) };
        values[0].until = self.lastUse(self.input);
        // Blue first, 0 to 255, black where there is no picture.
        @memset(values[0].data, 0);
        for (0..high) |y| for (0..wide) |x| for (0..3) |c| {
            values[0].data[(c * h + y) * w + x] = @floatFromInt(rgb[(y * wide + x) * 3 + 2 - c]);
        };
        for (self.nodes[0..self.node_count], 0..) |*n, i| {
            const a = valueOf(values[0..count], n.in[0]) orelse return error.OtherKind;
            var o: Value = .{ .name = n.out, .c = a.c, .h = a.h, .w = a.w, .last = a.last, .until = self.lastUse(n.out) };
            if (a.last and switch (n.kind) {
                .Conv, .MaxPool, .Resize, .Upsample, .Transpose => true,
                else => false,
            }) return error.OtherKind;
            var weights: *const Fixed = undefined;
            switch (n.kind) {
                .Conv => {
                    weights = self.fixedOf(n.in[1]) orelse return error.OtherKind;
                    const d = weights.dims;
                    if (d[2] != n.kernel or d[3] != n.kernel or n.group == 0 or d[1] * n.group != a.c or d[0] % n.group != 0 or weights.values.len == 0) return error.OtherKind;
                    o.c = d[0];
                    o.h = try n.side(a.h);
                    o.w = try n.side(a.w);
                },
                .MaxPool => {
                    if (n.pad != 0) return error.OtherKind;
                    o.h = try n.side(a.h);
                    o.w = try n.side(a.w);
                },
                .Resize, .Upsample => {
                    // A scale of 1, 1, 2, 2 where one is named.
                    for (n.in[1..n.in_count]) |name| if (self.fixedOf(name)) |f| if (f.values.len == 4 and !std.mem.eql(f32, f.values, &.{ 1, 1, 2, 2 })) return error.OtherKind;
                    o.h *= 2;
                    o.w *= 2;
                },
                .Transpose => {
                    if (!n.last) return error.OtherKind;
                    o.last = true;
                },
                else => {},
            }
            if (count == values.len) return error.OtherKind;
            o.data = try room.take(@as(usize, o.c) * o.h * o.w, values[0..count], i);
            switch (n.kind) {
                .Conv => {
                    const bias: []const f32 = if (n.in_count > 2) (self.fixedOf(n.in[2]) orelse return error.OtherKind).values else &.{};
                    if (bias.len != 0 and bias.len != o.c) return error.Damaged;
                    convolve(n, a, weights, bias, &o);
                },
                .Relu => for (o.data, a.data) |*y, x| {
                    y.* = @max(0, x);
                },
                .Sigmoid => for (o.data, a.data) |*y, x| {
                    y.* = 1 / (1 + @exp(-x));
                },
                .Add => {
                    const b = valueOf(values[0..count], n.in[1]) orelse return error.OtherKind;
                    if (b.c != a.c or b.h != a.h or b.w != a.w or b.last != a.last) return error.OtherKind;
                    for (o.data, a.data, b.data) |*y, x, z| y.* = x + z;
                },
                .MaxPool => for (0..o.c) |c| for (0..o.h) |y| for (0..o.w) |x| {
                    var most = -std.math.inf(f32);
                    for (0..n.kernel) |v| for (0..n.kernel) |u| {
                        most = @max(most, a.data[(c * a.h + y * n.stride + v) * a.w + x * n.stride + u]);
                    };
                    o.data[(c * o.h + y) * o.w + x] = most;
                },
                .Resize, .Upsample => for (0..o.c) |c| for (0..o.h) |y| for (0..o.w) |x| {
                    o.data[(c * o.h + y) * o.w + x] = a.data[(c * a.h + y / 2) * a.w + x / 2];
                },
                .Transpose => for (0..o.c) |c| for (0..o.h) |y| for (0..o.w) |x| {
                    o.data[(y * o.w + x) * o.c + c] = a.data[(c * a.h + y) * a.w + x];
                },
                // All places in one line: they lie so already.
                .Reshape, .Flatten, .Identity => @memcpy(o.data, a.data),
                .Constant => unreachable,
            }
            values[count] = o;
            count += 1;
        }
        return places(values[0..count], sure, out);
    }

    /// When a value is needed last; the net's answers to the end.
    fn lastUse(self: *const Net, name: []const u8) usize {
        var last: usize = std.math.maxInt(usize);
        for (self.nodes[0..self.node_count], 0..) |*n, i| for (n.in[0..n.in_count]) |x| if (std.mem.eql(u8, x, name)) {
            last = i;
        };
        return last;
    }
};

/// Enough for a picture of `max_input` pixels a side: about ten of its
/// largest layers at a time.
pub const max_input = 640;
pub const work_bytes = 128 << 20;

const Room = struct {
    all: []f32,

    /// The first gap that holds `n` numbers; `at`: the node that asks.
    fn take(r: *Room, n: usize, values: []const Value, at: usize) Error![]f32 {
        const size = std.mem.alignForward(usize, n, 16);
        var start: usize = 0;
        search: while (true) {
            if (size > r.all.len -| start) return error.OutOfMemory;
            for (values) |*v| if (v.until >= at) {
                const from = (@intFromPtr(v.data.ptr) - @intFromPtr(r.all.ptr)) / 4;
                const end = std.mem.alignForward(usize, from + v.data.len, 16);
                if (start < end and from < start + size) {
                    start = end;
                    continue :search;
                }
            };
            return r.all[start..][0..n];
        }
    }
};
fn valueOf(values: []const Value, name: []const u8) ?*const Value {
    return for (values) |*v| {
        if (std.mem.eql(u8, v.name, name)) break v;
    } else null;
}

fn convolve(n: *const Node, a: *const Value, weights: *const Fixed, bias: []const f32, o: *Value) void {
    const share = a.c / n.group;
    const each = o.c / n.group;
    const k = n.kernel;
    for (0..o.c) |c| {
        const plane = o.data[c * o.h * o.w ..][0 .. @as(usize, o.h) * o.w];
        @memset(plane, if (bias.len != 0) bias[c] else 0);
        const first = c / each * share;
        for (0..share) |s| {
            const from = a.data[(first + s) * a.h * a.w ..][0 .. @as(usize, a.h) * a.w];
            for (0..k) |v| for (0..k) |u| {
                const x = weights.values[((c * share + s) * k + v) * k + u];
                for (0..o.h) |y| {
                    const line = y * n.stride + v;
                    if (line < n.pad or line - n.pad >= a.h) continue;
                    const in = from[(line - n.pad) * a.w ..][0..a.w];
                    const to = plane[y * o.w ..][0..o.w];
                    // The outputs whose input lies in the picture.
                    const low = if (u >= n.pad) 0 else (n.pad - u + n.stride - 1) / n.stride;
                    const end = @min(o.w, (a.w + n.pad - u + n.stride - 1) / n.stride);
                    if (low >= end) continue;
                    if (n.stride == 1) {
                        for (to[low..end], in[low + u - n.pad ..][0 .. end - low]) |*y_, z| y_.* += x * z;
                    } else for (low..end) |p| {
                        to[p] += x * in[p * n.stride + u - n.pad];
                    }
                }
            };
        }
    }
}

/// face_detect.cpp, postProcess.
fn places(values: []const Value, sure: f32, out: *[max_faces]Face) Error![]Face {
    var count: usize = 0;
    inline for (.{ 8, 16, 32 }) |step| {
        const S = std.fmt.comptimePrint("_{d}", .{step});
        const cls = valueOf(values, "cls" ++ S) orelse return error.OtherKind;
        const obj = valueOf(values, "obj" ++ S) orelse return error.OtherKind;
        const box = valueOf(values, "bbox" ++ S) orelse return error.OtherKind;
        if (cls.c != 1 or obj.c != 1 or box.c != 4 or !box.last or cls.data.len != obj.data.len or box.data.len != 4 * cls.data.len) return error.OtherKind;
        for (cls.data, obj.data, 0..) |c, o, i| {
            const score = @sqrt(std.math.clamp(c, 0, 1) * std.math.clamp(o, 0, 1));
            if (!(score >= sure)) continue;
            const b = box.data[i * 4 ..][0..4];
            const x = (@as(f32, @floatFromInt(i % box.w)) + b[0]) * step;
            const y = (@as(f32, @floatFromInt(i / box.w)) + b[1]) * step;
            const wide = @exp(@min(b[2], 8)) * step;
            const high = @exp(@min(b[3], 8)) * step;
            count = add(out, count, .{ .x = x - wide / 2, .y = y - high / 2, .wide = wide, .high = high, .sure = score });
        }
    }
    return out[0..count];
}

/// Among those found, the surest first; one that lies on a surer one for the
/// most part is the same face.
pub fn add(all: *[max_faces]Face, count_: usize, one: Face) usize {
    var count = count_;
    for (all[0..count]) |f| if (f.sure >= one.sure and overlap(f, one) > 0.3) return count;
    // Less sure ones on the same place give way.
    var kept: usize = 0;
    for (0..count) |i| {
        if (overlap(all[i], one) > 0.3) continue;
        all[kept] = all[i];
        kept += 1;
    }
    count = kept;
    var at = count;
    while (at > 0 and all[at - 1].sure < one.sure) at -= 1;
    if (at == all.len) return count;
    if (count == all.len) count -= 1;
    std.mem.copyBackwards(Face, all[at + 1 .. count + 1], all[at..count]);
    all[at] = one;
    return count + 1;
}
fn overlap(a: Face, b: Face) f32 {
    const wide = @min(a.x + a.wide, b.x + b.wide) - @max(a.x, b.x);
    const high = @min(a.y + a.high, b.y + b.high) - @max(a.y, b.y);
    if (wide <= 0 or high <= 0) return 0;
    const both = wide * high;
    return both / (a.wide * a.high + b.wide * b.high - both);
}

test "one face for each place, the surest first" {
    const t = std.testing;
    var all: [max_faces]Face = undefined;
    var n = add(&all, 0, .{ .x = 0, .y = 0, .wide = 10, .high = 10, .sure = 0.6 });
    n = add(&all, n, .{ .x = 50, .y = 0, .wide = 10, .high = 10, .sure = 0.9 });
    n = add(&all, n, .{ .x = 1, .y = 1, .wide = 10, .high = 10, .sure = 0.8 });
    n = add(&all, n, .{ .x = 51, .y = 0, .wide = 10, .high = 10, .sure = 0.7 });
    try t.expectEqual(@as(usize, 2), n);
    try t.expectEqual(@as(f32, 0.9), all[0].sure);
    try t.expectEqual(@as(f32, 0.8), all[1].sure);
    for (0..40) |i| n = add(&all, n, .{ .x = @floatFromInt(100 * (i + 2)), .y = 0, .wide = 10, .high = 10, .sure = 0.5 });
    try t.expectEqual(max_faces, n);
}

test "a convolution as it is defined" {
    // The plain way: sum over the kernel, 0 outside.
    const t = std.testing;
    var a_data: [4 * 7 * 6]f32 = undefined;
    for (&a_data, 0..) |*x, i| x.* = @sin(@as(f32, @floatFromInt(i)));
    var w_data: [4 * 4 * 9]f32 = undefined;
    for (&w_data, 0..) |*x, i| x.* = @cos(@as(f32, @floatFromInt(3 * i)));
    const a: Value = .{ .c = 4, .h = 7, .w = 6, .data = &a_data };
    for ([_]Node{ .{ .kind = .Conv, .kernel = 3, .stride = 2, .pad = 1 }, .{ .kind = .Conv, .kernel = 3, .pad = 1, .group = 4 }, .{ .kind = .Conv, .kernel = 1 }, .{ .kind = .Conv, .kernel = 3 } }) |n| {
        const share = 4 / n.group;
        var o_data: [4 * 7 * 6]f32 = undefined;
        var o: Value = .{ .c = 4, .h = try n.side(7), .w = try n.side(6), .data = &o_data };
        o.data = o_data[0 .. 4 * @as(usize, o.h) * o.w];
        const w: Fixed = .{ .name = "", .dims = .{ 4, share, n.kernel, n.kernel }, .values = w_data[0 .. 4 * share * n.kernel * n.kernel] };
        convolve(&n, &a, &w, &.{ 1, 2, 3, 4 }, &o);
        for (0..4) |c| for (0..o.h) |y| for (0..o.w) |x| {
            var sum: f32 = @floatFromInt(c + 1);
            for (0..share) |s| for (0..n.kernel) |v| for (0..n.kernel) |u| {
                const from_y = @as(isize, @intCast(y * n.stride + v)) - n.pad;
                const from_x = @as(isize, @intCast(x * n.stride + u)) - n.pad;
                if (from_y < 0 or from_y >= 7 or from_x < 0 or from_x >= 6) continue;
                const plane = c / (4 / n.group) * share + s;
                sum += w.values[((c * share + s) * n.kernel + v) * n.kernel + u] * a_data[(plane * 7 + @as(usize, @intCast(from_y))) * 6 + @as(usize, @intCast(from_x))];
            };
            try t.expectApproxEqAbs(sum, o.data[(c * o.h + y) * o.w + x], 1e-4);
        };
    }
}
