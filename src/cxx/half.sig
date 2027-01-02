//! @zpm/cxx: `_Float16`: numbers of 16 bits. They live in general registers; all
//! arithmetic is done with `float` and rounded once more, which gives the same result as rounding
//! only once, because `float` has more than twice as many digits.
//!
//! The conversions are a few instructions on integers, so that no processor needs one for them and
//! no function of a library, whose way to pass such numbers differs from one to the next.

const opt = @import("opt");
const lex = @import("lex.sig");
const lower = @import("lower.sig");
const ir = opt.ir;
const V = ir.V;
const Ty = ir.Ty;
const Lower = lower.Lower;
const Error = lower.Error;
const Value = lower.Value;
const Rep = lower.Rep;

const single: Rep = .{ .flt = .f32 };

/// The same number as a `float`.
pub fn widen(l: *Lower, x: V) Error!V {
    const t: Ty = .i32;
    const b = try l.conv(.zext, t, .i16, x);
    const sign = try l.binc(.shl, t, try l.binc(.@"and", t, b, 0x8000), 16);
    const m = try l.binc(.shl, t, try l.binc(.@"and", t, b, 0x7fff), 13);
    // Its exponent counts from 15 and not from 127. The product is right for small numbers too,
    // whose highest digit has no fixed place.
    const n = try l.bin(.fmul, .f32, try l.conv(.bitcast, .f32, t, m), try l.floatCon(.f32, 0x7780_0000));
    // Infinite, or no number: the largest exponent stays the largest.
    const big = try l.binc(.@"or", t, m, 0x7f80_0000);
    const r = try l.sel(t, try l.cmpc(.uge, t, m, 0x7c00 << 13), big, try l.conv(.bitcast, t, .f32, n));
    return l.conv(.bitcast, .f32, t, try l.bin(.@"or", t, r, sign));
}

/// A `float` rounded to the nearest number, to an even one if there are two.
fn round(l: *Lower, x: V) Error!V {
    const t: Ty = .i32;
    const b = try l.conv(.bitcast, t, .f32, x);
    const a = try l.binc(.@"and", t, b, 0x7fff_ffff);
    const sign = try l.binc(.@"and", t, try l.binc(.shr, t, b, 16), 0x8000);
    const nan = try l.cmpc(.ugt, t, a, 0x7f80_0000);
    // Below 2^-14 the result has no exponent of its own: all digits, moved as far as it is small.
    const small = try l.cmpc(.ult, t, a, (127 - 14) << 23);
    const digits = try l.binc(.@"or", t, try l.binc(.@"and", t, a, 0x007f_ffff), 0x0080_0000);
    const far = try l.bin(.sub, t, try l.con(t, 127 + 23 - 24), try l.binc(.shr, t, a, 23));
    // From 25 places on nothing is left; more than 31 no instruction can do.
    const by = try l.sel(t, try l.cmpc(.ugt, t, far, 25), try l.con(t, 25), far);
    const n = try l.sel(t, small, digits, try l.binc(.sub, t, a, (127 - 15) << 23));
    const s = try l.sel(t, small, by, try l.con(t, 13));
    const odd = try l.binc(.@"and", t, try l.bin(.shr, t, n, s), 1);
    const below = try l.binc(.sub, t, try l.bin(.shl, t, try l.con(t, 1), try l.binc(.sub, t, s, 1)), 1);
    const near = try l.bin(.shr, t, try l.bin(.add, t, try l.bin(.add, t, n, below), odd), s);
    const bound = try l.sel(t, try l.cmpc(.ugt, t, near, 0x7c00), try l.con(t, 0x7c00), near);
    const quiet = try l.binc(.@"or", t, try l.binc(.@"and", t, try l.binc(.shr, t, a, 13), 0x3ff), 0x7e00);
    return l.conv(.trunc, .i16, t, try l.bin(.@"or", t, try l.sel(t, nan, quiet, bound), sign));
}

/// A longer number as a `float` whose last digit is 1 if anything was lost: rounding that again
/// gives what rounding the long one would have.
fn odd32(l: *Lower, x: Value, from: Rep) Error!V {
    const near = try l.convert(x, from, single);
    const back = try l.convert(near, single, from);
    const lost = try l.compare(.bang_equal, from, x, back);
    const b = try l.conv(.bitcast, .i32, .f32, near.v);
    // Rounded away from zero: the one before it.
    const over = try l.sel(.i8, try l.cmpc(.slt, .i32, b, 0), try l.compare(.greater, from, x, back), try l.compare(.less, from, x, back));
    const down = try l.bin(.sub, .i32, b, try l.conv(.zext, .i32, .i8, over));
    return l.conv(.bitcast, .f32, .i32, try l.sel(.i32, lost, try l.binc(.@"or", .i32, down, 1), b));
}

/// Any number as one of 16 bits.
pub fn narrow(l: *Lower, x: Value, from: Rep) Error!V {
    switch (from) {
        .half => return x.v,
        .flt => |t| return round(l, if (t == .f32) x.v else try odd32(l, x, from)),
        .x87, .quad, .twin => return round(l, try odd32(l, x, from)),
        // What `float` cannot hold of an integer is above the largest of them anyway.
        .int, .wide => return round(l, (try l.convert(x, from, single)).v),
        .none, .mem => return error.Unsupported,
    }
}

/// `+`, `-`, `*` and `/`.
pub fn arith(l: *Lower, op: lex.Kind, a: Value, b: Value) Error!Value {
    const x: Value = .{ .v = try widen(l, a.v) };
    const y: Value = .{ .v = try widen(l, b.v) };
    return .{ .v = try round(l, (try l.arith(op, single, x, y)).v) };
}
