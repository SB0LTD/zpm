//! @zpm/cxx: numbers in the optimizer's IR: conversions, arithmetic and comparisons of every width.
//! The same code as for C (cfront/Lower.sig in Sig), so that both languages compute alike.
//! The functions are methods of `Lower`.

const std = @import("std");
const opt = @import("opt");
const lex = @import("lex.sig");
const lower = @import("lower.sig");
const ir = opt.ir;
const V = ir.V;
const Ty = ir.Ty;
const Cc = ir.Cc;
const Loc = ir.Loc;
const none = ir.none;
const m68k_long = opt.m68k_long;
const Kind = lex.Kind;
const Lower = lower.Lower;
const Error = lower.Error;
const Rep = lower.Rep;
const Int = lower.Int;
const Ref = lower.Ref;
const Value = lower.Value;
const at = lower.at;
const u64_int = lower.u64_int;
const i32_rep = lower.i32_rep;
const i64_rep = lower.i64_rep;

// ---- conversions ----

/// To an integer of up to 64 bits, from one of any size or a float.
pub fn toInt(l: *Lower, x: Value, from: Rep, to: Int) Error!V {
    switch (from) {
        .int => |i| return l.wrap(try l.resize(x.v, i, to.ty), to, i),
        .wide => return l.wrap(try l.resize(x.pair[0], u64_int, to.ty), to, null),
        .flt => |t| {
            if (to.ty.size() == 8 and !to.signed) return l.floatToU64(x.v, t);
            if (to.ty.size() == 4 and !to.signed) return l.conv(.trunc, .i32, .i64, try l.conv(.fptosi, .i64, t, x.v));
            const wide: Ty = if (to.ty == .i64) .i64 else .i32;
            const v = try l.conv(.fptosi, wide, t, x.v);
            return l.wrap(if (to.ty.size() < 4) try l.conv(.trunc, to.ty, .i32, v) else v, to, null);
        },
        .x87 => return l.wrap(if (l.m.arch == .m68k) try m68k_long.toInt(l, x.at, to.ty, to.signed, try l.temp(8, 8)) else try l.x87ToInt(x.at, to), to, null),
        .quad => {
            const name = if (to.ty.size() == 8) (if (to.signed) "__fixtfdi" else "__fixunstfdi") else if (to.signed or to.ty.size() < 4) "__fixtfsi" else "__fixunstfsi";
            const r: Rep = if (to.ty.size() == 8) i64_rep else i32_rep;
            const v = (try l.callNamed(name, r, &.{x}, &.{.quad})).v;
            return l.wrap(if (to.ty.size() < 4) try l.conv(.trunc, to.ty, .i32, v) else v, to, null);
        },
        .half => return l.toInt(.{ .v = try l.halfToFloat(x.v) }, .{ .flt = .f32 }, to),
        .none, .mem => return error.Unsupported,
    }
}
pub fn resize(l: *Lower, v: V, from: Int, to: Ty) Error!V {
    if (from.ty == to) return v;
    if (from.ty.size() > to.size()) return l.conv(.trunc, to, from.ty, v);
    return l.conv(if (from.signed) .sext else .zext, to, from.ty, v);
}
/// Keeps an odd _BitInt extended to its type.
pub fn wrap(l: *Lower, v: V, to: Int, from: ?Int) Error!V {
    const spare = to.ty.bits() - @min(to.bits, to.ty.bits());
    if (spare == 0) return v;
    if (from) |i| if (i.bits < to.bits and (!i.signed or to.signed)) return v;
    return l.binc(if (to.signed) .sar else .shr, to.ty, try l.binc(.shl, to.ty, v, spare), spare);
}
pub fn wrapWide(l: *Lower, p: [2]V, to: Int) Error![2]V {
    const spare = 128 - @as(i64, to.bits);
    if (spare == 0) return p;
    return .{ p[0], try l.binc(if (to.signed) .sar else .shr, .i64, try l.binc(.shl, .i64, p[1], spare), spare) };
}

pub fn toWide(l: *Lower, x: Value, from: Rep, to: Int) Error![2]V {
    switch (from) {
        .int => |i| {
            const lo = try l.resize(x.v, i, .i64);
            return l.wrapWide(.{ lo, if (i.signed) try l.binc(.sar, .i64, lo, 63) else try l.con(.i64, 0) }, to);
        },
        .wide => return l.wrapWide(x.pair, to),
        .flt, .x87, .quad => {
            const name = switch (from) {
                .flt => |t| if (t == .f32) (if (to.signed) "__fixsfti" else "__fixunssfti") else if (to.signed) "__fixdfti" else "__fixunsdfti",
                .x87 => if (to.signed) "__fixxfti" else "__fixunsxfti",
                else => if (to.signed) "__fixtfti" else "__fixunstfti",
            };
            return l.wrapWide((try l.callNamed(name, .{ .wide = to }, &.{x}, &.{from})).pair, to);
        },
        .half => return l.toWide(.{ .v = try l.halfToFloat(x.v) }, .{ .flt = .f32 }, to),
        else => return error.Unsupported,
    }
}

/// Numbers above the largest signed one are read after subtracting it.
pub fn floatToU64(l: *Lower, x: V, t: Ty) Error!V {
    const big = try l.floatCon(t, if (t == .f32) 0x5f00_0000 else 0x43e0_0000_0000_0000);
    const slot = try l.newSlot(8, 8);
    const high = try l.newBlock();
    const low = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(try l.cmp(.uge, t, x, big), high, low, 1);
    l.cur = high;
    const y = try l.conv(.fptosi, .i64, t, try l.bin(.fsub, t, x, big));
    try l.store(.i64, try l.slotRef(slot), try l.bin(.xor, .i64, y, try l.con(.i64, std.math.minInt(i64))), false);
    try l.enter(end);
    l.cur = low;
    try l.store(.i64, try l.slotRef(slot), try l.conv(.fptosi, .i64, t, x), false);
    try l.enter(end);
    return l.load(.i64, try l.slotRef(slot), false);
}
pub fn u64ToFloat(l: *Lower, x: V, t: Ty) Error!V {
    const slot = try l.newSlot(8, 8);
    const high = try l.newBlock();
    const low = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(try l.cmpc(.slt, .i64, x, 0), high, low, 1);
    l.cur = high;
    // Half of it, with the lost bit kept for the rounding.
    const half = try l.bin(.@"or", .i64, try l.binc(.shr, .i64, x, 1), try l.binc(.@"and", .i64, x, 1));
    const h = try l.conv(.sitofp, t, .i64, half);
    try l.store(t, try l.slotRef(slot), try l.bin(.fadd, t, h, h), false);
    try l.enter(end);
    l.cur = low;
    try l.store(t, try l.slotRef(slot), try l.conv(.sitofp, t, .i64, x), false);
    try l.enter(end);
    return l.load(t, try l.slotRef(slot), false);
}

// ---- 16 bits ----
// A _Float16 is computed with as a float, which holds the result of one step well enough that rounding
// it a second time gives the right one. No processor and no library is asked for the conversions: not
// all have them.

pub fn halfToFloat(l: *Lower, x: V) Error!V {
    const bits = try l.conv(.zext, .i32, .i16, x);
    const size = try l.binc(.@"and", .i32, bits, 0x7fff);
    // The exponent is too small by 112 then; the product (with 2^112) is exact, for subnormal numbers too.
    const moved = try l.conv(.bitcast, .f32, .i32, try l.binc(.shl, .i32, size, 13));
    const product = try l.conv(.bitcast, .i32, .f32, try l.bin(.fmul, .f32, moved, try l.floatCon(.f32, 0x7780_0000)));
    // Infinity and what is no number.
    const top = try l.sel(.i32, try l.cmpc(.sge, .i32, size, 0x7c00), try l.con(.i32, 0x7f80_0000), try l.con(.i32, 0));
    const sign = try l.binc(.shl, .i32, try l.binc(.shr, .i32, bits, 15), 31);
    return l.conv(.bitcast, .f32, .i32, try l.bin(.@"or", .i32, try l.bin(.@"or", .i32, product, top), sign));
}

/// The nearest _Float16; of two that are as near the even one.
fn doubleToHalf(l: *Lower, x: V) Error!V {
    const memory = try l.temp(8, 8);
    try l.store(.f64, memory, x, false);
    const bits = try l.load(.i64, memory, false);
    const size = try l.bin(.@"and", .i64, bits, try l.con(.i64, std.math.maxInt(i64)));
    // 2^(e + 42), where 2^e is the exponent of the number or -14, the smallest of a half: added to it,
    // all that has no place in a half is rounded away.
    const own = try l.bin(.@"and", .i64, bits, try l.con(.i64, 0x7ff << 52));
    const least = try l.con(.i64, (1023 - 14) << 52);
    const e = try l.sel(.i64, try l.cmp(.slt, .i64, own, least), least, own);
    const one = try l.bin(.add, .i64, e, try l.con(.i64, 42 << 52));
    try l.store(.i64, memory, size, false);
    const positive = try l.load(.f64, memory, false);
    try l.store(.i64, memory, one, false);
    const sum = try l.bin(.fadd, .f64, positive, try l.load(.f64, memory, false));
    try l.store(.f64, memory, sum, false);
    const digits = try l.bin(.sub, .i64, try l.load(.i64, memory, false), one);
    // The first digit counts one up in the exponent.
    const exponent = try l.binc(.shl, .i64, try l.binc(.shr, .i64, try l.bin(.sub, .i64, e, least), 52), 10);
    const small = try l.conv(.trunc, .i32, .i64, try l.bin(.add, .i64, exponent, digits));
    const payload = try l.binc(.@"and", .i32, try l.conv(.trunc, .i32, .i64, try l.binc(.shr, .i64, size, 42)), 0x1ff);
    const nothing = try l.binc(.@"or", .i32, payload, 0x7e00);
    const large = try l.sel(.i32, try l.cmp(.sgt, .i64, size, try l.con(.i64, 0x7ff << 52)), nothing, try l.con(.i32, 0x7c00));
    const r = try l.sel(.i32, try l.cmp(.sge, .i64, size, try l.con(.i64, (1023 + 16) << 52)), large, small);
    const sign = try l.conv(.trunc, .i32, .i64, try l.binc(.shl, .i64, try l.binc(.shr, .i64, bits, 63), 15));
    return l.conv(.trunc, .i16, .i32, try l.bin(.@"or", .i32, r, sign));
}

/// A long double as a double whose last bit says that something was cut off: rounding that to a half gives the
/// same as rounding the long double at once.
fn oddDouble(l: *Lower, x: Value, from: Rep) Error!V {
    const f: Rep = .{ .flt = .f64 };
    const d = (try l.convert(x, from, f)).v;
    const back = try l.convert(.{ .v = d }, f, from);
    const memory = try l.temp(8, 8);
    try l.store(.f64, memory, d, false);
    const bits = try l.load(.i64, memory, false);
    // An even one that is not exact gives way to its neighbour on the side of `x`.
    const inexact = try compare(l, .bang_equal, from, back, x);
    const even = try l.cmpc(.eq, .i64, try l.binc(.@"and", .i64, bits, 1), 0);
    const less = try compare(l, .less, from, back, x);
    const negative = try l.cmpc(.slt, .i64, bits, 0);
    // Farther from zero, which is one up in the bits.
    const up = try l.bin(.xor, .i8, less, negative);
    const next = try l.sel(.i64, up, try l.binc(.add, .i64, bits, 1), try l.binc(.add, .i64, bits, -1));
    try l.store(.i64, memory, try l.sel(.i64, try l.bin(.@"and", .i8, inexact, even), next, bits), false);
    return l.load(.f64, memory, false);
}

// ---- from any to any ----

pub fn convert(l: *Lower, x: Value, from: Rep, to: Rep) Error!Value {
    switch (to) {
        .none => return .none,
        .int => |i| return .{ .v = try l.toInt(x, from, i) },
        .wide => |i| return .{ .pair = try l.toWide(x, from, i) },
        .flt => |t| switch (from) {
            .int => |i| {
                if (i.ty == .i64 and !i.signed) return .{ .v = try l.u64ToFloat(x.v, t) };
                const wide: Ty = if (i.ty == .i64 or (i.ty == .i32 and !i.signed)) .i64 else .i32;
                return .{ .v = try l.conv(.sitofp, t, wide, try l.resize(x.v, i, wide)) };
            },
            .wide => |i| return l.callNamed(if (t == .f32) (if (i.signed) "__floattisf" else "__floatuntisf") else if (i.signed) "__floattidf" else "__floatuntidf", to, &.{x}, &.{from}),
            .flt => |s| return .{ .v = if (s == t) x.v else try l.conv(if (t == .f64) .fpext else .fptrunc, t, s, x.v) },
            .x87 => {
                if (l.m.arch == .m68k) return .{ .v = try m68k_long.toFloat(l, t, x.at, try l.temp(8, 8)) };
                const d = try l.temp(8, 8);
                try l.x87(if (t == .f32) "\tfldt (%rcx)\n\tfstps (%rax)\n" else "\tfldt (%rcx)\n\tfstpl (%rax)\n", d, x.at, null);
                return .{ .v = try l.load(t, d, false) };
            },
            .quad => return l.callNamed(if (t == .f32) "__trunctfsf2" else "__trunctfdf2", to, &.{x}, &.{from}),
            .half => {
                const v = try l.halfToFloat(x.v);
                return .{ .v = if (t == .f32) v else try l.conv(.fpext, .f64, .f32, v) };
            },
            else => return error.Unsupported,
        },
        .half => switch (from) {
            .half => return x,
            .x87, .quad => return .{ .v = try doubleToHalf(l, try oddDouble(l, x, from)) },
            // Integers that a double does not hold are infinite here.
            else => return .{ .v = try doubleToHalf(l, (try l.convert(x, from, .{ .flt = .f64 })).v) },
        },
        .x87 => {
            if (l.m.arch == .m68k) {
                if (from == .x87) return x;
                const d = try l.temp(12, 4);
                const s = try l.temp(8, 8);
                switch (from) {
                    .flt => |t| try m68k_long.fromFloat(l, t, x.v, s, d),
                    .int => |i| try m68k_long.fromInt(l, try l.resize(x.v, i, .i64), i.signed or i.ty != .i64, s, d),
                    .wide => |i| return l.callNamed(if (i.signed) "__floattixf" else "__floatuntixf", to, &.{x}, &.{from}),
                    .quad => return l.callNamed("__trunctfxf2", to, &.{x}, &.{from}),
                    else => return error.Unsupported,
                }
                return .{ .at = d };
            }
            const d = try l.temp(16, 16);
            switch (from) {
                .x87 => return x,
                .flt => |t| {
                    const s = try l.temp(8, 8);
                    try l.store(t, s, x.v, false);
                    try l.x87(if (t == .f32) "\tflds (%rcx)\n\tfstpt (%rax)\n" else "\tfldl (%rcx)\n\tfstpt (%rax)\n", d, s, null);
                },
                .int => |i| {
                    const s = try l.temp(8, 8);
                    try l.store(.i64, s, try l.resize(x.v, i, .i64), false);
                    if (i.ty == .i64 and !i.signed) {
                        // The top bit was taken for a sign: add 2^64.
                        const c = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.constant(&.{ 0, 0, 0, 0, 0, 0, 0x80, 0x5f }, 8) });
                        try l.x87("\tfildll (%rcx)\n\tcmpl $0, 4(%rcx)\n\tjns 1f\n\tfadds 4(%rdx)\n1:\tfstpt (%rax)\n", d, s, .{ .p = c });
                    } else try l.x87("\tfildll (%rcx)\n\tfstpt (%rax)\n", d, s, null);
                },
                .wide => |i| return l.callNamed(if (i.signed) "__floattixf" else "__floatuntixf", to, &.{x}, &.{from}),
                .quad => return l.callNamed("__trunctfxf2", to, &.{x}, &.{from}),
                .half => return l.convert(.{ .v = try l.halfToFloat(x.v) }, .{ .flt = .f32 }, to),
                else => return error.Unsupported,
            }
            return .{ .at = d };
        },
        .quad => switch (from) {
            .quad => return x,
            .flt => |t| return l.callNamed(if (t == .f32) "__extendsftf2" else "__extenddftf2", to, &.{x}, &.{from}),
            .x87 => return l.callNamed("__extendxftf2", to, &.{x}, &.{from}),
            .half => return l.convert(.{ .v = try l.halfToFloat(x.v) }, .{ .flt = .f32 }, to),
            .int => |i| {
                const wide = i.ty == .i64;
                const v = if (wide) x.v else try l.resize(x.v, i, .i32);
                const signed = i.signed or i.ty.size() < 4;
                return l.callNamed(if (wide) (if (signed) "__floatditf" else "__floatunditf") else if (signed) "__floatsitf" else "__floatunsitf", to, &.{.{ .v = v }}, &.{if (wide) i64_rep else i32_rep});
            },
            .wide => |i| return l.callNamed(if (i.signed) "__floattitf" else "__floatuntitf", to, &.{x}, &.{from}),
            else => return error.Unsupported,
        },
        .mem => return error.Unsupported,
    }
}

/// Instructions of the x87: `rax` the result's address, `rcx` and `rdx` the operands'.
pub fn x87(l: *Lower, text: []const u8, d: Ref, a: Ref, b: ?Ref) Error!void {
    try l.needX87();
    var args: [3][2]u32 = undefined;
    args[0] = .{ try l.addr(d), Loc.gp(0) };
    args[1] = .{ try l.addr(a), Loc.gp(1) };
    if (b) |x| args[2] = .{ try l.addr(x), Loc.gp(2) };
    _ = try l.blob(text, args[0..if (b != null) 3 else 2], .{});
}
pub fn x87ToInt(l: *Lower, x: Ref, to: Int) Error!V {
    try l.needX87();
    const d = try l.temp(16, 8);
    const cut = "\tfldt (%rcx)\n\tfnstcw 8(%rax)\n\tmovzwl 8(%rax), %edx\n\torl $0xc00, %edx\n\tmovw %dx, 10(%rax)\n\tfldcw 10(%rax)\n\tfistpll (%rax)\n\tfldcw 8(%rax)\n";
    const args = [_][2]u32{ .{ try l.addr(d), Loc.gp(0) }, .{ try l.addr(x), Loc.gp(1) } };
    if (to.ty != .i64 or to.signed) {
        _ = try l.blob(cut, &args, .{ .gp = 1 << 2 });
        const v = try l.load(.i64, d, false);
        return if (to.ty == .i64) v else l.conv(.trunc, to.ty, .i64, v);
    }
    // From 2^63 up: without that bit, which comes back afterwards.
    const c = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.constant(&.{ 0, 0, 0, 0x5f }, 4) });
    const text = "\tfldt (%rcx)\n\tflds (%rdx)\n\txorl %ecx, %ecx\n\tfucomi %st(1), %st\n\tja 1f\n\tfsubr %st(1), %st\n\tfxch %st(1)\n\tmovl $0x80000000, %ecx\n1:\tfstp %st(0)\n" ++
        "\tfnstcw 8(%rax)\n\tmovzwl 8(%rax), %edx\n\torl $0xc00, %edx\n\tmovw %dx, 10(%rax)\n\tfldcw 10(%rax)\n\tfistpll (%rax)\n\tfldcw 8(%rax)\n\txorl %ecx, 4(%rax)\n";
    _ = try l.blob(text, &.{ args[0], args[1], .{ c, Loc.gp(2) } }, .{ .gp = (1 << 1) | (1 << 2) });
    return l.load(.i64, d, false);
}

/// 0 or 1 in 8 bits.
pub fn truth(l: *Lower, x: Value, rep: Rep) Error!V {
    return switch (rep) {
        .int => |i| l.cmpc(.ne, i.ty, x.v, 0),
        .wide => l.cmpc(.ne, .i64, try l.bin(.@"or", .i64, x.pair[0], x.pair[1]), 0),
        .flt => |t| l.cmp(.ne, t, x.v, try l.floatCon(t, 0)),
        .half => l.cmpc(.ne, .i16, try l.binc(.@"and", .i16, x.v, 0x7fff), 0),
        .x87, .quad => blk: {
            const zero = try l.temp(16, 16);
            try l.clear(zero, 16);
            break :blk l.compare(.bang_equal, rep, x, .{ .at = zero });
        },
        .none, .mem => error.Unsupported,
    };
}

// ---- arithmetic ----

pub fn arith(l: *Lower, op: Kind, rep: Rep, a: Value, b: Value) Error!Value {
    switch (rep) {
        .int => |i| return .{ .v = try l.intArith(op, i, a.v, b.v) },
        .flt => |t| return .{ .v = try l.bin(switch (op) {
            .plus => .fadd,
            .minus => .fsub,
            .star => .fmul,
            .slash => .fdiv,
            else => return error.Unsupported,
        }, t, a.v, b.v) },
        .wide => |i| return .{ .pair = try l.wideArith(op, i, a.pair, b.pair) },
        .x87 => {
            if (l.m.arch == .m68k) {
                const d = try l.temp(12, 4);
                try m68k_long.arith(l, switch (op) {
                    .plus => .add,
                    .minus => .sub,
                    .star => .mul,
                    .slash => .div,
                    else => return error.Unsupported,
                }, a.at, b.at, d);
                return .{ .at = d };
            }
            const d = try l.temp(16, 16);
            const ins = switch (op) {
                .plus => "fadd",
                .minus => "fsub",
                .star => "fmul",
                .slash => "fdiv",
                else => return error.Unsupported,
            };
            // With the result on top of the stack the names of all assemblers agree.
            const text = try l.format("\tfldt (%rdx)\n\tfldt (%rcx)\n\t{s} %st(1), %st\n\tfstpt (%rax)\n\tfstp %st(0)\n", .{ins});
            try l.x87(text, d, a.at, b.at);
            return .{ .at = d };
        },
        .quad => return l.callNamed(switch (op) {
            .plus => "__addtf3",
            .minus => "__subtf3",
            .star => "__multf3",
            .slash => "__divtf3",
            else => return error.Unsupported,
        }, .quad, &.{ a, b }, &.{ .quad, .quad }),
        .half => {
            const f: Rep = .{ .flt = .f32 };
            const r = try l.arith(op, f, .{ .v = try l.halfToFloat(a.v) }, .{ .v = try l.halfToFloat(b.v) });
            return l.convert(r, f, .half);
        },
        .none, .mem => return error.Unsupported,
    }
}

pub fn intArith(l: *Lower, op: Kind, i: Int, a: V, b: V) Error!V {
    const ty = i.ty;
    const checked = l.m.o.trap_undefined and i.signed and i.bits == ty.bits() and ty.size() >= 4;
    const o: ir.Op = switch (op) {
        .plus => .add,
        .minus => .sub,
        .star => .mul,
        .amp => return l.bin(.@"and", ty, a, b),
        .pipe => return l.bin(.@"or", ty, a, b),
        .caret => return l.bin(.xor, ty, a, b),
        .slash, .percent => {
            if (l.m.o.trap_undefined) {
                try l.check(try l.cmpc(.eq, ty, b, 0));
                if (i.signed) {
                    const low = try l.cmp(.eq, ty, a, try l.con(ty, @as(i64, std.math.minInt(i64)) >> @intCast(64 - ty.bits())));
                    try l.check(try l.bin(.@"and", .i8, low, try l.cmpc(.eq, ty, b, -1)));
                }
            }
            const div = op == .slash;
            return l.wrap(try l.bin(if (i.signed) (if (div) .sdiv else .srem) else if (div) .udiv else .urem, ty, a, b), i, null);
        },
        .less_less => {
            if (l.m.o.trap_undefined) try l.check(try l.cmpc(.uge, ty, b, i.bits));
            const r = try l.bin(.shl, ty, a, b);
            if (checked) try l.check(try l.cmp(.ne, ty, try l.bin(.sar, ty, r, b), a));
            return l.wrap(r, i, null);
        },
        .greater_greater => {
            if (l.m.o.trap_undefined) try l.check(try l.cmpc(.uge, ty, b, i.bits));
            return l.bin(if (i.signed) .sar else .shr, ty, a, b);
        },
        else => return error.Unsupported,
    };
    const r = try l.add(.{ .op = o, .ty = ty, .a = a, .b = b, .flags = .{ .nsw = i.signed and i.bits == ty.bits() and !l.m.o.wrapv and !checked } });
    if (checked) try l.check(try l.overflows(op, i, a, b, r));
    return l.wrap(r, i, null);
}

/// Whether `r`, the wrapped result, is not the true one. For integers as wide as their type.
pub fn overflows(l: *Lower, op: Kind, i: Int, a: V, b: V, r: V) Error!V {
    const ty = i.ty;
    switch (op) {
        .plus => {
            if (!i.signed) return l.cmp(.ult, ty, r, a);
            const x = try l.bin(.@"and", ty, try l.bin(.xor, ty, a, r), try l.bin(.xor, ty, b, r));
            return l.cmpc(.slt, ty, x, 0);
        },
        .minus => {
            if (!i.signed) return l.cmp(.ult, ty, a, b);
            const x = try l.bin(.@"and", ty, try l.bin(.xor, ty, a, b), try l.bin(.xor, ty, a, r));
            return l.cmpc(.slt, ty, x, 0);
        },
        .star => {
            if (ty == .i64) {
                const h = try l.bin(if (i.signed) .mulhs else .mulhu, ty, a, b);
                if (!i.signed) return l.cmpc(.ne, ty, h, 0);
                return l.cmp(.ne, ty, h, try l.binc(.sar, ty, r, 63));
            }
            const e: ir.Op = if (i.signed) .sext else .zext;
            const w = try l.bin(.mul, .i64, try l.conv(e, .i64, ty, a), try l.conv(e, .i64, ty, b));
            return l.cmp(.ne, .i64, w, try l.conv(e, .i64, ty, r));
        },
        else => return error.Unsupported,
    }
}

pub fn wideArith(l: *Lower, op: Kind, i: Int, a: [2]V, b: [2]V) Error![2]V {
    const t: Ty = .i64;
    switch (op) {
        .amp, .pipe, .caret => {
            const o: ir.Op = switch (op) {
                .amp => .@"and",
                .pipe => .@"or",
                else => .xor,
            };
            return .{ try l.bin(o, t, a[0], b[0]), try l.bin(o, t, a[1], b[1]) };
        },
        .plus => {
            const lo = try l.bin(.add, t, a[0], b[0]);
            const carry = try l.conv(.zext, t, .i8, try l.cmp(.ult, t, lo, a[0]));
            return l.wrapWide(.{ lo, try l.bin(.add, t, try l.bin(.add, t, a[1], b[1]), carry) }, i);
        },
        .minus => {
            const borrow = try l.conv(.zext, t, .i8, try l.cmp(.ult, t, a[0], b[0]));
            return l.wrapWide(.{ try l.bin(.sub, t, a[0], b[0]), try l.bin(.sub, t, try l.bin(.sub, t, a[1], b[1]), borrow) }, i);
        },
        .star => {
            const h = try l.bin(.mulhu, t, a[0], b[0]);
            const x = try l.bin(.add, t, try l.bin(.mul, t, a[0], b[1]), try l.bin(.mul, t, a[1], b[0]));
            return l.wrapWide(.{ try l.bin(.mul, t, a[0], b[0]), try l.bin(.add, t, h, x) }, i);
        },
        .slash, .percent => {
            const name = if (op == .slash) (if (i.signed) "__divti3" else "__udivti3") else if (i.signed) "__modti3" else "__umodti3";
            const r: Rep = .{ .wide = i };
            return l.wrapWide((try l.callNamed(name, r, &.{ .{ .pair = a }, .{ .pair = b } }, &.{ r, r })).pair, i);
        },
        .less_less, .greater_greater => {
            // The count is small: its lower half says all.
            const n = b[0];
            const far = try l.cmpc(.ne, t, try l.binc(.@"and", t, n, 64), 0);
            const k = try l.binc(.@"and", t, n, 63);
            const left = op == .less_less;
            const from = if (left) a[0] else a[1];
            const into_ = if (left) a[1] else a[0];
            const o: ir.Op = if (left) .shl else .shr;
            const back: ir.Op = if (left) .shr else .shl;
            // What crosses over: shifted by 1 and then by 63 - k, so that k = 0 gives nothing.
            const cross = try l.bin(back, t, try l.binc(back, t, from, 1), try l.binc(.xor, t, k, 63));
            const near_into = try l.bin(.@"or", t, try l.bin(o, t, into_, k), cross);
            const edge: ir.Op = if (!left and i.signed) .sar else o;
            const near_from = try l.bin(edge, t, from, k);
            const rest = if (!left and i.signed) try l.binc(.sar, t, from, 63) else try l.con(t, 0);
            const r_into = try l.sel(t, far, near_from, near_into);
            const r_from = try l.sel(t, far, rest, near_from);
            return l.wrapWide(if (left) .{ r_from, r_into } else .{ r_into, r_from }, i);
        },
        else => return error.Unsupported,
    }
}

/// 0 or 1 in 8 bits.
pub fn compare(l: *Lower, op: Kind, rep: Rep, a: Value, b: Value) Error!V {
    const signed = switch (rep) {
        .int, .wide => |i| i.signed,
        else => false,
    };
    const cc: Cc = switch (op) {
        .equal_equal => .eq,
        .bang_equal => .ne,
        .less => if (signed) .slt else .ult,
        .less_equal => if (signed) .sle else .ule,
        .greater => if (signed) .sgt else .ugt,
        .greater_equal => if (signed) .sge else .uge,
        else => return error.Unsupported,
    };
    switch (rep) {
        .int => |i| return l.cmp(cc, i.ty, a.v, b.v),
        .flt => |t| return l.cmp(cc, t, a.v, b.v),
        .wide => {
            if (cc == .eq or cc == .ne) {
                const x = try l.bin(.@"or", .i64, try l.bin(.xor, .i64, a.pair[0], b.pair[0]), try l.bin(.xor, .i64, a.pair[1], b.pair[1]));
                return l.cmpc(cc, .i64, x, 0);
            }
            // The upper halves decide unless they are equal.
            const low: Cc = switch (cc) {
                .slt => .ult,
                .sle => .ule,
                .sgt => .ugt,
                .sge => .uge,
                else => cc,
            };
            const same = try l.cmp(.eq, .i64, a.pair[1], b.pair[1]);
            return l.sel(.i8, same, try l.cmp(low, .i64, a.pair[0], b.pair[0]), try l.cmp(cc, .i64, a.pair[1], b.pair[1]));
        },
        .x87 => {
            if (l.m.arch == .m68k) return m68k_long.compare(l, cc, a.at, b.at);
            try l.needX87();
            // Unordered sets carry: only "above" and "above or equal" are safe.
            const swap = cc == .ult or cc == .ule;
            const take = switch (cc) {
                .eq => "\tsetnp %cl\n\tsete %al\n\tandb %cl, %al\n",
                .ne => "\tsetp %cl\n\tsetne %al\n\torb %cl, %al\n",
                .ugt, .ult => "\tseta %al\n",
                else => "\tsetae %al\n",
            };
            const text = try l.format("\tfldt (%rdx)\n\tfldt (%rcx)\n\tfucomip %st(1), %st\n\tfstp %st(0)\n{s}", .{take});
            const x = try l.addr(if (swap) b.at else a.at);
            const y = try l.addr(if (swap) a.at else b.at);
            return (try l.blob(text, &.{ .{ x, Loc.gp(1) }, .{ y, Loc.gp(2) } }, .{ .gp = 2, .ret = .{ .{ .ty = .i8, .loc = Loc.gp(0) }, .{} } }))[0];
        },
        .quad => {
            const name, const c: Cc = switch (cc) {
                .eq => .{ "__eqtf2", .eq },
                .ne => .{ "__netf2", .ne },
                .ult => .{ "__lttf2", .slt },
                .ule => .{ "__letf2", .sle },
                .ugt => .{ "__gttf2", .sgt },
                else => .{ "__getf2", .sge },
            };
            // Those of SPARC say yes or no.
            return l.cmpc(if (l.m.arch == .sparc64) .ne else c, .i32, (try l.callNamed(name, i32_rep, &.{ a, b }, &.{ .quad, .quad })).v, 0);
        },
        .half => return l.cmp(cc, .f32, try l.halfToFloat(a.v), try l.halfToFloat(b.v)),
        .none, .mem => return error.Unsupported,
    }
}

pub fn negate(l: *Lower, rep: Rep, x: Value) Error!Value {
    switch (rep) {
        .int => |i| return .{ .v = try l.intArith(.minus, i, try l.con(i.ty, 0), x.v) },
        .flt => |t| return .{ .v = try l.un(.fneg, t, x.v) },
        .wide => |i| {
            const z = try l.con(.i64, 0);
            return .{ .pair = try l.wideArith(.minus, i, .{ z, z }, x.pair) };
        },
        .x87, .quad => {
            const d = try l.temp(16, 16);
            try l.copy(d, x.at, if (rep == .x87 and l.ptr == .i32) 12 else 16);
            const top: i64 = if (l.isBig()) 0 else if (rep == .x87) 9 else 15;
            const b = try l.load(.i8, at(d, top), false);
            try l.store(.i8, at(d, top), try l.binc(.xor, .i8, b, 0x80), false);
            return .{ .at = d };
        },
        .half => return .{ .v = try l.binc(.xor, .i16, x.v, -0x8000) },
        .none, .mem => return error.Unsupported,
    }
}
