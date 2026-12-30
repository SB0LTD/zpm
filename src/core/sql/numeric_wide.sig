//! Arbitrary-length decimal integers for NUMERIC values that do not fit a
//! cell's coefficient (Layer 0, value-heap lane).
//!
//! A `Big` is a signed integer in base 10^9 limbs, least significant first,
//! held in caller storage: a `Scratch` carves limb arrays out of the
//! statement value region's free space (or a caller's stack buffer) and
//! hands them back by mark/reset. Nothing allocates; running out of scratch
//! is NumericCapacity (54000). numeric.sig and numeric_math.sig build the
//! PostgreSQL operations (scales, rounding) on these kernels.
const std = @import("std");
const types = @import("types.sig");
const Error = types.Error;

pub const radix: u32 = 1_000_000_000;
pub const limb_digits: usize = 9;
pub const pow10_limb = [10]u32{ 1, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000, 1000000000 };

/// PostgreSQL's numeric storage limits: weight up to 32767 base-10000
/// digits (131072 decimal digits before the point) and a display scale of
/// at most NUMERIC_DSCALE_MAX (16383); beyond them "value overflows numeric
/// format" (22003).
pub const max_integer_digits: usize = 131072;
pub const max_dscale: usize = 16383;

/// Limb arrays from caller-owned bytes, released by mark/reset.
pub const Scratch = struct {
    bytes: []u8,
    /// The first bytes stay free so a result can be written below the
    /// limbs it is copied from (numeric.sig finish()).
    top: usize = 8,

    pub fn init(bytes: []u8) Scratch {
        return .{ .bytes = bytes };
    }

    pub fn alloc(self: *Scratch, count: usize) Error![]u32 {
        const base = @intFromPtr(self.bytes.ptr);
        const start = std.mem.alignForward(usize, base + self.top, 4) - base;
        if (start > self.bytes.len or count > (self.bytes.len - start) / 4) return error.NumericCapacity;
        self.top = start + count * 4;
        const pointer: [*]u32 = @ptrCast(@alignCast(self.bytes.ptr + start));
        return pointer[0..count];
    }

    pub fn big(self: *Scratch, capacity: usize) Error!Big {
        return .{ .buf = try self.alloc(@max(capacity, 1)) };
    }

    pub fn mark(self: *const Scratch) usize {
        return self.top;
    }

    pub fn reset(self: *Scratch, at: usize) void {
        self.top = at;
    }
};

/// Limbs needed for `digits` decimal digits (plus one for carries).
pub fn limbsFor(digits: usize) usize {
    return digits / limb_digits + 2;
}

pub const Big = struct {
    buf: []u32 = &.{},
    len: usize = 0,
    neg: bool = false,

    pub fn mag(self: *const Big) []const u32 {
        return self.buf[0..self.len];
    }

    pub fn isZero(self: *const Big) bool {
        return self.len == 0;
    }

    pub fn trim(self: *Big) void {
        while (self.len != 0 and self.buf[self.len - 1] == 0) self.len -= 1;
        if (self.len == 0) self.neg = false;
    }

    pub fn setU64(self: *Big, value: u64, negative: bool) Error!void {
        var rest = value;
        self.len = 0;
        while (rest != 0) : (rest /= radix) {
            if (self.len == self.buf.len) return error.NumericCapacity;
            self.buf[self.len] = @intCast(rest % radix);
            self.len += 1;
        }
        self.neg = negative and self.len != 0;
    }

    pub fn setU256(self: *Big, value: u256, negative: bool) Error!void {
        var rest = value;
        self.len = 0;
        while (rest != 0) : (rest /= radix) {
            if (self.len == self.buf.len) return error.NumericCapacity;
            self.buf[self.len] = @intCast(rest % radix);
            self.len += 1;
        }
        self.neg = negative and self.len != 0;
    }

    pub fn setMag(self: *Big, limbs: []const u32, negative: bool) Error!void {
        if (limbs.len > self.buf.len) return error.NumericCapacity;
        if (self.buf.ptr != limbs.ptr) std.mem.copyForwards(u32, self.buf[0..limbs.len], limbs);
        self.len = limbs.len;
        self.neg = negative;
        self.trim();
    }

    pub fn set(self: *Big, other: *const Big) Error!void {
        return self.setMag(other.mag(), other.neg);
    }

    /// The value as u256 when it has at most 77 digits and fits.
    pub fn toU256(self: *const Big) ?u256 {
        if (self.len > 9) return null;
        var value: u512 = 0;
        var index = self.len;
        while (index != 0) {
            index -= 1;
            value = value * radix + self.buf[index];
        }
        if (value > std.math.maxInt(u256)) return null;
        return @intCast(value);
    }

    pub fn toU64(self: *const Big) ?u64 {
        if (self.len > 3) return null;
        var value: u128 = 0;
        var index = self.len;
        while (index != 0) {
            index -= 1;
            value = value * radix + self.buf[index];
        }
        if (value > std.math.maxInt(u64)) return null;
        return @intCast(value);
    }
};

fn need(value: *const Big, count: usize) Error!void {
    if (count > value.buf.len) return error.NumericCapacity;
}

pub fn digitsOfLimb(limb: u32) usize {
    var count: usize = 1;
    while (count < limb_digits and limb >= pow10_limb[count]) count += 1;
    return count;
}

/// Decimal digits of a magnitude (zero has none).
pub fn digitCount(limbs: []const u32) usize {
    if (limbs.len == 0) return 0;
    return (limbs.len - 1) * limb_digits + digitsOfLimb(limbs[limbs.len - 1]);
}

/// The decimal digit of weight 10^position.
pub fn digitAt(limbs: []const u32, position: usize) u8 {
    const index = position / limb_digits;
    if (index >= limbs.len) return 0;
    return @intCast((limbs[index] / pow10_limb[position % limb_digits]) % 10);
}

/// Whether any digit below 10^position is non-zero.
pub fn anyBelow(limbs: []const u32, position: usize) bool {
    const index = position / limb_digits;
    for (limbs[0..@min(index, limbs.len)]) |limb| if (limb != 0) return true;
    if (index >= limbs.len) return false;
    return limbs[index] % pow10_limb[position % limb_digits] != 0;
}

/// Trailing zero digits of a non-zero magnitude.
pub fn trailingZeros(limbs: []const u32) usize {
    var count: usize = 0;
    for (limbs) |limb| {
        if (limb == 0) {
            count += limb_digits;
            continue;
        }
        var rest = limb;
        while (rest % 10 == 0) : (rest /= 10) count += 1;
        return count;
    }
    return count;
}

pub fn compareMag(a: []const u32, b: []const u32) i8 {
    if (a.len != b.len) return if (a.len < b.len) -1 else 1;
    var index = a.len;
    while (index != 0) {
        index -= 1;
        if (a[index] != b[index]) return if (a[index] < b[index]) -1 else 1;
    }
    return 0;
}

/// out = a + b; out may start where a or b starts. Returns the length.
fn addMag(out: []u32, a: []const u32, b: []const u32) usize {
    const longer = if (a.len >= b.len) a else b;
    const shorter = if (a.len >= b.len) b else a;
    var carry: u32 = 0;
    for (0..longer.len) |index| {
        var sum: u32 = longer[index] + carry + (if (index < shorter.len) shorter[index] else 0);
        if (sum >= radix) {
            sum -= radix;
            carry = 1;
        } else carry = 0;
        out[index] = sum;
    }
    if (carry != 0) {
        out[longer.len] = 1;
        return longer.len + 1;
    }
    return longer.len;
}

/// out = a - b for a >= b; out may start where a or b starts.
fn subMag(out: []u32, a: []const u32, b: []const u32) usize {
    var borrow: u32 = 0;
    for (0..a.len) |index| {
        const subtrahend: u64 = @as(u64, if (index < b.len) b[index] else 0) + borrow;
        if (a[index] >= subtrahend) {
            out[index] = @intCast(a[index] - subtrahend);
            borrow = 0;
        } else {
            out[index] = @intCast(@as(u64, a[index]) + radix - subtrahend);
            borrow = 1;
        }
    }
    var length = a.len;
    while (length != 0 and out[length - 1] == 0) length -= 1;
    return length;
}

/// dst = a + b (signed). dst may be a or b.
pub fn add(dst: *Big, a: *const Big, b: *const Big) Error!void {
    const left = a.mag();
    const right = b.mag();
    const left_negative = a.neg;
    const right_negative = b.neg;
    if (left_negative == right_negative) {
        try need(dst, @max(left.len, right.len) + 1);
        dst.len = addMag(dst.buf, left, right);
        dst.neg = left_negative;
    } else if (compareMag(left, right) >= 0) {
        try need(dst, left.len);
        dst.len = subMag(dst.buf, left, right);
        dst.neg = left_negative;
    } else {
        try need(dst, right.len);
        dst.len = subMag(dst.buf, right, left);
        dst.neg = right_negative;
    }
    dst.trim();
}

pub fn sub(dst: *Big, a: *const Big, b: *const Big) Error!void {
    const negated: Big = .{ .buf = b.buf, .len = b.len, .neg = !b.neg and b.len != 0 };
    return add(dst, a, &negated);
}

/// dst = a * b; dst must not overlap a or b.
pub fn mul(dst: *Big, a: *const Big, b: *const Big) Error!void {
    if (a.len == 0 or b.len == 0) {
        dst.len = 0;
        dst.neg = false;
        return;
    }
    try need(dst, a.len + b.len);
    const out = dst.buf[0 .. a.len + b.len];
    @memset(out, 0);
    const left = a.mag();
    const right = b.mag();
    for (left, 0..) |x, i| {
        if (x == 0) continue;
        var carry: u64 = 0;
        for (right, 0..) |y, j| {
            const t: u64 = @as(u64, out[i + j]) + @as(u64, x) * y + carry;
            out[i + j] = @intCast(t % radix);
            carry = t / radix;
        }
        out[i + right.len] = @intCast(carry);
    }
    dst.len = a.len + b.len;
    dst.neg = a.neg != b.neg;
    dst.trim();
}

/// x = x * factor + addend (magnitude), factor and addend below radix.
pub fn mulSmall(x: *Big, factor: u32, addend: u32) Error!void {
    var carry: u64 = addend;
    for (x.buf[0..x.len]) |*limb| {
        const t: u64 = @as(u64, limb.*) * factor + carry;
        limb.* = @intCast(t % radix);
        carry = t / radix;
    }
    if (carry != 0) {
        try need(x, x.len + 1);
        x.buf[x.len] = @intCast(carry);
        x.len += 1;
    }
    x.trim();
}

/// x = x / divisor (magnitude, truncated); returns the remainder.
pub fn divSmall(x: *Big, divisor: u32) u32 {
    var rest: u64 = 0;
    var index = x.len;
    while (index != 0) {
        index -= 1;
        const t = rest * radix + x.buf[index];
        x.buf[index] = @intCast(t / divisor);
        rest = t % divisor;
    }
    x.trim();
    return @intCast(rest);
}

/// x = |x| + 1 keeping the sign (rounding away from zero).
pub fn bumpMagnitude(x: *Big) Error!void {
    const negative = x.neg;
    try mulSmall(x, 1, 1);
    x.neg = negative;
}

/// x *= 10^count.
pub fn scaleUp(x: *Big, count: usize) Error!void {
    if (x.len == 0 or count == 0) return;
    const negative = x.neg;
    try mulSmall(x, pow10_limb[count % limb_digits], 0);
    const shift = count / limb_digits;
    if (shift != 0) {
        try need(x, x.len + shift);
        std.mem.copyBackwards(u32, x.buf[shift .. shift + x.len], x.buf[0..x.len]);
        @memset(x.buf[0..shift], 0);
        x.len += shift;
    }
    x.neg = negative;
}

/// x = trunc(x / 10^count).
pub fn scaleDownTrunc(x: *Big, count: usize) void {
    if (x.len == 0 or count == 0) return;
    const negative = x.neg;
    const shift = count / limb_digits;
    if (shift >= x.len) {
        x.len = 0;
        x.neg = false;
        return;
    }
    if (shift != 0) {
        std.mem.copyForwards(u32, x.buf[0 .. x.len - shift], x.buf[shift..x.len]);
        x.len -= shift;
    }
    _ = divSmall(x, pow10_limb[count % limb_digits]);
    x.neg = negative and x.len != 0;
}

/// x = round(x / 10^count), half away from zero.
pub fn scaleDownRound(x: *Big, count: usize) Error!void {
    if (count == 0 or x.len == 0) return;
    const up = digitAt(x.mag(), count - 1) >= 5;
    const negative = x.neg;
    scaleDownTrunc(x, count);
    if (up) {
        try mulSmall(x, 1, 1);
        x.neg = negative;
    }
}

/// Magnitude division: quotient = trunc(|a| / |b|), remainder = |a| mod |b|
/// (either may be null). Neither may overlap a or b. Knuth's algorithm D.
pub fn divMod(quotient: ?*Big, remainder: ?*Big, a: *const Big, b: *const Big, scratch: *Scratch) Error!void {
    if (b.len == 0) return error.DivisionByZero;
    const top = scratch.mark();
    defer scratch.reset(top);
    if (compareMag(a.mag(), b.mag()) < 0) {
        if (quotient) |q| {
            q.len = 0;
            q.neg = false;
        }
        if (remainder) |r| try r.setMag(a.mag(), false);
        return;
    }
    if (b.len == 1) {
        var work = try scratch.big(a.len);
        try work.setMag(a.mag(), false);
        const rest = divSmall(&work, b.buf[0]);
        if (quotient) |q| try q.setMag(work.mag(), false);
        if (remainder) |r| try r.setU64(rest, false);
        return;
    }
    const n = b.len;
    const m = a.len - n;
    const factor: u32 = @intCast(radix / (@as(u64, b.buf[n - 1]) + 1));
    var u = try scratch.big(a.len + 1);
    try u.setMag(a.mag(), false);
    var v = try scratch.big(n + 1);
    try v.setMag(b.mag(), false);
    if (factor != 1) {
        try mulSmall(&u, factor, 0);
        try mulSmall(&v, factor, 0);
    }
    // u keeps a top limb of zero when the normalisation did not carry.
    while (u.len < a.len + 1) : (u.len += 1) u.buf[u.len] = 0;
    const q_limbs = try scratch.alloc(m + 1);
    const vt: u64 = v.buf[n - 1];
    const vs: u64 = v.buf[n - 2];
    var j: usize = m + 1;
    while (j != 0) {
        j -= 1;
        const numerator: u64 = @as(u64, u.buf[j + n]) * radix + u.buf[j + n - 1];
        var qhat: u64 = numerator / vt;
        var rhat: u64 = numerator % vt;
        while (qhat >= radix or qhat * vs > rhat * radix + u.buf[j + n - 2]) {
            qhat -= 1;
            rhat += vt;
            if (rhat >= radix) break;
        }
        var carry: u64 = 0;
        var borrow: i64 = 0;
        for (0..n) |i| {
            const product = qhat * v.buf[i] + carry;
            carry = product / radix;
            var t: i64 = @as(i64, u.buf[i + j]) - @as(i64, @intCast(product % radix)) - borrow;
            if (t < 0) {
                t += radix;
                borrow = 1;
            } else borrow = 0;
            u.buf[i + j] = @intCast(t);
        }
        const last: i64 = @as(i64, u.buf[j + n]) - @as(i64, @intCast(carry)) - borrow;
        if (last < 0) {
            qhat -= 1;
            var back: u64 = 0;
            for (0..n) |i| {
                const s: u64 = @as(u64, u.buf[i + j]) + v.buf[i] + back;
                u.buf[i + j] = @intCast(s % radix);
                back = s / radix;
            }
            u.buf[j + n] = @intCast(last + @as(i64, @intCast(back)));
        } else u.buf[j + n] = @intCast(last);
        q_limbs[j] = @intCast(qhat);
    }
    if (quotient) |q| try q.setMag(q_limbs, false);
    if (remainder) |r| {
        u.len = n;
        u.trim();
        if (factor != 1) _ = divSmall(&u, factor);
        try r.setMag(u.mag(), false);
    }
}

/// dst = trunc(a / b) with the sign of the quotient.
pub fn divTrunc(dst: *Big, a: *const Big, b: *const Big, scratch: *Scratch) Error!void {
    const negative = a.neg != b.neg;
    try divMod(dst, null, a, b, scratch);
    dst.neg = negative and dst.len != 0;
}

/// dst = round(a / b) half away from zero.
pub fn divRound(dst: *Big, a: *const Big, b: *const Big, scratch: *Scratch) Error!void {
    const negative = a.neg != b.neg;
    const top = scratch.mark();
    defer scratch.reset(top);
    var rest = try scratch.big(b.len + 1);
    try divMod(dst, &rest, a, b, scratch);
    // Round up when 2r >= |b|.
    try mulSmall(&rest, 2, 0);
    if (compareMag(rest.mag(), b.mag()) >= 0) try mulSmall(dst, 1, 1);
    dst.neg = negative and dst.len != 0;
}

/// dst = floor(sqrt(a)) for a >= 0 (Newton's method from an overestimate).
pub fn isqrt(dst: *Big, a: *const Big, scratch: *Scratch) Error!void {
    if (a.len == 0) {
        dst.len = 0;
        dst.neg = false;
        return;
    }
    if (a.len <= 2) {
        const value = a.toU64().?;
        try dst.setU64(std.math.sqrt(value), false);
        return;
    }
    const top = scratch.mark();
    defer scratch.reset(top);
    // Leading 18 or 19 digits L with a = L * 10^e (e even): sqrt(a) <
    // (sqrt(L) + 1) 10^(e/2), and the double's error is far below one.
    const digits = digitCount(a.mag());
    var exponent = digits - 18;
    if (exponent % 2 == 1) exponent -= 1;
    var leading: u64 = 0;
    var position = digits;
    while (position > exponent) {
        position -= 1;
        leading = leading * 10 + digitAt(a.mag(), position);
    }
    const root: u64 = @intFromFloat(@floor(@sqrt(@as(f64, @floatFromInt(leading)))));
    const capacity = a.len / 2 + 3;
    var x = try scratch.big(capacity + 1);
    try x.setU64(root + 2, false);
    try scaleUp(&x, exponent / 2);
    var q = try scratch.big(a.len + 1);
    var y = try scratch.big(capacity + 2);
    while (true) {
        try divMod(&q, null, a, &x, scratch);
        try add(&y, &x, &q);
        _ = divSmall(&y, 2);
        if (compareMag(y.mag(), x.mag()) >= 0) break;
        try x.set(&y);
    }
    try dst.setMag(x.mag(), false);
}

/// dst = trunc(a * b / 10^w): fixed-point product with `w` decimals.
pub fn fixedMul(dst: *Big, a: *const Big, b: *const Big, w: usize, scratch: *Scratch) Error!void {
    const top = scratch.mark();
    defer scratch.reset(top);
    var product = try scratch.big(a.len + b.len + 1);
    try mul(&product, a, b);
    scaleDownTrunc(&product, w);
    try dst.set(&product);
}

/// dst = trunc(a * 10^w / b): fixed-point quotient with `w` decimals.
pub fn fixedDiv(dst: *Big, a: *const Big, b: *const Big, w: usize, scratch: *Scratch) Error!void {
    const top = scratch.mark();
    defer scratch.reset(top);
    var numerator = try scratch.big(a.len + w / limb_digits + 2);
    try numerator.set(a);
    try scaleUp(&numerator, w);
    var out = try scratch.big(numerator.len + 1);
    try divTrunc(&out, &numerator, b, scratch);
    try dst.set(&out);
}

/// x = 10^power.
pub fn setPow10(x: *Big, power: usize) Error!void {
    try x.setU64(1, false);
    try scaleUp(x, power);
}

/// Decimal digits of the magnitude into `out` (no sign); returns the text.
pub fn writeDigits(limbs: []const u32, out: []u8) Error![]u8 {
    if (limbs.len == 0) {
        if (out.len == 0) return error.TextCapacity;
        out[0] = '0';
        return out[0..1];
    }
    const count = digitCount(limbs);
    if (count > out.len) return error.TextCapacity;
    var at = count;
    for (limbs, 0..) |limb, index| {
        var rest = limb;
        const width = if (index + 1 == limbs.len) digitsOfLimb(limb) else limb_digits;
        for (0..width) |_| {
            at -= 1;
            out[at] = @intCast('0' + rest % 10);
            rest /= 10;
        }
    }
    return out[0..count];
}

test "wide division and roots" {
    var bytes: [8192]u8 align(4) = undefined;
    var scratch = Scratch.init(&bytes);
    var a = try scratch.big(40);
    var b = try scratch.big(40);
    var q = try scratch.big(40);
    var r = try scratch.big(40);
    try setPow10(&a, 100);
    try b.setU64(7, false);
    try scaleUp(&b, 30);
    try mulSmall(&b, 1, 3);
    try divMod(&q, &r, &a, &b, &scratch);
    var check = try scratch.big(80);
    try mul(&check, &q, &b);
    try add(&check, &check, &r);
    try std.testing.expect(compareMag(check.mag(), a.mag()) == 0);
    try isqrt(&q, &a, &scratch);
    var expected = try scratch.big(40);
    try setPow10(&expected, 50);
    try std.testing.expect(compareMag(q.mag(), expected.mag()) == 0);
}
