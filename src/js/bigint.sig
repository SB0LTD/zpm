//! Whole numbers of any size: a sign and 32-bit digits, the lowest first.
const std = @import("std");
const val = @import("value.sig");
const strings = @import("strings.sig");
const vm_mod = @import("vm.sig");
const Op = @import("compiler.sig").Op;
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const BigInt = val.BigInt;

fn new(vm: *Vm, n: usize) Error!*BigInt {
    if (n > 1 << 20) return vm.throw(.RangeError, "Maximum BigInt size exceeded", .{});
    const b: *BigInt = @ptrCast(@alignCast(try vm.alloc(.bigint, 8 + 4 * n)));
    b.len = @intCast(n);
    return b;
}
fn trimmed(b: *BigInt) *BigInt {
    const d = b.digits();
    var n = d.len;
    while (n > 0 and d[n - 1] == 0) n -= 1;
    b.len = @intCast(n);
    if (n == 0) b.neg = 0;
    return b;
}
pub fn fromInt(vm: *Vm, x: anytype) Error!Value {
    const wide: i128 = x;
    var m: u128 = @abs(wide);
    const b = try new(vm, 4);
    b.neg = @intFromBool(wide < 0);
    for (b.digits()) |*d| {
        d.* = @truncate(m);
        m >>= 32;
    }
    return Value.big(trimmed(b));
}
pub fn fromF64(vm: *Vm, x: f64) Error!Value {
    if (x != @trunc(x) or std.math.isInf(x)) {
        var buf: [32]u8 = undefined;
        return vm.throw(.RangeError, "The number {s} cannot be converted to a BigInt because it is not an integer", .{strings.numberText(x, &buf)});
    }
    if (@abs(x) < 1e30) return fromInt(vm, @as(i128, @intFromFloat(x)));
    const bits: u64 = @bitCast(x);
    const exp: u32 = @intCast(((bits >> 52) & 0x7FF) - 1075);
    const m = try fromInt(vm, @as(i128, (bits & 0xF_FFFF_FFFF_FFFF) | (1 << 52)));
    const r = (try shift(vm, m.asBig(), exp)).asBig();
    r.neg = @intFromBool(x < 0);
    return Value.big(r);
}
pub fn toF64(b: *BigInt) f64 {
    const d = b.digits();
    if (d.len > 33) return if (b.neg == 1) -std.math.inf(f64) else std.math.inf(f64);
    // The top 128 bits; the rest only says whether there is more.
    const from_ = if (d.len > 4) d.len - 4 else 0;
    var m: u128 = 0;
    var i = d.len;
    while (i > from_) {
        i -= 1;
        m = (m << 32) | d[i];
    }
    for (d[0..from_]) |x| if (x != 0) {
        m |= 1;
    };
    const f = std.math.ldexp(@as(f64, @floatFromInt(m)), @intCast(from_ * 32));
    return if (b.neg == 1) -f else f;
}
/// BigInt(v), and what array elements of big integers do.
pub fn from(vm: *Vm, v0: Value) Error!Value {
    const v = try vm.toPrimitive(v0, .number);
    if (v.isBig()) return v;
    if (v.isBool()) return fromInt(vm, @as(i32, @intFromBool(v.truthy())));
    if (v.isString()) return try parse(vm, (try vm.text(v)).chars()) orelse vm.throw(.SyntaxError, "Cannot convert the text to a BigInt", .{});
    var b: [60]u8 = undefined;
    return vm.throw(.TypeError, "Cannot convert {s} to a BigInt", .{try vm.utf8(v, &b)});
}
pub fn toU64(vm: *Vm, v: Value) Error!u64 {
    const p = if (v.isBig()) v else if (v.isNumber()) return vm.throw(.TypeError, "Cannot convert a number to a BigInt", .{}) else try from(vm, v);
    const d = p.asBig().digits();
    var r: u64 = if (d.len > 0) d[0] else 0;
    if (d.len > 1) r |= @as(u64, d[1]) << 32;
    return if (p.asBig().neg == 1) 0 -% r else r;
}

pub fn parse(vm: *Vm, c0: val.Chars) Error!?Value {
    const c = strings.trim(c0, true, true);
    var i: usize = 0;
    var neg = false;
    var base: u32 = 10;
    if (c.len() == 0) return try fromInt(vm, 0);
    if (c.len() > 2 and c.at(0) == '0') {
        base = switch (c.at(1)) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 10,
        };
        if (base != 10) i = 2;
    } else if (c.len() > 1 and (c.at(0) == '-' or c.at(0) == '+')) {
        neg = c.at(0) == '-';
        i = 1;
    }
    const b = try new(vm, (c.len() - i) / 8 + 2);
    const room = b.digits();
    var n: usize = 0;
    while (i < c.len()) : (i += 1) {
        const u = c.at(i);
        const d: u32 = switch (u) {
            '0'...'9' => u - '0',
            'a'...'z' => u - 'a' + 10,
            'A'...'Z' => u - 'A' + 10,
            else => return null,
        };
        if (d >= base) return null;
        var carry: u64 = d;
        for (room[0..n]) |*x| {
            carry += @as(u64, x.*) * base;
            x.* = @truncate(carry);
            carry >>= 32;
        }
        if (carry > 0) {
            room[n] = @intCast(carry);
            n += 1;
        }
    }
    b.neg = @intFromBool(neg);
    return Value.big(trimmed(b));
}

pub fn toString(vm: *Vm, b: *BigInt, base: u32) Error!*val.String {
    if (b.len == 0) return strings.latin(vm, "0");
    const work = try new(vm, b.len);
    @memcpy(work.digits(), b.digits());
    // As many digits at once as fit in 32 bits.
    var chunk: u32 = base;
    var per: usize = 1;
    while (@as(u64, chunk) * base < 1 << 32) : (per += 1) chunk *= base;
    const max = b.len * 32 / std.math.log2_int(u32, base) + 40;
    const out = try strings.alloc8(vm, max);
    const t = strings.bytes(out);
    var at = max;
    var d = work.digits();
    while (d.len > 0) {
        var rem: u64 = 0;
        var i = d.len;
        while (i > 0) {
            i -= 1;
            const x = (rem << 32) | d[i];
            d[i] = @intCast(x / chunk);
            rem = x % chunk;
        }
        while (d.len > 0 and d[d.len - 1] == 0) d = d[0 .. d.len - 1];
        for (0..per) |_| {
            at -= 1;
            t[at] = "0123456789abcdefghijklmnopqrstuvwxyz"[@intCast(rem % base)];
            rem /= base;
            if (d.len == 0 and rem == 0) break;
        }
    }
    if (b.neg == 1) {
        at -= 1;
        t[at] = '-';
    }
    return strings.latin(vm, t[at..]);
}

pub fn negate(vm: *Vm, b: *BigInt) Error!Value {
    const r = try new(vm, b.len);
    @memcpy(r.digits(), b.digits());
    r.neg = if (b.len == 0) 0 else 1 - b.neg;
    return Value.big(r);
}
pub fn not(vm: *Vm, b: *BigInt) Error!Value {
    // ~x = -x - 1
    return binary(vm, .sub, (try negate(vm, b)).asBig(), (try fromInt(vm, 1)).asBig());
}
fn orderAbs(a: []const u32, b: []const u32) std.math.Order {
    if (a.len != b.len) return std.math.order(a.len, b.len);
    var i = a.len;
    while (i > 0) {
        i -= 1;
        if (a[i] != b[i]) return std.math.order(a[i], b[i]);
    }
    return .eq;
}
fn order(a: *BigInt, b: *BigInt) std.math.Order {
    if (a.neg != b.neg) return if (a.neg == 1) .lt else .gt;
    const o = orderAbs(a.digits(), b.digits());
    return if (a.neg == 1) o.invert() else o;
}
/// Of two values of which one is big; null: they have no order.
pub fn compare(vm: *Vm, a: Value, b: Value) Error!?std.math.Order {
    if (a.isBig() and b.isBig()) return order(a.asBig(), b.asBig());
    if (!a.isBig()) return if (try compare(vm, b, a)) |o| o.invert() else null;
    if (b.isString()) return if (try parse(vm, (try vm.text(b)).chars())) |x| order(a.asBig(), x.asBig()) else null;
    const y = try vm.toNumber(b);
    if (y != y) return null;
    if (std.math.isInf(y)) return if (y > 0) .lt else .gt;
    const whole = (try fromF64(vm, @floor(y))).asBig();
    const o = order(a.asBig(), whole);
    return if (o == .eq and y != @floor(y)) .lt else o;
}

fn addAbs(vm: *Vm, a: []const u32, b: []const u32) Error!*BigInt {
    if (a.len < b.len) return addAbs(vm, b, a);
    const r = try new(vm, a.len + 1);
    var carry: u64 = 0;
    for (r.digits(), 0..) |*d, i| {
        if (i < a.len) carry += a[i];
        if (i < b.len) carry += b[i];
        d.* = @truncate(carry);
        carry >>= 32;
    }
    return trimmed(r);
}
/// a >= b
fn subAbs(vm: *Vm, a: []const u32, b: []const u32) Error!*BigInt {
    const r = try new(vm, a.len);
    var borrow: i64 = 0;
    for (r.digits(), 0..) |*d, i| {
        const x = @as(i64, a[i]) - (if (i < b.len) b[i] else 0) + borrow;
        d.* = @truncate(@as(u64, @bitCast(x)));
        borrow = x >> 32;
    }
    return trimmed(r);
}
fn sum(vm: *Vm, a: *BigInt, b: *BigInt, b_neg: u8) Error!*BigInt {
    var r: *BigInt = undefined;
    if (a.neg == b_neg) {
        r = try addAbs(vm, a.digits(), b.digits());
        r.neg = a.neg;
    } else if (orderAbs(a.digits(), b.digits()) != .lt) {
        r = try subAbs(vm, a.digits(), b.digits());
        r.neg = a.neg;
    } else {
        r = try subAbs(vm, b.digits(), a.digits());
        r.neg = b_neg;
    }
    return trimmed(r);
}
fn mul(vm: *Vm, a: *BigInt, b: *BigInt) Error!*BigInt {
    const r = try new(vm, a.len + b.len);
    const d = r.digits();
    for (a.digits(), 0..) |x, i| {
        var carry: u64 = 0;
        for (b.digits(), 0..) |y, k| {
            carry += @as(u64, x) * y + d[i + k];
            d[i + k] = @truncate(carry);
            carry >>= 32;
        }
        d[i + b.len] = @truncate(carry);
    }
    r.neg = a.neg ^ b.neg;
    return trimmed(r);
}
const Division = struct { q: *BigInt, r: *BigInt };
/// Long division (Knuth's algorithm D).
fn divide(vm: *Vm, a: *BigInt, b: *BigInt) Error!Division {
    if (b.len == 0) return vm.throw(.RangeError, "Division by zero", .{});
    const v0 = b.digits();
    if (orderAbs(a.digits(), v0) == .lt) return .{ .q = try new(vm, 0), .r = a };
    const s: u5 = @intCast(@clz(v0[v0.len - 1]));
    const q = try new(vm, a.len - b.len + 1);
    const r = try new(vm, a.len + 1);
    const u = r.digits();
    const vb = try new(vm, b.len);
    const v = vb.digits();
    shl(u, a.digits(), s);
    shl(v, v0, s);
    const n = v.len;
    var k = q.len;
    while (k > 0) {
        k -= 1;
        const top = (@as(u64, u[k + n]) << 32) | u[k + n - 1];
        var g = top / v[n - 1];
        var rest = top % v[n - 1];
        while (g > 0xFFFF_FFFF or (n > 1 and g * v[n - 2] > ((rest << 32) | u[k + n - 2]))) {
            g -= 1;
            rest += v[n - 1];
            if (rest > 0xFFFF_FFFF) break;
        }
        var borrow: i64 = 0;
        var carry: u64 = 0;
        for (v, 0..) |y, i| {
            carry += g * y;
            const x = @as(i64, u[k + i]) - @as(i64, @intCast(carry & 0xFFFF_FFFF)) + borrow;
            u[k + i] = @truncate(@as(u64, @bitCast(x)));
            borrow = x >> 32;
            carry >>= 32;
        }
        const x = @as(i64, u[k + n]) - @as(i64, @intCast(carry)) + borrow;
        u[k + n] = @truncate(@as(u64, @bitCast(x)));
        if (x < 0) {
            g -= 1;
            var c: u64 = 0;
            for (v, 0..) |y, i| {
                c += @as(u64, u[k + i]) + y;
                u[k + i] = @truncate(c);
                c >>= 32;
            }
            u[k + n] +%= @truncate(c);
        }
        q.digits()[k] = @truncate(g);
    }
    if (s > 0) for (0..u.len) |i| {
        u[i] = (u[i] >> s) | (if (i + 1 < u.len) u[i + 1] << @intCast(32 - @as(u6, s)) else 0);
    };
    q.neg = a.neg ^ b.neg;
    r.neg = a.neg;
    return .{ .q = trimmed(q), .r = trimmed(r) };
}
fn shl(out: []u32, in: []const u32, s: u5) void {
    var carry: u32 = 0;
    for (out, 0..) |*o, i| {
        const x = if (i < in.len) in[i] else 0;
        o.* = (x << s) | carry;
        carry = if (s == 0) 0 else x >> @intCast(32 - @as(u6, s));
    }
}
/// By n bits to the left; to the right when n is below 0, rounding down.
fn shift(vm: *Vm, a: *BigInt, n: i64) Error!Value {
    if (a.len == 0 or n == 0) return Value.big(a);
    const m: u64 = @abs(n);
    const words: usize = @intCast(@min(m / 32, 1 << 21));
    const s: u5 = @intCast(m % 32);
    if (n > 0) {
        const r = try new(vm, a.len + words + 1);
        shl(r.digits()[words..], a.digits(), s);
        r.neg = a.neg;
        return Value.big(trimmed(r));
    }
    if (words >= a.len) return fromInt(vm, -@as(i32, a.neg));
    const d = a.digits();
    const r = try new(vm, a.len - words);
    var lost = false;
    for (d[0..words]) |x| lost = lost or x != 0;
    if (s > 0 and d[words] << @intCast(32 - @as(u6, s)) != 0) lost = true;
    for (r.digits(), words..) |*o, i| {
        o.* = (d[i] >> s) | (if (s > 0 and i + 1 < d.len) d[i + 1] << @intCast(32 - @as(u6, s)) else 0);
    }
    r.neg = a.neg;
    const t = trimmed(r);
    if (a.neg == 1 and lost) return Value.big(try sum(vm, t, (try fromInt(vm, 1)).asBig(), 1));
    return Value.big(t);
}
fn small(b: *BigInt) ?i64 {
    if (b.len > 1) return null;
    const x: i64 = if (b.len == 0) 0 else b.digits()[0];
    return if (b.neg == 1) -x else x;
}
/// Digits as two's complement.
fn complement(b: *BigInt, out: []u32) void {
    @memset(out, 0);
    @memcpy(out[0..b.len], b.digits());
    if (b.neg == 0) return;
    flip(out);
}
fn flip(out: []u32) void {
    var carry: u64 = 1;
    for (out) |*d| {
        carry += ~d.*;
        d.* = @truncate(carry);
        carry >>= 32;
    }
}

pub fn binary(vm: *Vm, op: Op, a: *BigInt, b: *BigInt) Error!Value {
    switch (op) {
        .add => return Value.big(try sum(vm, a, b, b.neg)),
        .sub => return Value.big(try sum(vm, a, b, if (b.len == 0) 0 else 1 - b.neg)),
        .mul => return Value.big(try mul(vm, a, b)),
        .div => return Value.big((try divide(vm, a, b)).q),
        .mod => return Value.big((try divide(vm, a, b)).r),
        .pow => {
            if (b.neg == 1) return vm.throw(.RangeError, "Exponent must be non-negative", .{});
            if (a.len == 0 and b.len > 0) return Value.big(a);
            if (a.len == 1 and a.digits()[0] == 1) return fromInt(vm, @as(i32, if (a.neg == 1 and b.len > 0 and b.digits()[0] & 1 == 1) -1 else 1));
            var e = small(b) orelse return vm.throw(.RangeError, "Maximum BigInt size exceeded", .{});
            var r = (try fromInt(vm, 1)).asBig();
            var x = a;
            while (e > 0) {
                if (e & 1 == 1) r = try mul(vm, r, x);
                e >>= 1;
                if (e > 0) x = try mul(vm, x, x);
            }
            return Value.big(r);
        },
        .shl, .shr => {
            const n = small(b) orelse {
                if ((b.neg == 1) == (op == .shl)) return fromInt(vm, -@as(i32, a.neg));
                return vm.throw(.RangeError, "Maximum BigInt size exceeded", .{});
            };
            return shift(vm, a, if (op == .shl) n else -n);
        },
        .band, .bor, .bxor => {
            const n = @max(a.len, b.len) + 1;
            const x = try new(vm, n);
            const y = try new(vm, n);
            complement(a, x.digits());
            complement(b, y.digits());
            for (x.digits(), y.digits()) |*p, q| p.* = switch (op) {
                .band => p.* & q,
                .bor => p.* | q,
                else => p.* ^ q,
            };
            if (x.digits()[n - 1] >> 31 == 1) {
                flip(x.digits());
                x.neg = 1;
            }
            return Value.big(trimmed(x));
        },
        else => return vm.throw(.TypeError, "BigInts have no unsigned right shift, use >> instead", .{}),
    }
}

/// BigInt.asIntN and asUintN.
pub fn wrap(vm: *Vm, bits: u32, b: *BigInt, signed: bool) Error!Value {
    if (bits == 0) return fromInt(vm, 0);
    const n = @max(b.len, (bits + 31) / 32) + 1;
    const x = try new(vm, n);
    const d = x.digits();
    complement(b, d);
    const w = bits / 32;
    const s: u5 = @intCast(bits % 32);
    const neg = signed and (d[(bits - 1) / 32] >> @intCast((bits - 1) % 32)) & 1 == 1;
    d[w] &= (@as(u32, 1) << s) - 1;
    for (d[w + 1 ..]) |*o| o.* = 0;
    if (neg) {
        d[w] |= ~((@as(u32, 1) << s) - 1);
        for (d[w + 1 ..]) |*o| o.* = 0xFFFF_FFFF;
        flip(d);
        x.neg = 1;
    }
    return Value.big(trimmed(x));
}
