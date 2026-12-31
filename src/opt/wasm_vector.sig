//! The vector instructions of WebAssembly that `op.machine` names, for the functions of
//! `wasm_simd128.h`: fixed-width SIMD and relaxed SIMD. Numbers, types and names are those of
//! wasm_asm.sig, so there is no table here.
//!
//! `Inst.imm` holds the number of the instruction (`as.Op`), `Inst.scale` its lane. A shuffle has 16
//! lanes of 5 bits: ten in `imm` above the number, six in `aux`. `v128.const` has its halves as two
//! constants of 8 bytes, `a` and `b`.
//!
//! What a recipe can write besides the names of the specification:
//!
//!   make.i32x4 0 1 2 3          a vector out of its elements; of constants it is one constant
//!   shuffle.4 0 1 2 3 4 5       the elements 2, 3, 4, 5 (constants) of the two vectors 0 and 1

const std = @import("std");
const ir = @import("ir.sig");
const as = @import("wasm_asm.sig");
const machine = @import("machine.sig");
const Kind = machine.Kind;
const Op = as.Op;
const V = ir.V;

/// 16 bytes out of two constants of 8.
pub const join_halves: i64 = @backingInt(Op.v128_const);

const number_bits = 12;

pub fn opOf(imm: i64) Op {
    return @fromBackingInt(@as(u16, @intCast(imm & ((1 << number_bits) - 1))));
}

/// `i8x16.add_sat_s`
pub fn find(name: []const u8) ?i64 {
    var buf: [48]u8 = undefined;
    if (name.len > buf.len) return null;
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return null;
    @memcpy(buf[0..name.len], name);
    buf[dot] = '_';
    const op = for (std.enums.values(Op)) |x| {
        if (std.mem.eql(u8, @tagName(x), buf[0..name.len])) break x;
    } else return null;
    // The others have operations of the IR.
    if (@backingInt(op) < @backingInt(Op.i8x16_swizzle) or @backingInt(op) >= @backingInt(Op.address)) return null;
    return @backingInt(op);
}

fn kindOf(v: ?as.Val) Kind {
    return switch (v orelse return .none) {
        .i32 => .w,
        .i64 => .x,
        .f32 => .s,
        .f64 => .d,
        .v128 => .q,
    };
}
pub const About = struct { result: Kind, args: [3]Kind, numbers: u32 };
pub fn describe(i: i64) About {
    const op = opOf(i);
    if (op == .v128_const) return .{ .result = .q, .args = .{ .d, .d, .none }, .numbers = 0 };
    // `find` gives none without.
    const s = as.sigOf(op, .i32) orelse unreachable;
    return .{
        .result = kindOf(s.out),
        .args = .{ kindOf(s.in[0]), kindOf(s.in[1]), kindOf(s.in[2]) },
        .numbers = if (as.immOf(op) == .lane) 1 else 0,
    };
}
fn lanesOf(op: Op) u32 {
    return switch (op) {
        .i8x16_extract_lane_s, .i8x16_extract_lane_u, .i8x16_replace_lane => 16,
        .i16x8_extract_lane_s, .i16x8_extract_lane_u, .i16x8_replace_lane => 8,
        .i32x4_extract_lane, .i32x4_replace_lane, .f32x4_extract_lane, .f32x4_replace_lane => 4,
        else => 2,
    };
}
pub fn number(i: i64, n: [2]i64, _: [3]u32) ?u8 {
    const op = opOf(i);
    if (as.immOf(op) != .lane) return 0;
    return if (n[0] >= 0 and n[0] < lanesOf(op)) @intCast(n[0]) else null;
}

/// The 16 lanes of the shuffle `i`, as the bytes of two numbers.
pub fn lanes(i: *const ir.Inst) [2]i64 {
    var r: [2]u64 = .{ 0, 0 };
    const low: u64 = @bitCast(i.imm);
    for (0..16) |k| {
        const x: u64 = if (k < 10) (low >> @intCast(number_bits + 5 * k)) & 31 else (i.aux >> @intCast(5 * (k - 10))) & 31;
        r[k / 8] |= x << @intCast(8 * (k % 8));
    }
    return .{ @bitCast(r[0]), @bitCast(r[1]) };
}

const Element = struct { name: []const u8, kind: Kind, splat: Op, replace: Op, lanes: u32 };
const elements = [_]Element{
    .{ .name = "i8x16", .kind = .w, .splat = .i8x16_splat, .replace = .i8x16_replace_lane, .lanes = 16 },
    .{ .name = "i16x8", .kind = .w, .splat = .i16x8_splat, .replace = .i16x8_replace_lane, .lanes = 8 },
    .{ .name = "i32x4", .kind = .w, .splat = .i32x4_splat, .replace = .i32x4_replace_lane, .lanes = 4 },
    .{ .name = "i64x2", .kind = .x, .splat = .i64x2_splat, .replace = .i64x2_replace_lane, .lanes = 2 },
    .{ .name = "f32x4", .kind = .s, .splat = .f32x4_splat, .replace = .f32x4_replace_lane, .lanes = 4 },
    .{ .name = "f64x2", .kind = .d, .splat = .f64x2_splat, .replace = .f64x2_replace_lane, .lanes = 2 },
};

/// The bits of a constant, also of one that a front end still converts: `wasm_f32x4_const_splat(0)`.
fn constant(f: *const ir.Func, v: V) ?u64 {
    const i = &f.insts[v];
    if (i.op == .iconst) return @bitCast(i.imm);
    if (i.a == ir.none) return null;
    switch (i.op) {
        .trunc, .zext, .sext, .sitofp, .fptrunc, .fpext => {},
        else => return null,
    }
    const x = constant(f, i.a) orelse return null;
    const from = f.typeOf(i.a);
    switch (i.op) {
        .trunc => return x,
        .zext, .sext => {
            if (!from.isInt()) return null;
            const n = ir.signExtend(@bitCast(x), from.bits());
            if (i.op == .sext or from.bits() == 64) return @bitCast(n);
            return @as(u64, @bitCast(n)) & ((@as(u64, 1) << @intCast(from.bits())) - 1);
        },
        .sitofp => {
            if (!from.isInt()) return null;
            const n = ir.signExtend(@bitCast(x), from.bits());
            return switch (i.ty) {
                .f32 => @as(u32, @bitCast(@as(f32, @floatFromInt(n)))),
                .f64 => @bitCast(@as(f64, @floatFromInt(n))),
                else => null,
            };
        },
        .fptrunc => {
            if (from != .f64 or i.ty != .f32) return null;
            return @as(u32, @bitCast(@as(f32, @floatCast(@as(f64, @bitCast(x))))));
        },
        else => {
            if (from != .f32 or i.ty != .f64) return null;
            return @bitCast(@as(f64, @as(f32, @bitCast(@as(u32, @truncate(x))))));
        },
    }
}

/// `e`: a `machine.For` of this file.
pub fn special(e: anytype, ctx: anytype, name: []const u8, it: anytype) !?V {
    if (std.mem.startsWith(u8, name, "make.")) {
        const t: *const Element = for (&elements) |*x| {
            if (std.mem.eql(u8, x.name, name[5..])) break x;
        } else return null;
        var xs: [16]V = undefined;
        const bits: u7 = @intCast(128 / t.lanes);
        var all: ?u128 = 0;
        for (xs[0..t.lanes], 0..) |*x, k| {
            x.* = try e.value(it.next() orelse return error.Unsupported);
            const whole = constant(e.f, x.*);
            all = if (all == null or whole == null) null else (all.? | ((@as(u128, whole.?) & ((@as(u128, 1) << bits) - 1)) << @intCast(k * bits)));
        }
        if (it.next() != null) return error.Unsupported;
        if (all) |x| {
            const lo = try ctx.add(.{ .op = .iconst, .ty = .f64, .imm = @bitCast(@as(u64, @truncate(x))) });
            const hi = try ctx.add(.{ .op = .iconst, .ty = .f64, .imm = @bitCast(@as(u64, @truncate(x >> 64))) });
            return try ctx.add(.{ .op = .machine, .ty = .v16i8, .a = lo, .b = hi, .imm = join_halves });
        }
        var v = try ctx.add(.{ .op = .machine, .ty = .v16i8, .a = try e.coerce(ctx, xs[0], t.kind), .imm = @backingInt(t.splat) });
        for (xs[1..t.lanes], 1..) |x, k| {
            if (x == xs[0]) continue;
            v = try ctx.add(.{ .op = .machine, .ty = .v16i8, .a = v, .b = try e.coerce(ctx, x, t.kind), .imm = @backingInt(t.replace), .scale = @intCast(k) });
        }
        return v;
    }
    if (std.mem.startsWith(u8, name, "shuffle.")) {
        const n = std.fmt.parseInt(u32, name[8..], 10) catch return error.Unsupported;
        if (n < 2 or n > 16 or !std.math.isPowerOfTwo(n)) return error.Unsupported;
        const a = try e.coerce(ctx, try e.value(it.next() orelse return error.Unsupported), .q);
        const b = try e.coerce(ctx, try e.value(it.next() orelse return error.Unsupported), .q);
        const size = 16 / n;
        var imm: u64 = @backingInt(Op.i8x16_shuffle);
        var aux: u32 = 0;
        for (0..n) |j| {
            const x = try e.number(it.next() orelse return error.Unsupported);
            if (x < 0 or x >= 2 * n) {
                e.problem = "this number, which the instruction cannot hold";
                return error.Unsupported;
            }
            for (0..size) |s| {
                const k = j * size + s;
                const from: u32 = @intCast(@as(u32, @intCast(x)) * size + s);
                if (k < 10) imm |= @as(u64, from) << @intCast(number_bits + 5 * k) else aux |= from << @intCast(5 * (k - 10));
            }
        }
        if (it.next() != null) return error.Unsupported;
        return try ctx.add(.{ .op = .machine, .ty = .v16i8, .a = a, .b = b, .imm = @bitCast(imm), .aux = aux });
    }
    return null;
}

test "every instruction with a name has types and a number" {
    var count: u32 = 0;
    for (std.enums.values(Op)) |op| {
        const n = @backingInt(op);
        if (n < @backingInt(Op.i8x16_swizzle) or n >= @backingInt(Op.address)) continue;
        try std.testing.expect(as.sigOf(op, .i32) != null);
        try std.testing.expect(n < 1 << number_bits);
        try std.testing.expectEqual(op, opOf(n));
        count += 1;
    }
    try std.testing.expectEqual(@as(u32, 232), count);
    try std.testing.expectEqual(@as(?i64, @backingInt(Op.i16x8_extadd_pairwise_i8x16_s)), find("i16x8.extadd_pairwise_i8x16_s"));
    try std.testing.expectEqual(@as(?i64, null), find("i8x16.shuffle"));
    try std.testing.expectEqual(@as(?i64, null), find("i32.add"));
    try std.testing.expectEqual(@as(?i64, null), find("f16x8.add"));
}
