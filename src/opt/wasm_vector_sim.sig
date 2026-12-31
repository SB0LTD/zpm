//! What the vector instructions of WebAssembly do, for tests: after chapter 4.3.3 of the core
//! specification ("Vector Operations"). Relaxed instructions take one of the results they may have.

const std = @import("std");
const as = @import("wasm_asm.sig");

pub const Error = error{Unsupported};

fn get(comptime T: type, v: u128, k: usize) T {
    const bits = @bitSizeOf(T);
    const U = std.meta.Int(.unsigned, bits);
    return @bitCast(@as(U, @truncate(v >> @intCast(k * bits))));
}
fn put(comptime T: type, v: *u128, k: usize, x: T) void {
    const bits = @bitSizeOf(T);
    const U = std.meta.Int(.unsigned, bits);
    const at: u7 = @intCast(k * bits);
    const ones: u128 = std.math.maxInt(U);
    v.* = (v.* & ~(ones << at)) | (@as(u128, @as(U, @bitCast(x))) << at);
}
fn lanes(comptime T: type) usize {
    return 128 / @bitSizeOf(T);
}
fn Signed(comptime T: type) type {
    return std.meta.Int(.signed, @bitSizeOf(T));
}

/// The rest of `name` behind `start`.
fn after(name: []const u8, start: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, name, start)) name[start.len..] else null;
}

/// `lane`: the number the instruction carries; `shuffle`: its 16 lanes.
pub fn run(op: as.Op, lane: u32, shuffle: u128, a: u128, b: u128, c: u128) Error!u128 {
    const name = @tagName(op);
    if (after(name, "v128_")) |x| {
        const eql = std.mem.eql;
        if (eql(u8, x, "not")) return ~a;
        if (eql(u8, x, "and")) return a & b;
        if (eql(u8, x, "or")) return a | b;
        if (eql(u8, x, "xor")) return a ^ b;
        if (eql(u8, x, "andnot")) return a & ~b;
        if (eql(u8, x, "bitselect")) return (a & c) | (b & ~c);
        if (eql(u8, x, "any_true")) return @intFromBool(a != 0);
        return error.Unsupported;
    }
    if (op == .i8x16_shuffle or op == .i8x16_swizzle or op == .i8x16_relaxed_swizzle) {
        var r: u128 = 0;
        for (0..16) |k| {
            const from: usize = get(u8, if (op == .i8x16_shuffle) shuffle else b, k);
            const x: u8 = if (from < 16) get(u8, a, from) else if (op == .i8x16_shuffle and from < 32) get(u8, b, from - 16) else 0;
            put(u8, &r, k, x);
        }
        return r;
    }
    const rest = name[6..];
    if (after(name, "i8x16_") != null) return ints(u8, name[6..], lane, a, b, c);
    if (after(name, "i16x8_") != null) return ints(u16, rest, lane, a, b, c);
    if (after(name, "i32x4_") != null) return ints(u32, rest, lane, a, b, c);
    if (after(name, "i64x2_") != null) return ints(u64, rest, lane, a, b, c);
    if (after(name, "f32x4_") != null) return floats(f32, rest, lane, a, b, c);
    if (after(name, "f64x2_") != null) return floats(f64, rest, lane, a, b, c);
    return error.Unsupported;
}

fn saturate(comptime T: type, x: i64) T {
    return @intCast(std.math.clamp(x, std.math.minInt(T), std.math.maxInt(T)));
}

const Two = enum { eq, ne, lt_s, lt_u, gt_s, gt_u, le_s, le_u, ge_s, ge_u, add, sub, mul, min_s, min_u, max_s, max_u, avgr_u, add_sat_s, add_sat_u, sub_sat_s, sub_sat_u };

fn ints(comptime U: type, name: []const u8, at: u32, a: u128, b: u128, c: u128) Error!u128 {
    const S = Signed(U);
    const bits = @bitSizeOf(U);
    const n = comptime lanes(U);
    const eql = std.mem.eql;
    var r: u128 = 0;
    if (eql(u8, name, "splat")) {
        for (0..n) |k| put(U, &r, k, @truncate(a));
        return r;
    }
    if (after(name, "extract_lane")) |x| {
        if (at >= n) return error.Unsupported;
        if (!eql(u8, x, "_s")) return get(U, a, at);
        return @as(u32, @bitCast(@as(i32, @truncate(@as(i64, get(S, a, at))))));
    }
    if (eql(u8, name, "replace_lane")) {
        if (at >= n) return error.Unsupported;
        r = a;
        put(U, &r, at, @truncate(b));
        return r;
    }
    if (eql(u8, name, "all_true")) {
        for (0..n) |k| if (get(U, a, k) == 0) return 0;
        return 1;
    }
    if (eql(u8, name, "bitmask")) {
        for (0..n) |k| if (get(S, a, k) < 0) {
            r |= @as(u128, 1) << @intCast(k);
        };
        return r;
    }
    if (eql(u8, name, "relaxed_laneselect")) return (a & c) | (b & ~c);
    if (eql(u8, name, "abs") or eql(u8, name, "neg") or eql(u8, name, "popcnt")) {
        for (0..n) |k| {
            const x = get(U, a, k);
            const less = get(S, a, k) < 0;
            put(U, &r, k, if (name[0] == 'p') @popCount(x) else if (name[0] == 'n' or less) 0 -% x else x);
        }
        return r;
    }
    if (eql(u8, name, "shl") or eql(u8, name, "shr_s") or eql(u8, name, "shr_u")) {
        const by: std.math.Log2Int(U) = @truncate(b);
        for (0..n) |k| switch (name[name.len - 1]) {
            'l' => put(U, &r, k, get(U, a, k) << by),
            's' => put(S, &r, k, get(S, a, k) >> by),
            else => put(U, &r, k, get(U, a, k) >> by),
        };
        return r;
    }
    const signed = name[name.len - 1] == 's';
    if (std.meta.stringToEnum(Two, name)) |two| {
        for (0..n) |k| {
            const x = get(U, a, k);
            const y = get(U, b, k);
            const sx = get(S, a, k);
            const sy = get(S, b, k);
            const truth: ?bool = switch (two) {
                .eq => x == y,
                .ne => x != y,
                .lt_s => sx < sy,
                .lt_u => x < y,
                .gt_s => sx > sy,
                .gt_u => x > y,
                .le_s => sx <= sy,
                .le_u => x <= y,
                .ge_s => sx >= sy,
                .ge_u => x >= y,
                else => null,
            };
            const z: U = if (truth) |t| (if (t) std.math.maxInt(U) else 0) else switch (two) {
                .add => x +% y,
                .sub => x -% y,
                .mul => x *% y,
                .min_s => @bitCast(@min(sx, sy)),
                .min_u => @min(x, y),
                .max_s => @bitCast(@max(sx, sy)),
                .max_u => @max(x, y),
                .avgr_u => @intCast((@as(u128, x) + y + 1) >> 1),
                .add_sat_s => @bitCast(sx +| sy),
                .add_sat_u => x +| y,
                .sub_sat_s => @bitCast(sx -| sy),
                .sub_sat_u => x -| y,
                else => unreachable,
            };
            put(U, &r, k, z);
        }
        return r;
    }
    if (bits == 8 or bits == 16) if (after(name, "narrow_") != null) {
        const Wide = std.meta.Int(.signed, 2 * bits);
        for (0..n) |k| {
            const x: i64 = get(Wide, if (k < n / 2) a else b, k % (n / 2));
            if (signed) put(S, &r, k, saturate(S, x)) else put(U, &r, k, saturate(U, x));
        }
        return r;
    };
    if (bits == 16) if (eql(u8, name, "q15mulr_sat_s") or eql(u8, name, "relaxed_q15mulr_s")) {
        for (0..n) |k| put(S, &r, k, saturate(S, (@as(i64, get(S, a, k)) * get(S, b, k) + 0x4000) >> 15));
        return r;
    };
    if (bits > 8) {
        const Half = std.meta.Int(.unsigned, bits / 2);
        const half = struct {
            fn f(v: u128, k: usize, s: bool) i128 {
                return if (s) get(Signed(Half), v, k) else get(Half, v, k);
            }
        }.f;
        const high: usize = if (std.mem.indexOf(u8, name, "_high_") != null) n else 0;
        for (0..n) |k| {
            const x: i128 = if (after(name, "extend_") != null)
                half(a, high + k, signed)
            else if (after(name, "extmul_") != null)
                half(a, high + k, signed) * half(b, high + k, signed)
            else if (after(name, "extadd_pairwise_") != null)
                half(a, 2 * k, signed) + half(a, 2 * k + 1, signed)
            else if (eql(u8, name, "dot_i16x8_s") or eql(u8, name, "relaxed_dot_i8x16_i7x16_s"))
                half(a, 2 * k, true) * half(b, 2 * k, true) + half(a, 2 * k + 1, true) * half(b, 2 * k + 1, true)
            else if (bits == 32 and eql(u8, name, "relaxed_dot_i8x16_i7x16_add_s")) blk: {
                var sum: i128 = get(i32, c, k);
                for (4 * k..4 * k + 4) |j| sum += @as(i128, get(i8, a, j)) * get(i8, b, j);
                break :blk sum;
            } else break;
            put(U, &r, k, @truncate(@as(u128, @bitCast(x))));
        } else return r;
    }
    if (bits == 32) {
        const double = std.mem.indexOf(u8, name, "f64x2") != null;
        const x = after(name, "trunc_sat_") orelse after(name, "relaxed_trunc_") orelse return error.Unsupported;
        const s = std.mem.indexOf(u8, x, "_s") != null;
        const count: usize = if (double) 2 else 4;
        for (0..count) |k| {
            const y: f64 = if (double) get(f64, a, k) else get(f32, a, k);
            const low: f64 = if (s) -0x1p31 else 0;
            const top: f64 = if (s) 0x1p31 - 1 else 0x1p32 - 1;
            const z: i64 = if (std.math.isNan(y)) 0 else @intFromFloat(@trunc(std.math.clamp(y, low, top)));
            put(u32, &r, k, @truncate(@as(u64, @bitCast(z))));
        }
        return r;
    }
    return error.Unsupported;
}

const Floats = enum { eq, ne, lt, gt, le, ge, add, sub, mul, div, min, max, pmin, pmax, relaxed_min, relaxed_max, relaxed_madd, relaxed_nmadd, abs, neg, sqrt, ceil, floor, trunc, nearest };

/// To the nearest whole number, of two the even one.
fn nearest(comptime T: type, x: T) T {
    const limit: T = if (T == f32) 0x1p23 else 0x1p52;
    if (!(@abs(x) < limit)) return x;
    const y = @floor(@abs(x));
    const d = @abs(x) - y;
    const up = d > 0.5 or (d == 0.5 and @mod(y, 2) == 1);
    return std.math.copysign(if (up) y + 1 else y, x);
}
/// A zero with a sign is smaller than one without.
fn least(comptime T: type, x: T, y: T, most: bool) T {
    if (std.math.isNan(x) or std.math.isNan(y)) return std.math.nan(T);
    if (x == y) return if (std.math.signbit(x) == most) y else x;
    return if ((x < y) == most) y else x;
}

fn floats(comptime T: type, name: []const u8, at: u32, a: u128, b: u128, c: u128) Error!u128 {
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const n = comptime lanes(T);
    const eql = std.mem.eql;
    if (eql(u8, name, "splat") or eql(u8, name, "extract_lane") or eql(u8, name, "replace_lane")) return ints(U, name, at, a, b, c);
    var r: u128 = 0;
    if (after(name, "convert_") != null) {
        for (0..n) |k| {
            const x: i64 = if (name[name.len - 1] == 's') get(i32, a, k) else get(u32, a, k);
            put(T, &r, k, @floatFromInt(x));
        }
        return r;
    }
    if (T == f32 and eql(u8, name, "demote_f64x2_zero")) {
        for (0..2) |k| put(f32, &r, k, @floatCast(get(f64, a, k)));
        return r;
    }
    if (T == f64 and eql(u8, name, "promote_low_f32x4")) {
        for (0..2) |k| put(f64, &r, k, get(f32, a, k));
        return r;
    }
    const op = std.meta.stringToEnum(Floats, name) orelse return error.Unsupported;
    for (0..n) |k| {
        const x = get(T, a, k);
        const y = get(T, b, k);
        const z = get(T, c, k);
        const truth: ?bool = switch (op) {
            .eq => x == y,
            .ne => x != y,
            .lt => x < y,
            .gt => x > y,
            .le => x <= y,
            .ge => x >= y,
            else => null,
        };
        if (truth) |t| {
            put(U, &r, k, if (t) std.math.maxInt(U) else 0);
            continue;
        }
        put(T, &r, k, switch (op) {
            .add => x + y,
            .sub => x - y,
            .mul => x * y,
            .div => x / y,
            .min, .relaxed_min => least(T, x, y, false),
            .max, .relaxed_max => least(T, x, y, true),
            .pmin => if (y < x) y else x,
            .pmax => if (x < y) y else x,
            .relaxed_madd => @mulAdd(T, x, y, z),
            .relaxed_nmadd => @mulAdd(T, -x, y, z),
            .abs => @abs(x),
            .neg => -x,
            .sqrt => @sqrt(x),
            .ceil => std.math.copysign(@ceil(x), x),
            .floor => std.math.copysign(@floor(x), x),
            .trunc => std.math.copysign(@trunc(x), x),
            .nearest => nearest(T, x),
            else => unreachable,
        });
    }
    return r;
}
