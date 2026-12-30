//! Exact NUMERIC values (Layer 0, design §4.2, Q02).
//!
//! A value is a signed decimal coefficient with a display scale:
//! value = coef x 10^-dscale. A coefficient below 10^digits
//! (Config.numeric_digits, at most 76, default 64) with a display scale of
//! at most max_scale is held inline in four 64-bit limbs (the fast path).
//! Any other finite value is out of line (`long`, value-heap lane): its
//! coefficient is base-10^9 limbs in the statement value region, the value
//! heap or a result's value bytes, as long text is. Values reach
//! PostgreSQL's limits (131072 digits before the point, display scale
//! 16383; beyond them 22003 "value overflows numeric format"). Without
//! bound value memory a value that needs to be out of line raises
//! NumericCapacity (54000), as long text raises TextCapacity.
//!
//! Rounding is half away from zero, division and modulo scales follow
//! PostgreSQL's select_div_scale / mod_var, NUMERIC(p,s) typmods follow
//! PostgreSQL 15+ (precision 1..1000, scales -1000..1000), and NaN /
//! +-Infinity are supported (NaN sorts after every other value; NaN = NaN).
//! There is no negative zero. PostgreSQL's base-10000 representation
//! (weight, first digit, ndigits) is derived on demand for select_div_scale
//! and the binary wire format.
const types = @import("types.sig");
const std = @import("std");
const Error = types.Error;
pub const wide = @import("numeric_wide.sig");
const W = wide;

pub const Special = enum(u8) { finite, nan, pinf, ninf };

/// NUMERIC_MAX_DISPLAY_SCALE: the largest scale a function chooses.
pub const max_display_scale: i32 = 1000;
/// The largest display scale held inline; larger scales are out of line.
pub const max_scale: usize = 120;
/// Text of any inline value fits format_bytes.
pub const format_bytes: usize = 200;
/// NUMERIC_MIN_SIG_DIGITS in PostgreSQL's select_div_scale.
const min_sig_digits: i32 = 16;
/// round()/trunc() scale limits (PostgreSQL 16+ numeric_round/_trunc).
pub const min_round_scale: i32 = -(32767 + 1) * 4 - 1;
pub const min_trunc_scale: i32 = -(32767 + 1) * 4;

/// The statement value region for out-of-line results (null: inline only).
pub const Region = ?*types.ValueBytes;
/// Scratch for wide arithmetic when no value region is bound: enough for
/// operands and results that fit inline at PostgreSQL's function scales.
const stack_scratch_bytes: usize = 4096;

pub const Numeric = struct {
    limbs: [4]u64 = @splat(0),
    dscale: u16 = 0,
    negative: bool = false,
    special: Special = .finite,
    /// Out of line: limbs[0] holds the address and limbs[1] the byte length
    /// of the coefficient's base-10^9 u32 limbs (little-endian, least
    /// significant first, no high zero limb). Values that fit inline are
    /// never long.
    long: bool = false,

    pub fn coef(self: *const Numeric) u256 {
        std.debug.assert(!self.long);
        return @bitCast(self.limbs);
    }

    pub fn setCoef(self: *Numeric, value: u256) void {
        self.limbs = @bitCast(value);
        self.long = false;
        if (value == 0) self.negative = false;
    }

    pub fn isZero(self: *const Numeric) bool {
        if (self.special != .finite) return false;
        if (self.long) return self.limbs[1] == 0;
        return self.coef() == 0;
    }

    pub fn longBytes(self: *const Numeric) []const u8 {
        std.debug.assert(self.long);
        const length: usize = @intCast(self.limbs[1]);
        if (length == 0) return &.{};
        const pointer: [*]const u8 = @ptrFromInt(@as(usize, @intCast(self.limbs[0])));
        return pointer[0..length];
    }

    /// The same value with its limbs at `bytes` (same length).
    pub fn relocated(self: *const Numeric, bytes: []const u8) Numeric {
        var out = self.*;
        out.limbs[0] = @intFromPtr(bytes.ptr);
        out.limbs[1] = bytes.len;
        return out;
    }
};

/// A long value over `bytes` (base-10^9 u32 limbs, little-endian).
pub fn fromLong(bytes: []const u8, dscale: u16, negative: bool) Numeric {
    var out: Numeric = .{ .dscale = dscale, .negative = negative and bytes.len != 0, .long = true };
    out.limbs[0] = @intFromPtr(bytes.ptr);
    out.limbs[1] = bytes.len;
    return out;
}

/// Whether `bytes` are valid long-value limbs (stored or logged values).
pub fn validLong(bytes: []const u8, dscale: usize) bool {
    if (bytes.len % 4 != 0 or dscale > W.max_dscale) return false;
    const count = bytes.len / 4;
    for (0..count) |index| if (std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little) >= W.radix) return false;
    if (count != 0 and std.mem.readInt(u32, bytes[(count - 1) * 4 ..][0..4], .little) == 0) return false;
    var digits = if (count == 0) 0 else (count - 1) * W.limb_digits + W.digitsOfLimb(std.mem.readInt(u32, bytes[(count - 1) * 4 ..][0..4], .little));
    digits -|= dscale;
    return digits <= W.max_integer_digits;
}

/// Read-only digits of an inline or long finite value.
pub const View = struct {
    small: [9]u32 = @splat(0),
    bytes: []const u8 = &.{},
    count: usize = 0,
    long: bool = false,
    dscale: usize = 0,
    negative: bool = false,

    pub fn of(value: *const Numeric) View {
        var out: View = .{ .dscale = value.dscale, .negative = value.negative, .long = value.long };
        if (value.long) {
            out.bytes = value.longBytes();
            out.count = out.bytes.len / 4;
            return out;
        }
        var rest = value.coef();
        if (rest <= std.math.maxInt(u64)) {
            var narrow: u64 = @intCast(rest);
            while (narrow != 0) : (narrow /= W.radix) {
                out.small[out.count] = @intCast(narrow % W.radix);
                out.count += 1;
            }
            return out;
        }
        while (rest != 0) : (rest /= W.radix) {
            out.small[out.count] = @intCast(rest % W.radix);
            out.count += 1;
        }
        return out;
    }

    pub fn limb(self: *const View, index: usize) u32 {
        if (index >= self.count) return 0;
        if (self.long) return std.mem.readInt(u32, self.bytes[index * 4 ..][0..4], .little);
        return self.small[index];
    }

    pub fn isZero(self: *const View) bool {
        return self.count == 0;
    }

    pub fn digits(self: *const View) usize {
        if (self.count == 0) return 0;
        return (self.count - 1) * W.limb_digits + W.digitsOfLimb(self.limb(self.count - 1));
    }

    /// The coefficient digit of weight 10^position.
    pub fn digit(self: *const View, position: usize) u8 {
        return @intCast((self.limb(position / W.limb_digits) / W.pow10_limb[position % W.limb_digits]) % 10);
    }

    /// The value's digit of weight 10^exponent.
    pub fn digitAtExponent(self: *const View, exponent: i64) u8 {
        const position = exponent + @as(i64, @intCast(self.dscale));
        if (position < 0) return 0;
        return self.digit(@intCast(position));
    }

    /// Decimal exponent of the leading digit (non-zero values).
    pub fn leadExponent(self: *const View) i64 {
        return @as(i64, @intCast(self.digits())) - 1 - @as(i64, @intCast(self.dscale));
    }

    pub fn trailingZeros(self: *const View) usize {
        var count: usize = 0;
        for (0..self.count) |index| {
            var rest = self.limb(index);
            if (rest == 0) {
                count += W.limb_digits;
                continue;
            }
            while (rest % 10 == 0) : (rest /= 10) count += 1;
            return count;
        }
        return count;
    }
};

pub const pow10 = blk: {
    var table: [155]u512 = undefined;
    table[0] = 1;
    for (1..table.len) |index| table[index] = table[index - 1] * 10;
    break :blk table;
};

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

/// The digits of a 0x / 0o / 0b integer after its prefix (PostgreSQL 16+
/// numeric_in): `(_?digit)+`. Values beyond 512 bits are NumericCapacity
/// here (the wide parser takes them).
fn nonDecimal(text: []const u8, base: u512) Error!u512 {
    var value: u512 = 0;
    var index: usize = 0;
    if (text.len == 0) return error.InvalidTextRepresentation;
    while (index < text.len) : (index += 1) {
        if (text[index] == '_') {
            index += 1;
            if (index == text.len) return error.InvalidTextRepresentation;
        }
        const digit_value = try nonDecimalDigit(text[index], base);
        if (value > (std.math.maxInt(u512) - @as(u512, digit_value)) / base) return error.NumericCapacity;
        value = value * base + digit_value;
    }
    return value;
}

fn nonDecimalDigit(byte_in: u8, base: u512) Error!u32 {
    const byte = lower(byte_in);
    const digit_value: u32 = if (byte >= '0' and byte <= '9') byte - '0' else if (byte >= 'a' and byte <= 'f') byte - 'a' + 10 else return error.InvalidTextRepresentation;
    if (digit_value >= base) return error.InvalidTextRepresentation;
    return digit_value;
}

fn digitEstimate(bits: usize) usize {
    return (bits * 1233) >> 12;
}

/// Decimal digits of a value (0 has zero digits).
pub fn digitCount(value: u512) usize {
    if (value == 0) return 0;
    const limbs: [8]u64 = @bitCast(value);
    var high = limbs.len;
    const bits = while (high != 0) {
        high -= 1;
        const index = if (@import("builtin").cpu.arch.endian() == .little) high else limbs.len - 1 - high;
        const limb = limbs[index];
        if (limb != 0) break high * 64 + 64 - @as(usize, @clz(limb));
    } else unreachable;
    const estimate = digitEstimate(bits);
    return estimate + @as(usize, @intFromBool(value >= pow10[estimate]));
}

/// Decimal digits of any finite value's coefficient.
pub fn coefficientDigits(value: *const Numeric) usize {
    if (!value.long) return digitCount(value.coef());
    const view = View.of(value);
    return view.digits();
}

comptime {
    @setEvalBranchQuota(20000);
    for (1..@bitSizeOf(u512) + 1) |bits| {
        const estimate = digitEstimate(bits);
        const smallest = @as(u1024, 1) << @as(u10, @intCast(bits - 1));
        const exclusive_end = @as(u1024, 1) << @as(u10, @intCast(bits));
        // Every nonzero value of this width lies in the two candidate
        // decimal digit lengths. One exact power comparison selects it.
        if ((estimate != 0 and smallest < pow10_wide[estimate - 1]) or
            exclusive_end > pow10_wide[estimate + 1] or estimate >= pow10.len)
            @compileError("binary digit estimate failed");
    }
}

pub fn nan() Numeric {
    return .{ .special = .nan };
}

const pow10_wide = blk: {
    @setEvalBranchQuota(100000);
    var table: [200]u1024 = undefined;
    table[0] = 1;
    for (1..table.len) |index| table[index] = table[index - 1] * 10;
    break :blk table;
};

fn rankOf(value: *const Numeric) i8 {
    return switch (value.special) {
        .ninf => -2,
        .finite => 0,
        .pinf => 2,
        .nan => 3,
    };
}

fn magnitudeOrder(a: anytype, b: @TypeOf(a)) i8 {
    return if (a < b) -1 else if (a > b) 1 else 0;
}

/// Compare a coefficient with fewer fractional digits to a more precise one.
/// At most (2^64 - 1) * 10^19 fits in u128. The wide path covers every
/// remaining supported scale and coefficient without dropping precision.
fn compareScaled(a: u256, b: u256, padding: usize) i8 {
    if (padding <= 19 and a <= std.math.maxInt(u64) and b <= std.math.maxInt(u128)) {
        const aligned: u128 = @as(u128, @intCast(a)) * @as(u128, @intCast(pow10[padding]));
        return magnitudeOrder(aligned, @as(u128, @intCast(b)));
    }
    return magnitudeOrder(@as(u1024, a) * pow10_wide[padding], @as(u1024, b));
}

/// btree order: -Infinity < finite < Infinity < NaN; NaN = NaN.
pub fn compareValues(a: *const Numeric, b: *const Numeric) i8 {
    const ra = rankOf(a);
    const rb = rankOf(b);
    if (ra != rb) return if (ra < rb) -1 else 1;
    if (a.special != .finite) return 0;
    if (a.long or b.long) return compareLong(a, b);
    const left = a.coef();
    const right = b.coef();
    const sa: i8 = if (left == 0) 0 else if (a.negative) -1 else 1;
    const sb: i8 = if (right == 0) 0 else if (b.negative) -1 else 1;
    if (sa != sb) return if (sa < sb) -1 else 1;
    if (sa == 0) return 0;
    const magnitude = if (a.dscale == b.dscale)
        magnitudeOrder(left, right)
    else if (a.dscale < b.dscale)
        compareScaled(left, right, b.dscale - a.dscale)
    else
        -compareScaled(right, left, a.dscale - b.dscale);
    return sa * magnitude;
}

/// Digit-by-digit order of finite values at least one of which is long.
fn compareLong(a: *const Numeric, b: *const Numeric) i8 {
    const left = View.of(a);
    const right = View.of(b);
    const sa: i8 = if (left.isZero()) 0 else if (a.negative) -1 else 1;
    const sb: i8 = if (right.isZero()) 0 else if (b.negative) -1 else 1;
    if (sa != sb) return if (sa < sb) -1 else 1;
    if (sa == 0) return 0;
    const ea = left.leadExponent();
    const eb = right.leadExponent();
    if (ea != eb) return if (ea < eb) -sa else sa;
    const low = -@as(i64, @intCast(@max(left.dscale, right.dscale)));
    var exponent = ea;
    while (exponent >= low) : (exponent -= 1) {
        const x = left.digitAtExponent(exponent);
        const y = right.digitAtExponent(exponent);
        if (x != y) return if (x < y) -sa else sa;
    }
    return 0;
}

fn hashCoefficient(coefficient: *u256, scale: *u64) void {
    if (coefficient.* <= std.math.maxInt(u64)) {
        var narrow: u64 = @intCast(coefficient.*);
        while (scale.* != 0 and narrow != 0 and narrow % 10 == 0) {
            narrow /= 10;
            scale.* -= 1;
        }
        coefficient.* = narrow;
        return;
    }
    while (scale.* != 0 and coefficient.* % 10 == 0) {
        coefficient.* /= 10;
        scale.* -= 1;
    }
}

/// Hash key consistent with compareValues (trailing fractional zeros
/// ignored), the same for an inline and a long spelling of one value.
pub fn numeric_hash(value: *const Numeric) [5]u64 {
    if (value.special != .finite) return .{ @intFromEnum(value.special), 0, 0, 0, 0 };
    if (value.long) return hashLong(value);
    var raw = value.coef();
    var scale: u64 = value.dscale;
    hashCoefficient(&raw, &scale);
    if (raw == 0) scale = 0;
    const limbs: [4]u64 = @bitCast(raw);
    return .{ scale | (@as(u64, @intFromBool(value.negative and raw != 0)) << 32), limbs[0], limbs[1], limbs[2], limbs[3] };
}

fn hashLong(value: *const Numeric) [5]u64 {
    const view = View.of(value);
    if (view.isZero()) return .{ 0, 0, 0, 0, 0 };
    const strip = @min(view.trailingZeros(), view.dscale);
    const scale: u64 = view.dscale - strip;
    const sign_bit = @as(u64, @intFromBool(value.negative)) << 32;
    const count = view.digits() - strip;
    if (count <= 78) {
        var raw: u512 = 0;
        var position = view.digits();
        while (position > strip) {
            position -= 1;
            raw = raw * 10 + view.digit(position);
        }
        if (raw <= std.math.maxInt(u256)) {
            const limbs: [4]u64 = @bitCast(@as(u256, @intCast(raw)));
            return .{ scale | sign_bit, limbs[0], limbs[1], limbs[2], limbs[3] };
        }
    }
    var out: [5]u64 = .{ scale | sign_bit | (@as(u64, 1) << 40), 0xcbf29ce484222325, 0x84222325cbf29ce4, 0x9e3779b97f4a7c15, @intCast(count) };
    var position = view.digits();
    var lane: usize = 1;
    while (position > strip) {
        position -= 1;
        out[lane] = (out[lane] ^ view.digit(position)) *% 0x100000001b3;
        lane = if (lane == 3) 1 else lane + 1;
    }
    return out;
}

/// Packs decimal digits, least significant first, into a Big's limbs.
const Packer = struct {
    big: *W.Big,
    position: usize = 0,

    fn push(self: *Packer, digit_value: u8) Error!void {
        const index = self.position / W.limb_digits;
        if (index >= self.big.buf.len) return error.NumericCapacity;
        if (self.position % W.limb_digits == 0) {
            self.big.buf[index] = 0;
            self.big.len = index + 1;
        }
        self.big.buf[index] += digit_value * W.pow10_limb[self.position % W.limb_digits];
        self.position += 1;
    }

    fn done(self: *Packer) void {
        self.big.trim();
    }
};

pub fn Ops(comptime digits: usize) type {
    if (digits == 0 or digits > 76) @compileError("numeric_digits must be 1..76");
    const limit: u512 = pow10[digits];
    return struct {
        pub const max_digits = digits;

        fn make(value: u512, dscale: usize, negative: bool) Error!Numeric {
            if (value >= limit) return error.NumericCapacity;
            if (dscale > max_scale) return error.NumericCapacity;
            var out: Numeric = .{ .dscale = @intCast(dscale), .negative = negative };
            out.setCoef(@intCast(value));
            return out;
        }

        // ---- wide (out-of-line) arithmetic --------------------------------

        pub fn scratchFor(region: Region, stack: []u8) W.Scratch {
            if (region) |bytes| {
                const free = bytes.available();
                if (free.len >= stack.len) return W.Scratch.init(free);
            }
            return W.Scratch.init(stack);
        }

        /// A wide result as a value: inline when its coefficient fits,
        /// else its limbs at the start of the region's free space (`big`
        /// may lie in that space above it).
        pub fn finish(big: *W.Big, scale: usize, region: Region) Error!Numeric {
            return finishUpTo(big, scale, W.max_dscale, region);
        }

        /// finish() for a result whose scale may reach `scale_limit`: an
        /// aggregate's internal NumericVar state (do_numeric_accum's X*X at
        /// twice the input scale), never a stored value.
        fn finishUpTo(big: *W.Big, scale: usize, scale_limit: usize, region: Region) Error!Numeric {
            big.trim();
            const count = W.digitCount(big.mag());
            if (count <= digits and scale <= max_scale) {
                var out: Numeric = .{ .dscale = @intCast(scale), .negative = big.neg };
                out.setCoef(big.toU256().?);
                return out;
            }
            if (scale > scale_limit) return error.NumericValueOutOfRange;
            // Aggregate state (scale_limit above NUMERIC_DSCALE_MAX) is a
            // NumericVar without the stored weight cap: sums of squares of
            // the largest values (times the row count) still fit; the value
            // region bounds the memory.
            const integer_limit: usize = if (scale_limit > W.max_dscale) 4 * W.max_integer_digits else W.max_integer_digits;
            if (count > scale and count - scale > integer_limit) return error.NumericValueOutOfRange;
            const target = region orelse return error.NumericCapacity;
            const length = big.len * 4;
            const free = target.available();
            if (length > free.len) return error.NumericCapacity;
            for (0..big.len) |index| {
                const limb = big.buf[index];
                std.mem.writeInt(u32, free[index * 4 ..][0..4], limb, .little);
            }
            target.used += length;
            return fromLong(free[0..length], @intCast(scale), big.neg);
        }

        /// `value`'s coefficient (finite) with room for `extra` more limbs.
        pub fn load(value: *const Numeric, scratch: *W.Scratch, extra: usize) Error!W.Big {
            if (!value.long) {
                var out = try scratch.big(9 + extra);
                try out.setU256(value.coef(), value.negative);
                return out;
            }
            const bytes = value.longBytes();
            const count = bytes.len / 4;
            var out = try scratch.big(count + extra);
            for (0..count) |index| out.buf[index] = std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little);
            out.len = count;
            out.neg = value.negative;
            out.trim();
            return out;
        }

        /// `value`'s coefficient scaled to `scale` (>= dscale) decimals.
        pub fn loadScaled(value: *const Numeric, scratch: *W.Scratch, scale: usize, extra: usize) Error!W.Big {
            const shift = scale - value.dscale;
            var out = try load(value, scratch, shift / W.limb_digits + 2 + extra);
            try W.scaleUp(&out, shift);
            return out;
        }

        noinline fn wideAdd(a: *const Numeric, b: *const Numeric, negate_b: bool, region: Region) Error!Numeric {
            return wideAddUpTo(a, b, negate_b, W.max_dscale, region);
        }

        noinline fn wideAddUpTo(a: *const Numeric, b: *const Numeric, negate_b: bool, scale_limit: usize, region: Region) Error!Numeric {
            var stack: [stack_scratch_bytes]u8 align(4) = undefined;
            var scratch = scratchFor(region, &stack);
            const scale: usize = @max(a.dscale, b.dscale);
            var x = try loadScaled(a, &scratch, scale, 0);
            var y = try loadScaled(b, &scratch, scale, 0);
            if (negate_b) y.neg = !y.neg and y.len != 0;
            var r = try scratch.big(@max(x.len, y.len) + 1);
            try W.add(&r, &x, &y);
            return finishUpTo(&r, scale, scale_limit, region);
        }

        noinline fn wideMul(a: *const Numeric, b: *const Numeric, region: Region) Error!Numeric {
            return wideMulUpTo(a, b, W.max_dscale, region);
        }

        noinline fn wideMulUpTo(a: *const Numeric, b: *const Numeric, scale_limit: usize, region: Region) Error!Numeric {
            var stack: [stack_scratch_bytes]u8 align(4) = undefined;
            var scratch = scratchFor(region, &stack);
            var x = try load(a, &scratch, 0);
            var y = try load(b, &scratch, 0);
            var r = try scratch.big(x.len + y.len + 1);
            try W.mul(&r, &x, &y);
            var scale: usize = @as(usize, a.dscale) + b.dscale;
            // numeric_mul rounds a scale beyond NUMERIC_DSCALE_MAX.
            if (scale > scale_limit) {
                try W.scaleDownRound(&r, scale - scale_limit);
                scale = scale_limit;
            }
            return finishUpTo(&r, scale, scale_limit, region);
        }

        /// a / b rounded (or truncated) to `rscale` decimals.
        noinline fn wideQuotient(a: *const Numeric, b: *const Numeric, rscale: usize, rounding: bool, region: Region) Error!Numeric {
            var stack: [stack_scratch_bytes]u8 align(4) = undefined;
            var scratch = scratchFor(region, &stack);
            const shift: i64 = @as(i64, @intCast(rscale)) + b.dscale - @as(i64, a.dscale);
            const up: usize = if (shift > 0) @intCast(shift) else 0;
            const down: usize = if (shift < 0) @intCast(-shift) else 0;
            var x = try load(a, &scratch, up / W.limb_digits + 2);
            var y = try load(b, &scratch, down / W.limb_digits + 2);
            try W.scaleUp(&x, up);
            try W.scaleUp(&y, down);
            var q = try scratch.big(x.len + 1);
            if (rounding) try W.divRound(&q, &x, &y, &scratch) else try W.divTrunc(&q, &x, &y, &scratch);
            return finish(&q, rscale, region);
        }

        noinline fn wideMod(a: *const Numeric, b: *const Numeric, region: Region) Error!Numeric {
            var stack: [stack_scratch_bytes]u8 align(4) = undefined;
            var scratch = scratchFor(region, &stack);
            const scale: usize = @max(a.dscale, b.dscale);
            var x = try loadScaled(a, &scratch, scale, 0);
            var y = try loadScaled(b, &scratch, scale, 0);
            var r = try scratch.big(y.len + 1);
            try W.divMod(null, &r, &x, &y, &scratch);
            r.neg = a.negative and r.len != 0;
            return finish(&r, scale, region);
        }

        /// round (or trunc) to `scale` decimals, scale within PostgreSQL's
        /// clamps; the result's dscale is max(scale, 0).
        noinline fn wideRound(value: *const Numeric, scale: i32, truncate: bool, region: Region) Error!Numeric {
            var stack: [stack_scratch_bytes]u8 align(4) = undefined;
            var scratch = scratchFor(region, &stack);
            const target: usize = @intCast(@max(scale, 0));
            if (scale >= value.dscale) {
                var x = try loadScaled(value, &scratch, target, 0);
                return finish(&x, target, region);
            }
            const drop: usize = @intCast(@as(i64, value.dscale) - scale);
            const back: usize = if (scale < 0) @intCast(-scale) else 0;
            var x = try load(value, &scratch, back / W.limb_digits + 2);
            if (truncate) W.scaleDownTrunc(&x, drop) else try W.scaleDownRound(&x, drop);
            if (x.len != 0) try W.scaleUp(&x, back);
            return finish(&x, target, region);
        }

        noinline fn wideDirected(value: *const Numeric, ceiling: bool, region: Region) Error!Numeric {
            var stack: [stack_scratch_bytes]u8 align(4) = undefined;
            var scratch = scratchFor(region, &stack);
            var x = try load(value, &scratch, 1);
            const fractional = W.anyBelow(x.mag(), value.dscale);
            W.scaleDownTrunc(&x, value.dscale);
            x.neg = value.negative;
            if (fractional and ceiling != value.negative) try W.mulSmall(&x, 1, 1);
            x.neg = value.negative and x.len != 0;
            return finish(&x, 0, region);
        }

        /// sqrt rounded to `scale` decimals (scale >= dscale).
        noinline fn wideSqrt(value: *const Numeric, scale: usize, region: Region) Error!Numeric {
            var stack: [stack_scratch_bytes]u8 align(4) = undefined;
            var scratch = scratchFor(region, &stack);
            // An even exponent: sqrt(c 10^-d) 10^w = sqrt(c 10^(2w - d)).
            const w: usize = @max(scale, (@as(usize, value.dscale) + 1) / 2);
            const exponent = 2 * w - @as(usize, value.dscale);
            var radicand = try load(value, &scratch, exponent / W.limb_digits + 2);
            try W.scaleUp(&radicand, exponent);
            var root = try scratch.big(radicand.len / 2 + 4);
            try W.isqrt(&root, &radicand, &scratch);
            if (w > scale) {
                // floor(root) decides half-up rounding exactly.
                try W.scaleDownRound(&root, w - scale);
                return finish(&root, scale, region);
            }
            // Round half up: sqrt(N) >= q + 1/2 iff N - q^2 > q.
            var square = try scratch.big(root.len * 2 + 1);
            try W.mul(&square, &root, &root);
            var rest = try scratch.big(radicand.len + 1);
            try W.sub(&rest, &radicand, &square);
            if (W.compareMag(rest.mag(), root.mag()) > 0) try W.mulSmall(&root, 1, 1);
            return finish(&root, scale, region);
        }

        // ---- values -------------------------------------------------------

        pub fn fromInt(value: i64) Numeric {
            var out: Numeric = .{ .negative = value < 0 };
            const magnitude: u64 = if (value < 0) @as(u64, @bitCast(-%value)) else @intCast(value);
            out.setCoef(magnitude);
            return out;
        }

        /// numeric_in: surrounding whitespace, sign, digits with an optional
        /// point and exponent, or NaN / [+-]Infinity / [+-]inf. Values that
        /// do not fit inline are NumericCapacity (see parseIn).
        pub fn parse(input: []const u8) Error!Numeric {
            return parseIn(input, null);
        }

        /// numeric_in with out-of-line values in `region`.
        pub fn parseIn(input: []const u8, region: Region) Error!Numeric {
            if (parseInline(input)) |value| return value else |err| {
                if (err != error.NumericCapacity) return err;
            }
            return wideParse(input, region);
        }

        fn parseInline(input: []const u8) Error!Numeric {
            var start: usize = 0;
            var end = input.len;
            while (start < end and space(input[start])) start += 1;
            while (end > start and space(input[end - 1])) end -= 1;
            const text = input[start..end];
            if (insensitive(text, "nan")) return nan();
            var index: usize = 0;
            var negative = false;
            if (index < text.len and (text[index] == '+' or text[index] == '-')) {
                negative = text[index] == '-';
                index += 1;
            }
            const rest = text[index..];
            if (insensitive(rest, "infinity") or insensitive(rest, "inf")) return .{ .special = if (negative) .ninf else .pinf };
            if (rest.len >= 2 and rest[0] == '0') {
                const marker = lower(rest[1]);
                if (marker == 'x' or marker == 'o' or marker == 'b')
                    return make(try nonDecimal(rest[2..], if (marker == 'x') 16 else if (marker == 'o') 8 else 2), 0, negative);
            }
            var value: u512 = 0;
            var significant: usize = 0;
            var fraction: usize = 0;
            var seen_digit = false;
            var seen_point = false;
            var previous_underscore = false;
            var overflow = false;
            while (index < text.len) : (index += 1) {
                const byte = text[index];
                if (byte == '.') {
                    if (seen_point or previous_underscore) return error.InvalidTextRepresentation;
                    seen_point = true;
                    continue;
                }
                if (byte == '_') {
                    // PostgreSQL 16+: single underscores between digits.
                    if (!seen_digit or previous_underscore or !types.digit(text[index - 1]) or index + 1 == text.len or !types.digit(text[index + 1])) return error.InvalidTextRepresentation;
                    previous_underscore = true;
                    continue;
                }
                if (!types.digit(byte)) break;
                previous_underscore = false;
                seen_digit = true;
                if (seen_point) fraction += 1;
                if (value != 0 or byte != '0') significant += 1;
                if (significant > digits + 2) overflow = true;
                if (!overflow) value = value * 10 + (byte - '0');
            }
            if (!seen_digit) return error.InvalidTextRepresentation;
            var exponent: i64 = 0;
            if (index < text.len and (text[index] == 'e' or text[index] == 'E')) {
                index += 1;
                var exponent_negative = false;
                if (index < text.len and (text[index] == '+' or text[index] == '-')) {
                    exponent_negative = text[index] == '-';
                    index += 1;
                }
                const exponent_start = index;
                while (index < text.len) : (index += 1) {
                    // PostgreSQL 16+: single underscores between exponent digits.
                    if (text[index] == '_' and index > exponent_start and index + 1 < text.len and types.digit(text[index + 1])) continue;
                    if (!types.digit(text[index])) break;
                    if (exponent < 1 << 40) exponent = exponent * 10 + (text[index] - '0');
                }
                if (index == exponent_start) return error.InvalidTextRepresentation;
                if (exponent_negative) exponent = -exponent;
            }
            if (index != text.len) return error.InvalidTextRepresentation;
            // The wide parser handles (and range-checks) everything else.
            if (overflow or exponent > 1000 or exponent < -1000) return error.NumericCapacity;
            var scale: i64 = @as(i64, @intCast(fraction)) - exponent;
            if (scale < 0) {
                const shift: usize = @intCast(-scale);
                if (value != 0) {
                    if (shift >= pow10.len or digitCount(value) + shift > digits) return error.NumericCapacity;
                    value *= pow10[shift];
                }
                scale = 0;
            }
            return make(value, @intCast(scale), negative);
        }

        noinline fn wideParse(input: []const u8, region: Region) Error!Numeric {
            var start: usize = 0;
            var end = input.len;
            while (start < end and space(input[start])) start += 1;
            while (end > start and space(input[end - 1])) end -= 1;
            const text = input[start..end];
            var index: usize = 0;
            var negative = false;
            if (index < text.len and (text[index] == '+' or text[index] == '-')) {
                negative = text[index] == '-';
                index += 1;
            }
            var stack: [stack_scratch_bytes]u8 align(4) = undefined;
            var scratch = scratchFor(region, &stack);
            const rest = text[index..];
            if (rest.len >= 2 and rest[0] == '0') {
                const marker = lower(rest[1]);
                if (marker == 'x' or marker == 'o' or marker == 'b') {
                    const base: u32 = if (marker == 'x') 16 else if (marker == 'o') 8 else 2;
                    const body = rest[2..];
                    // log10(16) < 1.21 decimal digits per character.
                    var big = try scratch.big(W.limbsFor(body.len * 121 / 100 + 2));
                    var at: usize = 0;
                    if (body.len == 0) return error.InvalidTextRepresentation;
                    while (at < body.len) : (at += 1) {
                        if (body[at] == '_') {
                            at += 1;
                            if (at == body.len) return error.InvalidTextRepresentation;
                        }
                        try W.mulSmall(&big, base, try nonDecimalDigit(body[at], base));
                    }
                    big.neg = negative and big.len != 0;
                    return finish(&big, 0, region);
                }
            }
            // Syntax was checked by the inline parser; find the mantissa.
            const mantissa_start = index;
            var count: usize = 0;
            var fraction: usize = 0;
            var seen_point = false;
            var leading = true;
            var significant: usize = 0;
            while (index < text.len) : (index += 1) {
                const byte = text[index];
                if (byte == '.') {
                    seen_point = true;
                    continue;
                }
                if (byte == '_') continue;
                if (!types.digit(byte)) break;
                count += 1;
                if (seen_point) fraction += 1;
                if (byte != '0') leading = false;
                if (!leading) significant += 1;
            }
            const mantissa_end = index;
            var exponent: i64 = 0;
            if (index < text.len) {
                index += 1;
                var exponent_negative = false;
                if (index < text.len and (text[index] == '+' or text[index] == '-')) {
                    exponent_negative = text[index] == '-';
                    index += 1;
                }
                while (index < text.len) : (index += 1) {
                    if (text[index] == '_') continue;
                    // INT_MAX / 2: PostgreSQL's bound before the storage limits.
                    exponent = exponent * 10 + (text[index] - '0');
                    if (exponent >= 1073741823) return error.NumericValueOutOfRange;
                }
                if (exponent_negative) exponent = -exponent;
            }
            const scale_signed: i64 = @as(i64, @intCast(fraction)) - exponent;
            const scale: usize = if (scale_signed > 0) @intCast(scale_signed) else 0;
            if (scale > W.max_dscale) return error.NumericValueOutOfRange;
            if (significant != 0 and @as(i64, @intCast(significant)) - scale_signed > W.max_integer_digits) return error.NumericValueOutOfRange;
            const shift: usize = if (scale_signed < 0) @intCast(-scale_signed) else 0;
            var big = try scratch.big(W.limbsFor(count + shift));
            var packer: Packer = .{ .big = &big };
            var at = mantissa_end;
            while (at > mantissa_start) {
                at -= 1;
                const byte = text[at];
                if (types.digit(byte)) try packer.push(byte - '0');
            }
            packer.done();
            if (big.len != 0) try W.scaleUp(&big, shift);
            big.neg = negative and big.len != 0;
            return finish(&big, scale, region);
        }

        /// Text length of `value` (numeric_out).
        pub fn formatLength(value: *const Numeric) usize {
            if (value.special != .finite) return 9;
            const view = View.of(value);
            const count = @max(view.digits(), view.dscale + 1);
            return count + @intFromBool(value.negative and !view.isZero()) + @intFromBool(view.dscale != 0);
        }

        /// numeric_out; TextCapacity when `out` is too short.
        pub fn format(value: *const Numeric, out: []u8) Error![]const u8 {
            switch (value.special) {
                .nan => return copy(out, "NaN"),
                .pinf => return copy(out, "Infinity"),
                .ninf => return copy(out, "-Infinity"),
                .finite => {},
            }
            if (value.long) return formatLong(value, out);
            var reversed: [format_bytes]u8 = undefined;
            var count: usize = 0;
            var magnitude: u256 = value.coef();
            while (magnitude != 0 or count <= value.dscale) {
                reversed[count] = @intCast('0' + magnitude % 10);
                magnitude /= 10;
                count += 1;
                if (count == reversed.len) break;
            }
            // `count` digits, at least dscale + 1 (a leading integer zero).
            const needed = count + @intFromBool(value.negative and value.coef() != 0) + @intFromBool(value.dscale != 0);
            if (needed > out.len) return error.TextCapacity;
            var at: usize = 0;
            if (value.negative and value.coef() != 0) {
                out[at] = '-';
                at += 1;
            }
            var position = count;
            while (position > 0) {
                position -= 1;
                if (position + 1 == value.dscale and value.dscale != 0) {
                    out[at] = '.';
                    at += 1;
                }
                out[at] = reversed[position];
                at += 1;
            }
            return out[0..at];
        }

        fn formatLong(value: *const Numeric, out: []u8) Error![]const u8 {
            const needed = formatLength(value);
            if (needed > out.len) return error.TextCapacity;
            const view = View.of(value);
            const count = @max(view.digits(), view.dscale + 1);
            var at: usize = 0;
            if (value.negative and !view.isZero()) {
                out[0] = '-';
                at = 1;
            }
            // Whole limbs at a time: position p's digit is limb p/9's.
            var position = count;
            while (position > 0) {
                position -= 1;
                if (position + 1 == view.dscale and view.dscale != 0) {
                    out[at] = '.';
                    at += 1;
                }
                out[at] = '0' + view.digit(position);
                at += 1;
            }
            return out[0..at];
        }

        pub const float_text_bytes: usize = 840;

        /// Text for float8in (strtod): an inline value's own text, a long
        /// value's leading 800 digits in scientific notation with a sticky
        /// last digit for any non-zero digit dropped (exact rounding).
        pub fn floatText(value: *const Numeric, out: *[float_text_bytes]u8) []const u8 {
            if (!value.long) return format(value, out) catch unreachable;
            const view = View.of(value);
            if (view.isZero()) return "0";
            const count = view.digits();
            const keep = @min(count, 800);
            var at: usize = 0;
            if (value.negative) {
                out[0] = '-';
                at = 1;
            }
            var position = count;
            while (position > count - keep) {
                position -= 1;
                out[at] = '0' + view.digit(position);
                at += 1;
            }
            var exponent: i64 = @as(i64, @intCast(count - keep)) - @as(i64, @intCast(view.dscale));
            if (keep < count) {
                var rest = count - keep;
                var sticky = false;
                while (rest > 0) {
                    rest -= 1;
                    if (view.digit(rest) != 0) {
                        sticky = true;
                        break;
                    }
                }
                if (sticky) {
                    out[at] = '1';
                    at += 1;
                    exponent -= 1;
                }
            }
            const tail = std.fmt.bufPrint(out[at..], "e{d}", .{exponent}) catch unreachable;
            return out[0 .. at + tail.len];
        }

        fn copy(out: []u8, text: []const u8) Error![]const u8 {
            if (text.len > out.len) return error.TextCapacity;
            @memcpy(out[0..text.len], text);
            return out[0..text.len];
        }

        /// Coefficient scaled to `scale` decimals (scale >= dscale).
        fn scaled(value: *const Numeric, scale: usize) Error!u512 {
            const shift = scale - value.dscale;
            if (shift >= pow10.len) return error.NumericCapacity;
            const raw: u512 = value.coef();
            if (shift == 0 or raw == 0) return raw;
            if (digitCount(raw) + shift > 150) return error.NumericCapacity;
            return raw * pow10[shift];
        }

        pub const compare = compareValues;
        pub const hashKey = numeric_hash;

        pub fn negate(value: Numeric) Numeric {
            var out = value;
            switch (value.special) {
                .pinf => out.special = .ninf,
                .ninf => out.special = .pinf,
                .nan => {},
                .finite => out.negative = !value.negative and !value.isZero(),
            }
            return out;
        }

        fn infinite(negative: bool) Numeric {
            return .{ .special = if (negative) .ninf else .pinf };
        }

        fn sign(value: *const Numeric) i8 {
            return switch (value.special) {
                .ninf => -1,
                .pinf => 1,
                .nan => 0,
                .finite => if (value.isZero()) 0 else if (value.negative) -1 else 1,
            };
        }

        fn signedAdd(a: u512, an: bool, b: u512, bn: bool, scale: usize) Error!Numeric {
            if (an == bn) return make(a + b, scale, an);
            if (a >= b) return make(a - b, scale, an);
            return make(b - a, scale, bn);
        }

        fn fallback(result: Error!Numeric) ?(Error!Numeric) {
            if (result) |value| return value else |err| {
                if (err != error.NumericCapacity) return err;
                return null;
            }
        }

        pub fn add(a: *const Numeric, b: *const Numeric) Error!Numeric {
            return addIn(a, b, null);
        }

        pub fn addIn(a: *const Numeric, b: *const Numeric, region: Region) Error!Numeric {
            if (a.special == .nan or b.special == .nan) return nan();
            if (a.special != .finite or b.special != .finite) {
                if (a.special != .finite and b.special != .finite and a.special != b.special) return nan();
                return if (a.special != .finite) a.* else b.*;
            }
            if (!a.long and !b.long) {
                if (fallback(addInline(a, b))) |result| return result;
            }
            return wideAdd(a, b, false, region);
        }

        fn addInline(a: *const Numeric, b: *const Numeric) Error!Numeric {
            const scale: usize = @max(a.dscale, b.dscale);
            return signedAdd(try scaled(a, scale), a.negative, try scaled(b, scale), b.negative, scale);
        }

        pub fn sub(a: *const Numeric, b: *const Numeric) Error!Numeric {
            return subIn(a, b, null);
        }

        pub fn subIn(a: *const Numeric, b: *const Numeric, region: Region) Error!Numeric {
            const negated = negate(b.*);
            return addIn(a, &negated, region);
        }

        pub fn mul(a: *const Numeric, b: *const Numeric) Error!Numeric {
            return mulIn(a, b, null);
        }

        pub fn mulIn(a: *const Numeric, b: *const Numeric, region: Region) Error!Numeric {
            if (a.special == .nan or b.special == .nan) return nan();
            if (a.special != .finite or b.special != .finite) {
                const product = sign(a) * sign(b);
                if (product == 0) return nan();
                return infinite(product < 0);
            }
            if (!a.long and !b.long) {
                const scale: usize = @as(usize, a.dscale) + b.dscale;
                const product = @as(u512, a.coef()) * @as(u512, b.coef());
                if (fallback(make(product, scale, a.negative != b.negative))) |result| return result;
            }
            return wideMul(a, b, region);
        }

        /// Twice NUMERIC_DSCALE_MAX: the largest scale of an aggregate's
        /// internal sums (mul_var(X, X, X.dscale * 2) never rounds).
        pub const accum_scale_limit: usize = 2 * W.max_dscale;

        /// Exact product for aggregate state (do_numeric_accum's X*X,
        /// numeric_stddev_internal's products): mul_var at rscale
        /// a.dscale + b.dscale, not rounded to NUMERIC_DSCALE_MAX like
        /// numeric_mul. The result is internal, never stored.
        pub fn mulExactIn(a: *const Numeric, b: *const Numeric, region: Region) Error!Numeric {
            if (a.special != .finite or b.special != .finite) return mulIn(a, b, region);
            if (!a.long and !b.long) {
                const scale: usize = @as(usize, a.dscale) + b.dscale;
                const product = @as(u512, a.coef()) * @as(u512, b.coef());
                if (fallback(make(product, scale, a.negative != b.negative))) |result| return result;
            }
            return wideMulUpTo(a, b, accum_scale_limit, region);
        }

        /// add_var for aggregate state whose scale may exceed
        /// NUMERIC_DSCALE_MAX (see mulExactIn).
        pub fn addExactIn(a: *const Numeric, b: *const Numeric, region: Region) Error!Numeric {
            if (a.special != .finite or b.special != .finite) return addIn(a, b, region);
            if (!a.long and !b.long) {
                if (fallback(addInline(a, b))) |result| return result;
            }
            return wideAddUpTo(a, b, false, accum_scale_limit, region);
        }

        /// sub_var counterpart of addExactIn.
        pub fn subExactIn(a: *const Numeric, b: *const Numeric, region: Region) Error!Numeric {
            const negated = negate(b.*);
            return addExactIn(a, &negated, region);
        }

        /// PostgreSQL's base-10000 weight and first digit of a non-zero value.
        pub fn baseWeight(value: *const Numeric) struct { weight: i32, first: u32 } {
            if (value.long) {
                const view = View.of(value);
                if (view.isZero()) return .{ .weight = 0, .first = 0 };
                const weight: i32 = @intCast(@divFloor(view.leadExponent(), 4));
                var first: u32 = 0;
                var t: i64 = 3;
                while (t >= 0) : (t -= 1) first = first * 10 + view.digitAtExponent(4 * @as(i64, weight) + t);
                return .{ .weight = weight, .first = first };
            }
            const raw: u512 = value.coef();
            if (raw == 0) return .{ .weight = 0, .first = 0 };
            // Decimal exponent of the leading digit.
            const exponent: i32 = @as(i32, @intCast(digitCount(raw))) - 1 - @as(i32, value.dscale);
            const weight = @divFloor(exponent, 4);
            // first = floor(|v| / 10000^weight) mod 10000.
            const shift: i32 = 4 * weight + @as(i32, value.dscale);
            if (shift >= 0 and raw <= ~@as(u128, 0) and pow10[@intCast(shift)] <= ~@as(u128, 0)) {
                // Ordinary values: native 128-bit division.
                const narrow: u128 = @as(u128, @intCast(raw)) / @as(u128, @intCast(pow10[@intCast(shift)]));
                return .{ .weight = weight, .first = @intCast(narrow % 10000) };
            }
            const whole: u512 = if (shift >= 0) raw / pow10[@intCast(shift)] else raw * pow10[@intCast(-shift)];
            return .{ .weight = weight, .first = @intCast(whole % 10000) };
        }

        /// select_div_scale.
        pub fn divScale(a: *const Numeric, b: *const Numeric) i32 {
            const left = baseWeight(a);
            const right = baseWeight(b);
            var qweight = left.weight - right.weight;
            if (left.first <= right.first) qweight -= 1;
            var rscale: i32 = min_sig_digits - qweight * 4;
            rscale = @max(rscale, @as(i32, a.dscale));
            rscale = @max(rscale, @as(i32, b.dscale));
            rscale = @max(rscale, 0);
            return @min(rscale, max_display_scale);
        }

        /// Quotient of coefficients rounded (or truncated) to `rscale`.
        fn quotient(a: *const Numeric, b: *const Numeric, rscale: usize, rounding: bool) Error!Numeric {
            const shift: i64 = @as(i64, @intCast(rscale)) + b.dscale - @as(i64, a.dscale);
            var numerator: u512 = a.coef();
            var denominator: u512 = b.coef();
            if (shift >= 0) {
                if (shift >= pow10.len or (numerator != 0 and digitCount(numerator) + @as(usize, @intCast(shift)) > 150)) return error.NumericCapacity;
                numerator *= pow10[@intCast(shift)];
            } else {
                if (-shift >= pow10.len or digitCount(denominator) + @as(usize, @intCast(-shift)) > 150) return error.NumericCapacity;
                denominator *= pow10[@intCast(-shift)];
            }
            // Ordinary operands (both below 2^128 after scaling) divide in
            // native 128-bit arithmetic; the u512 routine is a software loop.
            var q: u512 = undefined;
            var r: u512 = undefined;
            if (numerator <= ~@as(u128, 0) and denominator <= ~@as(u128, 0)) {
                const narrow_numerator: u128 = @intCast(numerator);
                const narrow_denominator: u128 = @intCast(denominator);
                q = narrow_numerator / narrow_denominator;
                r = narrow_numerator % narrow_denominator;
            } else {
                q = numerator / denominator;
                r = numerator % denominator;
            }
            if (rounding and r != 0 and r >= denominator - r) q += 1;
            return make(q, rscale, a.negative != b.negative);
        }

        /// Finite quotient rounded (or truncated) to `rscale` decimals.
        pub fn quotientIn(a: *const Numeric, b: *const Numeric, rscale: usize, rounding: bool, region: Region) Error!Numeric {
            if (b.isZero()) return error.DivisionByZero;
            if (!a.long and !b.long) {
                if (fallback(quotient(a, b, rscale, rounding))) |result| return result;
            }
            return wideQuotient(a, b, rscale, rounding, region);
        }

        pub fn div(a: *const Numeric, b: *const Numeric) Error!Numeric {
            return divIn(a, b, null);
        }

        pub fn divIn(a: *const Numeric, b: *const Numeric, region: Region) Error!Numeric {
            if (a.special == .nan or b.special == .nan) return nan();
            if (b.special == .finite and b.isZero()) return error.DivisionByZero;
            if (a.special != .finite) {
                if (b.special != .finite) return nan();
                return infinite((a.special == .ninf) != (sign(b) < 0));
            }
            if (b.special != .finite) return .{};
            return quotientIn(a, b, @intCast(divScale(a, b)), true, region);
        }

        pub fn mod(a: *const Numeric, b: *const Numeric) Error!Numeric {
            return modIn(a, b, null);
        }

        /// numeric % numeric: x - trunc(x / y) * y, scale max(dscales).
        pub fn modIn(a: *const Numeric, b: *const Numeric, region: Region) Error!Numeric {
            if (a.special == .nan or b.special == .nan) return nan();
            if (b.special == .finite and b.isZero()) return error.DivisionByZero;
            if (a.special != .finite) return nan();
            if (b.special != .finite) return a.*;
            if (!a.long and !b.long) {
                if (fallback(modInline(a, b))) |result| return result;
            }
            return wideMod(a, b, region);
        }

        fn modInline(a: *const Numeric, b: *const Numeric) Error!Numeric {
            const scale: usize = @max(a.dscale, b.dscale);
            const left = try scaled(a, scale);
            const right = try scaled(b, scale);
            return make(left % right, scale, a.negative);
        }

        pub fn sqrt(value: *const Numeric) Error!Numeric {
            return sqrtIn(value, null);
        }

        /// Exact decimal root, with the native base10000 display-scale rule.
        /// The scaled radicand is integer; nearest rounding needs no floating
        /// approximation: sqrt(N) rounds up iff N-q*q > q, q=floor(sqrt(N)).
        pub fn sqrtIn(value: *const Numeric, region: Region) Error!Numeric {
            if (value.special == .ninf or (value.special == .finite and value.negative and !value.isZero()))
                return error.InvalidArgumentForPowerFunction;
            if (value.special != .finite) return value.*;
            const weight = baseWeight(value).weight;
            // sqrt_var's rscale is at most NUMERIC_MAX_DISPLAY_SCALE, which
            // can be below a long input's dscale.
            const scale: usize = @intCast(@min(@max(min_sig_digits - (2 * weight + 1), @as(i32, value.dscale), 0), max_display_scale));
            if (!value.long and scale <= max_scale and scale >= value.dscale) {
                if (fallback(sqrtInline(value, scale))) |result| return result;
            }
            return wideSqrt(value, scale, region);
        }

        /// sqrt_var: the root rounded half away from zero to `scale`.
        pub fn sqrtAtIn(value: *const Numeric, scale: usize, region: Region) Error!Numeric {
            if (value.special != .finite) return value.*;
            if (value.negative and !value.isZero()) return error.InvalidArgumentForPowerFunction;
            if (!value.long and scale <= max_scale and scale >= value.dscale) {
                if (fallback(sqrtInline(value, scale))) |result| return result;
            }
            return wideSqrt(value, scale, region);
        }

        fn sqrtInline(value: *const Numeric, scale: usize) Error!Numeric {
            const exponent = 2 * scale - @as(usize, value.dscale);
            if (exponent >= pow10_wide.len) return error.NumericCapacity;
            // For supported inputs exponent<=120, so the u1024 product is
            // bounded by 196 decimal digits (76 coefficient +120 expansion).
            const radicand = @as(u1024, value.coef()) * pow10_wide[exponent];
            // Rounded coefficient reaches L=10^digits exactly at integer
            // N >= L*L-L+1. Reject before root computation and narrowing.
            if (radicand >= pow10_wide[2 * digits] - pow10_wide[digits] + 1) return error.NumericCapacity;
            if (radicand == 0) return make(0, scale, false);
            const radicand512: u512 = @intCast(radicand);
            const root: u512 = if (radicand512 <= ~@as(u128, 0)) std.math.sqrt(@as(u128, @intCast(radicand512)))
                else if (radicand512 <= ~@as(u256, 0)) std.math.sqrt(@as(u256, @intCast(radicand512)))
                else std.math.sqrt(radicand512);
            const remainder = radicand512 - root * root;
            const coefficient = root + @as(u512, if (remainder > root) 1 else 0);
            return make(@intCast(coefficient), scale, false);
        }

        pub fn absolute(value: *const Numeric) Numeric {
            var out = value.*;
            out.negative = false;
            if (out.special == .ninf) out.special = .pinf;
            return out;
        }

        pub fn signum(value: *const Numeric) Numeric {
            if (value.special == .nan) return value.*;
            if (value.isZero()) return fromInt(0);
            return fromInt(if (value.negative or value.special == .ninf) -1 else 1);
        }

        pub fn trunc(value: *const Numeric, scale: i32) Error!Numeric {
            return truncIn(value, scale, null);
        }

        /// Truncate toward zero, retaining max(scale,0) display decimals.
        pub fn truncIn(value: *const Numeric, scale_in: i32, region: Region) Error!Numeric {
            if (value.special != .finite) return value.*;
            const scale = @min(@max(scale_in, min_trunc_scale), @as(i32, W.max_dscale));
            if (scale == value.dscale) return value.*;
            if (!value.long) if (fallback(truncInline(value, scale))) |result| return result;
            return wideRound(value, scale, true, region);
        }

        fn truncInline(value: *const Numeric, scale: i32) Error!Numeric {
            const target: usize = @intCast(@max(scale, 0));
            if (target > max_scale or value.dscale > max_scale) return error.NumericCapacity;
            var raw: u512 = value.coef();
            const current: i32 = value.dscale;
            if (scale >= current) {
                const shift = target - value.dscale;
                if (raw != 0 and digitCount(raw) + shift > digits) return error.NumericCapacity;
                return make(raw * pow10[shift], target, value.negative);
            }
            const drop_wide: i64 = @as(i64, current) - scale;
            if (drop_wide >= 150) return make(0, target, false);
            raw /= pow10[@intCast(drop_wide)];
            if (scale < 0 and raw != 0) {
                if (digitCount(raw) + @as(usize, @intCast(-scale)) > digits) return error.NumericCapacity;
                raw *= pow10[@intCast(-scale)];
            }
            return make(raw, target, value.negative);
        }

        pub fn directedInteger(value: *const Numeric, ceiling: bool) Error!Numeric {
            return directedIntegerIn(value, ceiling, null);
        }

        /// ceil / floor.
        pub fn directedIntegerIn(value: *const Numeric, ceiling: bool, region: Region) Error!Numeric {
            if (value.special != .finite) return value.*;
            if (!value.long) {
                if (fallback(directedInline(value, ceiling))) |result| return result;
            }
            return wideDirected(value, ceiling, region);
        }

        fn directedInline(value: *const Numeric, ceiling: bool) Error!Numeric {
            const truncated = try truncInline(value, 0);
            const fractional = @as(u512, value.coef()) % pow10[value.dscale] != 0;
            if (fractional and (ceiling != value.negative)) return make(@as(u512, truncated.coef()) + 1, 0, value.negative);
            return truncated;
        }

        pub fn round(value: *const Numeric, scale: i32) Error!Numeric {
            return roundIn(value, scale, null);
        }

        /// Round half away from zero to `scale` decimals (scale may be
        /// negative: round to 10^-scale); the result's dscale is max(scale, 0).
        pub fn roundIn(value: *const Numeric, scale_in: i32, region: Region) Error!Numeric {
            if (value.special != .finite) return value.*;
            const scale = @min(@max(scale_in, min_round_scale), @as(i32, W.max_dscale));
            if (scale == value.dscale) return value.*;
            if (!value.long) if (fallback(roundInline(value, scale))) |result| return result;
            return wideRound(value, scale, false, region);
        }

        fn roundInline(value: *const Numeric, scale: i32) Error!Numeric {
            const target: usize = @intCast(@max(scale, 0));
            var raw: u512 = value.coef();
            const current: i32 = value.dscale;
            if (scale >= current) {
                if (target > max_scale) return error.NumericCapacity;
                const shift = target - value.dscale;
                // Reject before widening arithmetic: a bounded coefficient
                // times 10^120 can overflow even the u512 intermediate.
                if (raw != 0 and digitCount(raw) + shift > digits) return error.NumericCapacity;
                return make(raw * pow10[shift], target, value.negative);
            }
            const drop_wide: i64 = @as(i64, current) - scale;
            if (drop_wide >= 150) return make(0, target, false);
            const drop: usize = @intCast(drop_wide);
            const unit = pow10[drop];
            // Ordinary coefficients round in native 128-bit arithmetic.
            const remainder: u512 = if (raw <= ~@as(u128, 0) and unit <= ~@as(u128, 0)) blk: {
                const narrow: u128 = @intCast(raw);
                const narrow_unit: u128 = @intCast(unit);
                raw = narrow / narrow_unit;
                break :blk narrow % narrow_unit;
            } else blk: {
                const rest = raw % unit;
                raw /= unit;
                break :blk rest;
            };
            if (remainder * 2 >= unit) raw += 1;
            if (scale < 0 and raw != 0) {
                if (digitCount(raw) + @as(usize, @intCast(-scale)) > digits) return error.NumericCapacity;
                raw *= pow10[@intCast(-scale)];
            }
            return make(raw, target, value.negative);
        }

        pub const Typmod = struct { precision: i32, scale: i32 };

        pub fn encodeTypmod(precision: i32, scale: i32) Error!i32 {
            if (precision < 1 or precision > 1000) return error.InvalidParameterValue;
            if (scale < -1000 or scale > 1000) return error.InvalidParameterValue;
            return ((precision << 16) | (scale & 0x7ff)) + 4;
        }

        pub fn decodeTypmod(typmod: i32) ?Typmod {
            if (typmod < 4) return null;
            const raw = typmod - 4;
            const low: i32 = raw & 0x7ff;
            return .{ .precision = (raw >> 16) & 0xffff, .scale = if (low >= 0x400) low - 0x800 else low };
        }

        pub fn applyTypmod(value: *const Numeric, typmod: i32) Error!Numeric {
            return applyTypmodIn(value, typmod, null);
        }

        /// NUMERIC(p,s) coercion: round to s, then at most p - s integer
        /// digits (22003); NaN passes, infinities do not.
        pub fn applyTypmodIn(value: *const Numeric, typmod: i32, region: Region) Error!Numeric {
            const mod_value = decodeTypmod(typmod) orelse return value.*;
            if (value.special == .nan) return value.*;
            if (value.special != .finite) return error.NumericValueOutOfRange;
            const rounded = try roundIn(value, mod_value.scale, region);
            const integer_digits = @as(i64, @intCast(coefficientDigits(&rounded))) - @as(i64, rounded.dscale);
            if (!rounded.isZero() and integer_digits > mod_value.precision - mod_value.scale) return error.NumericValueOutOfRange;
            return rounded;
        }

        /// numeric -> int2/int4/int8: round half away, range check (22003);
        /// NaN and infinities cannot convert (0A000 in PostgreSQL).
        pub fn toInt(value: *const Numeric, low: i64, high: i64) Error!i64 {
            if (value.special != .finite) return error.UnsupportedStatement;
            const raw: u512 = if (value.long) try longIntegerPart(value) else blk: {
                const rounded = try round(value, 0);
                break :blk rounded.coef();
            };
            if (raw > 9223372036854775808) return error.NumericValueOutOfRange;
            const magnitude: u64 = @intCast(raw);
            const result: i64 = if (value.negative and magnitude != 0)
                (if (magnitude == 9223372036854775808) -9223372036854775808 else -@as(i64, @intCast(magnitude)))
            else if (magnitude > 9223372036854775807) return error.NumericValueOutOfRange else @intCast(magnitude);
            if (result < low or result > high) return error.NumericValueOutOfRange;
            return result;
        }

        /// |round(value, 0)| of a long value (out of range beyond 20 digits).
        fn longIntegerPart(value: *const Numeric) Error!u512 {
            const view = View.of(value);
            const count = view.digits();
            if (count > view.dscale + 20) return error.NumericValueOutOfRange;
            var raw: u512 = 0;
            var position = count;
            while (position > view.dscale) {
                position -= 1;
                raw = raw * 10 + view.digit(position);
            }
            if (view.dscale != 0 and view.digit(view.dscale - 1) >= 5) raw += 1;
            return raw;
        }

        /// Base-10000 digits for the PostgreSQL binary format. A long
        /// value gives its leading 40 digits (ndigits counts those).
        pub const Base10000 = struct { digits: [40]u16 = @splat(0), ndigits: u16 = 0, weight: i16 = 0 };

        pub fn toBase10000(value: *const Numeric) Base10000 {
            var out: Base10000 = .{};
            if (value.special != .finite or value.isZero()) return out;
            if (value.long) {
                const groups = Groups.of(value);
                const count = @min(groups.count(), out.digits.len);
                for (0..count) |index| out.digits[index] = groups.group(index);
                out.ndigits = @intCast(count);
                out.weight = @intCast(@max(@min(groups.weight, std.math.maxInt(i16)), std.math.minInt(i16)));
                return out;
            }
            // Align the fraction to a multiple of four digits.
            const pad: usize = (4 - value.dscale % 4) % 4;
            var raw: u512 = @as(u512, value.coef()) * pow10[pad];
            const fraction_groups: i32 = @intCast((value.dscale + pad) / 4);
            var groups: [40]u16 = undefined;
            var count: usize = 0;
            while (raw != 0) : (count += 1) {
                groups[count] = @intCast(raw % 10000);
                raw /= 10000;
            }
            // groups[0] is the least significant; weight of the top group.
            var first: usize = 0;
            while (first < count and groups[first] == 0) first += 1;
            const top: i32 = @as(i32, @intCast(count)) - 1 - fraction_groups;
            var position = count;
            while (position > first) {
                position -= 1;
                out.digits[out.ndigits] = groups[position];
                out.ndigits += 1;
            }
            out.weight = @intCast(top);
            return out;
        }

        /// Every base-10000 digit of a finite value, most significant first
        /// (numeric_send of any length).
        pub const Groups = struct {
            view: View,
            pad: usize = 0,
            low: usize = 0,
            high: usize = 0,
            weight: i32 = 0,
            empty: bool = true,

            pub fn of(value: *const Numeric) Groups {
                var out: Groups = .{ .view = View.of(value) };
                if (value.special != .finite or out.view.isZero()) return out;
                out.empty = false;
                out.pad = (4 - out.view.dscale % 4) % 4;
                out.high = (out.view.digits() + out.pad - 1) / 4;
                out.low = (out.view.trailingZeros() + out.pad) / 4;
                const fraction_groups: i32 = @intCast((out.view.dscale + out.pad) / 4);
                out.weight = @as(i32, @intCast(out.high)) - fraction_groups;
                return out;
            }

            pub fn count(self: *const Groups) usize {
                if (self.empty) return 0;
                return self.high - self.low + 1;
            }

            /// The index-th digit from the most significant one.
            pub fn group(self: *const Groups, index: usize) u16 {
                const g = self.high - index;
                var out: u16 = 0;
                var t: usize = 4;
                while (t > 0) {
                    t -= 1;
                    const position = 4 * g + t;
                    const digit_value: u8 = if (position < self.pad) 0 else self.view.digit(position - self.pad);
                    out = out * 10 + digit_value;
                }
                return out;
            }
        };

        /// Inverse of toBase10000 (binary input). Digits must be < 10000.
        pub fn fromBase10000(groups: []const u16, weight: i16, negative: bool, dscale: u16) Error!Numeric {
            var raw: u512 = 0;
            for (groups) |group| {
                if (group >= 10000) return error.InvalidTextRepresentation;
                if (digitCount(raw) > 140) return error.NumericCapacity;
                raw = raw * 10000 + group;
            }
            // value = raw * 10000^(weight - ndigits + 1); rescale to dscale.
            const exponent: i64 = 4 * (@as(i64, weight) - @as(i64, @intCast(groups.len)) + 1) + dscale;
            if (exponent >= 0) {
                if (raw != 0 and (exponent >= pow10.len or digitCount(raw) + @as(usize, @intCast(exponent)) > 150)) return error.NumericCapacity;
                if (raw != 0) raw *= pow10[@intCast(exponent)];
            } else {
                const drop: usize = @intCast(-exponent);
                if (drop >= pow10.len) raw = 0 else raw /= pow10[drop];
            }
            return make(raw, dscale, negative);
        }

        /// numeric_recv over big-endian base-10000 digits of any count;
        /// digits hidden by dscale are truncated.
        pub fn fromBase10000Bytes(bytes: []const u8, weight: i16, negative: bool, dscale: u16, region: Region) Error!Numeric {
            const count = bytes.len / 2;
            if (count <= 36) {
                var groups: [36]u16 = undefined;
                for (0..count) |index| groups[index] = std.mem.readInt(u16, bytes[index * 2 ..][0..2], .big);
                if (fallback(fromBase10000(groups[0..count], weight, negative, dscale))) |result| return result;
            }
            if (dscale > W.max_dscale) return error.NumericValueOutOfRange;
            var stack: [stack_scratch_bytes]u8 align(4) = undefined;
            var scratch = scratchFor(region, &stack);
            const exponent: i64 = 4 * (@as(i64, weight) - @as(i64, @intCast(count)) + 1) + dscale;
            const up: usize = if (exponent > 0) @intCast(exponent) else 0;
            if (up > W.max_integer_digits + W.max_dscale + 8) return error.NumericValueOutOfRange;
            var big = try scratch.big(W.limbsFor(count * 4 + up));
            var packer: Packer = .{ .big = &big };
            var index = count;
            while (index > 0) {
                index -= 1;
                var group = std.mem.readInt(u16, bytes[index * 2 ..][0..2], .big);
                if (group >= 10000) return error.InvalidTextRepresentation;
                for (0..4) |_| {
                    try packer.push(@intCast(group % 10));
                    group /= 10;
                }
            }
            packer.done();
            if (exponent >= 0) try W.scaleUp(&big, up) else W.scaleDownTrunc(&big, @intCast(-exponent));
            big.neg = negative and big.len != 0;
            return finish(&big, dscale, region);
        }
    };
}
