//! REAL / DOUBLE PRECISION text I/O and checked arithmetic (Layer 0, Q02).
//!
//! Input is checked against the float8in/float4in grammar measured on the
//! reference (musl strtod) BEFORE std.fmt.parseFloat sees it, after trimming
//! whitespace; letters match case-insensitively:
//!   decimal  [+-]?(digits.digits?|.digits|digits)([eE][+-]?digits)?
//!   hex      [+-]?0x(hex.hex?|.hex|hex)(p[+-]?digits)?
//!   special  [+-]?(Infinity|inf|NaN)
//! Anything else is 22P02; an overflow, or an underflow to zero of non-zero
//! digits, is 22003. Output is the shortest round-trip digits
//! (std.fmt.float.render) laid out like PostgreSQL's float8out/float4out with
//! extra_float_digits = 1: fixed notation for decimal exponents -4..14
//! (float4: -4..5), otherwise d.ddde+XX.
const std = @import("std");
const types = @import("types.sig");
const Error = types.Error;

fn space(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n' or byte == 0x0b or byte == 0x0c;
}

fn lower(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + 32 else byte;
}

fn insensitive(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lower(x) != y) return false;
    return true;
}

fn hexDigit(byte: u8) bool {
    return types.digit(byte) or (lower(byte) >= 'a' and lower(byte) <= 'f');
}

const Shape = struct { special: enum { none, inf, nan } = .none, negative: bool = false, nonzero: bool = false };

/// Grammar check; returns the trimmed text and its shape.
fn check(text: []const u8) Error!Shape {
    var out: Shape = .{};
    var index: usize = 0;
    if (index < text.len and (text[index] == '+' or text[index] == '-')) {
        out.negative = text[index] == '-';
        index += 1;
    }
    const rest = text[index..];
    if (insensitive(rest, "infinity") or insensitive(rest, "inf")) {
        out.special = .inf;
        return out;
    }
    if (insensitive(rest, "nan")) {
        out.special = .nan;
        return out;
    }
    const hex = rest.len > 2 and rest[0] == '0' and lower(rest[1]) == 'x';
    if (hex) index += 2;
    const digitFn = if (hex) &hexDigit else &types.digit;
    var mantissa: usize = 0;
    while (index < text.len and digitFn(text[index])) : (index += 1) {
        mantissa += 1;
        if (text[index] != '0') out.nonzero = true;
    }
    if (index < text.len and text[index] == '.') {
        index += 1;
        while (index < text.len and digitFn(text[index])) : (index += 1) {
            mantissa += 1;
            if (text[index] != '0') out.nonzero = true;
        }
    }
    if (mantissa == 0) return error.InvalidTextRepresentation;
    const marker: u8 = if (hex) 'p' else 'e';
    if (index < text.len and lower(text[index]) == marker) {
        index += 1;
        if (index < text.len and (text[index] == '+' or text[index] == '-')) index += 1;
        const start = index;
        while (index < text.len and types.digit(text[index])) index += 1;
        if (index == start) return error.InvalidTextRepresentation;
    }
    if (index != text.len) return error.InvalidTextRepresentation;
    return out;
}

/// float8in / float4in.
pub fn parse(comptime T: type, input: []const u8) Error!T {
    var start: usize = 0;
    var end = input.len;
    while (start < end and space(input[start])) start += 1;
    while (end > start and space(input[end - 1])) end -= 1;
    const text = input[start..end];
    const shape = try check(text);
    switch (shape.special) {
        .inf => return if (shape.negative) -inf(T) else inf(T),
        .nan => return nan(T),
        .none => {},
    }
    const value = std.fmt.parseFloat(T, text) catch return error.InvalidTextRepresentation;
    if (isInf(value)) return error.NumericValueOutOfRange;
    if (value == 0 and shape.nonzero) return error.NumericValueOutOfRange;
    return value;
}

/// float8out / float4out (extra_float_digits = 1: shortest exact digits).
pub fn format(comptime T: type, value: T, extra_digits: i8, out: []u8) []const u8 {
    if (isNan(value)) return copy(out, "NaN");
    if (isInf(value)) return copy(out, if (value < 0) "-Infinity" else "Infinity");
    if (value == 0) return copy(out, if (signbit(value)) "-0" else "0");
    const standard: i32 = if (T == f32) 6 else 15;
    if (extra_digits <= 0) {
        const precision = @max(standard + @as(i32, extra_digits), 1);
        const rounded = roundedSignificant(value, @intCast(precision));
        return writeDigits(rounded.digits[0..rounded.len], rounded.exponent, precision, signbit(value), out);
    }
    var buffer: [64]u8 = undefined;
    const scientific = std.fmt.float.render(&buffer, value, .{ .mode = .scientific }) catch unreachable;
    // scientific: [-]d[.ddd]e[-]x
    var digits: [32]u8 = undefined;
    var count: usize = 0;
    var index: usize = 0;
    const negative = scientific[0] == '-';
    if (negative) index = 1;
    while (index < scientific.len and scientific[index] != 'e') : (index += 1) {
        if (scientific[index] == '.') continue;
        digits[count] = scientific[index];
        count += 1;
    }
    index += 1;
    var exponent_negative = false;
    if (index < scientific.len and scientific[index] == '-') {
        exponent_negative = true;
        index += 1;
    }
    var exponent: i32 = 0;
    while (index < scientific.len) : (index += 1) exponent = exponent * 10 + (scientific[index] - '0');
    if (exponent_negative) exponent = -exponent;
    if (onMidpoint(T, value, digits[0..count], exponent)) {
        // PostgreSQL's Ryu is built with STRICTLY_SHORTEST 0 (ryu_common.h):
        // it never prints the exact midpoint between two representable
        // values, so the interval is open. Take the shortest correctly
        // rounded digits that are not a midpoint and read back as `value`.
        const limit: usize = if (T == f32) 9 else 17;
        var precision = count;
        while (precision <= limit) : (precision += 1) {
            const rounded = roundedSignificant(value, precision);
            const candidate = rounded.digits[0..rounded.len];
            if (onMidpoint(T, value, candidate, rounded.exponent)) continue;
            if (!readsBack(T, value, candidate, rounded.exponent)) continue;
            return writeDigits(candidate, rounded.exponent, standard, negative, out);
        }
    }
    return writeDigits(digits[0..count], exponent, standard, negative, out);
}

/// Whether digits d.ddd x 10^exponent is exactly the midpoint between the
/// finite non-zero `value` and one of its neighbours (integer arithmetic only:
/// both sides are compared as odd part x 2^power).
fn onMidpoint(comptime T: type, value: T, digits: []const u8, exponent: i32) bool {
    const mantissa_bits: u6 = if (T == f32) 23 else 52;
    const exponent_mask: u64 = if (T == f32) 0xff else 0x7ff;
    const bias: i32 = if (T == f32) 150 else 1075;
    const bits: u64 = if (T == f32) @as(u32, @bitCast(value)) else @as(u64, @bitCast(value));
    const fraction = bits & ((@as(u64, 1) << mantissa_bits) - 1);
    const biased: i32 = @intCast((bits >> mantissa_bits) & exponent_mask);
    const significand = fraction | (if (biased == 0) @as(u64, 0) else @as(u64, 1) << mantissa_bits);
    const binary: i32 = (if (biased == 0) 1 else biased) - bias;

    var decimal: u64 = 0;
    for (digits) |digit| decimal = decimal * 10 + (digit - '0');
    if (decimal == 0) return false;
    var power10: i32 = exponent - @as(i32, @intCast(digits.len - 1));
    // decimal x 10^power10 as odd x 2^twos.
    const zeros: i32 = @intCast(@ctz(decimal));
    var odd: u128 = decimal >> @intCast(zeros);
    const twos: i32 = zeros + power10;
    if (power10 >= 0) {
        if (power10 > 27) return false;
        while (power10 > 0) : (power10 -= 1) odd *= 5;
    } else {
        while (power10 < 0) : (power10 += 1) {
            if (odd % 5 != 0) return false;
            odd /= 5;
        }
    }
    const upper: u128 = 2 * @as(u128, significand) + 1;
    if (twos == binary - 1 and odd == upper) return true;
    if (fraction == 0 and biased > 1) {
        const below: u128 = 4 * @as(u128, significand) - 1;
        return twos == binary - 2 and odd == below;
    }
    if (significand == 0) return false;
    const below: u128 = 2 * @as(u128, significand) - 1;
    return twos == binary - 1 and odd == below;
}

fn readsBack(comptime T: type, value: T, digits: []const u8, exponent: i32) bool {
    var text: [48]u8 = undefined;
    var at: usize = 0;
    for (digits, 0..) |digit, index| {
        text[at] = digit;
        at += 1;
        if (index == 0) {
            text[at] = '.';
            at += 1;
        }
    }
    const written = std.fmt.bufPrint(text[at..], "e{d}", .{exponent}) catch return false;
    at += written.len;
    const parsed = std.fmt.parseFloat(T, text[0..at]) catch return false;
    return parsed == @abs(value);
}

const Significant = struct { digits: [17]u8 = undefined, len: usize = 0, exponent: i32 = 0 };

/// `value` (finite, non-zero) rounded once to `precision` (at most 16)
/// significant digits, trailing zeros removed, into `out`; returns their
/// count and the decimal exponent (XPath number formatting, B11 wave 5).
pub fn roundedDigits(value: f64, precision: usize, out: *[16]u8) struct { len: usize, exponent: i32 } {
    const rounded = roundedSignificant(value, precision);
    @memcpy(out[0..rounded.len], rounded.digits[0..rounded.len]);
    return .{ .len = rounded.len, .exponent = rounded.exponent };
}
const decimal_limb_base = 1000000000;

/// Round the exact binary value once. Rounding the shortest decimal first
/// loses the side of a decimal midpoint occupied by the original value.
fn roundedSignificant(value: anytype, precision: usize) Significant {
    const bits: u64 = @bitCast(@as(f64, value));
    const biased: i32 = @intCast((bits >> 52) & 0x7ff);
    const significand = (bits & 0xfffffffffffff) | (if (biased == 0) @as(u64, 0) else @as(u64, 1) << 52);
    const normalized_exponent: i32 = if (biased == 0) 1 else biased;
    var binary_exponent: i32 = normalized_exponent - 1075;
    const trailing: i32 = @intCast(@ctz(significand));
    const reduced = significand >> @intCast(trailing);
    binary_exponent += trailing;
    const decimal_places = @max(-binary_exponent, 0);

    // The longest exact f64 coefficient has at most 767 decimal digits.
    var limbs: [86]u32 = undefined;
    limbs[0] = @intCast(reduced % decimal_limb_base);
    const high: u32 = @intCast(reduced / decimal_limb_base);
    limbs[1] = high;
    var used: usize = if (high == 0) 1 else 2;
    var exponent_left = @abs(binary_exponent);
    const power_base: u32 = if (binary_exponent < 0) 5 else 2;
    const chunk: u32 = if (binary_exponent < 0) 13 else 29;
    while (exponent_left != 0) {
        const steps = @min(chunk, exponent_left);
        var factor: u32 = 1;
        for (0..steps) |_| factor *= power_base;
        var carry: u64 = 0;
        for (limbs[0..used]) |*limb| {
            const product = @as(u64, limb.*) * factor + carry;
            limb.* = @intCast(product % decimal_limb_base);
            carry = product / decimal_limb_base;
        }
        while (carry != 0) {
            limbs[used] = @intCast(carry % decimal_limb_base);
            used += 1;
            carry /= decimal_limb_base;
        }
        exponent_left -= steps;
    }

    var leading_divisor: u32 = 100000000;
    var leading_digits: i32 = 9;
    while (limbs[used - 1] < leading_divisor) : (leading_digits -= 1) leading_divisor /= 10;
    var result: Significant = .{ .exponent = @as(i32, @intCast((used - 1) * 9)) + leading_digits - 1 - decimal_places };
    var position = used;
    var guard: u8 = 0;
    var sticky = false;
    var divisor = leading_divisor;
    while (position != 0) {
        position -= 1;
        var limb = limbs[position];
        while (divisor != 0 and result.len < precision) : (divisor /= 10) {
            result.digits[result.len] = @intCast('0' + limb / divisor);
            result.len += 1;
            limb %= divisor;
        }
        if (divisor != 0) {
            guard = @intCast(limb / divisor);
            sticky = limb % divisor != 0;
            for (limbs[0..position]) |rest| sticky = sticky or rest != 0;
            break;
        }
        divisor = 100000000;
    }
    if (guard > 5 or (guard == 5 and (sticky or result.digits[result.len - 1] & 1 != 0))) {
        var digit = result.len;
        while (digit != 0 and result.digits[digit - 1] == '9') {
            digit -= 1;
            result.digits[digit] = '0';
        }
        if (digit == 0) {
            result.digits[0] = '1';
            result.exponent += 1;
        } else result.digits[digit - 1] += 1;
    }
    while (result.len > 1 and result.digits[result.len - 1] == '0') result.len -= 1;
    return result;
}

fn writeDigits(digits: []const u8, exponent: i32, fixed_limit: i32, negative: bool, out: []u8) []const u8 {
    const count = digits.len;
    var at: usize = 0;
    if (negative) {
        out[0] = '-';
        at = 1;
    }
    if (exponent < -4 or exponent >= fixed_limit) {
        out[at] = digits[0];
        at += 1;
        if (count > 1) {
            out[at] = '.';
            at += 1;
            @memcpy(out[at..][0 .. count - 1], digits[1..count]);
            at += count - 1;
        }
        out[at] = 'e';
        out[at + 1] = if (exponent < 0) '-' else '+';
        at += 2;
        const magnitude: u32 = @intCast(if (exponent < 0) -exponent else exponent);
        if (magnitude >= 100) {
            out[at] = @intCast('0' + magnitude / 100);
            at += 1;
        }
        out[at] = @intCast('0' + (magnitude / 10) % 10);
        out[at + 1] = @intCast('0' + magnitude % 10);
        return out[0 .. at + 2];
    }
    if (exponent < 0) {
        const zeros: usize = @intCast(-exponent - 1);
        out[at] = '0';
        out[at + 1] = '.';
        at += 2;
        @memset(out[at..][0..zeros], '0');
        at += zeros;
        @memcpy(out[at..][0..count], digits[0..count]);
        return out[0 .. at + count];
    }
    const integer: usize = @intCast(exponent + 1);
    for (0..@max(integer, count)) |position| {
        if (position == integer) {
            out[at] = '.';
            at += 1;
        }
        out[at] = if (position < count) digits[position] else '0';
        at += 1;
    }
    return out[0..at];
}

fn copy(out: []u8, text: []const u8) []const u8 {
    @memcpy(out[0..text.len], text);
    return out[0..text.len];
}

/// Scientific text of a finite value rounded to `significant` digits
/// (%.*e; float8_numeric uses DBL_DIG = 15, float4_numeric FLT_DIG = 6).
pub fn roundedText(comptime T: type, value: T, significant: usize, out: []u8) []const u8 {
    return std.fmt.float.render(out, value, .{ .mode = .scientific, .precision = significant - 1 }) catch unreachable;
}

pub fn isNan(value: anytype) bool {
    return value != value;
}

pub fn inf(comptime T: type) T {
    return if (T == f32) @as(f32, @bitCast(@as(u32, 0x7f800000))) else @as(f64, @bitCast(@as(u64, 0x7ff0000000000000)));
}

pub fn nan(comptime T: type) T {
    return if (T == f32) @as(f32, @bitCast(@as(u32, 0x7fc00000))) else @as(f64, @bitCast(@as(u64, 0x7ff8000000000000)));
}

pub fn isInf(value: anytype) bool {
    const T = @TypeOf(value);
    return value == inf(T) or value == -inf(T);
}

pub fn signbit(value: anytype) bool {
    const T = @TypeOf(value);
    if (T == f32) return @as(u32, @bitCast(value)) >> 31 != 0;
    return @as(u64, @bitCast(value)) >> 63 != 0;
}

pub fn ArithmeticOf(comptime T: type) type {
    return struct {
        fn overflow(result: T, a: T, b: T) bool {
            return isInf(result) and !isInf(a) and !isInf(b);
        }

        pub fn add(a: T, b: T) Error!T {
            const result = a + b;
            if (overflow(result, a, b)) return error.NumericValueOutOfRange;
            return result;
        }

        pub fn sub(a: T, b: T) Error!T {
            const result = a - b;
            if (overflow(result, a, b)) return error.NumericValueOutOfRange;
            return result;
        }

        pub fn mul(a: T, b: T) Error!T {
            const result = a * b;
            if (overflow(result, a, b)) return error.NumericValueOutOfRange;
            if (result == 0 and a != 0 and b != 0) return error.NumericValueOutOfRange;
            return result;
        }

        pub fn div(a: T, b: T) Error!T {
            // float4_div / float8_div: NaN divided by zero is NaN.
            if (b == 0 and a == a) return error.DivisionByZero;
            const result = a / b;
            if (isInf(result) and !isInf(a)) return error.NumericValueOutOfRange;
            if (result == 0 and a != 0 and !isInf(b)) return error.NumericValueOutOfRange;
            return result;
        }
    };
}

/// Portable rint(): nearest-even without libc or ambient rounding-mode state.
/// At/above 2^52 every finite float8 is integral; the same bit guard retains
/// NaNs and infinities. Smaller conversions are safely bounded inside i64.
pub fn rint(value: f64) f64 {
    const bits: u64 = @bitCast(value);
    if (bits & 0x7fff_ffff_ffff_ffff >= 0x4330_0000_0000_0000) return value;
    var whole: i64 = @intFromFloat(value);
    const fraction = value - @as(f64, @floatFromInt(whole));
    const distance = @abs(fraction);
    if (distance > 0.5 or (distance == 0.5 and whole & 1 != 0)) whole += if (fraction < 0) @as(i64, -1) else 1;
    // An integer cast loses the sign of zero, which ROUND(float8) retains.
    return if (whole == 0) @bitCast(bits & 0x8000_0000_0000_0000) else @floatFromInt(whole);
}

/// float -> integer cast (rint, range check 22003; NaN 22003).
pub fn toInt(value: f64, low: i64, high: i64) Error!i64 {
    if (isNan(value) or isInf(value)) return error.NumericValueOutOfRange;
    const rounded = rint(value);
    if (rounded < @as(f64, @floatFromInt(low)) or rounded > @as(f64, @floatFromInt(high))) return error.NumericValueOutOfRange;
    if (rounded >= 9223372036854775807.0) return error.NumericValueOutOfRange;
    return @intFromFloat(rounded);
}

/// btree float order: NaN after everything, NaN = NaN, -0 = 0.
pub fn compare(comptime T: type, a: T, b: T) i8 {
    const a_nan = isNan(a);
    const b_nan = isNan(b);
    if (a_nan or b_nan) return if (a_nan and b_nan) 0 else if (a_nan) 1 else -1;
    return if (a < b) -1 else if (a > b) 1 else 0;
}
