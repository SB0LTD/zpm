//! `long double` of C and C++ on the 68000 family: the 80 bits of the 68881, 12 bytes in memory (sign
//! and exponent, 16 bits of nothing, the digits), always in memory between two operations.
//!
//! The instructions are text with their addresses in registers: the result's in %a0, the first
//! operand's in %a1, the second one's in %d0, from where it goes to %a1 when the first one is read.
//! Results of functions are in %fp0. The control register is the system's: all digits are kept.
//!
//! `l` is the `Lower` of either front end, whose names are the same; the results' memory (`d`) comes
//! from the caller.

const std = @import("std");
const ir = @import("ir.sig");
const Loc = ir.Loc;
const Ty = ir.Ty;
const V = ir.V;

/// Two operands and what is written besides the result. %a1 always is.
fn run(l: anytype, text: []const u8, d: anytype, a: anytype, b: V, gp: u32, sse: u32) !void {
    const args = [3][2]u32{ .{ try l.addr(d), Loc.gp(8) }, .{ try l.addr(a), Loc.gp(9) }, .{ b, Loc.gp(0) } };
    _ = try l.blob(text, args[0..if (b != ir.none) 3 else 2], .{ .gp = gp | (1 << 9), .sse = sse });
}

/// The bytes of a constant, from those of the number with the lowest one first.
pub fn bytes(from: *const [10]u8) [12]u8 {
    var r: [12]u8 = @splat(0);
    r[0] = from[9];
    r[1] = from[8];
    for (r[4..], 0..) |*x, i| x.* = from[7 - i];
    return r;
}

/// Puts a result where the caller finds it: nothing between this and the return uses floats.
pub fn give(l: anytype, x: anytype) !void {
    _ = try l.blob("\tfmove.x (%a0), %fp0\n", &.{.{ try l.addr(x), Loc.gp(8) }}, .{ .sse = 1 });
}
/// Right behind a call.
pub fn take(l: anytype, to: anytype) !void {
    _ = try l.blob("\tfmove.x %fp0, (%a0)\n", &.{.{ try l.addr(to), Loc.gp(8) }}, .{});
}

/// `s`: 8 bytes of memory.
pub fn toFloat(l: anytype, t: Ty, x: anytype, s: anytype) !V {
    try run(l, if (t == .f32) "\tfmove.x (%a1), %fp0\n\tfmove.s %fp0, (%a0)\n" else "\tfmove.x (%a1), %fp0\n\tfmove.d %fp0, (%a0)\n", s, x, ir.none, 0, 1);
    return l.load(t, s, false);
}
pub fn fromFloat(l: anytype, t: Ty, x: V, s: anytype, d: anytype) !void {
    try l.store(t, s, x, false);
    try run(l, if (t == .f32) "\tfmove.s (%a1), %fp0\n\tfmove.x %fp0, (%a0)\n" else "\tfmove.d (%a1), %fp0\n\tfmove.x %fp0, (%a0)\n", d, s, ir.none, 0, 1);
}

/// From 64 bits: two halves, each read as a number with a sign, which 2^32 takes away again. Both
/// halves and their sum have no more digits than there is room for.
pub fn fromInt(l: anytype, x: V, signed: bool, s: anytype, d: anytype) !void {
    try l.store(.i64, s, x, false);
    const two32 = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.constant(&.{ 0x4f, 0x80, 0, 0 }, 4) });
    // The condition is that of `tst`: a move to an address register leaves it alone.
    const head = "\tfmove.l (%a1), %fp0\n\tfmove.l 4(%a1), %fp1\n\tmove.l (%a1), %d1\n\ttst.l 4(%a1)\n\tmove.l %d0, %a1\n\tbge 1f\n\tfadd.s (%a1), %fp1\n1:";
    const tail = "\tfmul.s (%a1), %fp0\n\tfadd.x %fp1, %fp0\n\tfmove.x %fp0, (%a0)\n";
    try run(l, if (signed) head ++ tail else head ++ "\ttst.l %d1\n\tbge 2f\n\tfadd.s (%a1), %fp0\n2:" ++ tail, d, s, two32, 1 << 1, 3);
}
/// Up to 64 bits, the fraction cut off. The processor knows only 32: more are the digits, moved to
/// where the point is.
pub fn toInt(l: anytype, x: anytype, ty: Ty, signed: bool, s: anytype) !V {
    if (ty.size() < 4 or (ty.size() == 4 and signed)) {
        try run(l, "\tfintrz.x (%a1), %fp0\n\tfmove.l %fp0, (%a0)\n", s, x, ir.none, 0, 1);
        const v = try l.load(.i32, s, false);
        return if (ty == .i32) v else l.conv(.trunc, ty, .i32, v);
    }
    var low = x;
    low.off += 4;
    const head = try l.load(.i16, x, false);
    const digits = try l.load(.i64, low, false);
    const exponent = try l.binc(.@"and", .i64, try l.conv(.zext, .i64, .i16, head), 0x7fff);
    // With this exponent the point is behind the last digit.
    const by = try l.bin(.sub, .i64, try l.con(.i64, 0x3fff + 63), exponent);
    const some = try l.bin(.shr, .i64, digits, try l.binc(.@"and", .i64, by, 63));
    const zero = try l.con(.i64, 0);
    const whole = try l.sel(.i64, try l.cmpc(.ult, .i64, by, 64), some, zero);
    const r = try l.sel(.i64, try l.cmpc(.slt, .i16, head, 0), try l.bin(.sub, .i64, zero, whole), whole);
    return if (ty == .i64) r else l.conv(.trunc, ty, .i64, r);
}

pub const Op = enum { add, sub, mul, div };
pub fn arith(l: anytype, op: Op, a: anytype, b: anytype, d: anytype) !void {
    const text: []const u8 = switch (op) {
        inline else => |o| "\tfmove.x (%a1), %fp0\n\tmove.l %d0, %a1\n\tf" ++ @tagName(o) ++ ".x (%a1), %fp0\n\tfmove.x %fp0, (%a0)\n",
    };
    try run(l, text, d, a, try l.addr(b), 0, 1);
}

/// 0 or 1 in 8 bits. What is not ordered is not equal, and nothing else.
pub fn compare(l: anytype, cc: ir.Cc, a: anytype, b: anytype) !V {
    const text: []const u8 = switch (cc) {
        inline else => |c| "\tfmove.x (%a1), %fp0\n\tmove.l %d0, %a1\n\tfcmp.x (%a1), %fp0\n\tfs" ++ switch (c) {
            .eq => "eq",
            .ne => "ne",
            .ult, .slt => "olt",
            .ule, .sle => "ole",
            .ugt, .sgt => "ogt",
            .uge, .sge => "oge",
        } ++ " %d0\n\tneg.b %d0\n",
    };
    return (try l.blob(text, &.{ .{ try l.addr(a), Loc.gp(9) }, .{ try l.addr(b), Loc.gp(0) } }, .{
        .gp = (1 << 9) | (1 << 0),
        .sse = 1,
        .ret = .{ .{ .ty = .i8, .loc = Loc.gp(0) }, .{} },
    }))[0];
}

test "the bytes of a long double" {
    // -1.5L
    try std.testing.expectEqual([12]u8{ 0xbf, 0xff, 0, 0, 0xc0, 0, 0, 0, 0, 0, 0, 0 }, bytes(&.{ 0, 0, 0, 0, 0, 0, 0, 0xc0, 0xff, 0xbf }));
}
