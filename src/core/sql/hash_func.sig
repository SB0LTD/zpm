//! PostgreSQL's hash functions (Layer 0), ported from src/common/hashfn.c
//! (Bob Jenkins' lookup3 as PostgreSQL ships it) and the type hash
//! functions of the backend (hashfunc.c, float.c, numeric.c, ...), so
//! hashint4(42) and its kin give PostgreSQL's values bit for bit.
//!
//! Every standard hash is the low 32 bits of the extended hash with seed 0;
//! a non-zero seed perturbs the state before the key is mixed in. Values
//! are computed little-endian (PostgreSQL's word fetches on x86-64 and
//! AArch64 read the key bytes in that order).
const std = @import("std");

inline fn rot(x: u32, k: u5) u32 {
    return std.math.rotl(u32, x, k);
}

const State = struct {
    a: u32,
    b: u32,
    c: u32,

    fn mix(s: *State) void {
        s.a -%= s.c;
        s.a ^= rot(s.c, 4);
        s.c +%= s.b;
        s.b -%= s.a;
        s.b ^= rot(s.a, 6);
        s.a +%= s.c;
        s.c -%= s.b;
        s.c ^= rot(s.b, 8);
        s.b +%= s.a;
        s.a -%= s.c;
        s.a ^= rot(s.c, 16);
        s.c +%= s.b;
        s.b -%= s.a;
        s.b ^= rot(s.a, 19);
        s.a +%= s.c;
        s.c -%= s.b;
        s.c ^= rot(s.b, 4);
        s.b +%= s.a;
    }

    fn final(s: *State) void {
        s.c ^= s.b;
        s.c -%= rot(s.b, 14);
        s.a ^= s.c;
        s.a -%= rot(s.c, 11);
        s.b ^= s.a;
        s.b -%= rot(s.a, 25);
        s.c ^= s.b;
        s.c -%= rot(s.b, 16);
        s.a ^= s.c;
        s.a -%= rot(s.c, 4);
        s.b ^= s.a;
        s.b -%= rot(s.a, 14);
        s.c ^= s.b;
        s.c -%= rot(s.b, 24);
    }

    fn init(length: u32, seed: u64) State {
        const start = 0x9e3779b9 +% length +% 3923095;
        var s: State = .{ .a = start, .b = start, .c = start };
        if (seed != 0) {
            s.a +%= @truncate(seed >> 32);
            s.b +%= @truncate(seed);
            s.mix();
        }
        return s;
    }

    fn result(s: *const State) u64 {
        return (@as(u64, s.b) << 32) | s.c;
    }
};

fn word(k: []const u8) u32 {
    return @as(u32, k[0]) | (@as(u32, k[1]) << 8) | (@as(u32, k[2]) << 16) | (@as(u32, k[3]) << 24);
}

/// hash_bytes_extended (hash_any_extended); seed 0 gives hash_bytes in the
/// low 32 bits.
pub fn bytesExtended(key: []const u8, seed: u64) u64 {
    var s = State.init(@truncate(key.len), seed);
    var k = key;
    while (k.len >= 12) {
        s.a +%= word(k[0..4]);
        s.b +%= word(k[4..8]);
        s.c +%= word(k[8..12]);
        s.mix();
        k = k[12..];
    }
    const len = k.len;
    if (len >= 11) s.c +%= @as(u32, k[10]) << 24;
    if (len >= 10) s.c +%= @as(u32, k[9]) << 16;
    if (len >= 9) s.c +%= @as(u32, k[8]) << 8;
    if (len >= 8) s.b +%= @as(u32, k[7]) << 24;
    if (len >= 7) s.b +%= @as(u32, k[6]) << 16;
    if (len >= 6) s.b +%= @as(u32, k[5]) << 8;
    if (len >= 5) s.b +%= k[4];
    if (len >= 4) s.a +%= @as(u32, k[3]) << 24;
    if (len >= 3) s.a +%= @as(u32, k[2]) << 16;
    if (len >= 2) s.a +%= @as(u32, k[1]) << 8;
    if (len >= 1) s.a +%= k[0];
    s.final();
    return s.result();
}

/// hash_bytes (hash_any).
pub fn bytes(key: []const u8) u32 {
    return @truncate(bytesExtended(key, 0));
}

/// hash_bytes_uint32_extended (hash_uint32_extended).
pub fn uint32Extended(k: u32, seed: u64) u64 {
    var s = State.init(4, seed);
    s.a +%= k;
    s.final();
    return s.result();
}

/// hash_bytes_uint32 (hash_uint32).
pub fn uint32(k: u32) u32 {
    return @truncate(uint32Extended(k, 0));
}

/// hashint8extended: the halves folded by the sign before hashing.
pub fn int8Extended(value: i64, seed: u64) u64 {
    var low: u32 = @truncate(@as(u64, @bitCast(value)));
    const high: u32 = @truncate(@as(u64, @bitCast(value)) >> 32);
    low ^= if (value >= 0) high else ~high;
    return uint32Extended(low, seed);
}

/// hashfloat8extended: zero (of either sign) hashes to the seed, every NaN
/// as the one canonical NaN.
pub fn float8Extended(value: f64, seed: u64) u64 {
    if (value == 0) return seed;
    const key: f64 = if (value != value) std.math.nan(f64) else value;
    var buffer: [8]u8 = undefined;
    std.mem.writeInt(u64, &buffer, @bitCast(key), .little);
    return bytesExtended(&buffer, seed);
}

/// The PostgreSQL rotate of both 32-bit halves (ROTATE_HIGH_AND_LOW_32BITS).
pub fn rotateHalves(v: u64) u64 {
    return ((v << 1) & 0xfffffffefffffffe) | ((v >> 31) & 0x100000001);
}

/// hash_numeric_extended over the value's decimal text (as numeric_out
/// prints it): base-10000 digits without leading or trailing zero
/// digits, the weight mixed in by XOR. Specials hash to the seed, zero to
/// seed - 1.
pub fn numericExtended(text: []const u8, seed: u64) u64 {
    var body = text;
    if (body.len != 0 and (body[0] == '-' or body[0] == '+')) body = body[1..];
    if (body.len == 0 or !(body[0] >= '0' and body[0] <= '9')) return seed;
    const point = std.mem.indexOfScalar(u8, body, '.') orelse body.len;
    const integer = body[0..point];
    const fraction = if (point < body.len) body[point + 1 ..] else body[0..0];
    // Digit groups: the integer part left-padded, the fraction part
    // right-padded to whole base-10000 digits.
    const integer_groups = (integer.len + 3) / 4;
    const fraction_groups = (fraction.len + 3) / 4;
    var digits: [512]i16 = undefined;
    var count: usize = 0;
    const pad = integer_groups * 4 - integer.len;
    var group: usize = 0;
    while (group < integer_groups + fraction_groups and count < digits.len) : (group += 1) {
        var value: i16 = 0;
        for (0..4) |offset| {
            const position = group * 4 + offset;
            var digit: u8 = 0;
            if (group < integer_groups) {
                if (position >= pad) digit = integer[position - pad] - '0';
            } else {
                const at = position - integer_groups * 4;
                if (at < fraction.len) digit = fraction[at] - '0';
            }
            value = value * 10 + digit;
        }
        digits[count] = value;
        count += 1;
    }
    var weight: i32 = @as(i32, @intCast(integer_groups)) - 1;
    var start: usize = 0;
    while (start < count and digits[start] == 0) : (start += 1) weight -= 1;
    if (start == count) return seed -% 1;
    var end = count;
    while (end > start and digits[end - 1] == 0) end -= 1;
    var raw: [1024]u8 = undefined;
    for (digits[start..end], 0..) |digit, index| std.mem.writeInt(i16, raw[index * 2 ..][0..2], digit, .little);
    const digit_hash = bytesExtended(raw[0 .. (end - start) * 2], seed);
    return digit_hash ^ @as(u64, @bitCast(@as(i64, weight)));
}

/// hash_numeric.
pub fn numeric(text: []const u8) u32 {
    // The standard hash of a special is 0 and of zero is -1 (seed 0).
    return @truncate(numericExtended(text, 0));
}
