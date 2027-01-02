//! @zpm/cxx: `long double` of 80 bits where no register for floats may be used: functions of
//! compiler_rt do what the x87 or the 68881 would. As an argument it is a struct of the digits and
//! of sign and exponent then (`cabi.State.soft`), which is what those functions expect.

const opt = @import("opt");
const lex = @import("lex.sig");
const lower = @import("lower.sig");

const V = opt.ir.V;
const Ty = opt.ir.Ty;
const Lower = lower.Lower;
const Value = lower.Value;
const Int = lower.Int;
const Rep = lower.Rep;
const Error = lower.Error;

/// Whether the target passes floats in general registers: if only the options of this file forbid
/// the others, the library still wants them.
pub fn on(l: *const Lower) bool {
    return l.m.o.soft;
}

pub fn toInt(l: *Lower, x: Value, to: Int) Error!V {
    const size = to.ty.size();
    const rep: Rep = if (size == 8) lower.i64_rep else lower.i32_rep;
    const name = if (size == 8) (if (to.signed) "__fixxfdi" else "__fixunsxfdi") else if (to.signed or size < 4) "__fixxfsi" else "__fixunsxfsi";
    const v = (try l.callNamed(name, rep, &.{x}, &.{.x87})).v;
    return if (size < 4) l.conv(.trunc, to.ty, .i32, v) else v;
}
pub fn toFloat(l: *Lower, x: Value, t: Ty) Error!Value {
    return l.callNamed(if (t == .f32) "__truncxfsf2" else "__truncxfdf2", .{ .flt = t }, &.{x}, &.{.x87});
}
/// Null where the processor makes no difference.
pub fn from(l: *Lower, x: Value, rep: Rep) Error!?Value {
    switch (rep) {
        .flt => |t| return try l.callNamed(if (t == .f32) "__extendsfxf2" else "__extenddfxf2", .x87, &.{x}, &.{rep}),
        .int => |i| {
            const wide = i.ty == .i64;
            const v = if (wide) x.v else try l.resize(x.v, i, .i32);
            const signed = i.signed or i.ty.size() < 4;
            return try l.callNamed(if (wide) (if (signed) "__floatdixf" else "__floatundixf") else if (signed) "__floatsixf" else "__floatunsixf", .x87, &.{.{ .v = v }}, &.{if (wide) lower.i64_rep else lower.i32_rep});
        },
        else => return null,
    }
}
pub fn arith(l: *Lower, op: lex.Kind, a: Value, b: Value) Error!Value {
    return l.callNamed(switch (op) {
        .plus => "__addxf3",
        .minus => "__subxf3",
        .star => "__mulxf3",
        .slash => "__divxf3",
        else => return error.Unsupported,
    }, .x87, &.{ a, b }, &.{ .x87, .x87 });
}
/// 0 or 1 in 8 bits.
pub fn compare(l: *Lower, cc: opt.ir.Cc, a: Value, b: Value) Error!V {
    const name: []const u8, const c: opt.ir.Cc = switch (cc) {
        .eq => .{ "__eqxf2", .eq },
        .ne => .{ "__nexf2", .ne },
        .ult => .{ "__ltxf2", .slt },
        .ule => .{ "__lexf2", .sle },
        .ugt => .{ "__gtxf2", .sgt },
        .uge => .{ "__gexf2", .sge },
        else => return error.Unsupported,
    };
    return l.cmpc(c, .i32, (try l.callNamed(name, lower.i32_rep, &.{ a, b }, &.{ .x87, .x87 })).v, 0);
}
