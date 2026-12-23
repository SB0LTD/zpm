//! The special functions of float.c (Layer 0): erf, erfc, gamma (tgamma)
//! and lgamma. They are computed in binary128 with series and continued
//! fractions whose error is far below a double's last bit, then rounded
//! once to double, so the printed digits are those of a correctly rounded
//! libm. Only + - * / are used (no libm): exp and ln are range-reduced
//! Taylor and atanh series here.
const std = @import("std");

const Q = f128;
const ln2: Q = 0.693147180559945309417232121458176568;
const pi: Q = 3.14159265358979323846264338327950288;
const sqrt_pi: Q = 1.77245385090551602729816748334114518;
const half_ln_two_pi: Q = 0.918938533204672741780329736405617640;

/// e^x in binary128 (x finite, |x| < 11000).
fn expQ(x: Q) Q {
    const k: Q = @round(x / ln2);
    const r = x - k * ln2;
    var term: Q = 1;
    var sum: Q = 1;
    var n: Q = 1;
    while (n < 60) : (n += 1) {
        term = term * r / n;
        sum += term;
        if (@abs(term) < 1e-40) break;
    }
    return std.math.ldexp(sum, @as(i32, @intFromFloat(k)));
}

/// ln(x) in binary128 (x > 0, finite).
fn lnQ(x: Q) Q {
    const parts = std.math.frexp(x);
    var m = parts.significand;
    var e: i32 = parts.exponent;
    // m in [0.5, 1): move to [sqrt(1/2), sqrt(2)).
    if (m < 0.70710678118654752440084436210484903) {
        m *= 2;
        e -= 1;
    }
    const z = (m - 1) / (m + 1);
    const z2 = z * z;
    var power = z;
    var sum: Q = 0;
    var k: Q = 1;
    while (k < 200) : (k += 2) {
        const term = power / k;
        sum += term;
        if (@abs(term) < 1e-40) break;
        power *= z2;
    }
    return 2 * sum + @as(Q, @floatFromInt(e)) * ln2;
}

/// sin(pi * x) in binary128 (x finite).
fn sinPiQ(x: Q) Q {
    // Reduce to [0, 2), then to [0, 1/2] with the sign.
    var f = x - 2 * @floor(x / 2);
    var sign: Q = 1;
    if (f >= 1) {
        f -= 1;
        sign = -1;
    }
    if (f > 0.5) f = 1 - f;
    const t = pi * f;
    const t2 = t * t;
    var term = t;
    var sum = t;
    var n: Q = 1;
    while (n < 80) : (n += 2) {
        term = -term * t2 / ((n + 1) * (n + 2));
        sum += term;
        if (@abs(term) < 1e-40) break;
    }
    return sign * sum;
}

const bernoulli = [_]Q{
    1.0 / 6.0,           -1.0 / 30.0,         1.0 / 42.0,          -1.0 / 30.0,
    5.0 / 66.0,          -691.0 / 2730.0,     7.0 / 6.0,           -3617.0 / 510.0,
    43867.0 / 798.0,     -174611.0 / 330.0,   854513.0 / 138.0,    -236364091.0 / 2730.0,
    8553103.0 / 6.0,     -23749461029.0 / 870.0, 8615841276005.0 / 14322.0,
};

/// ln(Gamma(x)) for x > 0 in binary128: Stirling's series after shifting
/// x to at least 40.
fn lgammaPositive(x: Q) Q {
    var z = x;
    var log_product: Q = 0;
    var product: Q = 1;
    while (z < 40) : (z += 1) {
        product *= z;
        // Keep the product in range: fold it into the logarithm.
        if (product > 1e300 or product < 1e-300) {
            log_product += lnQ(product);
            product = 1;
        }
    }
    log_product += lnQ(product);
    var series: Q = (z - 0.5) * lnQ(z) - z + half_ln_two_pi;
    const z2 = z * z;
    var power = z;
    for (bernoulli, 0..) |b, index| {
        const k: Q = @floatFromInt(index + 1);
        series += b / (2 * k * (2 * k - 1) * power);
        power *= z2;
    }
    return series - log_product;
}

pub const RangeError = enum { none, overflow, underflow };

pub const Result = struct { value: f64, failure: RangeError = .none };

/// tgamma with PostgreSQL's dgamma errors: a pole or a result beyond
/// double is overflow, a result that rounds to zero underflow.
pub fn gamma(x: f64) Result {
    if (x != x) return .{ .value = x };
    if (std.math.isInf(x)) {
        if (x < 0) return .{ .value = x, .failure = .overflow };
        return .{ .value = x };
    }
    if (x == 0) return .{ .value = x, .failure = .overflow };
    if (x < 0 and @floor(x) == x) return .{ .value = x, .failure = .overflow };
    const q: Q = x;
    var magnitude: Q = undefined;
    var negative = false;
    if (q > 0) {
        const l = lgammaPositive(q);
        if (l > 11000) return .{ .value = std.math.inf(f64), .failure = .overflow };
        magnitude = expQ(l);
    } else {
        // Reflection: Gamma(x) = pi / (sin(pi x) Gamma(1 - x)).
        const s = sinPiQ(q);
        const l = lnQ(pi) - lnQ(@abs(s)) - lgammaPositive(1 - q);
        negative = s < 0;
        if (l < -11000) return .{ .value = 0, .failure = .underflow };
        if (l > 11000) return .{ .value = std.math.inf(f64), .failure = .overflow };
        magnitude = expQ(l);
    }
    const value: f64 = @floatCast(if (negative) -magnitude else magnitude);
    if (std.math.isInf(value)) return .{ .value = value, .failure = .overflow };
    if (value == 0) return .{ .value = value, .failure = .underflow };
    return .{ .value = value };
}

/// lgamma with PostgreSQL's dlgamma errors: a pole (zero, a negative
/// integer) or an infinite result of a finite input is overflow.
pub fn lgamma(x: f64) Result {
    if (x != x) return .{ .value = x };
    if (std.math.isInf(x)) return .{ .value = std.math.inf(f64) };
    if (x <= 0 and @floor(x) == x) return .{ .value = std.math.inf(f64), .failure = .overflow };
    const q: Q = x;
    const l: Q = if (q > 0) lgammaPositive(q) else lnQ(pi) - lnQ(@abs(sinPiQ(q))) - lgammaPositive(1 - q);
    const value: f64 = @floatCast(l);
    if (std.math.isInf(value)) return .{ .value = value, .failure = .overflow };
    return .{ .value = value };
}

/// erf(x) for x >= 0 by the all-positive series
/// erf(x) = 2/sqrt(pi) e^(-x^2) sum 2^n x^(2n+1) / (1 3 5 ... (2n+1)).
fn erfSeries(x: Q) Q {
    const x2 = x * x;
    var term = x;
    var sum = x;
    var n: Q = 0;
    while (n < 400) : (n += 1) {
        term = term * 2 * x2 / (2 * n + 3);
        sum += term;
        if (term < sum * 1e-38) break;
    }
    return 2 / sqrt_pi * expQ(-x2) * sum;
}

/// erfc(x) for x >= 3 by its continued fraction.
fn erfcFraction(x: Q) Q {
    var t: Q = x;
    var k: Q = 600;
    while (k >= 1) : (k -= 1) t = x + (k / 2) / t;
    return expQ(-x * x) / (sqrt_pi * t);
}

pub fn erf(x: f64) f64 {
    if (x != x) return x;
    if (std.math.isInf(x)) return if (x > 0) 1 else -1;
    const q: Q = @abs(@as(Q, x));
    if (q == 0) return x;
    const value: Q = if (q < 3) erfSeries(q) else if (q > 27) 1 else 1 - erfcFraction(q);
    const out: f64 = @floatCast(value);
    return if (x < 0) -out else out;
}

pub fn erfc(x: f64) f64 {
    if (x != x) return x;
    if (std.math.isInf(x)) return if (x > 0) 0 else 2;
    const q: Q = x;
    const magnitude = @abs(q);
    const upper: Q = if (magnitude < 3) 1 - erfSeries(magnitude) else if (magnitude > 107) 0 else erfcFraction(magnitude);
    return @floatCast(if (q < 0) 2 - upper else upper);
}
