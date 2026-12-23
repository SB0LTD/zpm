//! NUMERIC transcendental and integer-valued functions (Layer 0, B11):
//! ln, log, log10, exp, power, div, gcd, lcm, scale, min_scale and
//! trim_scale with PostgreSQL 18's result scales (numeric.c).
//!
//! Values that fit are computed in caller-stack fixed point (i1024, `w`
//! fractional digits) with at least `guard` extra digits; long operands,
//! high precisions and long results use the same algorithms over
//! numeric_wide.sig limbs in the statement value region. Results are
//! rounded half away from zero to PostgreSQL's rscale, so they are
//! correctly rounded except when the exact value lies within about
//! 10^-(rscale+6) of a rounding boundary.
//! Series loops call the statement's execution checkpoint.
const std = @import("std");
const types = @import("types.sig");
const numeric = @import("numeric.sig");
const float_text = @import("float_text.sig");
const Error = types.Error;
const Numeric = numeric.Numeric;

pub const Control = ?*types.ExecutionControl;

fn tick(control: Control) Error!void {
    if (control) |active| try active.checkpoint();
}

const Big = i1024;
const guard: usize = 12;
const W = numeric.wide;
/// Guard digits of the arbitrary-precision kernels (square-root reductions
/// and the exponent's ln 10 multiple amplify truncation errors).
const wide_guard: usize = 30;
/// Scratch for the wide kernels without a statement value region.
const wide_stack_bytes: usize = 8192;
/// Largest working precision (fixed-point products need 2w+2 digits).
const max_working: usize = 150;

const pow10_big = blk: {
    @setEvalBranchQuota(200000);
    var table: [308]Big = undefined;
    table[0] = 1;
    for (1..table.len) |index| table[index] = table[index - 1] * 10;
    break :blk table;
};

fn ten(power: usize) Error!Big {
    if (power >= pow10_big.len) return error.NumericCapacity;
    return pow10_big[power];
}

fn digitCount(value: Big) usize {
    var count: usize = 0;
    const magnitude = if (value < 0) -value else value;
    while (count < pow10_big.len and magnitude >= pow10_big[count]) count += 1;
    return count;
}

fn isqrt(value: Big) Big {
    if (value <= 0) return 0;
    const unsigned: u1024 = @intCast(value);
    return @intCast(std.math.sqrt(unsigned));
}

/// round(value / 10^drop), half away from zero.
fn roundDown(value: Big, drop: usize) Error!Big {
    if (drop == 0) return value;
    const unit = try ten(drop);
    const magnitude = if (value < 0) -value else value;
    var quotient = @divTrunc(magnitude, unit);
    if (@rem(magnitude, unit) * 2 >= unit) quotient += 1;
    return if (value < 0) -quotient else quotient;
}

pub fn Math(comptime digits: usize) type {
    const N = numeric.Ops(digits);
    return struct {
        /// A finite value from a signed coefficient at `scale` decimals.
        pub fn make(value: Big, scale: usize) Error!Numeric {
            if (scale > numeric.max_scale) return error.NumericCapacity;
            const magnitude = if (value < 0) -value else value;
            if (magnitude >= pow10_big[digits]) return error.NumericCapacity;
            var out: Numeric = .{ .dscale = @intCast(scale), .negative = value < 0 };
            out.setCoef(@intCast(magnitude));
            return out;
        }

        fn signed(value: *const Numeric) Big {
            const magnitude: Big = @intCast(value.coef());
            return if (value.negative) -magnitude else magnitude;
        }

        /// x as fixed point with `w` decimals (truncated toward zero).
        fn fixed(value: *const Numeric, w: usize) Error!Big {
            if (value.long) return error.NumericCapacity;
            const raw = signed(value);
            if (w >= value.dscale) {
                if (value.coef() != 0 and numeric.digitCount(value.coef()) + (w - value.dscale) > 300) return error.NumericCapacity;
                return raw * try ten(w - value.dscale);
            }
            return @divTrunc(raw, try ten(value.dscale - w));
        }

        // ---- PostgreSQL's scale estimates --------------------------------

        /// Decimal exponent of the leading digit of a non-zero finite value.
        fn exponent(value: *const Numeric) i32 {
            const view = numeric.View.of(value);
            return @intCast(view.leadExponent());
        }

        /// numericvar_to_double_no_overflow: the decimal text through strtod.
        pub fn toDouble(value: *const Numeric) f64 {
            var buffer: [N.float_text_bytes]u8 = undefined;
            const text = N.floatText(value, &buffer);
            return float_text.parse(f64, text) catch if (value.negative) -std.math.floatMax(f64) else std.math.floatMax(f64);
        }

        /// Leading decimal exponent of value - 1 for 0.9 <= value <= 1.1,
        /// value != 1, read from the digits (no arithmetic).
        fn deltaExponent(value: *const Numeric) i32 {
            const view = numeric.View.of(value);
            const low = -@as(i64, @intCast(view.dscale));
            if (view.digitAtExponent(0) == 1) {
                // 1.000ddd: the first non-zero fractional digit.
                var x: i64 = -1;
                while (x >= low) : (x -= 1) if (view.digitAtExponent(x) != 0) return @intCast(x);
                return 0;
            }
            // 1 - 0.d1d2...: the last non-zero digit t, and above it the
            // first digit that is not 9.
            var last: i64 = low;
            while (last < 0 and view.digitAtExponent(last) == 0) last += 1;
            var x: i64 = -1;
            while (x > last) : (x -= 1) if (view.digitAtExponent(x) != 9) return @intCast(x);
            return @intCast(last);
        }

        /// estimate_ln_dweight over base-10000 digits.
        pub fn lnWeight(value: *const Numeric) Error!i32 {
            if (value.negative or value.isZero()) return 0;
            const low: Numeric = .{ .limbs = .{ 9, 0, 0, 0 }, .dscale = 1 };
            const high: Numeric = .{ .limbs = .{ 11, 0, 0, 0 }, .dscale = 1 };
            if (numeric.compareValues(value, &low) >= 0 and numeric.compareValues(value, &high) <= 0) {
                const one: Numeric = N.fromInt(1);
                if (numeric.compareValues(value, &one) == 0) return 0;
                return deltaExponent(value);
            }
            // First one or two base-10000 digits and the decimal weight.
            const groups = N.toBase10000(value);
            var leading: f64 = @floatFromInt(groups.digits[0]);
            var dweight: i32 = @as(i32, groups.weight) * 4;
            if (groups.ndigits > 1) {
                leading = leading * 10000 + @as(f64, @floatFromInt(groups.digits[1]));
                dweight -= 4;
            }
            const ln_value = @log(leading) + @as(f64, @floatFromInt(dweight)) * 2.302585092994046;
            const weight = @log10(@abs(ln_value));
            if (!(weight > -1000 and weight < 1000)) return 0;
            return @intFromFloat(@trunc(weight));
        }

        fn clampScale(scale: i64) i64 {
            return @min(@max(scale, 0), numeric.max_display_scale);
        }

        fn fallback(result: Error!Numeric) ?(Error!Numeric) {
            if (result) |value| return value else |err| {
                if (err != error.NumericCapacity) return err;
                return null;
            }
        }

        // ---- fixed-point kernels ----------------------------------------

        /// ln(m) for m = M / 10^w in [1, 10], by square-root reduction to
        /// below 1.1 and the atanh series 2(z + z^3/3 + ...).
        fn lnMantissa(start: Big, w: usize, control: Control) Error!Big {
            const one = try ten(w);
            var m = start;
            var halvings: u6 = 0;
            while (m * 10 > one * 11) : (halvings += 1) m = isqrt(m * one);
            const z = @divTrunc((m - one) * one, m + one);
            const z2 = @divTrunc(z * z, one);
            var term = z;
            var sum = z;
            var k: Big = 1;
            while (true) {
                try tick(control);
                term = @divTrunc(term * z2, one);
                k += 2;
                const part = @divTrunc(term, k);
                if (part == 0) break;
                sum += part;
            }
            return sum * 2 * (@as(Big, 1) << halvings);
        }

        /// ln(x) for finite x > 0 with `w` fractional digits.
        fn lnFixed(value: *const Numeric, w: usize, control: Control) Error!Big {
            const e = exponent(value);
            const leading_digits: usize = numeric.digitCount(value.coef());
            const raw: Big = @intCast(value.coef());
            const mantissa = if (leading_digits - 1 <= w) raw * try ten(w - (leading_digits - 1)) else @divTrunc(raw, try ten(leading_digits - 1 - w));
            var result = try lnMantissa(mantissa, w, control);
            if (e != 0) result += @as(Big, e) * try lnMantissa(10 * try ten(w), w, control);
            return result;
        }

        /// e^r for |r| <= 1.2 (fixed point, w decimals): halve 9 times,
        /// Taylor series, square back.
        fn expSmall(r: Big, w: usize, control: Control) Error!Big {
            const one = try ten(w);
            const halved = @divTrunc(r, 512);
            var term = one;
            var sum = one;
            var k: Big = 1;
            while (true) {
                try tick(control);
                term = @divTrunc(@divTrunc(term * halved, one), k);
                if (term == 0) break;
                sum += term;
                k += 1;
            }
            for (0..9) |_| sum = @divTrunc(sum * sum, one);
            return sum;
        }

        /// ln(x) rounded to `rscale` decimals (ln_var).
        fn lnAt(value: *const Numeric, rscale: usize, control: Control) Error!Big {
            if (value.isZero()) return error.InvalidArgumentForLogarithm;
            if (value.negative) return error.InvalidArgumentForLogarithm;
            if (value.long) return error.NumericCapacity;
            const w = rscale + guard;
            if (w > max_working) return error.NumericCapacity;
            return roundDown(try lnFixed(value, w, control), guard);
        }

        // ---- arbitrary-precision kernels (numeric_wide.sig) ---------------

        fn powerOfTen(scratch: *W.Scratch, exponent_ten: usize, extra: usize) Error!W.Big {
            var out = try scratch.big(exponent_ten / W.limb_digits + 3 + extra);
            try W.setPow10(&out, exponent_ten);
            return out;
        }

        fn capacity(w: usize) usize {
            return W.limbsFor(2 * w + 40);
        }

        /// x *= 2^count (magnitude; the sign is kept).
        fn shiftLeft(x: *W.Big, count: usize) Error!void {
            var rest = count;
            while (rest > 0) {
                const step: u5 = @intCast(@min(rest, 29));
                try W.mulSmall(x, @as(u32, 1) << step, 0);
                rest -= step;
            }
        }

        /// lnMantissa at any precision into `dst`.
        fn lnMantissaWide(dst: *W.Big, start: *const W.Big, w: usize, scratch: *W.Scratch, control: Control) Error!void {
            const top = scratch.mark();
            defer scratch.reset(top);
            const room = capacity(w);
            var one = try powerOfTen(scratch, w, 0);
            var m = try scratch.big(room);
            try m.set(start);
            // Reduce further at high precision: fewer series terms.
            const coarse = w <= 150;
            var limit = try scratch.big(room);
            try limit.set(&one);
            try W.mulSmall(&limit, if (coarse) 11 else 1001, 0);
            var probe = try scratch.big(room);
            var halvings: usize = 0;
            while (true) {
                try probe.set(&m);
                try W.mulSmall(&probe, if (coarse) 10 else 1000, 0);
                if (W.compareMag(probe.mag(), limit.mag()) <= 0) break;
                try tick(control);
                const mark = scratch.mark();
                var product = try scratch.big(m.len + one.len + 1);
                try W.mul(&product, &m, &one);
                var root = try scratch.big(room);
                try W.isqrt(&root, &product, scratch);
                try m.set(&root);
                scratch.reset(mark);
                halvings += 1;
            }
            var numerator = try scratch.big(room);
            try W.sub(&numerator, &m, &one);
            var denominator = try scratch.big(room);
            try W.add(&denominator, &m, &one);
            var z = try scratch.big(room);
            try W.fixedDiv(&z, &numerator, &denominator, w, scratch);
            var z2 = try scratch.big(room);
            try W.fixedMul(&z2, &z, &z, w, scratch);
            var term = try scratch.big(room);
            try term.set(&z);
            var sum = try scratch.big(room + 4);
            try sum.set(&z);
            var part = try scratch.big(room);
            var k: u32 = 1;
            while (true) {
                try tick(control);
                try W.fixedMul(&term, &term, &z2, w, scratch);
                k += 2;
                try part.set(&term);
                _ = W.divSmall(&part, k);
                if (part.isZero()) break;
                try W.add(&sum, &sum, &part);
            }
            try shiftLeft(&sum, halvings + 1);
            try dst.set(&sum);
        }

        /// ln 10 with `w` decimals into `dst`.
        fn lnTenWide(dst: *W.Big, w: usize, scratch: *W.Scratch, control: Control) Error!void {
            const top = scratch.mark();
            defer scratch.reset(top);
            var tens = try powerOfTen(scratch, w + 1, 0);
            try lnMantissaWide(dst, &tens, w, scratch, control);
        }

        fn decimalDigits(value: u64) usize {
            var count: usize = 1;
            var rest = value;
            while (rest >= 10) : (rest /= 10) count += 1;
            return count;
        }

        /// ln(x) of a finite x > 0 with `w` decimals (truncated kernels).
        fn lnFixedWide(dst: *W.Big, value: *const Numeric, w: usize, scratch: *W.Scratch, control: Control) Error!void {
            const top = scratch.mark();
            defer scratch.reset(top);
            const view = numeric.View.of(value);
            const count = view.digits();
            const e = view.leadExponent();
            var mantissa = try N.load(value, scratch, W.limbsFor(w) + 2);
            mantissa.neg = false;
            if (count - 1 <= w) try W.scaleUp(&mantissa, w - (count - 1)) else W.scaleDownTrunc(&mantissa, count - 1 - w);
            var result = try scratch.big(capacity(w));
            try lnMantissaWide(&result, &mantissa, w, scratch, control);
            if (e != 0) {
                var ln10 = try scratch.big(capacity(w));
                try lnTenWide(&ln10, w, scratch, control);
                try W.mulSmall(&ln10, @intCast(@abs(e)), 0);
                ln10.neg = e < 0;
                var total = try scratch.big(@max(result.len, ln10.len) + 2);
                try W.add(&total, &result, &ln10);
                try dst.set(&total);
                return;
            }
            try dst.set(&result);
        }

        /// ln(x) rounded to `rscale` decimals at any precision.
        fn lnAtWide(dst: *W.Big, value: *const Numeric, rscale: usize, scratch: *W.Scratch, control: Control) Error!void {
            if (value.isZero() or value.negative) return error.InvalidArgumentForLogarithm;
            const top = scratch.mark();
            defer scratch.reset(top);
            const view = numeric.View.of(value);
            const e = view.leadExponent();
            const w = rscale + wide_guard + decimalDigits(@abs(e));
            var result = try scratch.big(capacity(w));
            try lnFixedWide(&result, value, w, scratch, control);
            try W.scaleDownRound(&result, w - rscale);
            try dst.set(&result);
        }

        /// expSmall at any precision into `dst`.
        fn expSmallWide(dst: *W.Big, r: *const W.Big, w: usize, scratch: *W.Scratch, control: Control) Error!void {
            const top = scratch.mark();
            defer scratch.reset(top);
            const room = capacity(w);
            const halvings: u5 = if (w <= 150) 9 else 20;
            var halved = try scratch.big(room);
            try halved.set(r);
            _ = W.divSmall(&halved, @as(u32, 1) << halvings);
            var term = try powerOfTen(scratch, w, room);
            var sum = try powerOfTen(scratch, w, room);
            var k: u32 = 1;
            while (true) {
                try tick(control);
                try W.fixedMul(&term, &term, &halved, w, scratch);
                _ = W.divSmall(&term, k);
                if (term.isZero()) break;
                try W.add(&sum, &sum, &term);
                k += 1;
            }
            for (0..halvings) |_| {
                try tick(control);
                try W.fixedMul(&sum, &sum, &sum, w, scratch);
            }
            try dst.set(&sum);
        }

        /// A Big fixed-point value with `scale` decimals as a double.
        fn bigToDouble(value: *const W.Big, scale: usize) f64 {
            const count = W.digitCount(value.mag());
            if (count == 0) return 0;
            const take = @min(count, 18);
            var leading: u64 = 0;
            var position = count;
            while (position > count - take) {
                position -= 1;
                leading = leading * 10 + W.digitAt(value.mag(), position);
            }
            const ten_power: f64 = @floatFromInt(@as(i64, @intCast(count - take)) - @as(i64, @intCast(scale)));
            const magnitude = @as(f64, @floatFromInt(leading)) * std.math.pow(f64, 10, ten_power);
            return if (value.neg) -magnitude else magnitude;
        }

        /// e^x rounded to `rscale` decimals for a fixed-point exponent `x`
        /// with `scale` decimals, at any precision.
        fn expAtWide(x: *const W.Big, scale: usize, rscale: usize, scratch: *W.Scratch, control: Control, region: numeric.Region) Error!Numeric {
            var whole_big = try scratch.big(x.len + 1);
            try whole_big.set(x);
            W.scaleDownTrunc(&whole_big, scale);
            const magnitude = whole_big.toU64() orelse std.math.maxInt(u64);
            if (magnitude >= 6000) {
                if (!x.neg) return error.NumericValueOutOfRange;
                var zero = try scratch.big(1);
                return N.finish(&zero, rscale, region);
            }
            const whole: i64 = if (x.neg) -@as(i64, @intCast(magnitude)) else @intCast(magnitude);
            const k: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(whole)) / 2.302585092994046));
            const w_signed: i64 = @max(@as(i64, @intCast(rscale)) + k, 0) + @as(i64, wide_guard);
            const w: usize = @intCast(w_signed);
            const precise = w + 8;
            var x_fixed = try scratch.big(@max(capacity(precise), x.len + precise / W.limb_digits + 3));
            try x_fixed.set(x);
            if (precise >= scale) try W.scaleUp(&x_fixed, precise - scale) else W.scaleDownTrunc(&x_fixed, scale - precise);
            var ln10 = try scratch.big(capacity(precise));
            try lnTenWide(&ln10, precise, scratch, control);
            try W.mulSmall(&ln10, @intCast(@abs(k)), 0);
            ln10.neg = k < 0 and ln10.len != 0;
            var r = try scratch.big(capacity(precise));
            try W.sub(&r, &x_fixed, &ln10);
            W.scaleDownTrunc(&r, 8);
            var e_r = try scratch.big(capacity(w));
            try expSmallWide(&e_r, &r, w, scratch, control);
            // value = e_r * 10^k with w decimals: drop w - rscale - k digits.
            const drop: i64 = w_signed - @as(i64, @intCast(rscale)) - k;
            try W.scaleDownRound(&e_r, @intCast(drop));
            return N.finish(&e_r, rscale, region);
        }

        /// The coefficient of a finite value as a Big at `scale` decimals
        /// (truncated when scale < dscale).
        fn loadAt(value: *const Numeric, scale: usize, scratch: *W.Scratch) Error!W.Big {
            if (scale >= value.dscale) return N.loadScaled(value, scratch, scale, 2);
            var out = try N.load(value, scratch, 2);
            W.scaleDownTrunc(&out, value.dscale - scale);
            return out;
        }

        noinline fn lnWide(value: *const Numeric, rscale: usize, control: Control, region: numeric.Region) Error!Numeric {
            var stack: [wide_stack_bytes]u8 align(4) = undefined;
            var scratch = N.scratchFor(region, &stack);
            var result = try scratch.big(capacity(rscale + wide_guard + 8));
            try lnAtWide(&result, value, rscale, &scratch, control);
            return N.finish(&result, rscale, region);
        }

        // ---- public functions ---------------------------------------------

        /// numeric_ln.
        pub fn ln(value: *const Numeric, control: Control) Error!Numeric {
            return lnIn(value, control, null);
        }

        pub fn lnIn(value: *const Numeric, control: Control, region: numeric.Region) Error!Numeric {
            if (value.special != .finite) {
                if (value.special == .ninf) return error.InvalidArgumentForLogarithm;
                return value.*;
            }
            if (value.isZero() or value.negative) return error.InvalidArgumentForLogarithm;
            var rscale: i64 = 16 - @as(i64, try lnWeight(value));
            rscale = clampScale(@max(rscale, value.dscale));
            const scale: usize = @intCast(rscale);
            if (!value.long and scale <= numeric.max_scale) {
                if (fallback(if (lnAt(value, scale, control)) |raw| make(raw, scale) else |err| err)) |result| return result;
            }
            return lnWide(value, scale, control, region);
        }

        /// numeric_log(base, x) (log_var); log(x) is log(10, x).
        pub fn log(base: *const Numeric, value: *const Numeric, control: Control) Error!Numeric {
            return logIn(base, value, control, null);
        }

        pub fn logIn(base: *const Numeric, value: *const Numeric, control: Control, region: numeric.Region) Error!Numeric {
            if (base.special != .finite or value.special != .finite) {
                if (base.special == .nan or value.special == .nan) return numeric.nan();
                const sb = signOf(base);
                const sv = signOf(value);
                if (sb < 0 or sv < 0) return error.InvalidArgumentForLogarithm;
                if (sb == 0 or sv == 0) return error.InvalidArgumentForLogarithm;
                if (base.special == .pinf) return if (value.special == .pinf) numeric.nan() else .{};
                return .{ .special = .pinf };
            }
            if (base.isZero() or base.negative or value.isZero() or value.negative) return error.InvalidArgumentForLogarithm;
            const base_weight = try lnWeight(base);
            const value_weight = try lnWeight(value);
            const result_weight: i64 = @as(i64, value_weight) - base_weight;
            var rscale: i64 = 16 - result_weight;
            rscale = clampScale(@max(@max(rscale, base.dscale), value.dscale));
            const base_scale = @max(rscale + result_weight - base_weight + 8, 0);
            const value_scale = @max(rscale + result_weight - value_weight + 8, 0);
            if (!base.long and !value.long and rscale <= numeric.max_scale and base_scale <= max_working and value_scale <= max_working) {
                if (fallback(logInline(base, value, @intCast(rscale), @intCast(base_scale), @intCast(value_scale), control))) |result| return result;
            }
            return logWide(base, value, @intCast(rscale), @intCast(base_scale), @intCast(value_scale), control, region);
        }

        fn logInline(base: *const Numeric, value: *const Numeric, scale: usize, base_scale: usize, value_scale: usize, control: Control) Error!Numeric {
            const ln_base = try lnAt(base, base_scale, control);
            const ln_value = try lnAt(value, value_scale, control);
            if (ln_base == 0) return error.DivisionByZero;
            // div_var(ln_num, ln_base, rscale, round): both are fixed point.
            const numerator_shift = scale + base_scale + 1;
            if (numerator_shift < value_scale) return error.NumericCapacity;
            const shifted = ln_value * try ten(numerator_shift - value_scale);
            return make(try roundDown(@divTrunc(shifted, ln_base), 1), scale);
        }

        noinline fn logWide(base: *const Numeric, value: *const Numeric, scale: usize, base_scale: usize, value_scale: usize, control: Control, region: numeric.Region) Error!Numeric {
            var stack: [wide_stack_bytes]u8 align(4) = undefined;
            var scratch = N.scratchFor(region, &stack);
            const shift: i64 = @as(i64, @intCast(scale + base_scale)) - @as(i64, @intCast(value_scale));
            const up: usize = if (shift > 0) @intCast(shift) else 0;
            const down: usize = if (shift < 0) @intCast(-shift) else 0;
            var ln_base = try scratch.big(capacity(base_scale + wide_guard + down + 8));
            try lnAtWide(&ln_base, base, base_scale, &scratch, control);
            if (ln_base.isZero()) return error.DivisionByZero;
            var ln_value = try scratch.big(capacity(value_scale + wide_guard + up + 8));
            try lnAtWide(&ln_value, value, value_scale, &scratch, control);
            try W.scaleUp(&ln_value, up);
            try W.scaleUp(&ln_base, down);
            var q = try scratch.big(ln_value.len + 2);
            try W.divRound(&q, &ln_value, &ln_base, &scratch);
            return N.finish(&q, scale, region);
        }

        fn signOf(value: *const Numeric) i8 {
            return switch (value.special) {
                .ninf => -1,
                .pinf => 1,
                .nan => 0,
                .finite => if (value.isZero()) 0 else if (value.negative) -1 else 1,
            };
        }

        /// e^x rounded to `rscale` decimals for a fixed-point exponent `x`
        /// with `scale` decimals.
        fn expAt(x: Big, scale: usize, rscale: usize, control: Control) Error!Numeric {
            // x = k ln10 + r with |r| <= 1.16; e^x = e^r 10^k.
            // exp_var: |x| >= 3 * NUMERIC_MAX_RESULT_SCALE overflows or is 0.
            const whole = @divTrunc(x, try ten(scale));
            if (whole >= 6000) return error.NumericValueOutOfRange;
            if (whole <= -6000) return make(0, rscale);
            const approx: f64 = @as(f64, @floatFromInt(@as(i64, @intCast(whole)))) / 2.302585092994046;
            if (@abs(approx) > 400) return error.NumericCapacity;
            const k: i64 = @intFromFloat(@round(approx));
            const w_signed: i64 = @as(i64, @intCast(rscale)) + k + @as(i64, guard);
            if (w_signed < @as(i64, guard) or w_signed > max_working) return error.NumericCapacity;
            const w: usize = @intCast(w_signed);
            const precise = w + 4;
            const x_fixed = if (precise >= scale) x * try ten(precise - scale) else @divTrunc(x, try ten(scale - precise));
            const ln10 = try lnMantissa(10 * try ten(precise), precise, control);
            const r = @divTrunc(x_fixed - @as(Big, k) * ln10, 10000);
            const e_r = try expSmall(r, w, control);
            // value = e_r * 10^k with w decimals: drop w - rscale - k digits.
            const drop: i64 = w_signed - @as(i64, @intCast(rscale)) - k;
            return make(try roundDown(e_r, @intCast(drop)), rscale);
        }

        /// numeric_exp.
        pub fn exp(value: *const Numeric, control: Control) Error!Numeric {
            return expIn(value, control, null);
        }

        pub fn expIn(value: *const Numeric, control: Control, region: numeric.Region) Error!Numeric {
            if (value.special != .finite) return if (value.special == .ninf) .{} else value.*;
            var val = toDouble(value) * 0.434294481903252;
            val = @max(@min(val, 2000), -2000);
            var rscale: i64 = 16 - @as(i64, @intFromFloat(@trunc(val)));
            rscale = clampScale(@max(rscale, value.dscale));
            const scale: usize = @intCast(rscale);
            if (!value.long and scale <= numeric.max_scale) {
                if (fallback(expAt(signed(value), value.dscale, scale, control))) |result| return result;
            }
            return expWide(value, scale, control, region);
        }

        noinline fn expWide(value: *const Numeric, rscale: usize, control: Control, region: numeric.Region) Error!Numeric {
            var stack: [wide_stack_bytes]u8 align(4) = undefined;
            var scratch = N.scratchFor(region, &stack);
            const x = try N.load(value, &scratch, 0);
            return expAtWide(&x, value.dscale, rscale, &scratch, control, region);
        }

        /// Whether a finite value has no fractional digits.
        fn integral(value: *const Numeric) bool {
            if (value.special != .finite) return false;
            const view = numeric.View.of(value);
            return view.isZero() or view.trailingZeros() >= view.dscale;
        }

        /// numeric_power (power_var / power_var_int).
        pub fn power(base: *const Numeric, exponent_value: *const Numeric, control: Control) Error!Numeric {
            return powerIn(base, exponent_value, control, null);
        }

        pub fn powerIn(base: *const Numeric, exponent_value: *const Numeric, control: Control, region: numeric.Region) Error!Numeric {
            const one = N.fromInt(1);
            if (base.special != .finite or exponent_value.special != .finite) {
                if (base.special == .nan) return if (exponent_value.special == .finite and exponent_value.isZero()) one else numeric.nan();
                if (exponent_value.special == .nan) return if (base.special == .finite and numeric.compareValues(base, &one) == 0) one else numeric.nan();
                const s1 = signOf(base);
                const s2 = signOf(exponent_value);
                if (s1 == 0 and s2 < 0) return error.InvalidArgumentForPowerFunction;
                if (s1 < 0 and !integral(exponent_value) and exponent_value.special == .finite) return error.InvalidArgumentForPowerFunction;
                if (base.special == .finite and numeric.compareValues(base, &one) == 0) return one;
                if (s2 == 0) return one;
                if (s1 == 0 and s2 > 0) return .{};
                if (exponent_value.special != .finite) {
                    var greater = true;
                    if (base.special == .finite) {
                        const minus_one = N.fromInt(-1);
                        if (numeric.compareValues(base, &minus_one) == 0) return one;
                        const magnitude = N.absolute(base);
                        greater = numeric.compareValues(&magnitude, &one) > 0;
                    }
                    return if (greater == (s2 > 0)) .{ .special = .pinf } else .{};
                }
                if (base.special == .pinf) return if (s2 > 0) .{ .special = .pinf } else .{};
                // -Infinity ^ finite non-zero exponent.
                if (s2 < 0) return .{};
                const odd = integral(exponent_value) and oddIntegral(exponent_value);
                return .{ .special = if (odd) .ninf else .pinf };
            }
            if (base.isZero() and exponent_value.negative and !exponent_value.isZero()) return error.InvalidArgumentForPowerFunction;
            if (base.negative and !base.isZero() and !integral(exponent_value)) return error.InvalidArgumentForPowerFunction;
            if (integral(exponent_value)) {
                const whole = N.toInt(exponent_value, -2147483648, 2147483647) catch null;
                if (whole) |p| return powerInteger(base, p, exponent_value.dscale, control, region);
            }
            if (base.isZero()) return make(0, 16);
            // power_var: a negative base (the exponent is an integer here)
            // works on abs(base); an odd exponent makes the result negative.
            if (base.negative) {
                const magnitude = N.absolute(base);
                const result = try powerIn(&magnitude, exponent_value, control, region);
                return if (oddIntegral(exponent_value)) N.negate(result) else result;
            }
            // Non-integer exponent: exp(y ln|x|) with PostgreSQL's scales.
            if (!base.long and !exponent_value.long) {
                if (fallback(powerInline(base, exponent_value, control))) |result| return result;
            }
            return powerWide(base, exponent_value, control, region);
        }

        fn powerInline(base: *const Numeric, exponent_value: *const Numeric, control: Control) Error!Numeric {
            const ln_weight = try lnWeight(base);
            const first_scale: usize = @intCast(@max(8 - @as(i64, ln_weight), 0));
            const ln_low = try make(try lnAt(base, first_scale, control), first_scale);
            const product_low = try roundTo(try N.mul(&ln_low, exponent_value), first_scale);
            var val = toDouble(&product_low);
            if (@abs(val) > 2000 * 3.01) {
                if (val > 0) return error.NumericValueOutOfRange;
                return error.NumericCapacity;
            }
            val *= 0.434294481903252;
            var rscale: i64 = 16 - @as(i64, @intFromFloat(@trunc(val)));
            rscale = clampScale(@max(@max(rscale, base.dscale), exponent_value.dscale));
            if (rscale > numeric.max_scale) return error.NumericCapacity;
            const sig_digits: i64 = @max(rscale + @as(i64, @intFromFloat(@trunc(val))), 0);
            const local_signed: i64 = @max(sig_digits - ln_weight + 8, 0);
            const local_scale: usize = @intCast(local_signed);
            if (local_scale > max_working) return error.NumericCapacity;
            const ln_base = try make(try lnAt(base, local_scale, control), local_scale);
            const product = try roundTo(try N.mul(&ln_base, exponent_value), local_scale);
            return expAt(signed(&product), product.dscale, @intCast(rscale), control);
        }

        noinline fn powerWide(base: *const Numeric, exponent_value: *const Numeric, control: Control, region: numeric.Region) Error!Numeric {
            var stack: [wide_stack_bytes]u8 align(4) = undefined;
            var scratch = N.scratchFor(region, &stack);
            const ln_weight = try lnWeight(base);
            const first_scale: usize = @intCast(@max(8 - @as(i64, ln_weight), 0));
            const y = try N.load(exponent_value, &scratch, 0);
            var ln_low = try scratch.big(capacity(first_scale + wide_guard + 8));
            try lnAtWide(&ln_low, base, first_scale, &scratch, control);
            var product_low = try scratch.big(ln_low.len + y.len + 2);
            try W.mul(&product_low, &ln_low, &y);
            try W.scaleDownRound(&product_low, exponent_value.dscale);
            var val = bigToDouble(&product_low, first_scale);
            if (@abs(val) > 2000 * 3.01) {
                if (val > 0) return error.NumericValueOutOfRange;
                var zero = try scratch.big(1);
                return N.finish(&zero, @intCast(numeric.max_display_scale), region);
            }
            val *= 0.434294481903252;
            var rscale: i64 = 16 - @as(i64, @intFromFloat(@trunc(val)));
            rscale = clampScale(@max(@max(rscale, base.dscale), exponent_value.dscale));
            const sig_digits: i64 = @max(rscale + @as(i64, @intFromFloat(@trunc(val))), 0);
            const local_scale: usize = @intCast(@max(sig_digits - ln_weight + 8, 0));
            var ln_base = try scratch.big(capacity(local_scale + wide_guard + 8));
            try lnAtWide(&ln_base, base, local_scale, &scratch, control);
            var product = try scratch.big(ln_base.len + y.len + 2);
            try W.mul(&product, &ln_base, &y);
            try W.scaleDownRound(&product, exponent_value.dscale);
            return expAtWide(&product, local_scale, @intCast(rscale), &scratch, control, region);
        }

        fn oddIntegral(value: *const Numeric) bool {
            const view = numeric.View.of(value);
            return view.digit(view.dscale) % 2 == 1;
        }

        fn roundTo(value: Numeric, scale: usize) Error!Numeric {
            return N.round(&value, @intCast(scale));
        }

        /// power_var_int: result scale from the approximate decimal weight.
        fn powerInteger(base: *const Numeric, p: i64, exponent_scale: u16, control: Control, region: numeric.Region) Error!Numeric {
            var f: f64 = 0;
            if (!base.isZero()) {
                const magnitude = N.absolute(base);
                const groups = N.toBase10000(&magnitude);
                var leading: f64 = @floatFromInt(groups.digits[0]);
                var decimal: i64 = @as(i64, groups.weight) * 4;
                var index: usize = 1;
                while (index < groups.ndigits and index * 4 < 16) : (index += 1) {
                    leading = leading * 10000 + @as(f64, @floatFromInt(groups.digits[index]));
                    decimal -= 4;
                }
                f = @as(f64, @floatFromInt(p)) * (@log10(leading) + @as(f64, @floatFromInt(decimal)));
            }
            if (f > 4 * 32768) return error.NumericValueOutOfRange;
            if (f + 1 < -numeric.max_display_scale) {
                var stack: [64]u8 align(4) = undefined;
                var scratch = N.scratchFor(null, &stack);
                var zero = try scratch.big(1);
                return N.finish(&zero, @intCast(numeric.max_display_scale), region);
            }
            var rscale: i64 = 16 - @as(i64, @intFromFloat(@trunc(f)));
            rscale = clampScale(@max(@max(rscale, base.dscale), exponent_scale));
            const scale: usize = @intCast(rscale);
            if (!base.long and scale <= numeric.max_scale) {
                if (fallback(powerIntegerInline(base, p, f, scale, control))) |result| return result;
            }
            return powerIntegerWide(base, p, f, scale, control, region);
        }

        fn powerIntegerInline(base: *const Numeric, p: i64, f: f64, scale: usize, control: Control) Error!Numeric {
            if (p == 0) return make(try ten(scale), scale);
            if (base.isZero()) {
                if (p < 0) return error.DivisionByZero;
                return make(0, scale);
            }
            // Exact when the product fits; otherwise exp(p ln|x|).
            const raw: Big = @intCast(base.coef());
            const count: usize = @intCast(if (p < 0) -p else p);
            const coefficient_digits = numeric.digitCount(base.coef());
            const negative = base.negative and count % 2 == 1;
            if (coefficient_digits * count <= 140 and @as(usize, base.dscale) * count <= 280) {
                var product: Big = 1;
                for (0..count) |_| {
                    try tick(control);
                    product *= raw;
                }
                const product_scale: usize = @as(usize, base.dscale) * count;
                if (p > 0) {
                    const value = if (scale >= product_scale) product * try ten(scale - product_scale) else try roundDown(product, product_scale - scale);
                    return make(if (negative) -value else value, scale);
                }
                // 1 / x^|p| at `scale`, rounded: 10^(scale + product_scale) / product.
                const shift = scale + product_scale + 1;
                if (shift >= pow10_big.len or digitCount(product) + shift > 300) return error.NumericCapacity;
                const value = try roundDown(@divTrunc(try ten(shift), product), 1);
                return make(if (negative) -value else value, scale);
            }
            const magnitude = N.absolute(base);
            // ln|x| error is amplified by |p| (at most 10 digits).
            const w = scale + guard + 10 + @as(usize, @intCast(@max(@as(i64, @intFromFloat(@abs(f))), 0)));
            if (w > max_working) return error.NumericCapacity;
            const logarithm = try lnFixed(&magnitude, w, control);
            const result = try expAt(logarithm * p, w, scale, control);
            return if (negative) N.negate(result) else result;
        }

        /// Truncates `m` (value m 10^e) to `precision` significant digits.
        fn chop(m: *W.Big, e: *i64, precision: usize) void {
            const count = W.digitCount(m.mag());
            if (count <= precision) return;
            W.scaleDownTrunc(m, count - precision);
            e.* += @intCast(count - precision);
        }

        /// power_var_int at any size: binary powering in `precision`
        /// significant digits (exact whenever the exact power fits them).
        noinline fn powerIntegerWide(base: *const Numeric, p: i64, f: f64, scale: usize, control: Control, region: numeric.Region) Error!Numeric {
            var stack: [wide_stack_bytes]u8 align(4) = undefined;
            var scratch = N.scratchFor(region, &stack);
            if (p == 0) {
                var unit = try powerOfTen(&scratch, scale, 0);
                return N.finish(&unit, scale, region);
            }
            if (base.isZero()) {
                if (p < 0) return error.DivisionByZero;
                var zero = try scratch.big(1);
                return N.finish(&zero, scale, region);
            }
            const count: u64 = @intCast(if (p < 0) -p else p);
            const negative = base.negative and count % 2 == 1;
            const whole_digits: usize = @intCast(@max(@as(i64, @intFromFloat(@ceil(@abs(f)))), 0));
            const precision = scale + whole_digits + decimalDigits(count) + wide_guard;
            const room = W.limbsFor(2 * precision + 20);
            var square = try N.load(base, &scratch, room);
            square.neg = false;
            var square_e: i64 = -@as(i64, base.dscale);
            chop(&square, &square_e, precision);
            var result = try scratch.big(room);
            try result.setU64(1, false);
            var result_e: i64 = 0;
            var temp = try scratch.big(room);
            var rest = count;
            while (true) {
                try tick(control);
                if (rest & 1 == 1) {
                    try W.mul(&temp, &result, &square);
                    try result.set(&temp);
                    result_e += square_e;
                    chop(&result, &result_e, precision);
                }
                rest >>= 1;
                if (rest == 0) break;
                try W.mul(&temp, &square, &square);
                try square.set(&temp);
                square_e *= 2;
                chop(&square, &square_e, precision);
            }
            if (p < 0) {
                // 1 / (m 10^e) = (10^K / m) 10^(-K - e).
                const K = precision + W.digitCount(result.mag());
                var unit = try powerOfTen(&scratch, K, 0);
                try W.divTrunc(&temp, &unit, &result, &scratch);
                try result.set(&temp);
                result_e = -@as(i64, @intCast(K)) - result_e;
            }
            const shift = result_e + @as(i64, @intCast(scale));
            if (shift >= 0) {
                var out = try scratch.big(result.len + @as(usize, @intCast(shift)) / W.limb_digits + 3);
                try out.set(&result);
                try W.scaleUp(&out, @intCast(shift));
                out.neg = negative;
                return N.finish(&out, scale, region);
            }
            try W.scaleDownRound(&result, @intCast(-shift));
            result.neg = negative and result.len != 0;
            return N.finish(&result, scale, region);
        }

        /// sqrt_var: the square root rounded half up to `scale` decimals.
        pub fn sqrtAt(value: *const Numeric, scale: usize) Error!Numeric {
            return N.sqrtAtIn(value, scale, null);
        }

        /// numeric_div_trunc: the integer quotient toward zero (scale 0).
        pub fn divTrunc(a: *const Numeric, b: *const Numeric) Error!Numeric {
            return divTruncIn(a, b, null);
        }

        pub fn divTruncIn(a: *const Numeric, b: *const Numeric, region: numeric.Region) Error!Numeric {
            if (a.special == .nan or b.special == .nan) return numeric.nan();
            if (b.special == .finite and b.isZero()) return error.DivisionByZero;
            if (a.special != .finite) {
                if (b.special != .finite) return numeric.nan();
                const negative = (a.special == .ninf) != b.negative;
                return .{ .special = if (negative) .ninf else .pinf };
            }
            if (b.special != .finite) return .{};
            return N.quotientIn(a, b, 0, false, region);
        }

        fn gcdBig(a_in: Big, b_in: Big, control: Control) Error!Big {
            var a = if (a_in < 0) -a_in else a_in;
            var b = if (b_in < 0) -b_in else b_in;
            while (b != 0) {
                try tick(control);
                const t = @rem(a, b);
                a = b;
                b = t;
            }
            return a;
        }

        /// numeric gcd/lcm at the larger display scale; specials are NaN.
        pub fn gcdLcm(a: *const Numeric, b: *const Numeric, lcm: bool, control: Control) Error!Numeric {
            return gcdLcmIn(a, b, lcm, control, null);
        }

        pub fn gcdLcmIn(a: *const Numeric, b: *const Numeric, lcm: bool, control: Control, region: numeric.Region) Error!Numeric {
            if (a.special != .finite or b.special != .finite) return numeric.nan();
            if (!a.long and !b.long) {
                if (fallback(gcdLcmInline(a, b, lcm, control))) |result| return result;
            }
            return gcdLcmWide(a, b, lcm, control, region);
        }

        fn gcdLcmInline(a: *const Numeric, b: *const Numeric, lcm: bool, control: Control) Error!Numeric {
            const scale: usize = @max(a.dscale, b.dscale);
            const left = try fixed(a, scale);
            const right = try fixed(b, scale);
            const divisor = try gcdBig(left, right, control);
            if (!lcm) return make(divisor, scale);
            if (left == 0 or right == 0) return make(0, scale);
            const magnitude = if (left < 0) -left else left;
            const other = if (right < 0) -right else right;
            if (digitCount(magnitude) + digitCount(other) > 300) return error.NumericCapacity;
            return make(@divTrunc(magnitude, divisor) * other, scale);
        }

        noinline fn gcdLcmWide(a: *const Numeric, b: *const Numeric, lcm: bool, control: Control, region: numeric.Region) Error!Numeric {
            var stack: [wide_stack_bytes]u8 align(4) = undefined;
            var scratch = N.scratchFor(region, &stack);
            const scale: usize = @max(a.dscale, b.dscale);
            var x = try N.loadScaled(a, &scratch, scale, 0);
            var y = try N.loadScaled(b, &scratch, scale, 0);
            x.neg = false;
            y.neg = false;
            const room = @max(x.len, y.len) + 2;
            var g = try scratch.big(room);
            var h = try scratch.big(room);
            var t = try scratch.big(room);
            try g.set(&x);
            try h.set(&y);
            while (!h.isZero()) {
                try tick(control);
                try W.divMod(null, &t, &g, &h, &scratch);
                try g.set(&h);
                try h.set(&t);
            }
            if (!lcm) return N.finish(&g, scale, region);
            if (x.isZero() or y.isZero()) {
                var zero = try scratch.big(1);
                return N.finish(&zero, scale, region);
            }
            var q = try scratch.big(x.len + 1);
            try W.divTrunc(&q, &x, &g, &scratch);
            var out = try scratch.big(q.len + y.len + 1);
            try W.mul(&out, &q, &y);
            return N.finish(&out, scale, region);
        }

        /// min_scale: the fewest decimals that represent the value exactly.
        pub fn minScale(value: *const Numeric) ?i64 {
            if (value.special != .finite) return null;
            const view = numeric.View.of(value);
            if (view.isZero()) return 0;
            return @intCast(view.dscale - @min(view.trailingZeros(), view.dscale));
        }

        pub fn trimScale(value: *const Numeric) Numeric {
            return trimScaleIn(value, null) catch value.*;
        }

        pub fn trimScaleIn(value: *const Numeric, region: numeric.Region) Error!Numeric {
            if (value.special != .finite) return value.*;
            const scale = minScale(value).?;
            return N.truncIn(value, @intCast(scale), region);
        }
    };
}

/// Correctly rounded double precision exp, ln, log10 and pow (B11).
///
/// Library implementations differ in their last bit; PostgreSQL calls the
/// platform's libm, whose exp/log/pow are correctly rounded for practically
/// all inputs. These evaluate the exact binary input in 40-digit fixed point
/// and round once to the nearest double through the shortest-text parser, so
/// a result differs from the exact value's rounding only when that value is
/// within about 10^-35 relative of a rounding boundary. Overflow and
/// underflow are 22003 (float_text.parse), as check_float8_val reports.
pub const Doubles = struct {
    const w: usize = 40;

    const Parts = struct { mantissa: u64, exponent: i32 };

    /// x = mantissa * 2^exponent for finite x > 0.
    fn decompose(x: f64) Parts {
        const bits: u64 = @bitCast(x);
        const biased: i32 = @intCast((bits >> 52) & 0x7ff);
        const fraction = bits & 0xfffffffffffff;
        if (biased == 0) return .{ .mantissa = fraction, .exponent = -1074 };
        return .{ .mantissa = fraction | (@as(u64, 1) << 52), .exponent = biased - 1075 };
    }

    /// round(x * 10^w) for finite |x| < 2^20.
    fn fixedOf(x: f64) Big {
        const parts = decompose(@abs(x));
        var value: Big = @as(Big, parts.mantissa) * pow10_big[w];
        if (parts.exponent >= 0) {
            value <<= @intCast(parts.exponent);
        } else {
            if (-parts.exponent >= 1000) return 0;
            const shift: u10 = @intCast(-parts.exponent);
            value = (value + (@as(Big, 1) << (shift - 1))) >> shift;
        }
        return if (x < 0) -value else value;
    }

    /// The double nearest to `value` * 10^(exponent - w).
    fn nearest(value: Big, exponent: i64) Error!f64 {
        if (value == 0) return 0;
        var buffer: [96]u8 = undefined;
        var digits: [320]u8 = undefined;
        var magnitude = if (value < 0) -value else value;
        var count: usize = 0;
        while (magnitude != 0) : (count += 1) {
            digits[count] = @intCast('0' + @as(u8, @intCast(@rem(magnitude, 10))));
            magnitude = @divTrunc(magnitude, 10);
        }
        // Keep 45 significant digits; the rest only affect far-below ties.
        const keep = @min(count, 45);
        var at: usize = 0;
        if (value < 0) {
            buffer[0] = '-';
            at = 1;
        }
        for (0..keep) |index| {
            buffer[at] = digits[count - 1 - index];
            at += 1;
        }
        const scaled: i64 = exponent - @as(i64, w) + @as(i64, @intCast(count - keep));
        buffer[at] = 'e';
        at += 1;
        if (scaled < 0) {
            buffer[at] = '-';
            at += 1;
        }
        var power: u64 = @abs(scaled);
        var reversed: [20]u8 = undefined;
        var length: usize = 0;
        while (true) : (length += 1) {
            reversed[length] = @intCast('0' + power % 10);
            power /= 10;
            if (power == 0) break;
        }
        for (0..length + 1) |index| {
            buffer[at] = reversed[length - index];
            at += 1;
        }
        return float_text.parse(f64, buffer[0..at]);
    }

    fn lnTen(precision: usize) Error!Big {
        return Math(76).lnMantissa(10 * try ten(precision), precision, null);
    }

    /// e^(z / 10^w) for a fixed-point exponent with |z| <= 760 * 10^w.
    fn expFixed(z: Big) Error!f64 {
        const whole: f64 = @floatFromInt(@as(i64, @intCast(@divTrunc(z, pow10_big[w]))));
        const k: i64 = @intFromFloat(@round(whole / 2.302585092994046));
        const precise = w + 4;
        const ln10 = try lnTen(precise);
        const r = @divTrunc(z * 10000 - @as(Big, k) * ln10, 10000);
        const mantissa = try Math(76).expSmall(r, w, null);
        return nearest(mantissa, k);
    }

    pub fn exp(x: f64) Error!f64 {
        if (x > 710) return error.NumericValueOutOfRange;
        if (x < -746) return error.NumericValueOutOfRange;
        return expFixed(fixedOf(x));
    }

    /// ln(x) * 10^w for finite x > 0: ln(mantissa) + exponent ln 2.
    fn lnFixed(x: f64) Error!Big {
        const parts = decompose(x);
        const value: Numeric = .{ .limbs = .{ parts.mantissa, 0, 0, 0 } };
        const M = Math(76);
        var result = try M.lnFixed(&value, w, null);
        if (parts.exponent != 0) result += @as(Big, parts.exponent) * try M.lnMantissa(2 * pow10_big[w], w, null);
        return result;
    }

    pub fn ln(x: f64) Error!f64 {
        // log(1) is exactly zero (the fixed-point difference is not).
        if (x == 1) return 0;
        return nearest(try lnFixed(x), 0);
    }

    pub fn log10(x: f64) Error!f64 {
        if (x == 1) return 0;
        const numerator = try lnFixed(x);
        return nearest(@divTrunc(numerator * pow10_big[w], try lnTen(w)), 0);
    }

    /// |x|^y for finite x != 0 and finite y; `negative` flips the sign.
    pub fn pow(x: f64, y: f64, negative: bool) Error!f64 {
        const magnitude = @abs(x);
        if (magnitude == 1 or y == 0) return if (negative) -1.0 else 1.0;
        const approx = y * @log(magnitude);
        if (approx > 710) return error.NumericValueOutOfRange;
        if (approx < -746) return error.NumericValueOutOfRange;
        const logarithm = try lnFixed(magnitude);
        const parts = decompose(@abs(y));
        var z: Big = logarithm * @as(Big, parts.mantissa);
        if (parts.exponent >= 0) {
            z <<= @intCast(parts.exponent);
        } else if (-parts.exponent >= 1000) {
            z = 0;
        } else {
            const shift: u10 = @intCast(-parts.exponent);
            z >>= shift;
        }
        if (y < 0) z = -z;
        const result = try expFixed(z);
        return if (negative) -result else result;
    }
};
