//! Making, joining and reading strings and property keys.
const std = @import("std");
const val = @import("value.sig");
const heap = @import("heap.sig");
const Vm = @import("vm.sig").Vm;
const Error = @import("vm.sig").Error;
const Value = val.Value;
const String = val.String;
const Chars = val.Chars;

pub const max_len = 0x1FFF_FFFF;

fn alloc(vm: *Vm, len: usize, wide_: bool) Error!*String {
    if (len > max_len) return vm.throw(.RangeError, "Invalid string length", .{});
    const size = @max(32, String.head + if (wide_) len * 2 else len);
    const s: *String = @ptrCast(try vm.alloc(.string, size));
    s.len = @intCast(len);
    s.flags = .{ .wide = wide_ };
    return s;
}
/// A string of `len` bytes to fill in.
pub fn alloc8(vm: *Vm, len: usize) Error!*String {
    return alloc(vm, len, false);
}
pub fn alloc16(vm: *Vm, len: usize) Error!*String {
    return alloc(vm, len, true);
}
pub fn bytes(s: *String) []u8 {
    return s.data()[0..s.len];
}
pub fn units(s: *String) []u16 {
    return @as([*]u16, @ptrCast(@alignCast(s.data())))[0..s.len];
}

pub fn latin(vm: *Vm, b: []const u8) Error!*String {
    if (b.len == 0) return vm.empty;
    const s = try alloc8(vm, b.len);
    @memcpy(bytes(s), b);
    return s;
}
/// One byte a unit when they allow it.
pub fn wide(vm: *Vm, w: []const u16) Error!*String {
    if (w.len == 0) return vm.empty;
    for (w) |u| {
        if (u > 255) {
            const s = try alloc16(vm, w.len);
            @memcpy(units(s), w);
            return s;
        }
    }
    const s = try alloc8(vm, w.len);
    for (bytes(s), w) |*b, u| b.* = @intCast(u);
    return s;
}
pub fn make(vm: *Vm, c: Chars) Error!*String {
    if (c.len() == 1 and c.at(0) < 256) return vm.single(@intCast(c.at(0)));
    return switch (c) {
        .a => |b| latin(vm, b),
        .w => |w| wide(vm, w),
    };
}

/// The next character of UTF-8; a byte that fits nowhere is U+FFFD.
pub fn decode(b: []const u8, i: *usize) u32 {
    const c = b[i.*];
    i.* += 1;
    if (c < 0x80) return c;
    const n: usize = if (c & 0xE0 == 0xC0) 1 else if (c & 0xF0 == 0xE0) 2 else if (c & 0xF8 == 0xF0) 3 else return 0xFFFD;
    var cp: u32 = c & (@as(u32, 0x3F) >> @intCast(n));
    for (0..n) |k| {
        if (i.* + k >= b.len or b[i.* + k] & 0xC0 != 0x80) return 0xFFFD;
        cp = (cp << 6) | (b[i.* + k] & 0x3F);
    }
    if (cp > 0x10FFFF or cp < @as(u32, switch (n) {
        1 => 0x80,
        2 => 0x800,
        else => 0x10000,
    })) return 0xFFFD;
    i.* += n;
    return cp;
}
pub fn encode(cp: u32, out: []u8) usize {
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 63));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 63));
        out[2] = @intCast(0x80 | (cp & 63));
        return 3;
    }
    out[0] = @intCast(0xF0 | (cp >> 18));
    out[1] = @intCast(0x80 | ((cp >> 12) & 63));
    out[2] = @intCast(0x80 | ((cp >> 6) & 63));
    out[3] = @intCast(0x80 | (cp & 63));
    return 4;
}

pub fn utf8(vm: *Vm, b: []const u8) Error!*String {
    var n: usize = 0;
    var i: usize = 0;
    var top: u32 = 0;
    while (i < b.len) {
        if (b[i] < 0x80) {
            i += 1;
            n += 1;
            continue;
        }
        const cp = decode(b, &i);
        top = @max(top, cp);
        n += if (cp > 0xFFFF) 2 else 1;
    }
    if (n == 1 and top < 256) {
        i = 0;
        return vm.single(@intCast(decode(b, &i)));
    }
    if (top == 0) return latin(vm, b);
    i = 0;
    var k: usize = 0;
    if (top < 256) {
        const s = try alloc8(vm, n);
        while (i < b.len) : (k += 1) bytes(s)[k] = @intCast(decode(b, &i));
        return s;
    }
    const s = try alloc16(vm, n);
    const u = units(s);
    while (i < b.len) {
        const cp = decode(b, &i);
        if (cp > 0xFFFF) {
            u[k] = @intCast(0xD800 + ((cp - 0x10000) >> 10));
            u[k + 1] = @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF));
            k += 2;
        } else {
            u[k] = @intCast(cp);
            k += 1;
        }
    }
    return s;
}

/// How many bytes `c` has as UTF-8.
pub fn utf8Len(c: Chars) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < c.len()) {
        const p = c.point(i);
        i += p.n;
        n += if (p.cp < 0x80) 1 else if (p.cp < 0x800) 2 else if (p.cp < 0x10000) 3 else 4;
    }
    return n;
}
/// As UTF-8, as much as fits. A lone surrogate becomes U+FFFD.
pub fn toUtf8(c: Chars, out: []u8) []u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < c.len()) {
        const p = c.point(i);
        i += p.n;
        const cp = if (p.cp & 0xFFFFF800 == 0xD800) 0xFFFD else p.cp;
        if (n + 4 > out.len) {
            var tmp: [4]u8 = undefined;
            if (n + encode(cp, &tmp) > out.len) break;
            const k = encode(cp, &tmp);
            @memcpy(out[n..][0..k], tmp[0..k]);
            n += k;
            continue;
        }
        n += encode(cp, out[n..]);
    }
    return out[0..n];
}

/// Without a rope.
pub fn flat(vm: *Vm, s: *String) Error!*String {
    if (!s.flags.rope) return s;
    if (s.right == null) return s.left.?;
    const out = try alloc(vm, s.len, s.flags.wide);
    // The longer side waits while the shorter one is written, so no more
    // wait than the length has bits.
    var waiting: [40]struct { s: *String, end: usize } = undefined;
    var n: usize = 0;
    var x = s;
    var end: usize = s.len;
    while (true) {
        if (x.flags.rope and x.right != null) {
            const l = x.left.?;
            const r = x.right.?;
            const middle = end - r.len;
            if (l.len > r.len) {
                waiting[n] = .{ .s = l, .end = middle };
                x = r;
            } else {
                waiting[n] = .{ .s = r, .end = end };
                x = l;
                end = middle;
            }
            n += 1;
            continue;
        }
        const c = x.chars();
        const at = end - c.len();
        if (s.flags.wide) {
            const u = units(out)[at..][0..c.len()];
            switch (c) {
                .a => |b| for (u, b) |*q, v| {
                    q.* = v;
                },
                .w => |w| @memcpy(u, w),
            }
        } else @memcpy(bytes(out)[at..][0..c.len()], c.a);
        if (n == 0) break;
        n -= 1;
        x = waiting[n].s;
        end = waiting[n].end;
    }
    s.left = out;
    s.right = null;
    return out;
}

pub fn concat(vm: *Vm, a: *String, b: *String) Error!*String {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    const len = @as(usize, a.len) + b.len;
    const w = a.flags.wide or b.flags.wide;
    if (len < 24 and a.isFlat() and b.isFlat()) {
        const s = try alloc(vm, len, w);
        const x = a.chars();
        const y = b.chars();
        if (w) {
            for (0..x.len()) |i| units(s)[i] = x.at(i);
            for (0..y.len()) |i| units(s)[x.len() + i] = y.at(i);
        } else {
            @memcpy(bytes(s)[0..x.a.len], x.a);
            @memcpy(bytes(s)[x.a.len..], y.a);
        }
        return s;
    }
    if (len > max_len) return vm.throw(.RangeError, "Invalid string length", .{});
    const s: *String = @ptrCast(try vm.alloc(.string, 32));
    s.len = @intCast(len);
    s.flags = .{ .wide = w, .rope = true };
    s.left = a;
    s.right = b;
    return s;
}

pub fn sub(vm: *Vm, s: *String, from: usize, to: usize) Error!*String {
    if (from == 0 and to == s.len) return s;
    if (from >= to) return vm.empty;
    const f = try flat(vm, s);
    return make(vm, f.chars().sub(from, to));
}

// ── Atoms ───────────────────────────────────────────────────────────────────

/// The one string with these units.
pub fn internChars(vm: *Vm, c: Chars, have: ?*String) Error!*String {
    const h = c.hash();
    if (vm.n_atoms * 2 >= vm.atoms.len) try growAtoms(vm);
    var i = h & (vm.atoms.len - 1);
    while (vm.atoms[i]) |a| {
        if (a.hash == h and a.chars().eql(c)) return a;
        i = (i + 1) & (vm.atoms.len - 1);
    }
    const s = have orelse switch (c) {
        .a => |b| blk: {
            const s = try alloc8(vm, b.len);
            @memcpy(bytes(s), b);
            break :blk s;
        },
        .w => |w| try wide(vm, w),
    };
    // (making it may have collected, which rebuilds the table)
    i = h & (vm.atoms.len - 1);
    while (vm.atoms[i] != null) i = (i + 1) & (vm.atoms.len - 1);
    s.hash = h;
    s.flags.atom = true;
    vm.atoms[i] = s;
    vm.n_atoms += 1;
    return s;
}
pub fn intern(vm: *Vm, s0: *String) Error!*String {
    if (s0.flags.atom) return s0;
    const s = try flat(vm, s0);
    if (s.flags.atom) return s;
    const c = s.chars();
    // (equal units are equal atoms, however they are stored)
    if (c == .w) {
        var narrow = true;
        for (c.w) |u| narrow = narrow and u < 256;
        if (narrow) return internChars(vm, (try wide(vm, c.w)).chars(), null);
    }
    return internChars(vm, c, s);
}
pub fn atom(vm: *Vm, b: []const u8) Error!*String {
    for (b) |c| if (c >= 0x80) return intern(vm, try utf8(vm, b));
    return internChars(vm, .{ .a = b }, null);
}

fn growAtoms(vm: *Vm) Error!void {
    const n = vm.atoms.len * 2;
    vm.atoms_mem[1 - vm.atoms_at].need(n * 8) catch return vm.outOfMemory();
    const old = vm.atoms;
    vm.atoms_at = 1 - vm.atoms_at;
    const p: [*]?*String = @ptrCast(@alignCast(vm.atoms_mem[vm.atoms_at].base));
    vm.atoms = p[0..n];
    @memset(vm.atoms, null);
    for (old) |x| place(vm, x orelse continue);
}
fn place(vm: *Vm, s: *String) void {
    var i = s.hash & (vm.atoms.len - 1);
    while (vm.atoms[i] != null) i = (i + 1) & (vm.atoms.len - 1);
    vm.atoms[i] = s;
}
/// Drops the atoms that nothing marked.
pub fn sweepAtoms(vm: *Vm) void {
    var i: usize = 0;
    // In place: whoever dies leaves a gap, so each cluster is laid anew.
    var dead: usize = 0;
    while (i < vm.atoms.len) : (i += 1) {
        const s = vm.atoms[i] orelse continue;
        if (s.mark == 0) {
            vm.atoms[i] = null;
            dead += 1;
        }
    }
    if (dead == 0) return;
    vm.n_atoms -= dead;
    const old = vm.atoms;
    vm.atoms_mem[1 - vm.atoms_at].need(old.len * 8) catch @panic("no memory for the collector");
    vm.atoms_at = 1 - vm.atoms_at;
    const p: [*]?*String = @ptrCast(@alignCast(vm.atoms_mem[vm.atoms_at].base));
    vm.atoms = p[0..old.len];
    @memset(vm.atoms, null);
    for (old) |x| place(vm, x orelse continue);
}

/// "17" is 17; "017", "-1" and "x" are null.
pub fn index(c: Chars) ?u32 {
    const n = c.len();
    if (n == 0 or n > 10) return null;
    if (c.at(0) == '0') return if (n == 1) 0 else null;
    var x: u64 = 0;
    for (0..n) |i| {
        const u = c.at(i);
        if (u < '0' or u > '9') return null;
        x = x * 10 + (u - '0');
    }
    return if (x < 0xFFFF_FFFF) @intCast(x) else null;
}

/// The property key of a string: an integer when it is a small index.
pub fn key(vm: *Vm, s: *String) Error!Value {
    if (s.len <= 10 and s.len > 0) {
        const f = try flat(vm, s);
        const first = f.chars().at(0);
        if (first <= '9' and first >= '0') {
            if (index(f.chars())) |i| if (i < 0x7FFF_FFFF) return Value.int(@intCast(i));
        }
    }
    return Value.str(try intern(vm, s));
}
pub fn keyOf(vm: *Vm, v: Value) Error!Value {
    if (v.isInt() and v.asInt() >= 0) return v;
    if (v.isSymbol()) return v;
    if (v.isString()) return key(vm, v.asStr());
    const p = try vm.toPrimitive(v, .string);
    if (p.isSymbol()) return p;
    return key(vm, try vm.toString(p));
}
pub fn keyUtf8(vm: *Vm, b: []const u8) Error!Value {
    return key(vm, try atom(vm, b));
}

// ── Building ────────────────────────────────────────────────────────────────

/// Collects units, one byte each until a wider one comes. Lives on the
/// machine stack; the collector finds its cell there.
pub const Builder = struct {
    vm: *Vm,
    s: ?*String = null,
    cap: usize = 0,
    n: usize = 0,

    fn room(b: *Builder, more: usize, w: bool) Error!void {
        const is_wide = if (b.s) |s| s.flags.wide else false;
        if (b.n + more <= b.cap and (is_wide or !w)) return;
        const cap = if (b.n + more <= b.cap) b.cap else @max(b.n + more, b.cap * 2, 48);
        const new = try alloc(b.vm, cap, w or is_wide);
        if (b.s) |old| {
            if (is_wide) {
                @memcpy(units(new)[0..b.n], units(old)[0..b.n]);
            } else if (w) {
                for (units(new)[0..b.n], bytes(old)[0..b.n]) |*q, v| q.* = v;
            } else @memcpy(bytes(new)[0..b.n], bytes(old)[0..b.n]);
        }
        b.s = new;
        b.cap = cap;
    }
    pub fn chars(b: *Builder, c: Chars) Error!void {
        if (c.len() == 0) return;
        var w = false;
        if (c == .w) for (c.w) |u| {
            if (u > 255) {
                w = true;
                break;
            }
        };
        try b.room(c.len(), w);
        const s = b.s.?;
        if (s.flags.wide) {
            for (units(s)[b.n..][0..c.len()], 0..) |*q, i| q.* = c.at(i);
        } else switch (c) {
            .a => |x| @memcpy(bytes(s)[b.n..][0..x.len], x),
            .w => |x| for (bytes(s)[b.n..][0..x.len], x) |*q, u| {
                q.* = @intCast(u);
            },
        }
        b.n += c.len();
    }
    pub fn str(b: *Builder, s: *String) Error!void {
        try b.chars((try flat(b.vm, s)).chars());
    }
    pub fn ascii(b: *Builder, s: []const u8) Error!void {
        try b.chars(.{ .a = s });
    }
    pub fn unit(b: *Builder, u: u16) Error!void {
        if (b.n == b.cap or u > 255) try b.room(1, u > 255);
        const s = b.s.?;
        if (s.flags.wide) units(s)[b.n] = u else bytes(s)[b.n] = @intCast(u);
        b.n += 1;
    }
    pub fn point(b: *Builder, cp: u32) Error!void {
        if (cp < 0x10000) return b.unit(@intCast(cp));
        try b.unit(@intCast(0xD800 + ((cp - 0x10000) >> 10)));
        try b.unit(@intCast(0xDC00 + ((cp - 0x10000) & 0x3FF)));
    }
    pub fn done(b: *Builder) Error!*String {
        const s = b.s orelse return b.vm.empty;
        if (b.n == 0) return b.vm.empty;
        if (b.n == b.cap or (b.n > 64 and b.n > b.cap - b.cap / 4)) {
            s.len = @intCast(b.n);
            return s;
        }
        s.len = @intCast(b.n);
        return make(b.vm, s.chars());
    }
};

// ── Numbers ─────────────────────────────────────────────────────────────────

/// Number::toString in base ten.
pub fn numberText(x: f64, buf: *[32]u8) []const u8 {
    if (x != x) return "NaN";
    if (x == 0) return "0";
    var used: usize = 0;
    const m = @abs(x);
    if (x < 0) {
        buf[0] = '-';
        used = 1;
    }
    if (m == std.math.inf(f64)) return if (x < 0) "-Infinity" else "Infinity";
    if (m <= 9007199254740991 and m == @floor(m)) {
        const t = std.fmt.bufPrint(buf[used..], "{d}", .{@as(u64, @intFromFloat(m))}) catch unreachable;
        return buf[0 .. used + t.len];
    }
    var digits: [24]u8 = undefined;
    const d = shortest(m, &digits);
    const k = d.n;
    const e = d.exp; // value = 0.d1d2.. * 10^e
    const o = buf[used..];
    var n: usize = 0;
    if (e > 21 or e < -5) {
        o[0] = digits[0];
        n = 1;
        if (k > 1) {
            o[1] = '.';
            @memcpy(o[2..][0 .. k - 1], digits[1..k]);
            n = k + 1;
        }
        const t = std.fmt.bufPrint(o[n..], "e{s}{d}", .{ if (e - 1 < 0) "-" else "+", @abs(e - 1) }) catch unreachable;
        n += t.len;
    } else if (e <= 0) {
        o[0] = '0';
        o[1] = '.';
        n = 2;
        for (0..@intCast(-e)) |_| {
            o[n] = '0';
            n += 1;
        }
        @memcpy(o[n..][0..k], digits[0..k]);
        n += k;
    } else {
        const p: usize = @intCast(e);
        for (0..@max(p, k)) |i| {
            if (i == p) {
                o[n] = '.';
                n += 1;
            }
            o[n] = if (i < k) digits[i] else '0';
            n += 1;
        }
    }
    return buf[0 .. used + n];
}
/// The fewest digits that read back as x > 0, without zeros at the end.
pub fn shortest(x: f64, digits: *[24]u8) struct { n: usize, exp: i32 } {
    var tmp: [64]u8 = undefined;
    const t = std.fmt.bufPrint(&tmp, "{e}", .{x}) catch unreachable;
    var n: usize = 0;
    var i: usize = 0;
    while (i < t.len and t[i] != 'e') : (i += 1) {
        if (t[i] == '.') continue;
        digits[n] = t[i];
        n += 1;
    }
    const e = std.fmt.parseInt(i32, t[i + 1 ..], 10) catch 0;
    while (n > 1 and digits[n - 1] == '0') n -= 1;
    return .{ .n = n, .exp = e + 1 };
}

pub fn isSpace(u: u16) bool {
    return switch (u) {
        9...13, 32, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}
pub fn trim(c: Chars, start: bool, end: bool) Chars {
    var a: usize = 0;
    var b = c.len();
    if (start) while (a < b and isSpace(c.at(a))) : (a += 1) {};
    if (end) while (b > a and isSpace(c.at(b - 1))) : (b -= 1) {};
    return c.sub(a, b);
}

/// The longest decimal number at the start of `t`, or null.
pub fn decimalPrefix(t: []const u8) ?struct { x: f64, n: usize } {
    var i: usize = 0;
    if (i < t.len and (t[i] == '+' or t[i] == '-')) i += 1;
    if (std.mem.startsWith(u8, t[i..], "Infinity"))
        return .{ .x = if (t[0] == '-') -std.math.inf(f64) else std.math.inf(f64), .n = i + 8 };
    const d0 = i;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    var digits = i - d0;
    if (i < t.len and t[i] == '.') {
        const f0 = i + 1;
        var j = f0;
        while (j < t.len and std.ascii.isDigit(t[j])) j += 1;
        digits += j - f0;
        if (digits > 0) i = j;
    }
    if (digits == 0) return null;
    if (i < t.len and (t[i] == 'e' or t[i] == 'E')) {
        var j = i + 1;
        if (j < t.len and (t[j] == '+' or t[j] == '-')) j += 1;
        const e0 = j;
        while (j < t.len and std.ascii.isDigit(t[j])) j += 1;
        if (j > e0) i = j;
    }
    return .{ .x = parse(t[0..i]), .n = i };
}
/// Text that is known to be a decimal number.
pub fn parse(t: []const u8) f64 {
    var s = t;
    var neg = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        neg = s[0] == '-';
        s = s[1..];
    }
    // (the library wants a digit on both sides of the point)
    var x: f64 = 0;
    if (s.len > 0 and s[0] == '.') {
        var buf: [512]u8 = undefined;
        if (s.len < 500) {
            buf[0] = '0';
            @memcpy(buf[1..][0..s.len], s);
            x = std.fmt.parseFloat(f64, buf[0 .. s.len + 1]) catch 0;
        }
    } else x = std.fmt.parseFloat(f64, s) catch 0;
    return if (neg) -x else x;
}
pub fn radix(t: []const u8, base: u32) ?f64 {
    if (t.len == 0) return null;
    var x: f64 = 0;
    for (t) |c| {
        const d = std.fmt.charToDigit(c, @intCast(base)) catch return null;
        x = x * @as(f64, @floatFromInt(base)) + @as(f64, @floatFromInt(d));
    }
    return x;
}
/// StringToNumber.
pub fn toNumber(c0: Chars) f64 {
    const c = trim(c0, true, true);
    if (c.len() == 0) return 0;
    if (c.len() > 2000) return std.math.nan(f64);
    var buf: [2000]u8 = undefined;
    for (0..c.len()) |i| {
        if (c.at(i) > 127) return std.math.nan(f64);
        buf[i] = @intCast(c.at(i));
    }
    const t = buf[0..c.len()];
    if (t.len > 2 and t[0] == '0') {
        const base: u32 = switch (t[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 0,
        };
        if (base != 0) return radix(t[2..], base) orelse std.math.nan(f64);
    }
    const p = decimalPrefix(t) orelse return std.math.nan(f64);
    return if (p.n == t.len) p.x else std.math.nan(f64);
}
