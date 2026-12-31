//! What the instructions of arm64_vector.sig do, for the simulated ARM64 of testing.sig: written
//! lane by lane from the Arm manual's descriptions, in numbers wide enough that nothing overflows.
//! Not here, and `error.Unsupported`: SM3 and SM4, bfloat16 and the frint32 and frint64 families.

const std = @import("std");
const table = @import("arm64_vector.sig");
const machine = @import("machine.sig");
const opt = @import("opt.sig");
const ir = opt.ir;

const W = i256;
pub const R = [2]u64;
pub const Error = error{Unsupported};
const zero: R = .{ 0, 0 };

fn get(x: R, bits: u32, k: usize) u64 {
    const at = k * bits;
    const w = x[at / 64] >> @intCast(at % 64);
    return if (bits == 64) w else w & ((@as(u64, 1) << @intCast(bits)) - 1);
}
fn put(x: *R, bits: u32, k: usize, v: u64) void {
    const at = k * bits;
    const m: u64 = if (bits == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(bits)) - 1;
    const sh: u6 = @intCast(at % 64);
    x[at / 64] = (x[at / 64] & ~(m << sh)) | ((v & m) << sh);
}
/// The lowest `bits` of `all_bits` as a number.
fn wide(all_bits: u64, bits: u32, signed: bool) W {
    const x = if (bits == 64) all_bits else all_bits & ((@as(u64, 1) << @intCast(bits)) - 1);
    if (!signed or (x >> @intCast(bits - 1)) & 1 == 0) return x;
    return @as(W, x) - (@as(W, 1) << @intCast(bits));
}
fn cut(x: W) u64 {
    return @truncate(@as(u256, @bitCast(x)));
}
fn clamp(x: W, bits: u32, signed: bool) u64 {
    const one: W = 1;
    const hi = if (signed) (one << @intCast(bits - 1)) - 1 else (one << @intCast(bits)) - 1;
    const lo: W = if (signed) -hi - 1 else 0;
    return cut(@max(lo, @min(hi, x)));
}
/// By a positive number to the left, by a negative one to the right.
fn shifted(x: W, by: i64, round: bool, bits: u32) W {
    if (by >= 0) return x << @intCast(@min(by, bits));
    const k: u8 = @intCast(-by);
    const half: W = if (round) @as(W, 1) << @intCast(k - 1) else 0;
    return (x + half) >> @intCast(k);
}
fn all(yes: bool) u64 {
    return if (yes) ~@as(u64, 0) else 0;
}
fn among(name: []const u8, list: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}
fn starts(x: []const u8, y: []const u8) bool {
    return std.mem.startsWith(u8, x, y);
}
fn ends(x: []const u8, y: []const u8) bool {
    return std.mem.endsWith(u8, x, y);
}
const eql = std.mem.eql;

/// What two elements give: `x` and `y` are extended as the name says already.
fn binary(name: []const u8, x: W, y: W, bits: u32, signed: bool) ?W {
    const eq = eql;
    if (eq(u8, name, "add")) return x + y;
    if (eq(u8, name, "sub")) return x - y;
    if (eq(u8, name, "mul") or eq(u8, name, "mull")) return x * y;
    if (eq(u8, name, "max")) return @max(x, y);
    if (eq(u8, name, "min")) return @min(x, y);
    if (eq(u8, name, "abd")) return if (x > y) x - y else y - x;
    if (eq(u8, name, "hadd")) return (x + y) >> 1;
    if (eq(u8, name, "rhadd")) return (x + y + 1) >> 1;
    if (eq(u8, name, "hsub")) return (x - y) >> 1;
    if (eq(u8, name, "qadd")) return clamp(x + y, bits, signed);
    if (eq(u8, name, "qsub")) return clamp(x - y, bits, signed);
    return null;
}
fn carryless(x: u64, y: u64) u128 {
    var r: u128 = 0;
    for (0..64) |k| {
        if ((y >> @intCast(k)) & 1 != 0) r ^= @as(u128, x) << @intCast(k);
    }
    return r;
}

fn Bits(comptime F: type) type {
    return if (F == f16) u16 else if (F == f32) u32 else u64;
}
fn toF(comptime F: type, x: u64) F {
    return @bitCast(@as(Bits(F), @truncate(x)));
}
fn fromF(comptime F: type, x: F) u64 {
    // Which NaN comes out is nobody's business.
    return @as(Bits(F), @bitCast(if (x != x) std.math.nan(F) else x));
}
/// To a whole number: n: to even, a: away from 0, p: up, m: down, z: to 0.
fn whole(comptime F: type, x: F, how: u8) F {
    return switch (how) {
        'a' => @round(x),
        'p' => @ceil(x),
        'm' => @floor(x),
        'z' => @trunc(x),
        else => {
            const f = @floor(x);
            const rest = x - f;
            const up = rest > 0.5 or (rest == 0.5 and @rem(f, 2) != 0);
            const r = if (up) f + 1 else f;
            // Keeps the sign of what becomes 0.
            return std.math.copysign(if (rest == rest and std.math.isFinite(x)) r else x, x);
        },
    };
}
fn toInt(comptime F: type, x: F, bits: u32, signed: bool) u64 {
    if (x != x) return 0;
    const top = std.math.ldexp(@as(f64, 1), @intCast(if (signed) bits - 1 else bits));
    const y: f64 = @floatCast(x);
    if (y >= top) return clamp(@as(W, 1) << 200, bits, signed);
    if (y < (if (signed) -top else 0)) return clamp(-(@as(W, 1) << 200), bits, signed);
    return cut(@as(W, @intFromFloat(y)));
}
fn floats(comptime F: type, name: []const u8, x: F, y: F, z: F) ?u64 {
    const nan = x != x or y != y;
    const inf0 = (std.math.isInf(x) and y == 0) or (x == 0 and std.math.isInf(y));
    const minus = std.math.signbit(x) != std.math.signbit(y);
    const lesser = if (x == y) (if (std.math.signbit(x)) x else y) else if (x < y) x else y;
    const greater = if (x == y) (if (std.math.signbit(x)) y else x) else if (x > y) x else y;
    const r: F = if (among(name, "fadd faddp"))
        x + y
    else if (eql(u8, name, "fsub"))
        x - y
    else if (eql(u8, name, "fmul"))
        x * y
    else if (eql(u8, name, "fdiv"))
        x / y
    else if (eql(u8, name, "fabd"))
        @abs(x - y)
    else if (eql(u8, name, "fmulx"))
        (if (inf0) (if (minus) @as(F, -2) else 2) else x * y)
    else if (among(name, "fmax fmaxp"))
        (if (nan) std.math.nan(F) else greater)
    else if (among(name, "fmin fminp"))
        (if (nan) std.math.nan(F) else lesser)
    else if (among(name, "fmaxnm fmaxnmp"))
        (if (x != x) y else if (y != y) x else greater)
    else if (among(name, "fminnm fminnmp"))
        (if (x != x) y else if (y != y) x else lesser)
    else if (eql(u8, name, "fmla"))
        @mulAdd(F, y, z, x)
    else if (eql(u8, name, "fmls"))
        @mulAdd(F, -y, z, x)
    else if (eql(u8, name, "frecps"))
        (if (inf0) 2 else @mulAdd(F, -x, y, 2))
    else if (eql(u8, name, "frsqrts"))
        // Halves, so that the sum is exact before.
        (if (inf0) 1.5 else @mulAdd(F, -x / 2, y, 1.5))
    else if (eql(u8, name, "fabs"))
        @abs(x)
    else if (eql(u8, name, "fneg"))
        -x
    else if (eql(u8, name, "fsqrt"))
        @sqrt(x)
    else if (starts(name, "frint") and name.len == 6)
        whole(F, x, name[5])
    else {
        const yes = if (eql(u8, name, "fcmeq")) x == y else if (eql(u8, name, "fcmge")) x >= y else if (eql(u8, name, "fcmgt")) x > y else if (eql(u8, name, "facge")) @abs(x) >= @abs(y) else if (eql(u8, name, "facgt")) @abs(x) > @abs(y) else if (eql(u8, name, "fcmgtz")) x > 0 else if (eql(u8, name, "fcmgez")) x >= 0 else if (eql(u8, name, "fcmeqz")) x == 0 else if (eql(u8, name, "fcmlez")) x <= 0 else if (eql(u8, name, "fcmltz")) x < 0 else return null;
        return all(yes);
    };
    return fromF(F, r);
}
fn anyFloat(bits: u32, name: []const u8, x: u64, y: u64, z: u64) ?u64 {
    return switch (bits) {
        16 => floats(f16, name, toF(f16, x), toF(f16, y), toF(f16, z)),
        32 => floats(f32, name, toF(f32, x), toF(f32, y), toF(f32, z)),
        64 => floats(f64, name, toF(f64, x), toF(f64, y), toF(f64, z)),
        else => null,
    };
}
/// Between numbers and floats of as many bits, `n` of them behind the point.
fn convert(comptime F: type, name: []const u8, x: u64, n: u32, bits: u32) ?u64 {
    const signed = name[0] == 's' or (starts(name, "fcvt") and name[5] == 's');
    const by = std.math.ldexp(@as(f64, 1), @intCast(n));
    if (among(name, "scvtf ucvtf")) {
        const w = wide(x, bits, signed);
        // Dividing by a power of two changes no digit, but only a single rounding is right.
        const y: f128 = @as(f128, @floatFromInt(w)) / by;
        return fromF(F, @floatCast(y));
    }
    if (!starts(name, "fcvt") or name.len != 6) return null;
    const y: f64 = @as(f64, @floatCast(toF(F, x))) * by;
    return toInt(f64, whole(f64, y, name[4]), bits, signed);
}

// The estimates have 8 bits behind the point; the manual says which (RecipEstimate and
// RecipSqrtEstimate). Both take and give a number of 9 bits.

/// `x`: 256 to 511.
fn reciprocal(x: u64) u64 {
    return ((1 << 19) / (2 * x + 1) + 1) / 2;
}
/// `x`: 128 to 511, a number from a quarter on.
fn rootReciprocal(x: u64) u64 {
    const a = if (x < 256) 2 * x + 1 else 2 * ((x & ~@as(u64, 1)) + 1);
    var b: u64 = 512;
    while (a * (b + 1) * (b + 1) < (1 << 28)) b += 1;
    return (b + 1) / 2;
}
fn estimateOf(comptime F: type, name: []const u8, x: F) u64 {
    const inf = std.math.inf(f64);
    const minus = std.math.signbit(x);
    if (x != x) return fromF(F, x);
    if (eql(u8, name, "frecpx")) {
        // The exponent turned over, and no fraction.
        const digits = std.math.floatFractionalBits(F);
        const top = (@as(u64, 1) << (@bitSizeOf(F) - 1 - digits)) - 1;
        const e = (@as(u64, @as(Bits(F), @bitCast(x))) >> digits) & top;
        return (@as(u64, @intFromBool(minus)) << (@bitSizeOf(F) - 1)) | ((if (e == 0) top - 1 else top - e) << digits);
    }
    const root = eql(u8, name, "frsqrte");
    const y: f64 = @abs(@as(f64, x));
    if (root and minus and y != 0) return fromF(F, std.math.nan(F));
    const r: f64 = if (y == 0) inf else if (y == inf) 0 else blk: {
        const p = std.math.frexp(y);
        if (!root) break :blk std.math.ldexp(@as(f64, @floatFromInt(reciprocal(@intFromFloat(p.significand * 512)))), -p.exponent - 8);
        const odd = @mod(p.exponent, 2) != 0;
        const n: u64 = @intFromFloat(p.significand * @as(f64, if (odd) 256 else 512));
        const e = if (odd) p.exponent + 1 else p.exponent;
        break :blk std.math.ldexp(@as(f64, @floatFromInt(rootReciprocal(n))), -@divExact(e, 2) - 8);
    };
    return fromF(F, @floatCast(if (minus) -r else r));
}
fn estimate(name: []const u8, bits: u32, x: u64) ?u64 {
    if (eql(u8, name, "urecpe")) return if (x < (1 << 31)) all(true) else reciprocal(x >> 23) << 23;
    if (eql(u8, name, "ursqrte")) return if (x < (1 << 30)) all(true) else rootReciprocal(x >> 23) << 23;
    return switch (bits) {
        16 => estimateOf(f16, name, toF(f16, x)),
        32 => estimateOf(f32, name, toF(f32, x)),
        64 => estimateOf(f64, name, toF(f64, x)),
        else => null,
    };
}

/// The number of an instruction with `name`, elements of `bits`, with the elements of its
/// operands; `n`: what it carries.
fn element(name: []const u8, bits: u32, x: u64, y: u64, z: u64, n: u32) ?u64 {
    if (name[0] == 'f') if (anyFloat(bits, name, x, y, z)) |r| return r;
    if (among(name, "scvtf ucvtf") or starts(name, "fcvt")) return switch (bits) {
        16 => convert(f16, name, x, n, bits),
        32 => convert(f32, name, x, n, bits),
        64 => convert(f64, name, x, n, bits),
        else => null,
    };
    const signed = name[0] == 's';
    const a = wide(x, bits, signed);
    const b = wide(y, bits, signed);
    const sx = wide(x, bits, true);
    const sy = wide(y, bits, true);
    const sz = wide(z, bits, true);
    // Unsigned and signed.
    if (name[0] == 's' or name[0] == 'u') {
        const rest = name[1..];
        if (!eql(u8, name, "sub")) if (binary(rest, a, b, bits, signed)) |r| return cut(r);
        if (eql(u8, rest, "aba")) {
            const c = wide(z, bits, signed);
            return cut(a + if (b > c) b - c else c - b);
        }
        if (among(rest, "shl rshl qshl qrshl")) {
            const by: i64 = @as(i8, @bitCast(@as(u8, @truncate(y))));
            const r = shifted(a, by, rest[0] == 'r' or starts(rest, "qr"), bits);
            return if (rest[0] == 'q') clamp(r, bits, signed) else cut(r);
        }
        if (eql(u8, rest, "shr")) return cut(shifted(a, -@as(i64, n), false, bits));
        if (eql(u8, rest, "rshr")) return cut(shifted(a, -@as(i64, n), true, bits));
        if (eql(u8, rest, "sra")) return cut(a + shifted(b, -@as(i64, n), false, bits));
        if (eql(u8, rest, "rsra")) return cut(a + shifted(b, -@as(i64, n), true, bits));
        if (eql(u8, rest, "qshl_n")) return clamp(a << @intCast(n), bits, signed);
    }
    const m: u64 = if (bits == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(bits)) - 1;
    if (eql(u8, name, "add")) return x +% y;
    if (eql(u8, name, "sub")) return x -% y;
    if (eql(u8, name, "mul")) return x *% y;
    if (eql(u8, name, "mla")) return x +% y *% z;
    if (eql(u8, name, "mls")) return x -% y *% z;
    if (eql(u8, name, "cmeq")) return all(x == y);
    if (eql(u8, name, "cmgt")) return all(sx > sy);
    if (eql(u8, name, "cmge")) return all(sx >= sy);
    if (eql(u8, name, "cmhi")) return all(x > y);
    if (eql(u8, name, "cmhs")) return all(x >= y);
    if (eql(u8, name, "cmtst")) return all(x & y != 0);
    if (eql(u8, name, "cmgtz")) return all(sx > 0);
    if (eql(u8, name, "cmgez")) return all(sx >= 0);
    if (eql(u8, name, "cmeqz")) return all(sx == 0);
    if (eql(u8, name, "cmlez")) return all(sx <= 0);
    if (eql(u8, name, "cmltz")) return all(sx < 0);
    if (eql(u8, name, "abs")) return cut(if (sx < 0) -sx else sx);
    if (eql(u8, name, "neg")) return cut(-sx);
    if (eql(u8, name, "sqabs")) return clamp(if (sx < 0) -sx else sx, bits, true);
    if (eql(u8, name, "sqneg")) return clamp(-sx, bits, true);
    if (eql(u8, name, "suqadd")) return clamp(sx + y, bits, true);
    if (eql(u8, name, "usqadd")) return clamp(@as(W, x) + sy, bits, false);
    if (eql(u8, name, "pmul")) return @truncate(carryless(x, y));
    if (eql(u8, name, "sqdmulh")) return clamp((2 * sx * sy) >> @intCast(bits), bits, true);
    const half = @as(W, 1) << @intCast(bits - 1);
    if (eql(u8, name, "sqrdmulh")) return clamp((2 * sx * sy + half) >> @intCast(bits), bits, true);
    if (eql(u8, name, "sqrdmlah")) return clamp(((sx << @intCast(bits)) + 2 * sy * sz + half) >> @intCast(bits), bits, true);
    if (eql(u8, name, "sqrdmlsh")) return clamp(((sx << @intCast(bits)) - 2 * sy * sz + half) >> @intCast(bits), bits, true);
    if (eql(u8, name, "and")) return x & y;
    if (eql(u8, name, "bic")) return x & ~y;
    if (eql(u8, name, "orr")) return x | y;
    if (eql(u8, name, "orn")) return x | ~y;
    if (eql(u8, name, "eor")) return x ^ y;
    if (eql(u8, name, "bsl")) return (x & y) | (~x & z);
    if (eql(u8, name, "bit")) return (x & ~z) | (y & z);
    if (eql(u8, name, "bif")) return (x & z) | (y & ~z);
    if (eql(u8, name, "not")) return ~x;
    if (eql(u8, name, "cnt")) return @popCount(x);
    if (eql(u8, name, "rbit")) return @bitReverse(@as(u8, @truncate(x)));
    if (eql(u8, name, "clz")) return @clz(x) - (64 - bits);
    if (eql(u8, name, "cls")) return @as(u64, @clz((((x << 1) ^ x) & m & ~@as(u64, 1)) | 1)) - (64 - bits);
    if (eql(u8, name, "shl")) return x << @intCast(n);
    if (eql(u8, name, "sli")) return (y << @intCast(n)) | (x & ((@as(u64, 1) << @intCast(n)) - 1));
    if (eql(u8, name, "sri")) {
        const keep = if (n == bits) m else ~(m >> @intCast(n)) & m;
        return (x & keep) | (if (n == 64) 0 else y >> @intCast(n));
    }
    if (eql(u8, name, "sqshlu")) return clamp(sx << @intCast(n), bits, false);
    return null;
}
/// Twice as wide elements into half as wide ones.
fn narrow(name: []const u8, bits: u32, x: u64, n: u32) ?u64 {
    const s = wide(x, 2 * bits, true);
    if (among(name, "xtn shrn")) return cut(@as(W, x) >> @intCast(n));
    if (eql(u8, name, "rshrn")) return cut(shifted(x, -@as(i64, n), true, bits));
    if (among(name, "sqxtn sqshrn")) return clamp(s >> @intCast(n), bits, true);
    if (among(name, "uqxtn uqshrn")) return clamp(@as(W, x) >> @intCast(n), bits, false);
    if (among(name, "sqxtun sqshrun")) return clamp(s >> @intCast(n), bits, false);
    if (eql(u8, name, "sqrshrn")) return clamp(shifted(s, -@as(i64, n), true, bits), bits, true);
    if (eql(u8, name, "uqrshrn")) return clamp(shifted(x, -@as(i64, n), true, bits), bits, false);
    if (eql(u8, name, "sqrshrun")) return clamp(shifted(s, -@as(i64, n), true, bits), bits, false);
    if (eql(u8, name, "fcvtn")) return if (bits == 16) fromF(f16, @floatCast(toF(f32, x))) else fromF(f32, @floatCast(toF(f64, x)));
    if (eql(u8, name, "fcvtxn")) {
        // To the odd neighbour unless it is exact.
        const d = toF(f64, x);
        const y: f32 = @floatCast(d);
        const back: f64 = y;
        if (d != d or back == d) return fromF(f32, y);
        const u: u32 = @bitCast(y);
        if (u & 1 != 0) return u;
        return if (@abs(back) > @abs(d)) u - 1 else u + 1;
    }
    return null;
}
/// What a long instruction adds to or makes: `x` and `y` of `bits`.
fn long(name: []const u8, bits: u32, x: u64, y: u64) ?W {
    const signed = name[0] == 's';
    const a = wide(x, bits, signed);
    const b = wide(y, bits, signed);
    if (among(name, "saddl uaddl")) return a + b;
    if (among(name, "ssubl usubl")) return a - b;
    if (among(name, "sabdl uabdl sabal uabal")) return if (a > b) a - b else b - a;
    if (among(name, "smull umull smlal umlal smlsl umlsl")) return a * b;
    if (among(name, "sqdmull sqdmlal sqdmlsl")) return wide(clamp(2 * a * b, 2 * bits, true), 2 * bits, true);
    return null;
}

pub fn run(i: i64, n: u32, x: [3]R) Error!R {
    if (!table.known(i)) return error.Unsupported;
    const row = table.rowOf(i);
    const s = table.shapeOf(i);
    const d = table.describe(i);
    const bits = s.bits();
    const lanes: usize = if (s.isScalar()) 1 else (if (s.isQ()) @as(usize, 128) else 64) / bits;
    var r = zero;
    var name = row.name;
    var arg = x;
    var count = n;
    if (row.form == .lane) {
        // As with all lanes the same.
        name = name[0 .. name.len - 2];
        if (among(name, "sdot udot")) {
            const k = if (d.tied) @as(usize, 2) else 1;
            const v = get(x[k], 32, n);
            for (0..4) |j| put(&arg[k], 32, j, v);
        } else {
            const k = if (d.tied) @as(usize, 2) else 1;
            const v = get(x[k], bits, n);
            for (0..128 / bits) |j| put(&arg[k], bits, j, v);
        }
        count = 0;
    }
    if (ends(name, "_h") or ends(name, "_s")) name = name[0 .. name.len - 2];
    if (among(name, "scvtf_n ucvtf_n fcvtzs_n fcvtzu_n")) name = name[0 .. name.len - 2];
    // Of instructions with two sizes of elements, `bits` being the smaller one: how many there are, and
    // where those of the narrow vector begin.
    const many: usize = if (s.isScalar()) 1 else 64 / bits;
    const upper: usize = if (s.isQ()) many else 0;

    if (among(name, "sdot udot usdot")) {
        for (0..lanes) |k| {
            var sum: W = get(arg[0], 32, k);
            for (0..4) |j| sum += wide(get(arg[1], 8, 4 * k + j), 8, name[0] == 's') * wide(get(arg[2], 8, 4 * k + j), 8, name[0] == 's' or name[1] == 's');
            put(&r, 32, k, cut(sum));
        }
        return r;
    }
    if (among(name, "smmla ummla usmmla")) {
        for (0..2) |k| for (0..2) |j| {
            var sum: W = get(arg[0], 32, 2 * k + j);
            for (0..8) |m| sum += wide(get(arg[1], 8, 8 * k + m), 8, name[0] == 's') * wide(get(arg[2], 8, 8 * j + m), 8, name[0] == 's' or name[1] == 's');
            put(&r, 32, 2 * k + j, cut(sum));
        };
        return r;
    }
    if (starts(name, "fmlal") or starts(name, "fmlsl")) {
        const from = if (ends(name, "2")) lanes else 0;
        for (0..lanes) |k| {
            const a: f32 = toF(f16, get(arg[1], 16, from + k));
            const b: f32 = toF(f16, get(arg[2], 16, from + k));
            put(&r, 32, k, fromF(f32, @mulAdd(f32, if (name[3] == 's') -a else a, b, toF(f32, get(arg[0], 32, k)))));
        }
        return r;
    }
    if (eql(u8, name, "fcadd") or eql(u8, name, "fcmla")) return switch (bits) {
        16 => complex(f16, name, count, lanes, arg),
        32 => complex(f32, name, count, lanes, arg),
        else => complex(f64, name, count, lanes, arg),
    };
    switch (row.sig) {
        .long1, .long2, .long_into2, .wide => {
            for (0..many) |k| {
                const w = 2 * bits;
                if (row.sig == .wide) {
                    const b = wide(get(arg[1], bits, upper + k), bits, name[0] == 's');
                    const a: W = get(arg[0], w, k);
                    put(&r, w, k, cut(if (starts(name[1..], "add")) a + b else a - b));
                    continue;
                }
                const at: usize = @intFromBool(row.sig == .long_into2);
                const a = get(arg[at], bits, upper + k);
                if (row.sig == .long1) {
                    if (eql(u8, name, "fcvtl")) {
                        put(&r, w, k, if (bits == 16) fromF(f32, toF(f16, a)) else fromF(f64, toF(f32, a)));
                    } else if (eql(u8, name, "shll")) put(&r, w, k, a << @intCast(bits)) else put(&r, w, k, cut(wide(a, bits, name[0] == 's') << @intCast(count)));
                    continue;
                }
                const b = get(arg[at + 1], bits, upper + k);
                if (eql(u8, name, "pmull")) {
                    const p = carryless(a, b);
                    if (bits == 64) return .{ @truncate(p), @truncate(p >> 64) };
                    put(&r, w, k, @truncate(p));
                    continue;
                }
                const y = long(name, bits, a, b) orelse return error.Unsupported;
                if (at == 0) {
                    put(&r, w, k, cut(y));
                    continue;
                }
                const sat = starts(name, "sqd");
                const c = wide(get(arg[0], w, k), w, sat);
                const sum = if (ends(name, "lsl")) c - y else c + y;
                put(&r, w, k, if (sat) clamp(sum, w, true) else cut(sum));
            }
            return r;
        },
        .narrow1, .narrow2 => {
            const from: usize = @intFromBool(d.tied);
            if (d.tied) r[0] = arg[0][0];
            const to = if (d.tied) lanes / 2 else 0;
            for (0..many) |k| {
                const a = get(arg[from], 2 * bits, k);
                const y = if (row.sig == .narrow1) narrow(name, bits, a, count) orelse return error.Unsupported else blk: {
                    const b = get(arg[from + 1], 2 * bits, k);
                    const round: u64 = if (name[0] == 'r') @as(u64, 1) << @intCast(bits - 1) else 0;
                    const sum = (if (std.mem.find(u8, name, "add") != null) a +% b else a -% b) +% round;
                    break :blk sum >> @intCast(bits);
                };
                put(&r, bits, to + k, y);
            }
            return r;
        },
        .across, .across_long, .pair => {
            const signed = name[0] == 's';
            if (name[0] == 'f' or starts(name, "pair_f")) {
                const op = if (row.sig == .pair) name[5..] else name[0 .. name.len - 1];
                // The manual takes them in pairs, which only matters for NaN and signs of 0.
                var y = get(arg[0], bits, 0);
                for (1..lanes) |k| y = anyFloat(bits, op, y, get(arg[0], bits, k), 0) orelse return error.Unsupported;
                return .{ y, 0 };
            }
            var y = wide(get(arg[0], bits, 0), bits, signed);
            for (1..lanes) |k| {
                const z = wide(get(arg[0], bits, k), bits, signed);
                y = if (std.mem.find(u8, name, "max") != null) @max(y, z) else if (std.mem.find(u8, name, "min") != null) @min(y, z) else y + z;
            }
            put(&r, if (row.sig == .across_long) 2 * bits else bits, 0, cut(y));
            return r;
        },
        else => {},
    }
    if (among(name, "addp smaxp umaxp sminp uminp faddp fmaxp fminp fmaxnmp fminnmp")) {
        for (0..lanes) |k| {
            const v = arg[if (k < lanes / 2) 0 else 1];
            const at = 2 * (k % (lanes / 2));
            put(&r, bits, k, element(name[0 .. name.len - 1], bits, get(v, bits, at), get(v, bits, at + 1), 0, 0) orelse return error.Unsupported);
        }
        return r;
    }
    if (among(name, "saddlp uaddlp sadalp uadalp")) {
        const acc = name[3] == 'a';
        const v = arg[@intFromBool(acc)];
        for (0..lanes / 2) |k| {
            const y = wide(get(v, bits, 2 * k), bits, name[0] == 's') + wide(get(v, bits, 2 * k + 1), bits, name[0] == 's');
            put(&r, 2 * bits, k, cut(y + if (acc) @as(W, get(arg[0], 2 * bits, k)) else 0));
        }
        return r;
    }
    if (starts(name, "rev")) {
        const w: u32 = if (ends(name, "64")) 64 else if (ends(name, "32")) 32 else 16;
        const m = w / bits;
        for (0..lanes) |k| put(&r, bits, k, get(arg[0], bits, k ^ (m - 1)));
        return r;
    }
    if (eql(u8, name, "dup") or eql(u8, name, "dupr")) {
        for (0..lanes) |k| put(&r, bits, k, get(arg[0], bits, if (name.len == 3) n else 0));
        return r;
    }
    if (eql(u8, name, "join")) return .{ arg[0][0], arg[1][0] };
    if (eql(u8, name, "insr") or eql(u8, name, "ins")) {
        r = arg[0];
        put(&r, bits, n & 15, get(arg[1], bits, n >> 4));
        return if (d.result == .d) .{ r[0], 0 } else r;
    }
    if (eql(u8, name, "umov")) return .{ get(arg[0], bits, n), 0 };
    if (eql(u8, name, "smov")) return .{ cut(wide(get(arg[0], bits, n), bits, true)) & 0xffff_ffff, 0 };
    if (eql(u8, name, "fmov_to")) return .{ arg[0][0] & 0xffff_ffff, 0 };
    if (eql(u8, name, "ext")) {
        for (0..lanes) |k| put(&r, bits, k, if (k + n < lanes) get(arg[0], bits, k + n) else get(arg[1], bits, k + n - lanes));
        return r;
    }
    if (among(name, "uzp1 uzp2 trn1 trn2 zip1 zip2")) {
        const odd: usize = name[3] - '1';
        for (0..lanes) |k| {
            const half = lanes / 2;
            const v, const at = switch (name[0]) {
                'u' => .{ @intFromBool(k >= half), 2 * (k % half) + odd },
                't' => .{ @as(u1, @intCast(k & 1)), (k & ~@as(usize, 1)) + odd },
                else => .{ @as(u1, @intCast(k & 1)), k / 2 + odd * half },
            };
            put(&r, bits, k, get(arg[v], bits, at));
        }
        return r;
    }
    if (eql(u8, name, "tbl") or eql(u8, name, "tbx")) {
        const more = eql(u8, name, "tbx");
        for (0..lanes) |k| {
            const at = get(arg[if (more) 2 else 1], 8, k);
            put(&r, 8, k, if (at < 16) get(arg[@intFromBool(more)], 8, @intCast(at)) else if (more) get(arg[0], 8, k) else 0);
        }
        return r;
    }
    if (starts(name, "crc32")) {
        const poly: u32 = if (name[5] == 'c') 0x82f63b78 else 0xedb88320;
        const size: usize = switch (name[name.len - 1]) {
            'b' => 8,
            'h' => 16,
            'w' => 32,
            else => 64,
        };
        var c: u32 = @truncate(arg[0][0]);
        for (0..size) |k| {
            const bit = (c ^ @as(u32, @truncate(arg[1][0] >> @intCast(k)))) & 1;
            c = (c >> 1) ^ (if (bit != 0) poly else 0);
        }
        return .{ c, 0 };
    }
    // The number that is added is the last one here, and the first one of the vectors'.
    if (eql(u8, name, "fmadd") or eql(u8, name, "fmsub")) return .{ anyFloat(bits, if (name[2] == 'a') "fmla" else "fmls", arg[2][0], arg[0][0], arg[1][0]) orelse return error.Unsupported, 0 };
    if (eql(u8, name, "cvt_hs")) return .{ fromF(f32, toF(f16, arg[0][0])), 0 };
    if (eql(u8, name, "cvt_sh")) return .{ fromF(f16, @floatCast(toF(f32, arg[0][0]))), 0 };
    if (row.form == .float_type) {
        const w: u32 = if (std.mem.find(u8, name, "_w") != null) 32 else 64;
        const by = std.math.ldexp(@as(f64, 1), @intCast(n));
        if (row.sig == .from_w or row.sig == .from_x) {
            const y = @as(f128, @floatFromInt(wide(if (w == 32) arg[0][0] & 0xffff_ffff else arg[0][0], w, name[0] == 's'))) / by;
            return .{ switch (bits) {
                16 => fromF(f16, @floatCast(y)),
                32 => fromF(f32, @floatCast(y)),
                else => fromF(f64, @floatCast(y)),
            }, 0 };
        }
        const y: f128 = switch (bits) {
            16 => toF(f16, arg[0][0]),
            32 => toF(f32, arg[0][0]),
            else => toF(f64, arg[0][0]),
        };
        const v = toInt(f64, whole(f64, @floatCast(y * by), name[4]), w, name[5] == 's');
        return .{ if (w == 32) v & 0xffff_ffff else v, 0 };
    }
    if (row.form == .fixed or row.form == .six) if (crypto(name, arg, n)) |y| return y;
    if (among(name, "frecpe frsqrte urecpe ursqrte frecpx")) {
        for (0..lanes) |k| put(&r, bits, k, estimate(name, bits, get(arg[0], bits, k)) orelse return error.Unsupported);
        return r;
    }
    if (row.form == .two_bits or among(name, "bfcvt bfdot bfmmla bfmlalb bfmlalt sm4e")) return error.Unsupported;
    for (0..lanes) |k| put(&r, bits, k, element(name, bits, get(arg[0], bits, k), get(arg[1], bits, k), get(arg[2], bits, k), count) orelse return error.Unsupported);
    return r;
}

/// `n`: the rotation in quarters.
fn complex(comptime F: type, name: []const u8, n: u32, lanes: usize, x: [3]R) R {
    const bits = @bitSizeOf(F);
    var r = zero;
    for (0..lanes / 2) |k| {
        var v: [3][2]F = undefined;
        for (&v, x) |*o, y| for (o, 0..) |*e, j| {
            e.* = toF(F, get(y, bits, 2 * k + j));
        };
        const out: [2]F = if (eql(u8, name, "fcadd"))
            // 90: a + i b, 270: a - i b
            (if (n == 1) .{ v[0][0] - v[1][1], v[0][1] + v[1][0] } else .{ v[0][0] + v[1][1], v[0][1] - v[1][0] })
        else switch (n) {
            0 => .{ @mulAdd(F, v[1][0], v[2][0], v[0][0]), @mulAdd(F, v[1][0], v[2][1], v[0][1]) },
            1 => .{ @mulAdd(F, -v[1][1], v[2][1], v[0][0]), @mulAdd(F, v[1][1], v[2][0], v[0][1]) },
            2 => .{ @mulAdd(F, -v[1][0], v[2][0], v[0][0]), @mulAdd(F, -v[1][0], v[2][1], v[0][1]) },
            else => .{ @mulAdd(F, v[1][1], v[2][1], v[0][0]), @mulAdd(F, -v[1][1], v[2][0], v[0][1]) },
        };
        for (out, 0..) |e, j| put(&r, bits, 2 * k + j, fromF(F, e));
    }
    return r;
}

// Cryptography, from FIPS 180, 197 and 202.

fn times(a: u8, b: u8) u8 {
    var r: u8 = 0;
    var x = a;
    for (0..8) |k| {
        if ((b >> @intCast(k)) & 1 != 0) r ^= x;
        x = (x << 1) ^ (if (x & 0x80 != 0) @as(u8, 0x1b) else 0);
    }
    return r;
}
fn sbox(x: u8) u8 {
    // The inverse is the 254th power.
    var y: u8 = 1;
    for (0..254) |_| y = times(y, x);
    return y ^ std.math.rotl(u8, y, 1) ^ std.math.rotl(u8, y, 2) ^ std.math.rotl(u8, y, 3) ^ std.math.rotl(u8, y, 4) ^ 0x63;
}
fn unbox(x: u8) u8 {
    for (0..256) |k| if (sbox(@intCast(k)) == x) return @intCast(k);
    unreachable;
}
fn words(x: R) [4]u32 {
    return .{ @truncate(x[0]), @truncate(x[0] >> 32), @truncate(x[1]), @truncate(x[1] >> 32) };
}
fn unwords(x: [4]u32) R {
    return .{ x[0] | (@as(u64, x[1]) << 32), x[2] | (@as(u64, x[3]) << 32) };
}
fn ror(x: anytype, n: u32) @TypeOf(x) {
    return std.math.rotr(@TypeOf(x), x, n);
}
fn choose(x: anytype, y: @TypeOf(x), z: @TypeOf(x)) @TypeOf(x) {
    return (x & y) ^ (~x & z);
}
fn majority(x: anytype, y: @TypeOf(x), z: @TypeOf(x)) @TypeOf(x) {
    return (x & y) ^ (x & z) ^ (y & z);
}
fn crypto(name: []const u8, x: [3]R, n: u32) ?R {
    var r = zero;
    if (among(name, "aese aesd")) {
        for (0..16) |k| {
            // Rows move by their number, to the left or to the right.
            const by: usize = if (name[3] == 'e') 4 * (k % 4) else 16 - 4 * (k % 4);
            const at = (k + by) % 16;
            const y: u8 = @intCast(get(x[0], 8, at) ^ get(x[1], 8, at));
            put(&r, 8, k, if (name[3] == 'e') sbox(y) else unbox(y));
        }
        return r;
    }
    if (among(name, "aesmc aesimc")) {
        const f: [4]u8 = if (name[3] == 'm') .{ 2, 3, 1, 1 } else .{ 14, 11, 13, 9 };
        for (0..16) |k| {
            var y: u8 = 0;
            for (f, 0..) |m, j| y ^= times(@intCast(get(x[0], 8, (k & ~@as(usize, 3)) + (k + j) % 4)), m);
            put(&r, 8, k, y);
        }
        return r;
    }
    const a = words(x[0]);
    const b = words(x[1]);
    const c = words(x[2]);
    if (among(name, "sha1c sha1p sha1m")) {
        var y = a;
        var e = b[0];
        for (c) |w| {
            const f = switch (name[4]) {
                'c' => choose(y[1], y[2], y[3]),
                'p' => y[1] ^ y[2] ^ y[3],
                else => majority(y[1], y[2], y[3]),
            };
            const t = std.math.rotl(u32, y[0], 5) +% f +% e +% w;
            e = y[3];
            // From a copy: the elements are written one after the other.
            const o = y;
            y = .{ t, o[0], std.math.rotl(u32, o[1], 30), o[2] };
        }
        return unwords(y);
    }
    if (eql(u8, name, "sha1h")) return .{ std.math.rotl(u32, a[0], 30), 0 };
    if (eql(u8, name, "sha1su0")) return unwords(.{ a[0] ^ a[2] ^ c[0], a[1] ^ a[3] ^ c[1], a[2] ^ b[0] ^ c[2], a[3] ^ b[1] ^ c[3] });
    if (eql(u8, name, "sha1su1")) {
        var y: [4]u32 = undefined;
        for (0..3) |k| y[k] = std.math.rotl(u32, a[k] ^ b[k + 1], 1);
        y[3] = std.math.rotl(u32, a[3] ^ y[0], 1);
        return unwords(y);
    }
    if (among(name, "sha256h sha256h2")) {
        // abcd, efgh, words and constants; the second one has the two the other way round.
        const first = name.len == 7;
        var p = if (first) a else b;
        var q = if (first) b else a;
        for (c) |w| {
            const t1 = q[3] +% (ror(q[0], 6) ^ ror(q[0], 11) ^ ror(q[0], 25)) +% choose(q[0], q[1], q[2]) +% w;
            const t2 = (ror(p[0], 2) ^ ror(p[0], 13) ^ ror(p[0], 22)) +% majority(p[0], p[1], p[2]);
            const u = p;
            const v = q;
            q = .{ u[3] +% t1, v[0], v[1], v[2] };
            p = .{ t1 +% t2, u[0], u[1], u[2] };
        }
        return unwords(if (first) p else q);
    }
    if (eql(u8, name, "sha256su0")) {
        const w = a ++ b;
        var y: [4]u32 = undefined;
        for (&y, 0..) |*o, k| o.* = w[k] +% (ror(w[k + 1], 7) ^ ror(w[k + 1], 18) ^ (w[k + 1] >> 3));
        return unwords(y);
    }
    if (eql(u8, name, "sha256su1")) {
        // a: words 0 to 3 with half of the sum, b: 8 to 11, c: 12 to 15
        const w = b ++ c;
        var y: [6]u32 = undefined;
        y[0] = c[2];
        y[1] = c[3];
        for (0..4) |k| y[k + 2] = a[k] +% w[k + 1] +% (ror(y[k], 17) ^ ror(y[k], 19) ^ (y[k] >> 10));
        return unwords(y[2..6].*);
    }
    if (eql(u8, name, "sha512h")) return sha512h(x);
    if (eql(u8, name, "sha512h2")) {
        // The sums of `sha512h`; c in the lower half; a and b, a in the lower half.
        var y: R = undefined;
        y[1] = x[0][1] +% (ror(x[2][0], 28) ^ ror(x[2][0], 34) ^ ror(x[2][0], 39)) +% majority(x[1][0], x[2][1], x[2][0]);
        y[0] = x[0][0] +% (ror(y[1], 28) ^ ror(y[1], 34) ^ ror(y[1], 39)) +% majority(y[1], x[2][0], x[2][1]);
        return y;
    }
    if (eql(u8, name, "sha512su0")) return .{
        x[0][0] +% (ror(x[0][1], 1) ^ ror(x[0][1], 8) ^ (x[0][1] >> 7)),
        x[0][1] +% (ror(x[1][0], 1) ^ ror(x[1][0], 8) ^ (x[1][0] >> 7)),
    };
    if (eql(u8, name, "sha512su1")) return .{
        x[0][0] +% (ror(x[1][0], 19) ^ ror(x[1][0], 61) ^ (x[1][0] >> 6)) +% x[2][0],
        x[0][1] +% (ror(x[1][1], 19) ^ ror(x[1][1], 61) ^ (x[1][1] >> 6)) +% x[2][1],
    };
    for (&r, x[0], x[1], x[2]) |*o, p, q, s| o.* = if (eql(u8, name, "eor3"))
        p ^ q ^ s
    else if (eql(u8, name, "bcax"))
        p ^ (q & ~s)
    else if (eql(u8, name, "rax1"))
        p ^ ror(q, 63)
    else if (eql(u8, name, "xar"))
        ror(p ^ q, n)
    else
        return null;
    return r;
}
/// x[0]: h, g with words and constants added; x[1]: f, g; x[2]: d, e, each the lower half first.
fn sha512h(x: [3]R) R {
    const w = x[0];
    const n = x[1];
    const m = x[2];
    var y: R = undefined;
    y[1] = (ror(m[1], 14) ^ ror(m[1], 18) ^ ror(m[1], 41)) +% choose(m[1], n[0], n[1]) +% w[1];
    const t = y[1] +% m[0];
    y[0] = (ror(t, 14) ^ ror(t, 18) ^ ror(t, 41)) +% choose(t, m[1], n[0]) +% w[0];
    return y;
}

