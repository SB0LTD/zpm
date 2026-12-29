//! How C functions pass arguments and results: System V x86-64, Windows x64, AAPCS64,
//! Apple's ARM64 and Windows on ARM64.
//!
//! A front end describes a type by its size, its alignment and its scalar parts (`Type`),
//! and gets back where the bytes go. No allocator, no dependency on a front end's types.
//!
//!     var s: State = .init(.sysv, variadic);
//!     const r = s.ret(result_type);            // first: a hidden pointer takes a register
//!     for (params) |t| const a = s.arg(t, named);
//!     s.stack                                  // bytes of stack arguments

const std = @import("std");
const ir = @import("ir.sig");
const Loc = ir.Loc;

pub const Abi = enum {
    sysv,
    win64,
    aapcs64,
    apple_arm64,
    win_arm64,

    pub fn isArm(a: Abi) bool {
        return switch (a) {
            .sysv, .win64 => false,
            .aapcs64, .apple_arm64, .win_arm64 => true,
        };
    }
};

/// A scalar inside a type. `size` 16 of kind `float` is binary128 or a vector.
pub const Leaf = struct {
    off: u32,
    size: u32,
    kind: Kind,

    pub const Kind = enum { int, float, vector, x87 };
};

pub const Type = struct {
    size: u32,
    alignment: u32,
    /// A struct, union or array, or a complex number.
    aggregate: bool = false,
    /// Parts in any order; of a union those of all its members. More than `max_leaves` are not
    /// needed: a type of more than 64 bytes goes through memory everywhere.
    leaves: []const Leaf,
    /// A field that is not where its alignment wants it (`packed`).
    unaligned: bool = false,
    /// A complex number: Windows and System V treat it as a struct, `complex long double` not.
    complex: bool = false,
};

pub const max_leaves = 64;

/// Bytes [off, off + size) of a value and where they are.
pub const Part = struct { off: u32, size: u32, loc: u32 };

pub const Pass = struct {
    kind: Kind,
    parts: [4]Part = undefined,
    n: u8 = 0,
    /// Windows x64, floats in a call of a variadic function: the same bits in this register too.
    also: u32 = ir.none,

    pub const Kind = enum {
        /// No bytes.
        ignore,
        /// In `parts`.
        parts,
        /// The value's bytes themselves on the stack, at the one part's location.
        stack,
        /// A pointer to a copy the caller made; its place is the one part's.
        pointer,
        /// Results only: st(0), and st(1) for the second half of a complex number.
        x87,
    };
    pub fn slice(p: *const Pass) []const Part {
        return p.parts[0..p.n];
    }
    fn one(kind: Kind, size: u32, loc: u32) Pass {
        var p: Pass = .{ .kind = kind, .n = 1 };
        p.parts[0] = .{ .off = 0, .size = size, .loc = loc };
        return p;
    }
    fn add(p: *Pass, off: u32, size: u32, loc: u32) void {
        p.parts[p.n] = .{ .off = off, .size = size, .loc = loc };
        p.n += 1;
    }
};

const sysv_gp = [_]u8{ 7, 6, 2, 1, 8, 9 };
const win_gp = [_]u8{ 1, 2, 8, 9 };

pub const State = struct {
    abi: Abi,
    variadic: bool,
    gp: u32 = 0,
    sse: u32 = 0,
    stack: u32 = 0,

    pub fn init(abi: Abi, variadic: bool) State {
        return .{ .abi = abi, .variadic = variadic, .stack = if (abi == .win64) 32 else 0 };
    }

    /// Where the result is. `pointer`: the caller passes the address of memory for it, at the
    /// part's location, and on x86-64 the callee gives that address back in rax.
    pub fn ret(s: *State, t: Type) Pass {
        if (t.size == 0) return .{ .kind = .ignore };
        switch (s.abi) {
            .sysv => {
                if (isX87(t)) return .{ .kind = .x87, .n = if (t.complex) 2 else 1 };
                var class: [2]Class = undefined;
                if (!classify(t, &class)) {
                    s.gp = 1;
                    return .one(.pointer, 8, Loc.gp(7));
                }
                var g: u32 = 0;
                var x: u32 = 0;
                return eightbytes(t, &class, &.{ 0, 2 }, &g, &x);
            },
            .win64 => {
                if (!t.aggregate) {
                    const l = t.leaves[0];
                    if ((l.kind == .float and t.size <= 8) or (l.kind == .vector and t.size == 16)) return .one(.parts, t.size, Loc.sse(0));
                    // A 128-bit integer comes back in xmm0.
                    if (l.kind == .int and t.size == 16) return .one(.parts, 16, Loc.sse(0));
                }
                if (winDirect(t)) return .one(.parts, t.size, Loc.gp(0));
                s.gp = 1;
                return .one(.pointer, 8, Loc.gp(1));
            },
            else => {
                // Results are never treated as those of variadic functions.
                if (hfa(t)) |size| {
                    var p: Pass = .{ .kind = .parts };
                    var off: u32 = 0;
                    while (off < t.size) : (off += size) p.add(off, size, Loc.sse(p.n));
                    return p;
                }
                if (t.size > 16) return .one(.pointer, 8, Loc.gp(8));
                var p: Pass = .{ .kind = .parts };
                var off: u32 = 0;
                while (off < t.size) : (off += 8) p.add(off, @min(8, t.size - off), Loc.gp(p.n));
                return p;
            },
        }
    }

    /// `named`: a parameter of the prototype, not one behind `...`.
    pub fn arg(s: *State, t: Type, named: bool) Pass {
        if (t.size == 0) return .{ .kind = .ignore };
        return switch (s.abi) {
            .sysv => s.argSysV(t),
            .win64 => s.argWin64(t),
            else => s.argArm(t, named),
        };
    }

    fn argSysV(s: *State, t: Type) Pass {
        var class: [2]Class = undefined;
        if (!isX87(t) and classify(t, &class)) {
            var g: u32 = 0;
            var x: u32 = 0;
            const n = words(t);
            for (class[0..n]) |c| switch (c) {
                .int => g += 1,
                .sse, .sse16 => x += 1,
                .up => {},
            };
            if (s.gp + g <= 6 and s.sse + x <= 8) return eightbytes(t, &class, &sysv_gp, &s.gp, &s.sse);
        }
        return s.onStack(t, @max(8, t.alignment), 8);
    }

    fn argWin64(s: *State, t: Type) Pass {
        const k = s.gp;
        s.gp += 1;
        const direct = winDirect(t);
        const kind: Pass.Kind = if (direct) .parts else .pointer;
        const size: u32 = if (direct) t.size else 8;
        if (k >= 4) {
            s.stack = 32 + 8 * (k - 4) + 8;
            return .one(kind, size, Loc.stack(s.stack - 8));
        }
        if (direct and !t.aggregate and t.leaves[0].kind == .float) {
            var p: Pass = .one(.parts, size, Loc.sse(k));
            if (s.variadic) p.also = Loc.gp(win_gp[k]);
            return p;
        }
        return .one(kind, size, Loc.gp(win_gp[k]));
    }

    fn argArm(s: *State, t: Type, named: bool) Pass {
        const apple = s.abi == .apple_arm64;
        const as_ints = s.abi == .win_arm64 and s.variadic;
        if (apple and !named) {
            if (t.size > 16 and hfa(t) == null) return .one(.pointer, 8, Loc.stack(s.take(8, 8, 8)));
            return s.onStack(t, @max(8, t.alignment), 8);
        }
        if (!as_ints) if (hfa(t)) |size| {
            const n = t.size / size;
            if (s.sse + n <= 8) {
                var p: Pass = .{ .kind = .parts };
                for (0..n) |_| {
                    p.add(p.n * size, size, Loc.sse(s.sse));
                    s.sse += 1;
                }
                return p;
            }
            s.sse = 8;
            if (apple) return s.onStack(t, t.alignment, 1);
            return s.onStack(t, @max(8, @min(16, t.alignment)), 8);
        };
        if (t.size > 16) {
            if (s.gp < 8) {
                s.gp += 1;
                return .one(.pointer, 8, Loc.gp(s.gp - 1));
            }
            return .one(.pointer, 8, Loc.stack(s.take(8, 8, 8)));
        }
        const n = (t.size + 7) / 8;
        const wide = t.alignment >= 16;
        if (wide and !apple) s.gp = std.mem.alignForward(u32, s.gp, 2);
        if (s.gp + n <= 8) {
            var p: Pass = .{ .kind = .parts };
            for (0..n) |_| {
                p.add(8 * p.n, @min(8, t.size - 8 * p.n), Loc.gp(s.gp));
                s.gp += 1;
            }
            return p;
        }
        if (as_ints and s.gp == 7 and !wide) {
            // The registers are the first 64 bytes of one area of arguments.
            s.gp = 8;
            var p: Pass = .{ .kind = .parts };
            p.add(0, 8, Loc.gp(7));
            p.add(8, t.size - 8, Loc.stack(s.take(8, 8, 8)));
            return p;
        }
        s.gp = 8;
        if (apple and !t.aggregate) return s.onStack(t, t.alignment, 1);
        return s.onStack(t, if (wide) 16 else 8, 8);
    }

    fn take(s: *State, size: u32, alignment: u32, round: u32) u32 {
        const at = std.mem.alignForward(u32, s.stack, alignment);
        s.stack = std.mem.alignForward(u32, at + size, round);
        return at;
    }
    fn onStack(s: *State, t: Type, alignment: u32, round: u32) Pass {
        return .one(.stack, t.size, Loc.stack(s.take(t.size, alignment, round)));
    }
};

fn words(t: Type) u32 {
    return (t.size + 7) / 8;
}

/// `long double`, alone or complex or as all there is in a struct (for results).
fn isX87(t: Type) bool {
    if (t.leaves.len == 0 or t.leaves[0].kind != .x87) return false;
    if (t.complex) return true;
    if (t.size > 16) return false;
    for (t.leaves) |l| if (l.kind != .x87) return false;
    return true;
}

const Class = enum { int, sse, sse16, up };

/// The classes of the eightbytes, or false for memory.
fn classify(t: Type, class: *[2]Class) bool {
    if (t.size > 16 or t.unaligned) return false;
    var seen: [2]bool = .{ false, false };
    class.* = .{ .sse, .sse };
    for (t.leaves) |l| {
        if (l.size == 0) continue;
        switch (l.kind) {
            .x87 => return false,
            .int => {
                var k = l.off / 8;
                while (k <= (l.off + l.size - 1) / 8) : (k += 1) {
                    class[k] = .int;
                    seen[k] = true;
                }
            },
            .float, .vector => {
                if (l.size == 16) {
                    if (!seen[0] or class[0] != .int) class[0] = .sse16;
                    if (!seen[1]) class[1] = .up;
                    seen = .{ true, true };
                } else {
                    seen[l.off / 8] = true;
                    if (class[l.off / 8] == .up) class[l.off / 8] = .sse;
                }
            },
        }
    }
    // A union of a 16-byte vector and integers: each half by itself.
    if (class[0] == .sse16 and class[1] != .up) class[0] = .sse;
    if (class[1] == .up and class[0] != .sse16) class[1] = .sse;
    return true;
}

fn eightbytes(t: Type, class: *const [2]Class, gps: []const u8, g: *u32, x: *u32) Pass {
    var p: Pass = .{ .kind = .parts };
    for (class[0..words(t)], 0..) |c, k| {
        const off: u32 = @intCast(8 * k);
        switch (c) {
            .int => {
                p.add(off, @min(8, t.size - off), Loc.gp(gps[g.*]));
                g.* += 1;
            },
            .sse, .sse16 => {
                p.add(off, if (c == .sse16) 16 else @min(8, t.size - off), Loc.sse(x.*));
                x.* += 1;
            },
            .up => {},
        }
    }
    return p;
}

/// Windows x64 passes 1, 2, 4 and 8 bytes as they are.
fn winDirect(t: Type) bool {
    if (!t.aggregate and t.leaves[0].kind == .x87) return false;
    return switch (t.size) {
        1, 2, 4, 8 => true,
        // An odd _BitInt is as wide as its register.
        else => false,
    };
}

/// One to four floats (or vectors) of one size and nothing else: that size.
fn hfa(t: Type) ?u32 {
    if (t.leaves.len == 0) return null;
    const size = t.leaves[0].size;
    const kind = t.leaves[0].kind;
    if (size == 0 or t.size > 4 * size or t.size % size != 0) return null;
    // Every place must be taken: padding is not part of such a type.
    var taken: u32 = 0;
    for (t.leaves) |l| {
        if (l.kind != kind or l.kind == .int or l.kind == .x87 or l.size != size or l.off % size != 0) return null;
        taken |= @as(u32, 1) << @intCast(l.off / size);
    }
    if (taken != (@as(u32, 1) << @intCast(t.size / size)) - 1) return null;
    return size;
}

const testing = std.testing;
fn int(size: u32) Type {
    return .{ .size = size, .alignment = size, .leaves = switch (size) {
        1 => &.{.{ .off = 0, .size = 1, .kind = .int }},
        4 => &.{.{ .off = 0, .size = 4, .kind = .int }},
        8 => &.{.{ .off = 0, .size = 8, .kind = .int }},
        else => &.{.{ .off = 0, .size = 16, .kind = .int }},
    } };
}
const f64_: Type = .{ .size = 8, .alignment = 8, .leaves = &.{.{ .off = 0, .size = 8, .kind = .float }} };
const f80_: Type = .{ .size = 16, .alignment = 16, .leaves = &.{.{ .off = 0, .size = 10, .kind = .x87 }} };
/// struct { double a; int b; }
const mixed: Type = .{ .size = 16, .alignment = 8, .aggregate = true, .leaves = &.{
    .{ .off = 0, .size = 8, .kind = .float },
    .{ .off = 8, .size = 4, .kind = .int },
} };
/// struct { float x, y, z; }
const three: Type = .{ .size = 12, .alignment = 4, .aggregate = true, .leaves = &.{
    .{ .off = 0, .size = 4, .kind = .float },
    .{ .off = 4, .size = 4, .kind = .float },
    .{ .off = 8, .size = 4, .kind = .float },
} };
const big: Type = .{ .size = 24, .alignment = 8, .aggregate = true, .leaves = &.{
    .{ .off = 0, .size = 8, .kind = .int },
    .{ .off = 8, .size = 8, .kind = .int },
    .{ .off = 16, .size = 8, .kind = .int },
} };

test "System V" {
    var s: State = .init(.sysv, false);
    const r = s.ret(big);
    try testing.expectEqual(Pass.Kind.pointer, r.kind);
    const a = s.arg(mixed, true);
    try testing.expectEqual(@as(u8, 2), a.n);
    try testing.expectEqual(Loc.sse(0), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(6), a.parts[1].loc);
    try testing.expectEqual(@as(u32, 8), a.parts[1].size);
    const b = s.arg(f80_, true);
    try testing.expectEqual(Pass.Kind.stack, b.kind);
    const c = s.arg(big, true);
    try testing.expectEqual(Loc.stack(16), c.parts[0].loc);
    const d = s.arg(three, true);
    try testing.expectEqual(Loc.sse(1), d.parts[0].loc);
    try testing.expectEqual(@as(u32, 4), d.parts[1].size);
    for (0..3) |_| _ = s.arg(int(8), true);
    // One register is left: a pair goes to the stack whole, and the next one still gets it.
    try testing.expectEqual(Pass.Kind.stack, s.arg(int(16), true).kind);
    try testing.expectEqual(Loc.gp(9), s.arg(int(4), true).parts[0].loc);
    var q: State = .init(.sysv, false);
    try testing.expectEqual(Pass.Kind.x87, q.ret(f80_).kind);
}

test "Windows x64" {
    var s: State = .init(.win64, true);
    try testing.expectEqual(Loc.gp(1), s.ret(mixed).parts[0].loc);
    const a = s.arg(f64_, true);
    try testing.expectEqual(Loc.sse(1), a.parts[0].loc);
    try testing.expectEqual(Loc.gp(2), a.also);
    try testing.expectEqual(Pass.Kind.pointer, s.arg(three, true).kind);
    _ = s.arg(int(4), true);
    try testing.expectEqual(Loc.stack(32), s.arg(int(4), true).parts[0].loc);
    try testing.expectEqual(@as(u32, 40), s.stack);
}

test "ARM64" {
    var s: State = .init(.aapcs64, false);
    try testing.expectEqual(Loc.gp(8), s.ret(big).parts[0].loc);
    _ = s.arg(int(4), true);
    try testing.expectEqual(Loc.gp(2), s.arg(int(16), true).parts[0].loc);
    const h = s.arg(three, true);
    try testing.expectEqual(@as(u8, 3), h.n);
    try testing.expectEqual(Loc.sse(2), h.parts[2].loc);
    try testing.expectEqual(Pass.Kind.pointer, s.arg(big, true).kind);
    var a: State = .init(.apple_arm64, true);
    _ = a.arg(int(8), true);
    try testing.expectEqual(Loc.stack(0), a.arg(int(4), false).parts[0].loc);
    try testing.expectEqual(Loc.stack(8), a.arg(f64_, false).parts[0].loc);
    var w: State = .init(.win_arm64, true);
    try testing.expectEqual(Loc.gp(0), w.arg(f64_, true).parts[0].loc);
    for (0..6) |_| _ = w.arg(int(8), true);
    const split = w.arg(mixed, false);
    try testing.expectEqual(Loc.gp(7), split.parts[0].loc);
    try testing.expectEqual(Loc.stack(0), split.parts[1].loc);
}
