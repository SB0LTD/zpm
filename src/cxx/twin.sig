//! @zpm/cxx: `long double` of PowerPC as two of `double`: the first is the whole number rounded, the second
//! what is missing. It lives in memory as those of IEEE with 128 bits do. Sums, products and quotients are
//! functions of compiler-rt (`__gcc_qadd`), everything else is a few instructions here.
//!
//! And its way to call the functions of compiler-rt for the numbers of IEEE, which have names of their own
//! on PowerPC ("kf" for "tf").

const std = @import("std");
const opt = @import("opt");
const lex = @import("lex.sig");
const target_ = @import("target.sig");
const lower = @import("lower.sig");
const half16 = @import("half.sig");

const ir = opt.ir;
const V = ir.V;
const Lower = lower.Lower;
const Error = lower.Error;
const Value = lower.Value;
const Rep = lower.Rep;
const Int = lower.Int;
const Ref = lower.Ref;
const at = lower.at;

// ---- constants ----

/// The number of 128 bits that memory has, read as the processor reads one.
pub fn bitsOf(v: f128, big: bool) u128 {
    const high: f64 = @floatCast(v);
    const low: f64 = if (std.math.isFinite(high)) @floatCast(v - high) else 0;
    const h: u128 = @as(u64, @bitCast(high));
    const l: u128 = @as(u64, @bitCast(low));
    return if (big) (h << 64) | l else (l << 64) | h;
}
pub fn valueOf(x: u128, big: bool) f128 {
    const upper: f64 = @bitCast(@as(u64, @truncate(x >> 64)));
    const lower_: f64 = @bitCast(@as(u64, @truncate(x)));
    const high = if (big) upper else lower_;
    if (!std.math.isFinite(high)) return high;
    return @as(f128, high) + @as(f128, if (big) lower_ else upper);
}

test "two of double" {
    const third: f128 = 1.0 / @as(f128, 3.0);
    for ([_]bool{ false, true }) |big| {
        const x = bitsOf(third, big);
        const high: u64 = @truncate(if (big) x >> 64 else x);
        try std.testing.expectEqual(@as(u64, 0x3fd5555555555555), high);
        try std.testing.expect(@abs(valueOf(x, big) - third) < 0x1p-107);
        try std.testing.expectEqual(@as(f128, -2.5), valueOf(bitsOf(-2.5, big), big));
        try std.testing.expect(std.math.isInf(valueOf(bitsOf(std.math.inf(f128), big), big)));
    }
}

const run_test = @import("run_test.sig");

test "PowerPC: code for long doubles, and vectors in registers" {
    const src =
        \\typedef __complex__ long double Z; typedef int V __attribute__((vector_size(16)));
        \\struct one { long double x; }; struct pair { long double x, y; }; struct rows { V a, b; };
        \\long double sum(int n, long double a, struct one b) { return a * n + b.x / 3; }
        \\struct pair twice(struct pair p) { p.x = -p.x; p.y += 1.5L; return p; }
        \\Z times(Z a, Z b) { return a * b; }
        \\struct rows turn(V a, struct rows b) { b.a = a + b.b; return b; }
        \\static V add(V a, V b) { return a + b; }
        \\long f(long double x, unsigned long long k, float y, unsigned char c) {
        \\  long double z = k; int i = x; unsigned long long u = x; float g = x; big w = x;
        \\  struct one o = { z }; struct pair p = { x, z };
        \\  x += c; x = x - y; if (x < z || !x || x != x || __builtin_signbit(x)) z = g;
        \\  return i + (long)u + (long)w + (long)sum(2, x, o) + (long)twice(p).y;
        \\}
        \\long double rest(int n, ...) {
        \\  __builtin_va_list v; __builtin_va_start(v, n); long double r = 0;
        \\  while (n--) r += __builtin_va_arg(v, long double);
        \\  struct pair p = __builtin_va_arg(v, struct pair); __builtin_va_end(v); return r + p.x;
        \\}
        \\int main(void) {
        \\  V a = { 1, 2, 3, 4 }; struct rows s = { a, a }; struct rows r = turn(a, s); struct pair t = { 1, 2 };
        \\  Z z; __real__ z = 1; __imag__ z = 2; z = times(z, z);
        \\  long double (*p)(int, ...) = rest; V (*q)(V, V) = add;
        \\  return f(1, 2, 3, 4) + r.a[0] + q(a, add(a, a))[0] + (int)__real__ z + (int)p(2, 1.0L, 2.0L, t);
        \\}
    ;
    defer run_test.long_doubles = .short;
    for ([_]@TypeOf(run_test.long_doubles){ .twin, .ieee }) |how| {
        run_test.long_doubles = how;
        try run_test.compiles("typedef int big;\n" ++ src, .powerpc64le, .elfv2, 3);
        try run_test.compiles("typedef __int128 big;\n" ++ src, .powerpc64, .elfv1, 3);
    }
}

// ---- code ----

fn first(l: *Lower, x: Value) Error!V {
    return l.load(.f64, x.at, false);
}
fn second(l: *Lower, x: Value) Error!V {
    return l.load(.f64, at(x.at, 8), false);
}
fn join(l: *Lower, high: V, low: V) Error!Value {
    const d = try l.temp(16, 16);
    try l.store(.f64, d, high, false);
    try l.store(.f64, at(d, 8), low, false);
    return .{ .at = d };
}

pub fn toInt(l: *Lower, x: Value, to: Int) Error!V {
    // The second one may take away from a number that looks whole: no short cut for narrow ones.
    const signed = to.signed or to.ty.size() < 8;
    const v = (try l.callNamed(if (signed) "__fixtfdi" else "__fixunstfdi", lower.i64_rep, &.{x}, &.{.twin})).v;
    return if (to.ty == .i64) v else l.conv(.trunc, to.ty, .i64, v);
}
pub fn toFloat(l: *Lower, x: Value, t: ir.Ty) Error!V {
    const high = try first(l, x);
    return if (t == .f64) high else l.conv(.fptrunc, t, .f64, high);
}

/// Any number as one of these.
pub fn from(l: *Lower, x: Value, rep: Rep) Error!Value {
    switch (rep) {
        .twin => return x,
        .flt => |t| return join(l, if (t == .f64) x.v else try l.conv(.fpext, .f64, t, x.v), try l.floatCon(.f64, 0)),
        .half => return from(l, .{ .v = try half16.widen(l, x.v) }, .{ .flt = .f32 }),
        .int => |i| {
            if (i.ty != .i64) {
                // `double` has it with all its digits.
                const v = (try l.convert(x, rep, .{ .flt = .f64 })).v;
                return join(l, v, try l.floatCon(.f64, 0));
            }
            const two32 = try l.floatCon(.f64, 0x41f0_0000_0000_0000);
            const upper = try l.binc(if (i.signed) .sar else .shr, .i64, x.v, 32);
            const high = try l.bin(.fmul, .f64, try l.conv(.sitofp, .f64, .i64, upper), two32);
            const low = try l.conv(.sitofp, .f64, .i64, try l.binc(.@"and", .i64, x.v, 0xffff_ffff));
            const sum = try l.bin(.fadd, .f64, high, low);
            return join(l, sum, try l.bin(.fsub, .f64, low, try l.bin(.fsub, .f64, sum, high)));
        },
        .wide => |i| return l.callNamed(if (i.signed) "__floattitf" else "__floatuntitf", .twin, &.{x}, &.{rep}),
        .quad => return l.callNamed("__extendkftf2", .twin, &.{x}, &.{rep}),
        .x87, .none, .mem => return error.Unsupported,
    }
}

pub fn truth(l: *Lower, x: Value) Error!V {
    return l.cmp(.ne, .f64, try first(l, x), try l.floatCon(.f64, 0));
}
pub fn negate(l: *Lower, x: Value) Error!Value {
    return join(l, try l.un(.fneg, .f64, try first(l, x)), try l.un(.fneg, .f64, try second(l, x)));
}
pub fn arith(l: *Lower, op: lex.Kind, a: Value, b: Value) Error!Value {
    return l.callNamed(switch (op) {
        .plus => "__gcc_qadd",
        .minus => "__gcc_qsub",
        .star => "__gcc_qmul",
        .slash => "__gcc_qdiv",
        else => return error.Unsupported,
    }, .twin, &.{ a, b }, &.{ .twin, .twin });
}
/// `cc`: as for floats. The first ones decide unless they are equal, and nothing equals what is no number.
pub fn compare(l: *Lower, cc: ir.Cc, a: Value, b: Value) Error!V {
    const x = try first(l, a);
    const y = try first(l, b);
    const same = try l.cmp(.eq, .f64, x, y);
    return l.sel(.i8, same, try l.cmp(cc, .f64, try second(l, a), try second(l, b)), try l.cmp(cc, .f64, x, y));
}

// ---- the numbers of IEEE ----

/// Whether `name` is a function of compiler-rt for numbers of 128 bits, and no function of the C library.
fn isOwn(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "__") and std.mem.indexOf(u8, name, "ieee128") == null;
}
/// "__addtf3" is `__addkf3`, "__multc3" `__mulkc3`.
pub fn nameOf(l: *Lower, name: []const u8) Error![]const u8 {
    if (std.mem.indexOf(u8, name, "kf") != null) return name;
    const k = std.mem.indexOf(u8, name, "tf") orelse (std.mem.indexOf(u8, name, "tc3") orelse return name);
    return l.format("{s}k{s}", .{ name[0..k], name[k + 1 ..] });
}
/// How such a function takes one and gives it back: compiler-rt is in Sig, whose functions have it as the
/// two words of an integer, or by its address where words have 32 bits.
pub fn abiOf(l: *Lower) Error!opt.cabi.Type {
    return if (l.word() == 8) l.abiRep(.{ .wide = lower.u64_int }, 0) else l.abiRep(.quad, 0);
}
/// `Lower.callNamed` where one of the numbers is of that kind; null: it is not, or not such a function.
pub fn callQuad(l: *Lower, name: []const u8, rep: Rep, xs: []const Value, reps: []const Rep) Error!?Value {
    var some = rep == .quad;
    for (reps[0..xs.len]) |r| some = some or r == .quad;
    if (!some or !isOwn(name)) return null;
    var args: [4]lower.Arg = undefined;
    if (xs.len > args.len) return error.Unsupported;
    for (xs, reps[0..xs.len], args[0..xs.len]) |x, r, *a| a.* = .{ .x = x, .t = if (r == .quad) try abiOf(l) else try l.abiRep(r, 0) };
    l.nothrow = true;
    return try l.call(.{ .sym = try l.m.library(try nameOf(l, name)) }, false, rep, if (rep == .quad) try abiOf(l) else try l.abiRep(rep, 0), args[0..xs.len], false, null);
}

/// The function of the GNU library for `name` that reads or writes text, when a `long double` is one of
/// IEEE's: the usual ones take two of `double`. Any other name is as it was.
pub fn formatName(target: target_.Target, name: []const u8, room: *[48]u8) []const u8 {
    if (!target.quadIsLong() or target.libc != .gnu) return name;
    const plain = if (std.mem.cutPrefix(u8, name, "__")) |x| (std.mem.cutSuffix(u8, x, "_chk") orelse return name) else name;
    const reads = std.mem.endsWith(u8, plain, "scanf");
    if (!reads and !std.mem.endsWith(u8, plain, "printf")) return name;
    const start = if (reads) "__isoc99_" else if (plain.len == name.len) "__" else "";
    return std.fmt.bufPrint(room, "{s}{s}ieee128", .{ start, name }) catch name;
}
/// What the GNU library calls its functions for a `long double` that is one of IEEE's. Its headers say
/// so too; this is for those that the program names as `__builtin_sinl`. `rep`, `reps`: of what it gives
/// and takes. null: it is one without.
pub fn libraryName(l: *Lower, name: []const u8, rep: Rep, reps: []const Rep) Error!?[]const u8 {
    if (!l.u.target.quadIsLong() or l.u.target.libc != .gnu) return null;
    var some = rep == .quad;
    for (reps) |r| some = some or r == .quad;
    if (!some) return null;
    if (name.len < 2 or name[0] == '_' or name[name.len - 1] != 'l') return null;
    return try l.format("__{s}ieee128", .{name[0 .. name.len - 1]});
}
