//! How the optimizer is tested: random functions run three ways, as written, after the
//! machine-independent passes, and as machine instructions, and must do the same.

const std = @import("std");
const opt = @import("opt.sig");
const ir = opt.ir;
const emit = opt.emit;
pub const vector_sim = @import("arm64_vector_sim.sig");
const vector_sim32 = @import("arm32_vector_sim.sig");
/// What `op.machine` does, of ARM64 or of 32-bit ARM.
pub fn machineOp(i: i64, n: u32, x: [3][2]u64) vector_sim.Error![2]u64 {
    return if (opt.arm32.vector.known(i)) vector_sim32.run(i, n, x) else vector_sim.run(i, n, x);
}
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const none = ir.none;

pub const base: i64 = 0x10000;
pub const globals = 256;
pub const mem_size = 16384;
pub const Val = [4]u64;
pub const zero: Val = @splat(0);

pub const Failure = error{ BadAddress, BadFlags, TooLong, Trap, BadRegister, BadReturn, BadStack, Unsupported, WrongPlace };

pub fn mask(x: Val, ty: Ty) Val {
    var r = x;
    const n = ty.size();
    if (n < 8) {
        r = zero;
        r[0] = x[0] & ((@as(u64, 1) << @intCast(n * 8)) - 1);
    } else for (n / 8..4) |k| {
        r[k] = 0;
    }
    return r;
}
pub fn lane(x: Val, e: Ty, k: u32) u64 {
    const bits = e.bits();
    const at = k * bits;
    const w = x[at / 64] >> @intCast(at % 64);
    return if (bits == 64) w else w & ((@as(u64, 1) << @intCast(bits)) - 1);
}
pub fn put(x: *Val, e: Ty, k: u32, v: u64) void {
    const bits = e.bits();
    const at = k * bits;
    const m: u64 = if (bits == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(bits)) - 1;
    const sh: u6 = @intCast(at % 64);
    x[at / 64] = (x[at / 64] & ~(m << sh)) | ((v & m) << sh);
}
pub fn floatOp(comptime F: type, op: ir.Op, a: F, b: F, c: F) ?F {
    const r = switch (op) {
        .fadd => a + b,
        .fsub => a - b,
        .fmul => a * b,
        .fdiv => a / b,
        // One of the two as it is.
        .fmin => return if (a < b) a else b,
        .fmax => return if (a > b) a else b,
        .fma => @mulAdd(F, a, b, c),
        .fneg => -a,
        .fabs => @abs(a),
        .fsqrt => @sqrt(a),
        else => return null,
    };
    // Which NaN comes out is nobody's business.
    if (r != r) return std.math.nan(F);
    return r;
}
pub fn laneOp(op: ir.Op, e: Ty, a: u64, b: u64, c: u64) Failure!u64 {
    if (e == .f32) return @as(u32, @bitCast(floatOp(f32, op, @bitCast(@as(u32, @truncate(a))), @bitCast(@as(u32, @truncate(b))), @bitCast(@as(u32, @truncate(c)))) orelse return error.Unsupported));
    if (e == .f64) return @bitCast(floatOp(f64, op, @bitCast(a), @bitCast(b), @bitCast(c)) orelse return error.Unsupported);
    const n = e.bits();
    const sa = ir.signExtend(@bitCast(a), n);
    const sb = ir.signExtend(@bitCast(b), n);
    const sh: u6 = @intCast(b & (n - 1));
    return switch (op) {
        .add => a +% b,
        .sub => a -% b,
        .mul => a *% b,
        .@"and" => a & b,
        .@"or" => a | b,
        .xor => a ^ b,
        .shl => a << sh,
        .shr => a >> sh,
        .sar => @bitCast(sa >> sh),
        .mulhu => @truncate((@as(u128, a) * b) >> @intCast(n)),
        .mulhs => @truncate(@as(u128, @bitCast((@as(i128, sa) * sb) >> @intCast(n)))),
        .udiv => if (b == 0) error.Trap else a / b,
        .urem => if (b == 0) error.Trap else a % b,
        .sdiv => if (b == 0 or (sb == -1 and sa == ir.signExtend(@as(i64, 1) << @intCast(n - 1), n))) error.Trap else @bitCast(@divTrunc(sa, sb)),
        .srem => if (b == 0 or (sb == -1 and sa == ir.signExtend(@as(i64, 1) << @intCast(n - 1), n))) error.Trap else @bitCast(@rem(sa, sb)),
        .neg => 0 -% a,
        .not => ~a,
        .clz => if (n == 64) @clz(a) else @clz((a << @intCast(64 - n)) | (@as(u64, 1) << @intCast(63 - n))),
        .ctz => if (n == 64) @ctz(a) else @ctz(a | (@as(u64, 1) << @intCast(n))),
        .popcnt => @popCount(a),
        .bswap => @byteSwap(a) >> @intCast(64 - n),
        .smin => if (sa < sb) a else b,
        .smax => if (sa > sb) a else b,
        .umin => @min(a, b),
        .umax => @max(a, b),
        else => error.Unsupported,
    };
}
/// `fma` in its four forms.
pub fn fused(ty: Ty, a: Val, b: Val, c: Val, sign: i64) Failure!Val {
    const x = if (sign & 1 != 0) try alu(.fneg, ty, a, zero, zero) else a;
    const z = if (sign & 2 != 0) try alu(.fneg, ty, c, zero, zero) else c;
    return alu(.fma, ty, x, b, z);
}
pub fn alu(op: ir.Op, ty: Ty, a: Val, b: Val, c: Val) Failure!Val {
    var r = zero;
    switch (op) {
        // On floats these work on the bits too.
        .@"and", .@"or", .xor => {
            for (&r, a, b) |*o, x, y| o.* = if (op == .@"and") x & y else if (op == .@"or") x | y else x ^ y;
            return mask(r, ty);
        },
        else => {},
    }
    for (0..ty.lanes()) |k| {
        const i: u32 = @intCast(k);
        put(&r, ty.elem(), i, try laneOp(op, ty.elem(), lane(a, ty.elem(), i), lane(b, ty.elem(), i), lane(c, ty.elem(), i)));
    }
    return r;
}
/// All bits of each lane where `a cc b` holds.
pub fn maskOf(cc: ir.Cc, ty: Ty, a: Val, b: Val) Val {
    const e = ty.elem();
    var r = zero;
    for (0..ty.lanes()) |k| {
        const x = lane(a, e, @intCast(k));
        const y = lane(b, e, @intCast(k));
        const yes = if (e.isInt()) cc.eval(@bitCast(x), @bitCast(y), e.bits()) else fcompare(cc, toF(e, x), toF(e, y));
        put(&r, e, @intCast(k), if (yes) ~@as(u64, 0) else 0);
    }
    return r;
}
/// What `bits` gives: a bit for each lane of mask `x`, or four for each byte.
pub fn bitsOf(ty: Ty, x: Val, nibbles: bool) Val {
    const e: Ty = if (nibbles) .i8 else ty.elem();
    var r: u64 = 0;
    for (0..ty.size() / e.size()) |k| {
        if ((lane(x, e, @intCast(k)) >> @intCast(e.bits() - 1)) & 1 == 0) continue;
        r |= if (nibbles) @as(u64, 15) << @intCast(4 * k) else @as(u64, 1) << @intCast(k);
    }
    return .{ r, 0, 0, 0 };
}
pub fn blend(m: Val, a: Val, b: Val) Val {
    var r = zero;
    for (&r, m, a, b) |*o, k, x, y| o.* = (k & x) | (~k & y);
    return r;
}
pub fn lengthen(ty: Ty, from: Ty, x: Val, sign: bool) Val {
    var r = zero;
    for (0..ty.lanes()) |k| {
        const y = lane(x, from, @intCast(k));
        put(&r, ty.elem(), @intCast(k), if (sign) @bitCast(ir.signExtend(@bitCast(y), from.bits())) else y);
    }
    return r;
}
/// Products of the 16-bit lanes, and the sums of two neighbours.
pub fn pairsOf(ty: Ty, a: Val, b: Val) Val {
    var r = zero;
    for (0..ty.lanes()) |k| {
        var sum: i64 = 0;
        for (2 * k..2 * k + 2) |n| sum += ir.signExtend(@bitCast(lane(a, .i16, @intCast(n))), 16) * ir.signExtend(@bitCast(lane(b, .i16, @intCast(n))), 16);
        put(&r, .i32, @intCast(k), @bitCast(sum));
    }
    return r;
}
pub fn toF(ty: Ty, x: u64) f64 {
    if (ty == .i16) return @as(f16, @bitCast(@as(u16, @truncate(x))));
    return if (ty == .f32) @as(f32, @bitCast(@as(u32, @truncate(x)))) else @bitCast(x);
}
pub fn fromF(ty: Ty, x: f64) u64 {
    if (ty == .i16) {
        const y: f16 = @floatCast(x);
        return @as(u16, @bitCast(if (y != y) std.math.nan(f16) else y));
    }
    if (ty == .f32) {
        const y: f32 = @floatCast(x);
        return @as(u32, @bitCast(if (y != y) std.math.nan(f32) else y));
    }
    return @bitCast(if (x != x) std.math.nan(f64) else x);
}
pub fn fcompare(cc: ir.Cc, x: f64, y: f64) bool {
    return switch (cc) {
        .eq => x == y,
        .ne => x != y,
        .ult => x < y,
        .ule => x <= y,
        .ugt => x > y,
        .uge => x >= y,
        else => false,
    };
}
pub fn toInt(ty: Ty, x: f64, arm: bool) u64 {
    const lim: f64 = if (ty == .i64) 0x1p63 else 0x1p31;
    // Too large: ARM64 gives the nearest, x86-64 always the least.
    if (arm and x != x) return 0;
    if (arm and x >= lim) return (@as(u64, 1) << @intCast(ty.bits() - 1)) - 1;
    if (!(x > -lim and x < lim)) return @as(u64, 1) << @intCast(ty.bits() - 1);
    return @bitCast(@as(i64, @trunc(x)));
}

pub const Mem = struct {
    b: [mem_size]u8 = @splat(0),
    /// Of a processor whose most significant byte comes first. A vector is one number there.
    big: bool = false,

    pub fn at(m: *Mem, a: i64, n: u32) Failure![]u8 {
        const o = a -% base;
        if (o < 0 or o > mem_size - @as(i64, n)) return error.BadAddress;
        return m.b[@intCast(o)..][0..n];
    }
    pub fn load(m: *Mem, a: i64, ty: Ty) Failure!Val {
        var r = zero;
        @memcpy(std.mem.asBytes(&r)[0..ty.size()], try m.at(a, ty.size()));
        return if (m.big) turned(r, ty) else r;
    }
    pub fn store(m: *Mem, a: i64, ty: Ty, v: Val) Failure!void {
        const x: Val = if (m.big) turned(v, ty) else v;
        @memcpy(try m.at(a, ty.size()), std.mem.asBytes(&x)[0..ty.size()]);
    }
    /// The bytes in the other order.
    fn turned(v: Val, ty: Ty) Val {
        if (ty.size() == 16) return .{ @byteSwap(v[1]), @byteSwap(v[0]), 0, 0 };
        return .{ @byteSwap(v[0]) >> @intCast(64 - ty.bits()), 0, 0, 0 };
    }
};

/// Callee `aux`: takes what `sig` says, writes one global, gives back a mix.
pub const callee_args = 11;
pub fn callee(m: *Mem, trace: *u64, sum: u64) u64 {
    trace.* = (trace.* ^ sum) *% 0x100000001b3 +% 7;
    m.b[@intCast(trace.* >> 56)] ^= @truncate(trace.* >> 20);
    return trace.* *% 0x9e3779b97f4a7c15;
}

/// One more argument. On a 32-bit processor eight bytes are two of them.
pub fn mix(sum: u64, x: u64, halves: bool) u64 {
    if (!halves) return (sum ^ x) *% 0x100000001b3;
    return mix(mix(sum, x & 0xffff_ffff, false), x >> 32, false);
}

pub const Outcome = struct { ret: u64, trace: u64, mem: [globals]u8 };

/// `soft`: where a processor without float registers finds it.
pub const Param = struct { ty: Ty, loc: u32, soft: u32 = none };
pub const params = [_]Param{
    .{ .ty = .i64, .loc = ir.Loc.gp(7) }, // the globals
    .{ .ty = .i32, .loc = ir.Loc.gp(6) },
    .{ .ty = .i64, .loc = ir.Loc.gp(2) },
    .{ .ty = .i8, .loc = ir.Loc.gp(1) },
    .{ .ty = .f32, .loc = ir.Loc.sse(0) },
    .{ .ty = .f64, .loc = ir.Loc.sse(1) },
    .{ .ty = .i64, .loc = ir.Loc.stack(0) },
    .{ .ty = .i32, .loc = ir.Loc.stack(8) },
};
/// The same for a 32-bit processor; an integer of 64 bits takes two places.
pub const params32 = [params.len]Param{
    .{ .ty = .i32, .loc = ir.Loc.gp(0) }, // the globals
    .{ .ty = .i32, .loc = ir.Loc.gp(1) },
    .{ .ty = .i64, .loc = ir.Loc.gp(2) },
    .{ .ty = .i8, .loc = ir.Loc.stack(12) },
    .{ .ty = .f32, .loc = ir.Loc.sse(0), .soft = ir.Loc.stack(16) },
    .{ .ty = .f64, .loc = ir.Loc.sse(1), .soft = ir.Loc.stack(24) },
    .{ .ty = .i64, .loc = ir.Loc.stack(0) },
    .{ .ty = .i32, .loc = ir.Loc.stack(8) },
};
/// And for one with addresses of 16 bits (AVR), which has no floats: its C convention.
pub const params16 = [params.len]Param{
    .{ .ty = .i16, .loc = ir.Loc.gp(24) }, // the globals
    .{ .ty = .i32, .loc = ir.Loc.gp(20) },
    .{ .ty = .i64, .loc = ir.Loc.gp(12) },
    .{ .ty = .i8, .loc = ir.Loc.gp(10) },
    .{ .ty = .i32, .loc = ir.Loc.stack(0) },
    .{ .ty = .i64, .loc = ir.Loc.stack(4) },
    .{ .ty = .i64, .loc = ir.Loc.stack(12) },
    .{ .ty = .i32, .loc = ir.Loc.stack(20) },
};
pub const Inputs = [params.len]u64;
/// Library functions of a 32-bit processor (split64.sig, softfloat32.sig) as the interpreter knows them.
pub const Library = *const fn (m: *Mem, sym: u32, args: []const u32) Failure!?u64;

/// Runs the IR.
pub fn interpret(f: *const ir.Func, s: *ir.Scratch, in: Inputs, budget: u32, arm: bool) (Failure || ir.Error)!Outcome {
    return interpretWith(f, s, in, budget, arm, null);
}
pub fn interpretWith(f: *const ir.Func, s: *ir.Scratch, in: Inputs, budget: u32, arm: bool, library: ?Library) (Failure || ir.Error)!Outcome {
    return interpretLogged(f, s, in, budget, arm, library, null);
}

/// What the variables of a function hold at each of its calls, which the optimizer neither removes
/// nor repeats: written down while the function runs as written, and compared while its machine code
/// runs with what a debugger would find there.
pub const Log = struct {
    /// The slots of all calls, one after the other, each with the values of `said` behind.
    data: []u8,
    said: []const opt.variables.Said = &.{},
    /// Bytes for one call, and where each slot begins in them.
    size: usize = 0,
    at: []const i64 = &.{},
    calls: usize = 0,
    /// Of the machine code.
    f: ?*const ir.Func = null,
    points: []const u32 = &.{},
    seen: usize = 0,
    /// Places that were right.
    good: u32 = 0,

    const first = base + 1024;

    fn write(g: *Log, m: *Mem, at: []const i64, end: i64, val: []const Val) void {
        g.at = at;
        const slots: usize = @intCast(end - first);
        g.size = slots + 8 * g.said.len;
        if ((g.calls + 1) * g.size > g.data.len) return;
        const to = g.data[g.calls * g.size ..][0..g.size];
        @memcpy(to[0..slots], m.b[1024..][0..slots]);
        for (g.said, 0..) |y, k| to[slots + 8 * k ..][0..8].* = @bitCast(val[y.value][0]);
        g.calls += 1;
    }
    /// `pc`: the call; `slots`: the address of the frame's slots. `r`: the registers by DWARF's number.
    fn compare(g: *Log, m: *Mem, pc: usize, slots: i64, r: []const u64) Failure!void {
        const f = g.f.?;
        defer g.seen += 1;
        if (g.seen >= g.calls) return;
        const now = g.data[g.seen * g.size ..][0..g.size];
        for (f.vars.locations) |*x| {
            if (pc < g.points[x.start] or pc >= g.points[x.end]) continue;
            const have: u64 = switch (x.place) {
                // Only half of a vector is looked at.
                .reg => |n| r[n],
                .slot => |y| (try m.load(slots + f.slots[y.slot].off + y.off, .i64))[0],
                .constant => |n| @bitCast(n),
                .symbol => |y| @bitCast(base + y.off),
                // The frame of the other one is elsewhere.
                .address => continue,
            };
            const n = @min(x.size, 8);
            const begin: usize = if (x.slot >= opt.variables.no_memory)
                g.size - 8 * g.said.len + 8 * (x.slot - opt.variables.no_memory) + x.off
            else
                @intCast(g.at[x.slot] - first + x.off);
            const want = now[begin..][0..n];
            if (!std.mem.eql(u8, want, std.mem.asBytes(&have)[0..n])) {
                std.debug.print("call {d} at {d}: slot {d}+{d} is {x}, not {x} as {any} says\n", .{ g.seen, pc, x.slot, x.off, want, std.mem.asBytes(&have)[0..n], x.place });
                return error.WrongPlace;
            }
            g.good += 1;
        }
    }
};

pub fn interpretLogged(f: *const ir.Func, s: *ir.Scratch, in: Inputs, budget: u32, arm: bool, library: ?Library, log: ?*Log) (Failure || ir.Error)!Outcome {
    const small = f.ptr == .i32;
    // Addresses of 16 bits count from `base`, whose lower 16 bits are 0.
    const tiny = f.ptr == .i16;
    const mark = s.pos;
    defer s.pos = mark;
    const val = try s.fill(Val, f.n, zero);
    const tmp = try s.take(Val, f.n);
    const m = &(try s.take(Mem, 1))[0];
    m.* = .{ .big = f.big };
    for (m.b[0..globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(m.b[globals..], 0xaa);
    const soff = try s.take(i64, f.ns);
    var top: i64 = base + 1024;
    for (f.slots[0..f.ns], soff) |x, *o| {
        top = std.mem.alignForward(i64, top, @as(i64, 1) << @intCast(x.log2_align));
        o.* = top;
        top += x.size;
    }
    var trace: u64 = 1;
    var b: B = 0;
    var from: B = none;
    var left = budget;
    while (true) {
        // All phis at once.
        var v = f.blocks[b].first;
        if (from != none) {
            var k: usize = 0;
            for (f.preds(b), 0..) |p, i| if (p == from) {
                k = i;
            };
            while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) tmp[v] = val[f.inputs(v)[k]];
            v = f.blocks[b].first;
            while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) val[v] = tmp[v];
        }
        next: while (v != none) : (v = f.insts[v].next) {
            if (left == 0) return error.TooLong;
            left -= 1;
            const i = &f.insts[v];
            const a = if (i.a != none and i.op != .callres) val[i.a] else zero;
            var y = if (i.b != none) val[i.b] else zero;
            if (i.b == none) for (0..i.ty.lanes()) |k| put(&y, i.ty.elem(), @intCast(k), @bitCast(i.imm));
            const c = if (i.c != none) val[i.c] else zero;
            var addr: i64 = @as(i64, @bitCast(a[0])) +% (if (i.b != none) @as(i64, @bitCast(val[i.b][0])) << @intCast(i.scale) else 0) +% i.imm;
            if (small and i.op != .lea) addr = ir.zeroExtend(addr, 32);
            if (tiny and i.op != .lea) addr = ir.zeroExtend(addr, 16) + base;
            var r = zero;
            switch (i.op) {
                .nop, .phi => continue,
                .param => for (if (tiny) params16 else if (small) params32 else params, in) |p, x| {
                    if (p.loc == i.aux or (p.soft != none and p.soft == i.aux)) r[0] = x;
                    if (small and p.ty.size() == 8 and i.ty == .i32) for ([_]u32{ p.loc, p.soft }) |l| if (l != none) {
                        if ((if (f.big) l else opt.split64.upper(l) catch none) == i.aux) r[0] = x >> 32;
                        if (f.big and (opt.split64.upper(l) catch none) == i.aux) r[0] = x;
                    };
                },
                .iconst => for (0..i.ty.lanes()) |k| put(&r, i.ty.elem(), @intCast(k), @bitCast(i.imm)),
                .sym => r[0] = @bitCast(base + i.imm),
                .slot => r[0] = @bitCast(soff[i.aux] + i.imm),
                .icmp => r[0] = @intFromBool(i.cc.eval(@bitCast(a[0]), @bitCast(y[0]), i.ty.bits())),
                .fcmp => r[0] = @intFromBool(fcompare(i.cc, toF(i.ty, a[0]), toF(i.ty, y[0]))),
                .select => r = if (@as(u8, @truncate(a[0])) != 0) y else c,
                .mask => r = maskOf(i.cc, i.ty, a, y),
                .blend => r = blend(a, y, c),
                .lengthen => r = lengthen(i.ty, i.from, a, i.imm != 0),
                .pairs => r = pairsOf(i.ty, a, y),
                .fma => r = try fused(i.ty, a, y, c, i.imm),
                .machine => {
                    const x = try machineOp(i.imm, i.scale, .{ a[0..2].*, if (i.b != none) y[0..2].* else .{ 0, 0 }, c[0..2].* });
                    r = .{ x[0], x[1], 0, 0 };
                },
                .bits => r = bitsOf(i.from, a, i.imm != 0),
                .zext => r = mask(a, i.from),
                .sext => r[0] = @bitCast(ir.signExtend(@bitCast(a[0]), i.from.bits())),
                .trunc, .bitcast, .copy => r = a,
                .sitofp => r[0] = if (i.ty == .f32) @as(u32, @bitCast(@as(f32, @floatFromInt(ir.signExtend(@bitCast(a[0]), i.from.bits()))))) else @bitCast(@as(f64, @floatFromInt(ir.signExtend(@bitCast(a[0]), i.from.bits())))),
                .fptosi => r[0] = toInt(i.ty, toF(i.from, a[0]), arm),
                .fpext, .fptrunc => r[0] = fromF(i.ty, toF(i.from, a[0])),
                .splat => for (0..i.ty.lanes()) |k| put(&r, i.ty.elem(), @intCast(k), a[0]),
                .extract => r[0] = lane(a, i.from.elem(), @intCast(i.imm)),
                .load => r = try m.load(addr, i.ty),
                .lea => r[0] = @bitCast(addr),
                .store => {
                    try m.store(addr, i.ty, c);
                    continue;
                },
                .fence => continue,
                .swap, .fetchadd, .cas => {
                    const at: i64 = if (tiny) ir.zeroExtend(@bitCast(a[0]), 16) + base else @bitCast(a[0]);
                    r = try m.load(at, i.ty);
                    if (i.op == .swap) try m.store(at, i.ty, c);
                    if (i.op == .fetchadd) try m.store(at, i.ty, .{ r[0] +% c[0], 0, 0, 0 });
                    if (i.op == .cas and mask(c, i.ty)[0] == r[0]) try m.store(at, i.ty, y);
                },
                .call => {
                    if (log) |g| g.write(m, soff, top, val);
                    const ar = f.args(v);
                    if (library) |lib| {
                        var words: [16]u32 = undefined;
                        var n: usize = 0;
                        var k: usize = 0;
                        while (k < ar.len) : (k += 2) {
                            const x = mask(val[ar[k]], f.typeOf(ar[k]))[0];
                            words[n] = @truncate(x);
                            n += 1;
                            if (f.typeOf(ar[k]).size() == 8) {
                                words[n] = @truncate(x >> 32);
                                n += 1;
                            }
                            if (n > words.len - 2) break;
                        }
                        if (try lib(m, i.aux, words[0..n])) |x| {
                            val[v] = mask(.{ x, 0, 0, 0 }, i.ty);
                            tmp[v][0] = x >> 32;
                            continue;
                        }
                    }
                    var sum: u64 = i.aux;
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) sum = mix(sum, mask(val[ar[k]], f.typeOf(ar[k]))[0], small and f.typeOf(ar[k]).size() == 8);
                    r[0] = callee(m, &trace, sum);
                    tmp[v][0] = r[0] >> 32;
                },
                .callres => r[0] = if (small) tmp[i.a][0] else ~val[i.a][0],
                .adc, .sbb => {
                    const carry: u64 = c[0] & 0xff;
                    r[0] = if (i.op == .adc) a[0] +% y[0] +% carry else a[0] -% y[0] -% carry;
                },
                .icmpc => {
                    // The whole numbers' difference, from the halves and the lower ones' borrow.
                    const bits = i.from.bits();
                    const w: u64 = if (i.b != none) val[i.b][0] else @bitCast(i.imm);
                    const x: [2]i64 = if (i.cc.isSigned()) .{ ir.signExtend(@bitCast(a[0]), bits), ir.signExtend(@bitCast(w), bits) } else .{ ir.zeroExtend(@bitCast(a[0]), bits), ir.zeroExtend(@bitCast(w), bits) };
                    const lt = x[0] - x[1] - @as(i64, @intCast(c[0] & 0xff)) < 0;
                    r[0] = @intFromBool(switch (i.cc) {
                        .slt, .ult => lt,
                        .sge, .uge => !lt,
                        else => return error.Unsupported,
                    });
                },
                .pack => r[0] = (a[0] & 0xffff_ffff) | (y[0] << 32),
                .unpack => r[0] = if (i.imm == 0) a[0] else a[0] >> 32,
                .br => {
                    from = b;
                    b = f.blocks[b].succ[0];
                    break :next;
                },
                .cbr => {
                    from = b;
                    b = f.blocks[b].succ[if (@as(u8, @truncate(a[0])) != 0) 0 else 1];
                    break :next;
                },
                .table => {
                    const list = f.entries(v);
                    const at = mask(a, i.ty)[0];
                    from = b;
                    b = f.succs(b)[if (at < list.len) list[@intCast(at)] else 0];
                    break :next;
                },
                .ret => {
                    const rs = f.rets(v);
                    const x = rs[0];
                    var whole = mask(val[x], f.insts[x].ty)[0];
                    if (small and rs.len == 4) whole |= val[rs[2]][0] << 32;
                    return .{ .ret = whole, .trace = trace, .mem = m.b[0..globals].* };
                },
                .unreach, .trap => return error.Trap,
                else => r = alu(i.op, i.ty, a, y, c) catch |e| {
                    if (e == error.Unsupported) std.debug.print("%{d} = {s}.{s} {s}\n", .{ v, @tagName(i.op), @tagName(i.ty), @tagName(i.from) });
                    return e;
                },
            }
            val[v] = if (i.op == .icmp or i.op == .fcmp) r else mask(r, i.ty);
        }
    }
}

/// Collects machine instructions.
pub const Program = struct {
    code: []emit.M,
    n: usize = 0,
    labels: []u32,
    frame: emit.Frame = undefined,
    points: []u32 = &.{},
    log: ?*Log = null,

    pub fn point(p: *Program, k: u32, _: bool) ir.Error!void {
        p.points[k] = @intCast(p.n);
    }

    pub fn begin(p: *Program, fr: emit.Frame) ir.Error!void {
        p.frame = fr;
    }
    pub fn label(p: *Program, b: B) ir.Error!void {
        p.labels[b] = @intCast(p.n);
    }
    pub fn inst(p: *Program, m: emit.M) ir.Error!void {
        if (p.n == p.code.len) return error.NoSpace;
        p.code[p.n] = m;
        p.n += 1;
    }
};

const Cpu = struct {
    r: [32]Val = undefined,
    m: Mem = .{},
    flags: union(enum) { none, int: struct { a: u64, b: u64, bits: u32 }, float: struct { a: f64, b: f64 } } = .none,

    fn addr(c: *const Cpu, x: emit.Mem) i64 {
        var a: i64 = x.disp;
        if (x.base != 0xff) a +%= @bitCast(c.r[x.base][0]);
        if (x.index != 0xff) a +%= @as(i64, @bitCast(c.r[x.index][0])) << @intCast(x.scale);
        return a;
    }
    fn arg(c: *Cpu, x: emit.Arg, ty: Ty) Failure!Val {
        return switch (x) {
            .none => zero,
            .reg => |g| c.r[g],
            .imm => |i| .{ @bitCast(i), 0, 0, 0 },
            .mem => |y| try c.m.load(c.addr(y), ty),
        };
    }
    /// Writes a general register as the machine does.
    fn gp(c: *Cpu, d: u8, ty: Ty, v: u64) Failure!void {
        if (d >= 16 or d == 4 or d == 5) return error.BadRegister;
        c.r[d][0] = switch (ty) {
            .i64 => v,
            .i32 => v & 0xffff_ffff,
            .i16 => (c.r[d][0] & ~@as(u64, 0xffff)) | (v & 0xffff),
            .i8 => (c.r[d][0] & ~@as(u64, 0xff)) | (v & 0xff),
            else => return error.Unsupported,
        };
    }
    fn test_(c: *const Cpu, cc: ir.Cc, float: bool) Failure!bool {
        switch (c.flags) {
            .none => return error.BadFlags,
            .int => |x| return if (float) error.BadFlags else cc.eval(@bitCast(x.a), @bitCast(x.b), x.bits),
            .float => |x| {
                if ((cc == .eq or cc == .ne) != float) return error.BadFlags;
                // With a NaN, ucomis sets carry and zero: `below` is true then.
                if ((cc == .ult or cc == .ule) and (x.a != x.a or x.b != x.b)) return true;
                return fcompare(cc, x.a, x.b);
            },
        }
    }
};

/// Runs the machine instructions.
pub fn simulate(p: *const Program, s: *ir.Scratch, conf: emit.Config, in: Inputs, budget: u32) (Failure || ir.Error)!Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    c.* = .{};
    for (&c.r, 0..) |*x, i| x.* = @splat(0xdead_0000_beef_0001 *% (i + 3));
    for (c.m.b[0..globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[globals..], 0x55);
    // Return address at `sp`, stack arguments above.
    const sp: i64 = base + mem_size - 1024 - 8;
    for (params, in) |q, x| {
        const l: ir.Loc = @bitCast(q.loc);
        switch (l.kind) {
            .gp => c.r[l.n][0] = if (q.ty.size() == 8) x else x | 0x7777_7777_0000_0000,
            .sse => c.r[16 + l.n][0] = x,
            .stack => try c.m.store(sp + 8 + l.n, q.ty, .{ x, 0, 0, 0 }),
        }
        if (l.kind == .gp and q.ty == .i8) c.r[l.n][0] |= 0x5500;
    }
    const entry = c.r;
    const rbp = sp - 8;
    var rsp = rbp - 8 * @as(i64, @popCount(p.frame.saved_gp));
    if (p.frame.realign != 0) rsp &= -@as(i64, p.frame.realign);
    rsp -= p.frame.size;
    c.r[4][0] = @bitCast(rsp);
    c.r[5][0] = @bitCast(rbp);
    var trace: u64 = 1;
    var pc: usize = 0;
    var left = budget;
    while (true) {
        if (left == 0) return error.TooLong;
        left -= 1;
        const i = &p.code[pc];
        pc += 1;
        const it = if (i.ty == .i8 or i.ty == .i16) .i32 else i.ty;
        switch (i.op) {
            .mov => try c.gp(i.d, i.ty, (try c.arg(i.b, i.ty))[0]),
            .store => try c.m.store(c.addr(i.b.mem), i.ty, if (i.a == 0xff) .{ @bitCast(i.imm), 0, 0, 0 } else c.r[i.a]),
            .lea => try c.gp(i.d, it, @bitCast(c.addr(i.b.mem))),
            .lea_sym => try c.gp(i.d, .i64, @bitCast(base)),
            .movzx => try c.gp(i.d, i.ty, mask(try c.arg(i.b, i.from), i.from)[0]),
            .movsx => try c.gp(i.d, i.ty, @bitCast(ir.signExtend(@bitCast((try c.arg(i.b, i.from))[0]), i.from.bits()))),
            .add, .sub, .@"and", .@"or", .xor, .imul, .shl, .shr, .sar => {
                const op: ir.Op = switch (i.op) {
                    .add => .add,
                    .sub => .sub,
                    .@"and" => .@"and",
                    .@"or" => .@"or",
                    .xor => .xor,
                    .imul => .mul,
                    .shl => .shl,
                    .shr => .shr,
                    else => .sar,
                };
                const x = mask(c.r[i.d], i.ty);
                const y = mask(try c.arg(i.b, i.ty), i.ty);
                try c.gp(i.d, i.ty, (try alu(op, i.ty, x, y, zero))[0]);
                c.flags = .none;
            },
            .ror => {
                const n: u6 = @truncate(if (i.b == .imm) @as(u64, @bitCast(i.b.imm)) else c.r[i.b.reg][0]);
                const x = c.r[i.d][0];
                try c.gp(i.d, i.ty, if (i.ty == .i64) std.math.rotr(u64, x, n) else std.math.rotr(u32, @truncate(x), n));
                c.flags = .none;
            },
            .shlx, .shrx, .sarx => {
                const x = mask(c.r[i.a], i.ty);
                try c.gp(i.d, i.ty, (try alu(if (i.op == .shlx) .shl else if (i.op == .shrx) .shr else .sar, i.ty, x, mask(try c.arg(i.b, i.ty), i.ty), zero))[0]);
            },
            .imul3 => {
                try c.gp(i.d, i.ty, (try c.arg(i.b, i.ty))[0] *% @as(u64, @bitCast(i.imm)));
                c.flags = .none;
            },
            .cmp => c.flags = .{ .int = .{ .a = c.r[i.a][0], .b = (try c.arg(i.b, i.ty))[0], .bits = i.ty.bits() } },
            .@"test" => c.flags = .{ .int = .{ .a = c.r[i.a][0] & (try c.arg(i.b, i.ty))[0], .b = 0, .bits = i.ty.bits() } },
            .neg, .bswap => {
                try c.gp(i.d, i.ty, (try alu(if (i.op == .neg) .neg else .bswap, i.ty, mask(c.r[i.d], i.ty), zero, zero))[0]);
                if (i.op == .neg) c.flags = .none;
            },
            .not => try c.gp(i.d, i.ty, ~c.r[i.d][0]),
            .mul_hi, .imul_hi => {
                const x = mask(c.r[0], i.ty);
                const y = mask(c.r[i.a], i.ty);
                try c.gp(2, i.ty, (try alu(if (i.op == .mul_hi) .mulhu else .mulhs, i.ty, x, y, zero))[0]);
                try c.gp(0, i.ty, x[0] *% y[0]);
                c.flags = .none;
            },
            .cdq => try c.gp(2, i.ty, if (ir.signExtend(@bitCast(c.r[0][0]), i.ty.bits()) < 0) ~@as(u64, 0) else 0),
            .div, .idiv => {
                const x = mask(c.r[0], i.ty);
                const y = mask(c.r[i.a], i.ty);
                const neg = i.op == .idiv and ir.signExtend(@bitCast(x[0]), i.ty.bits()) < 0;
                if (mask(c.r[2], i.ty)[0] != if (neg) mask(@splat(~@as(u64, 0)), i.ty)[0] else 0) return error.BadRegister;
                try c.gp(0, i.ty, (try alu(if (i.op == .div) .udiv else .sdiv, i.ty, x, y, zero))[0]);
                try c.gp(2, i.ty, (try alu(if (i.op == .div) .urem else .srem, i.ty, x, y, zero))[0]);
                c.flags = .none;
            },
            .lzcnt, .tzcnt, .popcnt => {
                try c.gp(i.d, i.ty, (try alu(switch (i.op) {
                    .lzcnt => .clz,
                    .tzcnt => .ctz,
                    else => .popcnt,
                }, i.ty, mask(try c.arg(i.b, i.ty), i.ty), zero, zero))[0]);
                c.flags = .none;
            },
            .setcc => try c.gp(i.d, .i8, @intFromBool(try c.test_(i.cc, i.float))),
            .cmov => try c.gp(i.d, i.ty, if (try c.test_(i.cc, i.float)) (try c.arg(i.b, i.ty))[0] else c.r[i.d][0]),
            .xchg => std.mem.swap(Val, &c.r[i.d], &c.r[i.a]),
            .xchg_mem, .xadd_mem => {
                const at = c.addr(i.b.mem);
                const old = try c.m.load(at, i.ty);
                const x = c.r[i.d][0];
                try c.gp(i.d, i.ty, old[0]);
                try c.m.store(c.addr(i.b.mem), i.ty, .{ if (i.op == .xchg_mem) x else x +% old[0], 0, 0, 0 });
                if (at != c.addr(i.b.mem)) return error.BadRegister;
                if (i.op == .xadd_mem) c.flags = .none;
            },
            .cas_mem => {
                const at = c.addr(i.b.mem);
                const old = try c.m.load(at, i.ty);
                if (i.a == 0) return error.BadRegister;
                if (old[0] == mask(c.r[0], i.ty)[0]) try c.m.store(at, i.ty, c.r[i.a]) else try c.gp(0, i.ty, old[0]);
                c.flags = .none;
            },
            .mfence => {},
            .jmp => pc = p.labels[i.aux],
            .jump_table => {
                const at = c.r[i.a][0];
                if (at >= @as(u64, @intCast(i.imm)) or p.code[pc + at].op != .jump_entry) return error.BadRegister;
                pc = p.labels[p.code[pc + at].aux];
            },
            .jump_entry => return error.Trap,
            .jcc => if (try c.test_(i.cc, i.float)) {
                pc = p.labels[i.aux];
            },
            .call_sym, .call_reg => {
                if (@mod(rsp, conf.call_align) != 0) return error.BadStack;
                if (p.log) |g| {
                    var r: [33]u64 = undefined;
                    for (0..32) |k| r[opt.regalloc.X86.dwarf(@intCast(k))] = c.r[k][0];
                    try g.compare(&c.m, pc - 1, rsp, &r);
                }
                var sum: u64 = if (i.op == .call_sym) i.aux else none;
                for (0..callee_args) |k| {
                    const q = argument(k);
                    const l: ir.Loc = @bitCast(q.loc);
                    const x = switch (l.kind) {
                        .gp => c.r[l.n],
                        .sse => c.r[16 + l.n],
                        .stack => try c.m.load(rsp + l.n, q.ty),
                    };
                    sum = (sum ^ mask(x, q.ty)[0]) *% 0x100000001b3;
                }
                const r = callee(&c.m, &trace, sum);
                for (0..32) |g| if (g != 4 and g != 5 and (g >= 16 or (conf.regs.saved_gp >> @intCast(g)) & 1 == 0)) {
                    c.r[g] = @splat(0xbad0_bad0_bad0_bad0 +% g);
                };
                c.r[0][0] = r;
                c.r[2][0] = ~r;
                c.flags = .none;
            },
            .ret => {
                if (c.r[4][0] != @as(u64, @bitCast(rsp)) or c.r[5][0] != @as(u64, @bitCast(rbp))) return error.BadReturn;
                for (0..16) |g| if ((conf.regs.saved_gp >> @intCast(g)) & 1 != 0 and (p.frame.saved_gp >> @intCast(g)) & 1 == 0) {
                    if (c.r[g][0] != entry[g][0]) return error.BadReturn;
                };
                return .{ .ret = c.r[0][0], .trace = trace, .mem = c.m.b[0..globals].* };
            },
            .ud2 => return error.Trap,
            .endbr => {},
            .fmov => c.r[i.d] = c.r[i.b.reg],
            .fload => c.r[i.d] = try c.m.load(c.addr(i.b.mem), i.ty),
            .fstore => try c.m.store(c.addr(i.b.mem), i.ty, c.r[i.a]),
            .gp_to_sse => c.r[i.d] = mask(c.r[i.b.reg], i.ty),
            .sse_to_gp => try c.gp(i.d, i.ty, c.r[i.a][0]),
            .zero => c.r[i.d] = zero,
            .fsqrt => c.r[i.d] = try alu(.fsqrt, i.ty, c.r[i.b.reg], zero, zero),
            .fma213 => c.r[i.d] = try fused(i.ty, c.r[i.d], c.r[i.a], c.r[i.b.reg], i.imm),
            .fcmp => c.flags = .{ .float = .{ .a = toF(i.ty, c.r[i.a][0]), .b = toF(i.ty, (try c.arg(i.b, i.ty))[0]) } },
            .cvt_int_float => c.r[i.d][0] = if (i.ty == .f32) @as(u32, @bitCast(@as(f32, @floatFromInt(ir.signExtend(@bitCast(c.r[i.b.reg][0]), i.from.bits()))))) else @bitCast(@as(f64, @floatFromInt(ir.signExtend(@bitCast(c.r[i.b.reg][0]), i.from.bits())))),
            .cvt_float_int => try c.gp(i.d, i.ty, toInt(i.ty, toF(i.from, c.r[i.b.reg][0]), false)),
            .cvt_float => c.r[i.d][0] = fromF(i.ty, toF(i.from, c.r[i.b.reg][0])),
            .splat => {
                const x = c.r[i.b.reg][0];
                c.r[i.d] = zero;
                for (0..i.ty.lanes()) |k| put(&c.r[i.d], i.ty.elem(), @intCast(k), x);
            },
            .lengthen => c.r[i.d] = lengthen(i.ty, i.from, c.r[i.b.reg], i.imm != 0),
            .unpack => {
                if (i.a != i.d or i.ty.size() != 16) return error.BadRegister;
                const x = c.r[i.a];
                const y = c.r[i.b.reg];
                var r = zero;
                for (0..i.ty.lanes()) |k| put(&r, i.ty.elem(), @intCast(k), lane(if (k & 1 == 0) x else y, i.ty.elem(), @intCast(k / 2)));
                c.r[i.d] = r;
            },
            .extract_half => c.r[i.d] = .{ c.r[i.a][2], c.r[i.a][3], 0, 0 },
            .shuffle => {
                const x = c.r[i.b.reg];
                var y = zero;
                for (0..4) |k| put(&y, .i32, @intCast(k), lane(x, .i32, @intCast((@as(u64, @bitCast(i.imm)) >> @intCast(2 * k)) & 3)));
                c.r[i.d] = y;
            },
            .vcmpeq, .vcmpgt, .vcmp, .vandn => {
                if (!conf.feat.avx and i.a != i.d) return error.BadRegister;
                const x = c.r[i.a];
                const y = c.r[i.b.reg];
                c.r[i.d] = switch (i.op) {
                    .vcmpeq => maskOf(.eq, i.ty, x, y),
                    .vcmpgt => maskOf(.sgt, i.ty, x, y),
                    .vcmp => maskOf(if (i.imm == 0) .eq else if (i.imm == 1) .ult else .ule, i.ty, x, y),
                    else => blend(x, zero, y),
                };
            },
            .vpairs => {
                if (!conf.feat.avx and i.a != i.d) return error.BadRegister;
                c.r[i.d] = pairsOf(i.ty, c.r[i.a], try c.arg(i.b, i.ty));
            },
            .vbits => {
                if (i.from.elem() == .i16) return error.Unsupported;
                try c.gp(i.d, .i32, bitsOf(i.from, c.r[i.a], false)[0]);
            },
            .vpack => {
                if (!conf.feat.avx and i.a != i.d) return error.BadRegister;
                const x = c.r[i.a];
                const y = c.r[i.b.reg];
                var z = zero;
                for (0..16) |k| {
                    const w = ir.signExtend(@bitCast(lane(if (k < 8) x else y, .i16, @intCast(k % 8))), 16);
                    put(&z, .i8, @intCast(k), @as(u64, @bitCast(std.math.clamp(w, -128, 127))));
                }
                c.r[i.d] = z;
            },
            .vblend => {
                if (!conf.feat.avx) return error.BadRegister;
                c.r[i.d] = blend(c.r[@intCast(i.imm)], c.r[i.b.reg], c.r[i.a]);
            },
            else => {
                const op: ir.Op = switch (i.op) {
                    .vmins => .smin,
                    .vmaxs => .smax,
                    .vminu => .umin,
                    .vmaxu => .umax,
                    .fadd => .fadd,
                    .fsub => .fsub,
                    .fmul => .fmul,
                    .fdiv => .fdiv,
                    .fmin => .fmin,
                    .fmax => .fmax,
                    .vadd => .add,
                    .vsub => .sub,
                    .vmul => .mul,
                    .vand => .@"and",
                    .vor => .@"or",
                    .vxor => .xor,
                    .vshl => .shl,
                    .vshr => .shr,
                    .vsar => .sar,
                    .fand, .fxor => {
                        for (&c.r[i.d], c.r[i.a], c.r[i.b.reg]) |*d, x, y| d.* = if (i.op == .fand) x & y else x ^ y;
                        const z = toF(i.ty, c.r[i.d][0]);
                        if (z != z) c.r[i.d][0] = fromF(i.ty, z);
                        continue;
                    },
                    else => return error.Unsupported,
                };
                if (!conf.feat.avx and i.a != i.d) return error.BadRegister;
                var y = try c.arg(i.b, i.ty);
                if (i.b == .imm) for (0..i.ty.lanes()) |k| put(&y, i.ty.elem(), @intCast(k), @bitCast(i.b.imm));
                c.r[i.d] = try alu(op, i.ty, c.r[i.a], y, zero);
            },
        }
    }
}

/// Argument `k` of a call on a 32-bit processor.
pub fn argument32(k: usize) Param {
    return ([callee_args]Param{
        .{ .ty = .i64, .loc = ir.Loc.gp(0) },
        .{ .ty = .i32, .loc = ir.Loc.gp(2) },
        .{ .ty = .f64, .loc = ir.Loc.sse(0), .soft = ir.Loc.stack(48) },
        .{ .ty = .i8, .loc = ir.Loc.gp(3) },
        .{ .ty = .i64, .loc = ir.Loc.stack(0) },
        .{ .ty = .f32, .loc = ir.Loc.sse(1), .soft = ir.Loc.stack(44) },
        .{ .ty = .i32, .loc = ir.Loc.stack(8) },
        .{ .ty = .i64, .loc = ir.Loc.stack(16) },
        .{ .ty = .i64, .loc = ir.Loc.stack(24) },
        .{ .ty = .f64, .loc = ir.Loc.stack(32) },
        .{ .ty = .i16, .loc = ir.Loc.stack(40) },
    })[k];
}
pub const stack_args32 = 56;
pub fn argument16(k: usize) Param {
    return ([callee_args]Param{
        .{ .ty = .i64, .loc = ir.Loc.gp(18) },
        .{ .ty = .i32, .loc = ir.Loc.gp(14) },
        .{ .ty = .i8, .loc = ir.Loc.gp(12) },
        .{ .ty = .i16, .loc = ir.Loc.gp(10) },
        .{ .ty = .i8, .loc = ir.Loc.gp(8) },
        .{ .ty = .i64, .loc = ir.Loc.stack(0) },
        .{ .ty = .i32, .loc = ir.Loc.stack(8) },
        .{ .ty = .i64, .loc = ir.Loc.stack(12) },
        .{ .ty = .i64, .loc = ir.Loc.stack(20) },
        .{ .ty = .i32, .loc = ir.Loc.stack(28) },
        .{ .ty = .i16, .loc = ir.Loc.stack(32) },
    })[k];
}
pub const stack_args16 = 34;
pub fn argument(k: usize) Param {
    const t = [_]Ty{ .i64, .i32, .f64, .i8, .i64, .f32, .i32, .i64, .i64, .f64, .i16 };
    const l = [callee_args]u32{ ir.Loc.gp(7), ir.Loc.gp(6), ir.Loc.sse(0), ir.Loc.gp(2), ir.Loc.gp(1), ir.Loc.sse(1), ir.Loc.gp(8), ir.Loc.gp(9), ir.Loc.stack(0), ir.Loc.stack(8), ir.Loc.stack(16) };
    return .{ .ty = t[k], .loc = l[k] };
}

/// Makes a random function: local variables in slots, arithmetic, memory, calls, branches, loops.
pub const Gen = struct {
    f: *ir.Func,
    r: std.Random,
    b: B = 0,
    locals: [40]struct { slot: u32, ty: Ty } = undefined,
    nl: usize = 0,
    glob: V = none,
    fixed: usize = 0, // locals that only loops write
    big: bool,
    arm: bool = false,
    /// The processor converts an f16, which is an integer here.
    halves: bool = false,
    /// Comparisons of vectors, and what comes of them; vectors of small elements in memory.
    masks: bool = false,
    cmp64: bool = false,
    wide: bool = false,
    /// For processors without vectors.
    scalar: bool = false,
    /// `fma` in all its forms.
    fused: bool = false,
    /// The type of an address; i32: a 32-bit processor, which has no vectors either; i16: AVR,
    /// which has no floats besides.
    ptr: Ty = .i64,

    const all_types = [_]Ty{ .i8, .i16, .i32, .i32, .i64, .i64, .f32, .f64, .v4f32, .v4i32, .v8f32 };
    fn anyType(g: *Gen) Ty {
        if (g.ptr == .i16) return all_types[g.r.uintLessThan(usize, 6)];
        if (g.scalar) return all_types[g.r.uintLessThan(usize, 8)];
        // ARM64 has no vectors of 32 bytes.
        const vectors: usize = if (g.ptr == .i32) 3 else @intFromBool(g.arm);
        return all_types[g.r.uintLessThan(usize, all_types.len - vectors)];
    }

    fn add(g: *Gen, i: ir.Inst) ir.Error!V {
        return g.f.append(g.b, i);
    }
    fn con(g: *Gen, ty: Ty, x: i64) ir.Error!V {
        return g.add(.{ .op = .iconst, .ty = ty, .imm = if (ty.isInt()) ir.signExtend(x, ty.bits()) else x });
    }
    fn local(g: *Gen, ty: Ty) ir.Error!u32 {
        const s = try g.f.newSlot(ty.size(), @intCast(@ctz(ty.size())));
        g.locals[g.nl] = .{ .slot = s, .ty = ty };
        g.nl += 1;
        return s;
    }
    fn addrOf(g: *Gen, s: u32) ir.Error!V {
        return g.add(.{ .op = .slot, .ty = g.ptr, .aux = s });
    }
    fn get(g: *Gen, s: u32, ty: Ty) ir.Error!V {
        return g.add(.{ .op = .load, .ty = ty, .a = try g.addrOf(s) });
    }
    fn set(g: *Gen, s: u32, ty: Ty, v: V) ir.Error!void {
        _ = try g.add(.{ .op = .store, .ty = ty, .a = try g.addrOf(s), .c = v });
    }
    fn number(g: *Gen, ty: Ty) i64 {
        if (ty == .f32) return @as(u32, @bitCast(@as(f32, @floatFromInt(g.r.intRangeAtMost(i32, -9, 9))) * 0.5));
        if (ty == .f64) return @bitCast(@as(f64, @floatFromInt(g.r.intRangeAtMost(i32, -9, 9))) * 0.25);
        return switch (g.r.uintLessThan(u32, 6)) {
            0 => 0,
            1 => 1,
            2 => g.r.intRangeAtMost(i64, -9, 9),
            3 => @as(i64, 1) << g.r.int(u6),
            4 => g.r.int(i32),
            else => g.r.int(i64),
        };
    }
    fn leaf(g: *Gen, ty: Ty) ir.Error!V {
        if (g.r.uintLessThan(u32, 4) == 0) {
            if (ty.isVec()) return g.add(.{ .op = .splat, .ty = ty, .from = ty.elem(), .a = try g.leaf(ty.elem()) });
            return g.con(ty, g.number(ty));
        }
        const from = g.r.uintLessThan(usize, g.nl);
        for (0..g.nl) |k| {
            const l = g.locals[(from + k) % g.nl];
            if (l.ty == ty) return g.get(l.slot, ty);
        }
        if (ty.isVec()) return g.add(.{ .op = .splat, .ty = ty, .from = ty.elem(), .a = try g.leaf(ty.elem()) });
        return g.con(ty, g.number(ty));
    }
    /// An address inside the globals for `ty`.
    fn place(g: *Gen, ty: Ty) ir.Error!struct { a: V, i: V, s: u8, o: i64 } {
        if (g.r.boolean()) return .{ .a = g.glob, .i = none, .s = 0, .o = g.r.uintLessThan(u32, (globals - 32) / ty.size()) * ty.size() };
        const x = try g.expr(g.ptr, 0);
        var m = try g.add(.{ .op = .@"and", .ty = g.ptr, .a = x, .b = try g.con(g.ptr, 15) });
        var from: i64 = 0;
        if (g.ptr == .i64 and g.r.uintLessThan(u32, 3) == 0) {
            // An index of 32 bits, below zero now and then.
            const k = try g.add(.{ .op = .@"and", .ty = .i32, .a = try g.expr(.i32, 0), .b = try g.con(.i32, 15) });
            const y = try g.add(.{ .op = .sub, .ty = .i32, .a = k, .b = try g.con(.i32, 2) });
            const signed = g.r.boolean();
            if (signed) from = 16;
            m = try g.add(.{ .op = if (signed) .sext else .zext, .ty = .i64, .from = .i32, .a = if (signed) y else k });
        }
        const sc: u8 = @intCast(@min(@ctz(ty.size()), 3));
        return .{ .a = g.glob, .i = m, .s = sc, .o = from + g.r.uintLessThan(u32, 8) * 8 };
    }
    /// The bits of a comparison of two vectors, straight or through a choice between them.
    fn asked(g: *Gen, ty: Ty) ir.Error!V {
        const all = [_]Ty{ .v16i8, .v8i16, .v4i32, .v4f32, .v2f64, .v2i64, .v32i8, .v16i16, .v8i32, .v8f32, .v4f64, .v4i64 };
        const t = all[g.r.uintLessThan(usize, if (g.wide) 12 else if (g.cmp64) 6 else 5)];
        var x: [2]V = undefined;
        for (&x) |*y| {
            const p = try g.place(.i64);
            y.* = try g.add(.{ .op = .load, .ty = t, .a = g.glob, .imm = 8 * g.r.uintLessThan(u32, (globals - 32) / 8) });
            // A number that may come close to what is there.
            _ = try g.add(.{ .op = .store, .ty = .i64, .a = p.a, .b = p.i, .scale = p.s, .imm = p.o, .c = try g.expr(.i64, 0) });
        }
        const cc: ir.Cc = if (t.isFloat()) ([_]ir.Cc{ .eq, .ult, .ule })[g.r.uintLessThan(usize, 3)] else if (g.r.boolean()) .eq else .sgt;
        var m = try g.add(.{ .op = .mask, .ty = t, .cc = cc, .a = x[0], .b = x[1] });
        if (g.r.uintLessThan(u32, 3) == 0) {
            const z = try g.add(.{ .op = .blend, .ty = t, .a = m, .b = x[0], .c = x[1] });
            m = try g.add(.{ .op = .mask, .ty = t, .cc = .eq, .a = z, .b = x[g.r.uintLessThan(usize, 2)] });
        }
        if (g.arm and ty == .i64 and g.r.boolean()) return g.add(.{ .op = .bits, .ty = .i64, .from = t, .a = m, .imm = 1 });
        const r = try g.add(.{ .op = .bits, .ty = .i32, .from = t, .a = m });
        return if (ty == .i32) r else g.add(.{ .op = .zext, .ty = ty, .from = .i32, .a = r });
    }
    fn cond(g: *Gen, d: u32) ir.Error!V {
        // The same variable against a few constants: one test often says how the next one goes.
        if (g.nl > g.fixed and g.r.uintLessThan(u32, 3) == 0) {
            const l = g.locals[g.fixed + g.r.uintLessThan(usize, @min(3, g.nl - g.fixed))];
            if (l.ty.isInt()) {
                const y = ([_]i64{ 0, 4, 8, 20, -1 })[g.r.uintLessThan(usize, 5)];
                return g.add(.{ .op = .icmp, .ty = l.ty, .cc = g.r.enumValue(ir.Cc), .a = try g.get(l.slot, l.ty), .b = try g.con(l.ty, y) });
            }
        }
        const ty = ([_]Ty{ .i8, .i16, .i32, .i64, .f32, .f64 })[g.r.uintLessThan(usize, if (g.ptr == .i16) 4 else 6)];
        const a = try g.expr(ty, d);
        const b = try g.expr(ty, d);
        if (ty.isInt()) return g.add(.{ .op = .icmp, .ty = ty, .cc = g.r.enumValue(ir.Cc), .a = a, .b = b });
        const cs = [_]ir.Cc{ .eq, .ne, .ult, .ule, .ugt, .uge };
        return g.add(.{ .op = .fcmp, .ty = ty, .cc = cs[g.r.uintLessThan(usize, 6)], .a = a, .b = b });
    }
    fn expr(g: *Gen, ty: Ty, d: u32) ir.Error!V {
        if (d == 0) return g.leaf(ty);
        const n = d - 1;
        if (ty.isInt() and g.r.uintLessThan(u32, 24) == 0) {
            const op = ([_]ir.Op{ .swap, .fetchadd, .cas })[g.r.uintLessThan(usize, 3)];
            const c = try g.expr(ty, n);
            const b = if (op == .cas) try g.expr(ty, n) else none;
            if (g.r.boolean()) _ = try g.add(.{ .op = .fence, .imm = g.r.uintLessThan(u32, 2) });
            var a: V = undefined;
            const k = g.r.uintLessThan(usize, g.nl);
            if (g.r.boolean() and k >= g.fixed and g.locals[k].ty == ty) a = try g.addrOf(g.locals[k].slot) else {
                const p = try g.place(ty);
                a = try g.add(.{ .op = .lea, .ty = g.ptr, .a = p.a, .b = p.i, .scale = p.s, .imm = p.o });
            }
            return g.add(.{ .op = op, .ty = ty, .a = a, .b = b, .c = c, .flags = .{ .ordered = g.r.boolean() } });
        }
        const pick = g.r.uintLessThan(u32, 16);
        if (pick < 2) return g.leaf(ty);
        if (pick == 2) {
            if ((ty == .i32 or ty == .i64) and g.r.uintLessThan(u32, 4) == 0) return g.bytes(ty);
            const p = try g.place(ty);
            return g.add(.{ .op = .load, .ty = ty, .a = p.a, .b = p.i, .scale = p.s, .imm = p.o });
        }
        if (ty.isVec()) {
            const ops: []const ir.Op = if (ty.isFloat()) &.{ .fadd, .fsub, .fmul, .fdiv } else &.{ .add, .sub, .@"and", .xor };
            return g.add(.{ .op = ops[g.r.uintLessThan(usize, ops.len)], .ty = ty, .a = try g.expr(ty, n), .b = try g.expr(ty, n) });
        }
        if (pick == 3) return g.add(.{ .op = .select, .ty = ty, .a = try g.cond(n), .b = try g.expr(ty, n), .c = try g.expr(ty, n) });
        if (ty == .f32 or ty == .f64) {
            switch (pick) {
                4 => {
                    const from: Ty = if (g.r.boolean()) .i32 else .i64;
                    return g.add(.{ .op = .sitofp, .ty = ty, .from = from, .a = try g.expr(from, n) });
                },
                5 => {
                    const o: Ty = if (ty == .f32) .f64 else .f32;
                    if (g.halves and g.r.boolean()) {
                        // By way of an f16. On x86 only an f32 becomes one, and it an f32.
                        const via: Ty = if (g.arm) o else .f32;
                        const f16_ = try g.add(.{ .op = .fptrunc, .ty = .i16, .from = via, .a = try g.expr(via, n) });
                        const wider = try g.add(.{ .op = .fpext, .ty = if (g.arm) ty else .f32, .from = .i16, .a = f16_ });
                        return g.quiet(if (g.arm or ty == .f32) wider else try g.add(.{ .op = .fpext, .ty = .f64, .from = .f32, .a = wider }));
                    }
                    return g.quiet(try g.add(.{ .op = if (ty == .f32) .fptrunc else .fpext, .ty = ty, .from = o, .a = try g.expr(o, n) }));
                },
                6 => return g.same(try g.add(.{ .op = ([_]ir.Op{ .fneg, .fabs, .fsqrt })[g.r.uintLessThan(usize, 3)], .ty = ty, .a = try g.expr(ty, n) })),
                7 => if (ty == .f32 and !g.scalar and g.ptr == .i64) {
                    const vt: Ty = if (g.r.boolean() or g.arm) .v4f32 else .v8f32;
                    return g.add(.{ .op = .extract, .ty = ty, .from = vt, .a = try g.expr(vt, n), .imm = g.r.uintLessThan(u32, vt.lanes()) });
                },
                8 => { // the greater or the smaller one
                    const x = try g.expr(ty, n);
                    const y = try g.expr(ty, n);
                    const c = try g.add(.{ .op = .fcmp, .ty = ty, .cc = if (g.r.boolean()) .ult else .ugt, .a = x, .b = y });
                    const turn = g.r.boolean();
                    return g.add(.{ .op = .select, .ty = ty, .a = c, .b = if (turn) y else x, .c = if (turn) x else y });
                },
                else => {},
            }
            if (g.fused and g.r.uintLessThan(u32, 5) == 0) return g.add(.{ .op = .fma, .ty = ty, .a = try g.expr(ty, n), .b = try g.expr(ty, n), .c = try g.expr(ty, n), .imm = g.r.uintLessThan(u32, 4) });
            const ops = [_]ir.Op{ .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax };
            return g.same(try g.add(.{ .op = ops[g.r.uintLessThan(usize, 6)], .ty = ty, .a = try g.expr(ty, n), .b = try g.expr(ty, n) }));
        }
        if (g.masks and ty.size() >= 4 and g.r.uintLessThan(u32, 12) == 0) return g.asked(ty);
        switch (pick) {
            4 => { // width change
                const from = ([_]Ty{ .i8, .i16, .i32, .i64 })[g.r.uintLessThan(usize, 4)];
                const x = try g.expr(from, n);
                if (from == ty) return x;
                if (from.size() > ty.size()) return g.add(.{ .op = .trunc, .ty = ty, .from = from, .a = x });
                return g.add(.{ .op = if (g.r.boolean()) .zext else .sext, .ty = ty, .from = from, .a = x });
            },
            5 => {
                const c = try g.cond(n);
                return if (ty == .i8) c else g.add(.{ .op = .zext, .ty = ty, .from = .i8, .a = c });
            },
            6, 7 => { // division by something that is not zero
                const signed = g.r.boolean();
                const op: ir.Op = if (g.r.boolean()) (if (signed) .sdiv else .udiv) else if (signed) .srem else .urem;
                const a = try g.expr(ty, n);
                const y = if (g.r.uintLessThan(u32, 3) != 0) blk: {
                    var k = ir.signExtend(g.number(ty), ty.bits());
                    if (k == 0 or k == -1) k = 7;
                    break :blk try g.con(ty, k);
                } else blk: {
                    const m = try g.add(.{ .op = .@"and", .ty = ty, .a = try g.expr(ty, n), .b = try g.con(ty, 31) });
                    break :blk try g.add(.{ .op = .add, .ty = ty, .a = m, .b = try g.con(ty, 1) });
                };
                return g.add(.{ .op = op, .ty = ty, .a = a, .b = y });
            },
            8, 9 => {
                const op = ([_]ir.Op{ .shl, .shr, .sar })[g.r.uintLessThan(usize, 3)];
                const y = if (g.r.boolean()) try g.con(ty, g.r.uintLessThan(u32, ty.bits())) else try g.add(.{ .op = .@"and", .ty = ty, .a = try g.expr(ty, n), .b = try g.con(ty, ty.bits() - 1) });
                return g.add(.{ .op = op, .ty = ty, .a = try g.expr(ty, n), .b = y });
            },
            10 => {
                if (ty.size() < 4) return g.add(.{ .op = if (g.r.boolean()) .neg else .not, .ty = ty, .a = try g.expr(ty, n) });
                if (g.r.uintLessThan(u32, 4) == 0) { // the bits turned around
                    const x = try g.expr(ty, n);
                    if (g.r.boolean()) return g.turnedBy(ty, x, n);
                    const k = 1 + g.r.uintLessThan(u32, ty.bits() - 1);
                    const l = try g.add(.{ .op = .shl, .ty = ty, .a = x, .b = try g.con(ty, k) });
                    const h = try g.add(.{ .op = .shr, .ty = ty, .a = x, .b = try g.con(ty, ty.bits() - k) });
                    return g.add(.{ .op = .@"or", .ty = ty, .a = if (k & 1 == 0) l else h, .b = if (k & 1 == 0) h else l });
                }
                const ops = [_]ir.Op{ .neg, .not, .clz, .ctz, .popcnt, .bswap };
                return g.add(.{ .op = ops[g.r.uintLessThan(usize, 6)], .ty = ty, .a = try g.expr(ty, n) });
            },
            11 => if (ty.size() >= 4 and g.ptr != .i16) {
                const from: Ty = if (g.r.boolean()) .f32 else .f64;
                return g.add(.{ .op = .fptosi, .ty = ty, .from = from, .a = try g.expr(from, n) });
            },
            else => {},
        }
        const ops = [_]ir.Op{ .add, .add, .sub, .mul, .@"and", .@"or", .xor };
        return g.add(.{ .op = ops[g.r.uintLessThan(usize, ops.len)], .ty = ty, .a = try g.expr(ty, n), .b = try g.expr(ty, n) });
    }
    /// The bits of `x` turned around by a distance that is no constant; now and then with a mistake.
    fn turnedBy(g: *Gen, ty: Ty, x: V, n: u32) ir.Error!V {
        const few: Ty = if (g.r.boolean()) ty else .i8;
        const all = try g.con(few, ty.bits() - 1);
        const k = try g.add(.{ .op = .@"and", .ty = few, .a = try g.expr(few, n), .b = all });
        const back = switch (g.r.uintLessThan(u32, 8)) {
            0, 1, 2 => try g.add(.{ .op = .neg, .ty = few, .a = k }),
            3, 4 => try g.add(.{ .op = .sub, .ty = few, .a = try g.con(few, ty.bits()), .b = k }),
            5, 6 => blk: {
                const o = try g.add(.{ .op = .not, .ty = few, .a = k });
                const m = try g.add(.{ .op = .@"and", .ty = few, .a = o, .b = all });
                break :blk try g.add(.{ .op = .add, .ty = few, .a = m, .b = try g.con(few, 1) });
            },
            else => try g.add(.{ .op = .not, .ty = few, .a = k }),
        };
        var by = [_]V{ k, try g.add(.{ .op = .@"and", .ty = few, .a = back, .b = all }) };
        if (few != ty) for (&by) |*y| {
            y.* = try g.add(.{ .op = .zext, .ty = ty, .from = few, .a = y.* });
        };
        const left = g.r.uintLessThan(usize, 2);
        const l = try g.add(.{ .op = .shl, .ty = ty, .a = x, .b = by[left] });
        const h = try g.add(.{ .op = .shr, .ty = ty, .a = x, .b = by[1 - left] });
        return g.add(.{ .op = ([_]ir.Op{ .@"or", .@"or", .@"or", .xor })[g.r.uintLessThan(usize, 4)], .ty = ty, .a = l, .b = h });
    }
    /// A number from bytes, or from pairs of them, in either order; now and then with a mistake.
    fn bytes(g: *Gen, ty: Ty) ir.Error!V {
        const each: Ty = if (g.r.uintLessThan(u32, 4) == 0) .i16 else .i8;
        const p = try g.place(each);
        const n = ([_]u32{ 2, 4, 8 })[g.r.uintLessThan(usize, 3)] / each.size();
        if (n * each.size() > ty.size()) return g.leaf(ty);
        const back = g.r.boolean();
        const odd = g.r.uintLessThan(u32, 4 * n);
        var x: V = none;
        for (0..n) |k| {
            const at = if (k == odd) 0 else k;
            const l = try g.add(.{ .op = .load, .ty = each, .a = p.a, .b = p.i, .scale = p.s, .imm = p.o + @as(i64, @intCast(at * each.size())) });
            const w = try g.add(.{ .op = if (g.r.uintLessThan(u32, 8) == 0) .sext else .zext, .ty = ty, .from = each, .a = l });
            const to = (if (back) n - 1 - k else k) * each.bits();
            const y = try g.add(.{ .op = .shl, .ty = ty, .a = w, .b = try g.con(ty, @intCast(to)) });
            x = if (x == none) y else try g.add(.{ .op = if (g.r.boolean()) .@"or" else .add, .ty = ty, .a = x, .b = y });
        }
        return x;
    }
    /// The other way round.
    fn unbytes(g: *Gen) ir.Error!void {
        const ty: Ty = if (g.r.boolean()) .i32 else .i64;
        const each: Ty = if (g.r.uintLessThan(u32, 4) == 0) .i16 else .i8;
        const x = try g.expr(ty, 2);
        const p = try g.place(each);
        const n = ty.size() / each.size();
        const back = g.r.boolean();
        const odd = g.r.uintLessThan(u32, 4 * n);
        for (0..n) |k| {
            const at = if (k == odd) 0 else k;
            const to = (if (back) n - 1 - k else k) * each.bits();
            const y = try g.add(.{ .op = .shr, .ty = ty, .a = x, .b = try g.con(ty, @intCast(to)) });
            const c = try g.add(.{ .op = .trunc, .ty = each, .from = ty, .a = y });
            _ = try g.add(.{ .op = .store, .ty = each, .a = p.a, .b = p.i, .scale = p.s, .imm = p.o + @as(i64, @intCast(at * each.size())), .c = c });
        }
    }
    /// A number made from one of the other size: many processors leave in a NaN what it carried,
    /// and some do nothing at all. The addition makes every NaN the same one.
    fn quiet(g: *Gen, x: V) ir.Error!V {
        if (!g.scalar and g.ptr == .i64) return x;
        const ty = g.f.insts[x].ty;
        return g.add(.{ .op = .fadd, .ty = ty, .a = x, .b = try g.con(ty, 0) });
    }
    /// The same for what may change only the sign of a NaN.
    fn same(g: *Gen, x: V) ir.Error!V {
        if (!g.scalar) return g.quiet(x);
        const ty = g.f.insts[x].ty;
        return g.add(.{ .op = .fadd, .ty = ty, .a = x, .b = try g.leaf(ty) });
    }
    fn argumentOf(g: *const Gen, k: usize) Param {
        return if (g.ptr == .i16) argument16(k) else if (g.ptr == .i32) argument32(k) else argument(k);
    }
    fn goto(g: *Gen, t: B) ir.Error!void {
        _ = try g.add(.{ .op = .br });
        g.f.blocks[g.b].succ = .{ t, none };
    }
    fn branch(g: *Gen, c: V, t: B, e: B) ir.Error!void {
        _ = try g.add(.{ .op = .cbr, .a = c });
        g.f.blocks[g.b].succ = .{ t, e };
    }
    fn assign(g: *Gen, d: u32) ir.Error!void {
        const k = g.fixed + g.r.uintLessThan(usize, g.nl - g.fixed);
        const l = g.locals[k];
        try g.set(l.slot, l.ty, try g.expr(l.ty, d));
    }
    fn stmt(g: *Gen, depth: u32) ir.Error!void {
        switch (g.r.uintLessThan(u32, if (depth == 0) 7 else 14)) {
            11, 12 => if (g.r.uintLessThan(u32, 4) == 0) try g.walk() else try g.array(),
            13 => {
                // Successor 0 for what is outside, and up to five others.
                const n = 1 + g.r.uintLessThan(u32, 6);
                const list = 1 + g.r.uintLessThan(u32, 20);
                const small = try g.add(.{ .op = .@"and", .ty = .i64, .a = try g.expr(.i64, 2), .b = try g.con(.i64, 31) });
                const at = try g.f.newExtra(2 + n + list);
                g.f.extra[at] = n;
                g.f.extra[at + 1] = list;
                const first = g.f.nb;
                for (0..n) |k| g.f.extra[at + 2 + k] = try g.f.newBlock();
                for (0..list) |k| g.f.extra[at + 2 + n + k] = g.r.uintLessThan(u32, n);
                const end = try g.f.newBlock();
                _ = try g.add(.{ .op = .table, .ty = .i64, .a = small, .aux = at });
                for (0..n) |k| {
                    g.b = @intCast(first + k);
                    if (g.r.uintLessThan(u32, 4) != 0) try g.assign(2);
                    try g.goto(end);
                }
                g.b = end;
            },
            0...3 => try g.assign(3),
            4, 5 => {
                if (g.r.uintLessThan(u32, 6) == 0) return g.unbytes();
                const ty = g.anyType();
                const v = try g.expr(ty, 2);
                const p = try g.place(ty);
                _ = try g.add(.{ .op = .store, .ty = ty, .a = p.a, .b = p.i, .scale = p.s, .imm = p.o, .c = v });
            },
            6 => {
                var a: [callee_args]V = undefined;
                const small = g.ptr == .i32;
                const tiny = g.ptr == .i16;
                for (&a, 0..) |*x, k| x.* = try g.expr(g.argumentOf(k).ty, 1);
                const at = try g.f.newExtra(ir.Call.words + 2 * callee_args);
                const v = try g.add(.{ .op = .call, .ty = .i64, .aux = 5, .info = at });
                g.f.call(v).* = .{ .gp_clobber = if (g.arm) 0x4007_ffff else 0x07c7, .sse_clobber = if (g.arm) 0xffff_00ff else 0xffff, .ret = .{ ir.Loc.gp(0), ir.Loc.gp(2) }, .stack_size = 24, .noreturn_ = 0, .nargs = callee_args };
                if (small) {
                    const c = g.f.call(v);
                    c.gp_clobber = 0x500f;
                    c.sse_clobber = 0x00ff;
                    c.ret = .{ ir.Loc.gp(0), none };
                    c.stack_size = stack_args32;
                }
                if (tiny) {
                    const c = g.f.call(v);
                    c.gp_clobber = opt.avr.call_clobber;
                    c.sse_clobber = 0;
                    c.ret = .{ ir.Loc.gp(18), none };
                    c.stack_size = stack_args16;
                }
                for (a, 0..) |x, k| {
                    g.f.args(v)[2 * k] = x;
                    g.f.args(v)[2 * k + 1] = g.argumentOf(k).loc;
                }
                var x = v;
                if (g.r.boolean() and !small and !tiny) x = try g.add(.{ .op = .callres, .ty = .i64, .a = v });
                for (g.fixed..g.nl) |k| if (g.locals[k].ty == .i64) return g.set(g.locals[k].slot, .i64, x);
            },
            7, 8 => {
                const k = g.fixed + g.r.uintLessThan(usize, g.nl - g.fixed);
                const l = g.locals[k];
                if (l.ty == .f32 or l.ty == .f64) { // if (x > l) l = x
                    const in = try g.f.newBlock();
                    const end = try g.f.newBlock();
                    const x = try g.expr(l.ty, 2);
                    try g.branch(try g.add(.{ .op = .fcmp, .ty = l.ty, .cc = if (g.r.boolean()) .ult else .ugt, .a = x, .b = try g.get(l.slot, l.ty) }), in, end);
                    g.b = in;
                    try g.set(l.slot, l.ty, x);
                    try g.goto(end);
                    g.b = end;
                    return;
                }
                const t = try g.f.newBlock();
                const e = try g.f.newBlock();
                const end = try g.f.newBlock();
                try g.branch(try g.cond(1), t, e);
                g.b = t;
                try g.body(depth - 1);
                try g.goto(end);
                g.b = e;
                if (g.r.boolean()) try g.body(depth - 1);
                try g.goto(end);
                g.b = end;
            },
            else => { // while (i < n) : (i += 1)
                if (g.fixed == 3) return g.assign(3);
                const c = g.locals[g.fixed];
                g.fixed += 1;
                defer g.fixed -= 1;
                const head = try g.f.newBlock();
                const in = try g.f.newBlock();
                const end = try g.f.newBlock();
                try g.set(c.slot, c.ty, try g.con(c.ty, 0));
                try g.goto(head);
                g.b = head;
                const cc: ir.Cc = if (g.r.boolean()) .ult else .slt;
                try g.branch(try g.add(.{ .op = .icmp, .ty = c.ty, .cc = cc, .a = try g.get(c.slot, c.ty), .b = try g.con(c.ty, g.r.uintLessThan(u32, 7)) }), in, end);
                g.b = in;
                try g.body(depth - 1);
                if (g.r.uintLessThan(u32, 3) == 0) {
                    const on = try g.f.newBlock();
                    try g.branch(try g.cond(1), end, on);
                    g.b = on;
                }
                try g.set(c.slot, c.ty, try g.add(.{ .op = .add, .ty = c.ty, .a = try g.get(c.slot, c.ty), .b = try g.con(c.ty, 1), .flags = .{ .nsw = cc == .slt } }));
                try g.goto(head);
                g.b = end;
            },
        }
    }
    fn compared(g: *Gen, ty: Ty, x: V, y: V) ir.Error!V {
        if (ty.isInt()) return g.add(.{ .op = .icmp, .ty = ty, .cc = g.r.enumValue(ir.Cc), .a = x, .b = y });
        const cs = [_]ir.Cc{ .eq, .ne, .ult, .ule, .ugt, .uge };
        return g.add(.{ .op = .fcmp, .ty = ty, .cc = cs[g.r.uintLessThan(usize, 6)], .a = x, .b = y });
    }
    fn shorter(g: *Gen, ty: Ty) Ty {
        return ([_]Ty{ .i8, .i16, .i32 })[g.r.uintLessThan(usize, if (ty == .i64) 3 else 2)];
    }
    /// a[i], of an array of `ty`.
    fn element(g: *Gen, ty: Ty, a: V, i: V) ir.Error!V {
        const size = ty.size();
        return g.add(.{ .op = .load, .ty = ty, .a = a, .b = i, .scale = @intCast(@ctz(size)), .imm = if (g.r.boolean()) 0 else g.r.uintLessThan(u32, 16 / size) * size });
    }
    /// The same from an array of something shorter.
    fn short(g: *Gen, ty: Ty, a: V, i: V) ir.Error!V {
        const from = g.shorter(ty);
        return g.add(.{ .op = if (g.r.boolean()) .sext else .zext, .ty = ty, .from = from, .a = try g.element(from, a, i) });
    }
    /// for (from..to) |i| x[i] = ... y[i] ..., over arrays that may overlap; sums on the side.
    fn array(g: *Gen) ir.Error!void {
        if (g.fixed == 3) return;
        const ty = ([_]Ty{ .i8, .i16, .i32, .i32, .i64, .f32, .f64 })[g.r.uintLessThan(usize, if (g.ptr == .i16) 5 else 7)];
        const size = ty.size();
        const s = try g.f.newSlot(8, 3);
        const sum = for (0..g.nl) |_| {
            const k = g.r.uintLessThan(usize, g.nl);
            if (k >= g.fixed and g.locals[k].ty == ty) break g.locals[k].slot;
        } else none;
        var at: [3]V = undefined;
        for (&at) |*a| {
            a.* = g.glob;
            if (g.r.boolean()) {
                const m = try g.add(.{ .op = .@"and", .ty = g.ptr, .a = try g.expr(g.ptr, 1), .b = try g.con(g.ptr, 0x78) });
                a.* = try g.add(.{ .op = .add, .ty = g.ptr, .a = g.glob, .b = m });
            }
        }
        // Loop bodies read variables that are written nowhere inside.
        const other = try g.leaf(ty);
        const from = g.r.uintLessThan(u32, 3);
        const most = (globals - 128 - 16) / size;
        const to = if (g.r.boolean()) try g.con(g.ptr, from + 1 + g.r.uintLessThan(u32, most - from)) else blk: {
            const m = try g.add(.{ .op = .@"and", .ty = g.ptr, .a = try g.expr(g.ptr, 1), .b = try g.con(g.ptr, (std.math.floorPowerOfTwo(u32, most) - 1)) });
            break :blk m;
        };
        const head = try g.f.newBlock();
        const in = try g.f.newBlock();
        const end = try g.f.newBlock();
        // The counter may have 32 bits, as in C.
        const it: Ty = if (g.ptr == .i64 and g.r.uintLessThan(u32, 3) == 0) .i32 else g.ptr;
        const signed = g.r.boolean();
        const limit = if (it == g.ptr) to else try g.add(.{ .op = .trunc, .ty = it, .from = g.ptr, .a = to });
        try g.set(s, it, try g.con(it, from));
        try g.goto(head);
        g.b = head;
        try g.branch(try g.add(.{ .op = .icmp, .ty = it, .cc = if (signed) .slt else .ult, .a = try g.get(s, it), .b = limit }), in, end);
        g.b = in;
        const count = try g.get(s, it);
        const i = if (it == g.ptr) count else try g.add(.{ .op = if (signed) .sext else .zext, .ty = g.ptr, .from = it, .a = count });
        const sc: u8 = @intCast(@ctz(size));
        const ops: []const ir.Op = if (ty.isInt()) &.{ .add, .sub, .xor, .@"and", .@"or", .mul } else &.{ .fadd, .fsub, .fmul, .fmin, .fmax };
        for (0..1 + g.r.uintLessThan(usize, 2)) |_| {
            var x = other;
            for (0..1 + g.r.uintLessThan(usize, 3)) |_| {
                if (ty.isInt() and g.r.uintLessThan(u32, 5) == 0) {
                    const op = ([_]ir.Op{ .shl, .shr, .sar })[g.r.uintLessThan(usize, 3)];
                    x = try g.add(.{ .op = op, .ty = ty, .a = x, .b = try g.con(ty, g.r.uintLessThan(u32, ty.bits())) });
                }
                const y = switch (g.r.uintLessThan(u32, if (ty == .i32 or ty == .i64) 6 else 4)) {
                    0 => try g.con(ty, g.number(ty)),
                    4 => try g.short(ty, at[g.r.uintLessThan(usize, 3)], i),
                    5 => blk: {
                        // 1 where a shorter element is smaller, or whatever, than something else.
                        const less = g.shorter(ty);
                        const p = try g.element(less, at[g.r.uintLessThan(usize, 3)], i);
                        const q = if (g.r.boolean()) try g.element(less, at[g.r.uintLessThan(usize, 3)], i) else try g.con(less, g.number(less));
                        break :blk try g.add(.{ .op = .zext, .ty = ty, .from = .i8, .a = try g.compared(less, p, q) });
                    },
                    else => try g.add(.{ .op = .load, .ty = ty, .a = at[g.r.uintLessThan(usize, 3)], .b = i, .scale = sc, .imm = if (g.r.boolean()) 0 else g.r.uintLessThan(u32, 16 / size) * size }),
                };
                const old = x;
                if (ty == .i32 and !g.scalar and g.ptr == .i64 and sum != none and g.r.uintLessThan(u32, 6) == 0) {
                    // A product of shorter numbers, added up.
                    const p = try g.short(ty, at[g.r.uintLessThan(usize, 3)], i);
                    const q = if (g.r.uintLessThan(u32, 4) == 0) p else try g.short(ty, at[g.r.uintLessThan(usize, 3)], i);
                    const m = try g.add(.{ .op = .mul, .ty = ty, .a = p, .b = q });
                    try g.set(sum, ty, try g.add(.{ .op = .add, .ty = ty, .a = try g.get(sum, ty), .b = m }));
                }
                x = if (g.fused and !ty.isInt() and g.r.uintLessThan(u32, 3) == 0)
                    try g.add(.{ .op = .fma, .ty = ty, .a = x, .b = y, .c = other, .imm = g.r.uintLessThan(u32, 4) })
                else
                    try g.add(.{ .op = ops[g.r.uintLessThan(usize, ops.len)], .ty = ty, .a = x, .b = y });
                if (g.r.uintLessThan(u32, 4) == 0) {
                    // One of two by a comparison: the greater or smaller one, or any.
                    const c = try g.compared(ty, x, y);
                    x = switch (g.r.uintLessThan(u32, 4)) {
                        0 => try g.add(.{ .op = .select, .ty = ty, .a = c, .b = x, .c = y }),
                        1 => try g.add(.{ .op = .select, .ty = ty, .a = c, .b = y, .c = x }),
                        2 => try g.add(.{ .op = .select, .ty = ty, .a = c, .b = old, .c = x }),
                        else => if (ty == .i8) c else if (ty.isInt()) try g.add(.{ .op = .zext, .ty = ty, .from = .i8, .a = c }) else x,
                    };
                }
            }
            if (g.r.uintLessThan(u32, 3) != 0) {
                _ = try g.add(.{ .op = .store, .ty = ty, .a = at[g.r.uintLessThan(usize, 3)], .b = i, .scale = sc, .imm = if (g.r.boolean()) 0 else g.r.uintLessThan(u32, 16 / size) * size, .c = x });
            } else if (sum != none and ty.isInt()) {
                if (g.r.uintLessThan(u32, 3) == 0) {
                    const so = try g.get(sum, ty);
                    const c = try g.compared(ty, so, x);
                    const swap = g.r.boolean();
                    try g.set(sum, ty, try g.add(.{ .op = .select, .ty = ty, .a = c, .b = if (swap) x else so, .c = if (swap) so else x }));
                    continue;
                }
                const all = [_]ir.Op{ .add, .xor, .@"or", .@"and" };
                try g.set(sum, ty, try g.add(.{ .op = all[g.r.uintLessThan(usize, 4)], .ty = ty, .a = try g.get(sum, ty), .b = x }));
            }
        }
        if (g.ptr == .i64 and ty == .i64 and sum != none and g.r.boolean()) {
            const m = try g.add(.{ .op = .add, .ty = .i64, .a = i, .b = try g.con(.i64, g.r.uintLessThan(u32, 3)) });
            const w = try g.add(.{ .op = .mul, .ty = .i64, .a = m, .b = try g.con(.i64, ([_]i64{ 6, 7, 24, -40 })[g.r.uintLessThan(usize, 4)]) });
            try g.set(sum, .i64, try g.add(.{ .op = .xor, .ty = .i64, .a = try g.get(sum, .i64), .b = w }));
        }
        try g.set(s, it, try g.add(.{ .op = .add, .ty = it, .a = count, .b = try g.con(it, 1), .flags = .{ .nsw = signed } }));
        try g.goto(head);
        g.b = end;
    }
    /// while (n--) *d++ = *s++ op k, or up to an end; one or two pointers, perhaps a sum.
    fn walk(g: *Gen) ir.Error!void {
        if (g.fixed == 3 or g.ptr != .i64) return;
        const ty = ([_]Ty{ .i8, .i16, .i32, .i64, .f32 })[g.r.uintLessThan(usize, 5)];
        const size = ty.size();
        const from = g.glob;
        const far = try g.add(.{ .op = .@"and", .ty = .i64, .a = try g.expr(.i64, 1), .b = try g.con(.i64, 0x38) });
        const to = try g.add(.{ .op = .add, .ty = .i64, .a = g.glob, .b = far });
        const most = 128 / size;
        const n = try g.add(.{ .op = .@"and", .ty = .i64, .a = try g.expr(.i64, 1), .b = try g.con(.i64, most - 1) });
        const other = try g.leaf(ty);
        const p = try g.f.newSlot(8, 3);
        const q = try g.f.newSlot(8, 3);
        const c = try g.f.newSlot(8, 3);
        const down = g.r.boolean();
        const half = g.r.boolean();
        const ct: Ty = if (down and half) .i32 else .i64;
        try g.set(p, .i64, from);
        try g.set(q, .i64, to);
        const last = try g.add(.{ .op = .lea, .ty = .i64, .a = from, .b = n, .scale = @intCast(@ctz(size)) });
        if (down) try g.set(c, ct, if (half) try g.add(.{ .op = .trunc, .ty = .i32, .from = .i64, .a = n }) else n);
        const head = try g.f.newBlock();
        const in = try g.f.newBlock();
        const end = try g.f.newBlock();
        try g.goto(head);
        g.b = head;
        if (down) {
            const x = try g.get(c, ct);
            if (g.r.boolean()) {
                try g.set(c, ct, try g.add(.{ .op = .add, .ty = ct, .a = x, .b = try g.con(ct, -1) }));
                try g.branch(try g.add(.{ .op = .icmp, .ty = ct, .cc = .ne, .a = x, .b = try g.con(ct, 0) }), in, end);
                g.b = in;
            } else {
                const sign = g.r.boolean();
                try g.branch(try g.add(.{ .op = .icmp, .ty = ct, .cc = if (sign) .sgt else .ne, .a = x, .b = try g.con(ct, 0) }), in, end);
                g.b = in;
                try g.set(c, ct, try g.add(.{ .op = .add, .ty = ct, .a = x, .b = try g.con(ct, -1), .flags = .{ .nsw = sign } }));
            }
        } else {
            try g.branch(try g.add(.{ .op = .icmp, .ty = .i64, .cc = if (g.r.boolean()) .ne else .ult, .a = try g.get(p, .i64), .b = last }), in, end);
            g.b = in;
        }
        const a = try g.get(p, .i64);
        const b = try g.get(q, .i64);
        var x = try g.add(.{ .op = .load, .ty = ty, .a = a });
        // Times one it stays what it is, but only of numbers that were computed: others may be signaling.
        if (g.r.boolean() or !ty.isInt()) x = try g.add(.{ .op = if (ty.isInt()) .xor else .fadd, .ty = ty, .a = x, .b = try g.add(.{ .op = .load, .ty = ty, .a = b }) });
        x = try g.add(.{ .op = if (ty.isInt()) .add else .fmul, .ty = ty, .a = x, .b = other });
        _ = try g.add(.{ .op = .store, .ty = ty, .a = if (g.r.uintLessThan(u32, 4) == 0) a else b, .c = x });
        try g.set(p, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = a, .b = try g.con(.i64, size) }));
        try g.set(q, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = b, .b = try g.con(.i64, size) }));
        try g.goto(head);
        g.b = end;
    }
    fn body(g: *Gen, depth: u32) ir.Error!void {
        for (0..1 + g.r.uintLessThan(usize, if (g.big) 6 else 3)) |_| try g.stmt(depth);
    }
    pub fn run(g: *Gen) ir.Error!void {
        g.b = try g.f.newBlock();
        var ps: [params.len]V = undefined;
        const list = if (g.ptr == .i16) params16 else if (g.ptr == .i32) params32 else params;
        for (list, &ps) |p, *v| v.* = try g.add(.{ .op = .param, .ty = p.ty, .aux = p.loc });
        g.glob = ps[0];
        for ([_]Ty{ .i64, .i32, .i8 }) |ty| try g.set(try g.local(ty), ty, try g.con(ty, 0));
        g.fixed = 0;
        for (list[1..], ps[1..]) |p, v| try g.set(try g.local(p.ty), p.ty, v);
        for (0..if (g.big) 24 else 5) |_| {
            const ty = g.anyType();
            const x = try g.leaf(ty);
            try g.set(try g.local(ty), ty, x);
        }
        try g.body(3);
        try g.body(3);
        // Everything still in a variable counts.
        var x = try g.con(.i64, 0);
        for (g.locals[0..g.nl]) |l| {
            var v = try g.get(l.slot, l.ty);
            var ty = l.ty;
            if (ty.isVec()) {
                v = try g.add(.{ .op = .extract, .ty = ty.elem(), .from = ty, .a = v, .imm = ty.lanes() - 1 });
                ty = ty.elem();
            }
            if (!ty.isInt()) {
                v = try g.add(.{ .op = .bitcast, .ty = Ty.int(ty.size()), .from = ty, .a = v });
                ty = Ty.int(ty.size());
            }
            if (ty != .i64) v = try g.add(.{ .op = .zext, .ty = .i64, .from = ty, .a = v });
            x = try g.add(.{ .op = .mul, .ty = .i64, .a = try g.add(.{ .op = .xor, .ty = .i64, .a = x, .b = v }), .b = try g.con(.i64, 0x100000001b3) });
        }
        const at = try g.f.newExtra(3);
        g.f.extra[at..][0..3].* = .{ 1, x, ir.Loc.gp(0) };
        _ = try g.add(.{ .op = .ret, .aux = at });
    }
};

pub const Stats = struct { ran: u32 = 0, vectors: u32 = 0, skipped: u32 = 0, unsupported: u32 = 0, before: u64 = 0, after: u64 = 0, pass: []const u8 = "" };

/// One seed; false when it says nothing (ran too long, or trapped as written).
pub fn check(mem: []align(16) u8, seed: u64, stats: *Stats, verbose: ?*std.Io.Writer, arm: bool) !void {
    return checkOrder(mem, seed, stats, verbose, arm, false);
}
/// `most`: the most significant byte comes first, and there are no vectors to compute with.
fn checkOrder(mem: []align(16) u8, seed: u64, stats: *Stats, verbose: ?*std.Io.Writer, arm: bool, most: bool) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 });
    const avx = !arm and r.boolean();
    f.big = most;
    var g: Gen = .{ .f = &f, .r = r, .big = seed % 3 == 0, .arm = arm, .halves = arm or avx, .masks = !most, .cmp64 = avx or (arm and !most), .wide = avx, .fused = true, .scalar = most };
    try g.run();
    try opt.cfg.analyze(&f, &s);
    if (verbose) |w| {
        try w.writeAll("== as written\n");
        try opt.print.write(&f, w);
    }
    var in: [3]Inputs = undefined;
    var want: [3]Outcome = undefined;
    for (&in, &want, 0..) |*x, *o, k| {
        x.* = .{ @bitCast(base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, @floatFromInt(r.int(i8))))), @bitCast(@as(f64, @floatFromInt(r.int(i16))) / 3), r.int(u64), r.int(u32) };
        if (k == 1) x[1] = 3;
        o.* = interpret(&f, &s, x.*, 400_000, arm) catch |e| switch (e) {
            error.TooLong, error.Trap => {
                stats.skipped += 1;
                return;
            },
            else => return e,
        };
    }
    const Watch = struct {
        f: *ir.Func,
        s: *ir.Scratch,
        in: []const Inputs,
        want: []const Outcome,
        w: ?*std.Io.Writer,
        stats: *Stats,
        arm: bool,
        pub fn after(t: @This(), name: []const u8) !void {
            t.stats.pass = name;
            if (t.w) |w| {
                try w.print("== after {s}\n", .{name});
                try opt.print.write(t.f, w);
                try w.flush();
            }
            for (t.in, t.want) |x, o| {
                const got = try interpret(t.f, t.s, x, 2_000_000, t.arm);
                if (!std.meta.eql(got, o)) return error.WrongAfterPass;
            }
        }
    };
    try opt.optimizeWith(&f, &s, if (most) .{ .bytes = 0, .tables = seed % 4 != 0, .unaligned = true, .widen = true } else .{ .bytes = if (avx) 32 else 16, .mul32 = true, .small = avx, .tables = seed % 4 != 0, .masks = true, .cmp64 = avx or arm, .unaligned = true, .widen = true, .dot = !arm }, Watch{ .f = &f, .s = &s, .in = &in, .want = &want, .w = verbose, .stats = stats, .arm = arm });
    stats.pass = "code generation";
    for (f.insts[0..f.n]) |*i| if (i.op == .load and i.ty.isVec() and i.b != none and i.block != none) {
        stats.vectors += 1;
        break;
    };
    if (arm) return checkArm(&f, &s, &in, &want, stats, verbose, r);
    const conf: emit.Config = .{
        .regs = .{ .saved_gp = 0xf808, .avx = avx, .bmi2 = avx },
        .feat = .{ .avx = avx, .avx2 = avx, .fma = avx, .bmi2 = avx, .sse41 = avx or seed % 3 != 0, .popcnt = true, .lzcnt = true, .bmi = true },
        .in_align = 16,
        .call_align = if (avx) 32 else 16,
        .landing = avx,
        .twice = avx,
    };
    var p: Program = .{ .code = try s.take(emit.M, 100000), .labels = try s.fill(u32, 4000, none) };
    try opt.select.run(&f, &s, conf.feat);
    if (verbose) |w| {
        try w.writeAll("== selected\n");
        try opt.print.write(&f, w);
    }
    const ra = opt.regalloc.run(&f, &s, conf.regs) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    _ = try emit.run(&f, &s, conf, &ra, &p);
    if (verbose) |w| {
        try w.writeAll("== allocated\n");
        try opt.print.write(&f, w);
        for (ra.reg[0..f.n], ra.slot[0..f.n], 0..) |g1, sl, v| if (g1 != 0xff or sl != none) try w.print("%{d}: r{d} slot {d}\n", .{ v, g1, @as(i32, @bitCast(sl)) });
        for (p.code[0..p.n], 0..) |m, k| {
            for (p.labels, 0..) |l, b| if (l == k) try w.print("b{d}:\n", .{b});
            try w.print("  {d}: {s}.{s} {s} d={d} a={d} b={any} imm={d} aux={d}\n", .{ k, @tagName(m.op), @tagName(m.ty), @tagName(m.cc), m.d, m.a, m.b, m.imm, @as(i32, @bitCast(m.aux)) });
        }
        try w.flush();
    }
    for (in, want) |x, o| {
        const got = try simulate(&p, &s, conf, x, 4_000_000);
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

// ARM64.

const as = opt.arm64.as;
/// Collects ARM64 instructions, and their words.
pub const Program64 = struct {
    code: []as.M,
    n: usize = 0,
    labels: []u32,
    words: opt.arm64.Words,
    points: []u32 = &.{},
    log: ?*Log = null,
    /// The most significant byte comes first in memory.
    big: bool = false,

    pub fn point(p: *Program64, k: u32, _: bool) ir.Error!void {
        p.points[k] = @intCast(p.n);
    }

    pub fn label(p: *Program64, b: B) ir.Error!void {
        p.labels[b] = @intCast(p.n);
        try p.words.label(b);
    }
    pub fn inst(p: *Program64, m: as.M) ir.Error!void {
        if (p.n == p.code.len) return error.NoSpace;
        p.code[p.n] = m;
        p.n += 1;
        try p.words.inst(m);
    }
};

const Cpu64 = struct {
    r: [64]Val = undefined,
    sp: i64 = 0,
    m: Mem = .{},
    /// negative, zero, carry, overflow; null: nobody has set them
    f: ?[4]bool = null,

    fn x(c: *const Cpu64, g: u8, ty: Ty) Val {
        if (g == 31) return zero;
        return mask(c.r[g], if (ty == .i64 or ty.isSse()) ty else .i32);
    }
    fn at(c: *const Cpu64, g: u8) i64 {
        return if (g == 31) c.sp else @bitCast(c.r[g][0]);
    }
    fn set(c: *Cpu64, g: u8, ty: Ty, v: u64) Failure!void {
        if (g == 18 or g > 31) return error.BadRegister;
        if (g != 31) c.r[g][0] = if (ty == .i64) v else v & 0xffff_ffff;
    }
    fn setV(c: *Cpu64, g: u8, ty: Ty, v: Val) Failure!void {
        if (g < 32) return error.BadRegister;
        c.r[g] = mask(v, ty);
    }
    fn setSp(c: *Cpu64, g: u8, ty: Ty, v: u64) Failure!void {
        if (g != 31) return c.set(g, ty, v);
        if (ty != .i64 or v % 16 != 0) return error.BadStack;
        c.sp = @bitCast(v);
    }
    fn is(c: *const Cpu64, cc: as.Cond) Failure!bool {
        const n, const z, const cy, const v = c.f orelse return error.BadFlags;
        return switch (cc) {
            .eq => z,
            .ne => !z,
            .cs => cy,
            .cc => !cy,
            .mi => n,
            .pl => !n,
            .vs => v,
            .vc => !v,
            .hi => cy and !z,
            .ls => !cy or z,
            .ge => n == v,
            .lt => n != v,
            .gt => !z and n == v,
            .le => z or n != v,
            .al, .nv => true,
        };
    }
    fn compare(c: *Cpu64, ty: Ty, a: u64, b: u64, plus: bool) void {
        const bits = ty.bits();
        const all: u64 = if (bits == 64) ~@as(u64, 0) else 0xffff_ffff;
        const y = if (plus) b else ~b & all;
        const sum = @as(u128, a) + y + @intFromBool(!plus);
        const r: u64 = @as(u64, @truncate(sum)) & all;
        const top: u6 = @intCast(bits - 1);
        c.f = .{ (r >> top) & 1 != 0, r == 0, (sum >> @intCast(bits)) & 1 != 0, (((a ^ r) & (y ^ r)) >> top) & 1 != 0 };
    }
    fn fcompare_(c: *Cpu64, a: f64, b: f64) void {
        c.f = if (a != a or b != b) .{ false, false, true, true } else .{ a < b, a == b, a >= b, false };
    }
    fn address(c: *const Cpu64, m: *const as.M) i64 {
        return c.at(m.a) +% m.imm +% (if (m.b == 31) 0 else c.extended(m));
    }
    fn extended(c: *const Cpu64, m: *const as.M) i64 {
        const v: i64 = @bitCast(c.r[m.b][0]);
        return switch (m.ext) {
            .none => v,
            .uxtw => ir.zeroExtend(v, 32),
            .sxtw => ir.signExtend(v, 32),
        } << @intCast(m.shift);
    }
};

pub fn simulate64(p: *const Program64, s: *ir.Scratch, conf: opt.arm64.Config, in: Inputs, budget: u32) (Failure || ir.Error)!Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu64, 1))[0];
    c.* = .{};
    c.m.big = p.big;
    for (&c.r, 0..) |*x, i| x.* = @splat(0xdead_0000_beef_0001 *% (i + 3));
    for (c.m.b[0..globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[globals..], 0x55);
    c.sp = base + mem_size - 1024;
    for (params, in) |q, x| {
        const l: ir.Loc = @bitCast(q.loc);
        switch (l.kind) {
            .gp => c.r[l.n][0] = if (q.ty.size() == 8) x else x | 0x7777_7777_0000_0000,
            .sse => c.r[32 + l.n][0] = x,
            .stack => try c.m.store(c.sp + l.n, q.ty, .{ x, 0, 0, 0 }),
        }
        if (l.kind == .gp and q.ty == .i8) c.r[l.n][0] |= 0x5500;
    }
    const entry = c.r;
    const entry_sp = c.sp;
    var trace: u64 = 1;
    var pc: usize = 0;
    var left = budget;
    // An exclusive read that nothing has disturbed.
    var mine: ?i64 = null;
    var tries: u32 = 0;
    while (true) {
        if (left == 0) return error.TooLong;
        left -= 1;
        const i = &p.code[pc];
        const here = pc;
        pc += 1;
        const ty = i.ty;
        const w = if (ty.isSse()) ty else if (ty == .i64) ty else .i32;
        const imm: u64 = @bitCast(i.imm);
        const jump: usize = if (i.aux != none) (if (i.aux < p.labels.len) p.labels[i.aux] else 0) else @intCast(@max(0, @as(i64, @intCast(here)) +% i.imm));
        switch (i.op) {
            .movz => try c.set(i.d, ty, imm << @intCast(i.shift)),
            .movn => try c.set(i.d, ty, ~(imm << @intCast(i.shift))),
            .movk => try c.set(i.d, ty, (c.r[i.d][0] & ~(@as(u64, 0xffff) << @intCast(i.shift))) | (imm << @intCast(i.shift))),
            .add_imm, .sub_imm => {
                if (i.imm < 0 or i.imm > 4095) return error.BadRegister;
                const y = imm << @intCast(i.shift);
                const a: u64 = @bitCast(c.at(i.a));
                try c.setSp(i.d, ty, if (i.op == .add_imm) a +% y else a -% y);
            },
            .cmp_imm, .cmn_imm => c.compare(w, c.x(i.a, w)[0], imm << @intCast(i.shift), i.op == .cmn_imm),
            .and_imm, .orr_imm, .eor_imm, .tst_imm => {
                const y = as.unmask(as.bitmask(i.imm, w == .i64) orelse return error.BadRegister);
                const a = c.x(i.a, w)[0];
                const r = switch (i.op) {
                    .orr_imm => a | y,
                    .eor_imm => a ^ y,
                    else => a & y,
                };
                if (i.op == .tst_imm) c.compare(w, mask(.{ r, 0, 0, 0 }, w)[0], 0, false) else try c.setSp(i.d, w, r);
            },
            .add, .sub, .@"and", .orr, .orn, .eor, .cmp, .tst => {
                const a = c.x(i.a, w)[0];
                const y = (try laneOp(switch (i.sh) {
                    .lsl => .shl,
                    .lsr => .shr,
                    .asr => .sar,
                    .ror => return error.Unsupported,
                }, w, c.x(i.b, w)[0], i.shift, 0));
                switch (i.op) {
                    .add => try c.set(i.d, w, a +% y),
                    .sub => try c.set(i.d, w, a -% y),
                    .@"and" => try c.set(i.d, w, a & y),
                    .orr => try c.set(i.d, w, a | y),
                    .orn => try c.set(i.d, w, a | ~y),
                    .eor => try c.set(i.d, w, a ^ y),
                    .cmp => c.compare(w, a, mask(.{ y, 0, 0, 0 }, w)[0], false),
                    else => c.compare(w, mask(.{ a & y, 0, 0, 0 }, w)[0], 0, false),
                }
            },
            .add_ext => try c.setSp(i.d, .i64, @bitCast(c.at(i.a) +% (if (i.b == 31) 0 else c.extended(i)))),
            .madd => try c.set(i.d, w, c.x(i.c, w)[0] +% c.x(i.a, w)[0] *% c.x(i.b, w)[0]),
            .msub => try c.set(i.d, w, c.x(i.c, w)[0] -% c.x(i.a, w)[0] *% c.x(i.b, w)[0]),
            .umull => try c.set(i.d, .i64, c.x(i.a, .i32)[0] * c.x(i.b, .i32)[0]),
            .smull => try c.set(i.d, .i64, @bitCast(ir.signExtend(@bitCast(c.x(i.a, .i32)[0]), 32) * ir.signExtend(@bitCast(c.x(i.b, .i32)[0]), 32))),
            .umulh, .smulh => try c.set(i.d, .i64, try laneOp(if (i.op == .umulh) .mulhu else .mulhs, .i64, c.x(i.a, .i64)[0], c.x(i.b, .i64)[0], 0)),
            .rorv => {
                const a = c.x(i.a, w)[0];
                const n = c.x(i.b, w)[0];
                try c.set(i.d, w, if (w == .i64) std.math.rotr(u64, a, n % 64) else std.math.rotr(u32, @as(u32, @truncate(a)), n % 32));
            },
            .udiv, .sdiv, .lslv, .lsrv, .asrv => try c.set(i.d, w, try laneOp(switch (i.op) {
                .udiv => .udiv,
                .sdiv => .sdiv,
                .lslv => .shl,
                .lsrv => .shr,
                else => .sar,
            }, w, c.x(i.a, w)[0], c.x(i.b, w)[0], 0)),
            .ubfm, .sbfm => {
                const n = w.bits();
                const immr: u32 = @intCast(i.imm);
                const a = c.x(i.a, w)[0];
                const top: u32 = i.shift;
                if (immr >= n or top >= n) return error.BadRegister;
                // A field from immr up, or one from 0 put at n - immr.
                const len = if (top >= immr) top - immr + 1 else top + 1;
                const f = if (top >= immr) a >> @intCast(immr) else a;
                const g: i64 = if (i.op == .sbfm) ir.signExtend(@bitCast(f), len) else ir.zeroExtend(@bitCast(f), len);
                try c.set(i.d, w, @as(u64, @bitCast(g)) << @intCast(if (top >= immr) 0 else n - immr));
            },
            .extr => {
                const n = w.bits();
                const both = (@as(u128, c.x(i.a, w)[0]) << @intCast(n)) | c.x(i.b, w)[0];
                try c.set(i.d, w, @truncate(both >> @intCast(i.imm)));
            },
            .clz => try c.set(i.d, w, try laneOp(.clz, w, c.x(i.a, w)[0], 0, 0)),
            .rbit => try c.set(i.d, w, @bitReverse(c.x(i.a, w)[0]) >> @intCast(64 - w.bits())),
            .rev => try c.set(i.d, w, try laneOp(.bswap, w, c.x(i.a, w)[0], 0, 0)),
            .csel => try c.set(i.d, w, c.x(if (try c.is(i.cc)) i.a else i.b, w)[0]),
            .csinc => try c.set(i.d, w, if (try c.is(i.cc)) c.x(i.a, w)[0] else c.x(i.b, w)[0] +% 1),
            .ldr => {
                const v = try c.m.load(c.address(i), ty);
                if (ty.isSse()) try c.setV(i.d, ty, v) else try c.set(i.d, .i64, v[0]);
            },
            .ldrs => try c.set(i.d, i.from, @bitCast(ir.signExtend(@bitCast((try c.m.load(c.address(i), ty))[0]), ty.bits()))),
            .str => try c.m.store(c.address(i), ty, if (i.d == 31) zero else c.r[i.d]),
            .ldr_pre, .str_pre, .ldr_post, .str_post => {
                if (i.d == i.a or i.a == 31) return error.BadRegister;
                const to = c.at(i.a) +% i.imm;
                const o = if (i.op == .ldr_pre or i.op == .str_pre) to else c.at(i.a);
                if (i.op == .str_pre or i.op == .str_post) try c.m.store(o, ty, if (i.d == 31) zero else c.r[i.d]) else {
                    const v = try c.m.load(o, ty);
                    if (ty.isSse()) try c.setV(i.d, ty, v) else try c.set(i.d, .i64, v[0]);
                }
                try c.set(i.a, .i64, @bitCast(to));
            },
            .ldp, .stp, .stp_pre, .ldp_post => {
                if (i.op == .stp_pre) try c.setSp(i.a, .i64, @bitCast(c.at(i.a) + i.imm));
                const at = c.at(i.a) + if (i.op == .ldp or i.op == .stp) i.imm else 0;
                for ([_]u8{ i.d, i.c }, 0..) |g, k| {
                    const o = at + @as(i64, @intCast(k * ty.size()));
                    if (i.op == .stp or i.op == .stp_pre) try c.m.store(o, ty, if (g == 31) zero else c.r[g]) else {
                        const v = try c.m.load(o, ty);
                        if (ty.isSse()) try c.setV(g, ty, v) else try c.set(g, .i64, v[0]);
                    }
                }
                if (i.op == .ldp_post) try c.setSp(i.a, .i64, @bitCast(at + i.imm));
            },
            .ldar, .ldaxr => {
                const at = c.at(i.a);
                try c.set(i.d, .i64, (try c.m.load(at, ty))[0]);
                if (i.op == .ldaxr) mine = at;
            },
            .stlr => try c.m.store(c.at(i.a), ty, if (i.d == 31) zero else c.r[i.d]),
            .stlxr => {
                if (i.b == i.d or i.b == i.a) return error.BadRegister;
                // Now and then somebody was in between.
                tries +%= 1;
                const ok = mine != null and mine.? == c.at(i.a) and tries % 7 != 0;
                if (ok) try c.m.store(c.at(i.a), ty, if (i.d == 31) zero else c.r[i.d]);
                try c.set(i.b, .i32, @intFromBool(!ok));
                mine = null;
            },
            .swpal, .ldaddal, .casal => {
                const at = c.at(i.a);
                const old = try c.m.load(at, ty);
                const new: Val = if (i.c == 31) zero else c.r[i.c];
                switch (i.op) {
                    .swpal => try c.m.store(at, ty, new),
                    .ldaddal => try c.m.store(at, ty, .{ old[0] +% new[0], 0, 0, 0 }),
                    else => if (mask(c.r[i.d], ty)[0] == old[0]) try c.m.store(at, ty, new),
                }
                try c.set(i.d, .i64, old[0]);
            },
            .dmb => {},
            .b => pc = jump,
            // By instructions, not words: only the entries of a table are counted this way.
            .adr => try c.set(i.d, .i64, 4 * here + imm),
            .br => {
                pc = c.r[i.a][0] / 4;
                if (pc >= p.n or (if (conf.landing) p.code[pc].op != .hint or p.code[pc].imm != as.Hint.bti_j else p.code[pc].op != .b)) return error.BadRegister;
            },
            .tail => return error.Unsupported,
            .bcond => if (try c.is(i.cc)) {
                pc = jump;
            },
            .cbz, .cbnz => if ((c.x(i.a, w)[0] == 0) == (i.op == .cbz)) {
                pc = jump;
            },
            .tbz, .tbnz => if (((c.r[i.a][0] >> @intCast(i.imm)) & 1 == 0) == (i.op == .tbz)) {
                pc = jump;
            },
            .bl, .blr => {
                if (p.log) |g| {
                    var r: [96]u64 = undefined;
                    for (0..64) |k| r[opt.arm64.Target.dwarf(@intCast(k))] = c.r[k][0];
                    try g.compare(&c.m, here, c.sp, &r);
                }
                var sum: u64 = if (i.op == .bl) i.aux else none;
                for (0..callee_args) |k| {
                    const q = argument(k);
                    const l: ir.Loc = @bitCast(q.loc);
                    const v = switch (l.kind) {
                        .gp => c.r[l.n],
                        .sse => c.r[32 + l.n],
                        .stack => try c.m.load(c.sp + l.n, q.ty),
                    };
                    sum = (sum ^ mask(v, q.ty)[0]) *% 0x100000001b3;
                }
                const r = callee(&c.m, &trace, sum);
                for (0..64) |g| {
                    const n: u5 = @intCast(g & 31);
                    if (g < 32) {
                        if ((conf.saved_gp >> n) & 1 == 0 and g != 29 and g != 31) c.r[g] = @splat(0xbad0_bad0_bad0_bad0 +% g);
                    } else {
                        if ((conf.saved_sse >> n) & 1 == 0) c.r[g][0] = 0xbad0_bad0_bad0_bad0 +% g;
                        c.r[g][1] = 0xbad1_bad1_bad1_bad1;
                    }
                }
                c.r[0][0] = r;
                c.r[2][0] = ~r;
                c.f = null;
                mine = null;
            },
            .ret => {
                if (c.sp != entry_sp or c.r[30][0] != entry[30][0] or c.r[29][0] != entry[29][0]) return error.BadReturn;
                for (0..64) |g| {
                    const m = if (g < 32) conf.saved_gp else conf.saved_sse;
                    if ((m >> @intCast(g & 31)) & 1 != 0 and c.r[g][0] != entry[g][0]) return error.BadReturn;
                }
                return .{ .ret = c.r[0][0], .trace = trace, .mem = c.m.b[0..globals].* };
            },
            .brk => return error.Trap,
            .hint => switch (i.imm) {
                as.Hint.paciasp, as.Hint.pacibsp, as.Hint.autiasp, as.Hint.autibsp => {
                    // Not the processor's cipher, but both have to see the same stack pointer and key.
                    if ((i.imm & 2 != 0) != conf.key_b) return error.BadReturn;
                    c.r[30][0] ^= ((@as(u64, @bitCast(c.sp)) *% 0x9e37_79b9) << 48) | (1 << 63);
                },
                as.Hint.bti_c, as.Hint.bti_j => {},
                else => return error.Unsupported,
            },
            .sym => try c.set(i.d, .i64, @bitCast(base + i.imm)),
            .fmov => try c.setV(i.d, ty, c.r[i.a]),
            .fmov_imm => {
                // As the manual spells it out.
                const k: u64 = imm;
                const b6 = (k >> 6) & 1;
                const v = if (ty == .f64)
                    ((k >> 7) << 63) | ((b6 ^ 1) << 62) | ((if (b6 == 1) @as(u64, 0xff) else 0) << 54) | ((k & 0x3f) << 48)
                else
                    ((k >> 7) << 31) | ((b6 ^ 1) << 30) | ((if (b6 == 1) @as(u64, 0x1f) else 0) << 25) | ((k & 0x3f) << 19);
                try c.setV(i.d, ty, .{ v, 0, 0, 0 });
            },
            .fmov_to => try c.setV(i.d, if (ty == .i64) .f64 else .f32, c.x(i.a, w)),
            .fmov_from => try c.set(i.d, w, c.r[i.a][0]),
            .fcmp => c.fcompare_(toF(ty, c.r[i.a][0]), toF(ty, c.r[i.b][0])),
            .fcmp_zero => c.fcompare_(toF(ty, c.r[i.a][0]), 0),
            .fcsel => {
                try c.setV(i.d, ty, c.r[if (try c.is(i.cc)) i.a else i.b]);
            },
            .vcmeq, .fcmeq => try c.setV(i.d, ty, maskOf(.eq, ty, c.r[i.a], c.r[i.b])),
            .vcmgt => try c.setV(i.d, ty, maskOf(.sgt, ty, c.r[i.a], c.r[i.b])),
            .xtn => {
                const half = Ty.int(ty.elem().size() / 2);
                var r = zero;
                for (0..ty.lanes()) |k| put(&r, half, @intCast(k), lane(c.r[i.a], ty.elem(), @intCast(k)));
                try c.setV(i.d, ty, r);
            },
            .vaddp => {
                const e = ty.elem();
                const n: u32 = ty.lanes() / 2;
                var r = zero;
                for (0..n) |k0| {
                    const k: u32 = @intCast(k0);
                    put(&r, e, k, lane(c.r[i.a], e, 2 * k) +% lane(c.r[i.a], e, 2 * k + 1));
                    put(&r, e, n + k, lane(c.r[i.b], e, 2 * k) +% lane(c.r[i.b], e, 2 * k + 1));
                }
                try c.setV(i.d, ty, r);
            },
            .shrn4 => {
                var r = zero;
                for (0..8) |k| put(&r, .i8, @intCast(k), lane(c.r[i.a], .i16, @intCast(k)) >> 4);
                try c.setV(i.d, .f64, r);
            },
            .fcmge => try c.setV(i.d, ty, maskOf(.uge, ty, c.r[i.a], c.r[i.b])),
            .fcmgt => {
                var r = zero;
                for (0..ty.lanes()) |k| {
                    const e = ty.elem();
                    put(&r, e, @intCast(k), if (toF(e, lane(c.r[i.a], e, @intCast(k))) > toF(e, lane(c.r[i.b], e, @intCast(k)))) ~@as(u64, 0) else 0);
                }
                try c.setV(i.d, ty, r);
            },
            .bsl => {
                var r = zero;
                for (&r, c.r[i.d], c.r[i.a], c.r[i.b]) |*o, m, a, b| o.* = (m & a) | (~m & b);
                try c.setV(i.d, ty, r);
            },
            .scvtf => {
                const x = ir.signExtend(@bitCast(c.x(i.a, i.from)[0]), i.from.bits());
                try c.setV(i.d, ty, .{ if (ty == .f32) @as(u32, @bitCast(@as(f32, @floatFromInt(x)))) else @bitCast(@as(f64, @floatFromInt(x))), 0, 0, 0 });
            },
            .fcvtzs => try c.set(i.d, w, toInt(w, toF(i.from, c.r[i.a][0]), true)),
            .fcvt => try c.setV(i.d, ty, .{ fromF(ty, toF(i.from, c.r[i.a][0])), 0, 0, 0 }),
            .vushll, .vsshll => {
                const from = Ty.int(ty.elem().size() / 2);
                try c.setV(i.d, ty, lengthen(ty, from, c.r[i.a], i.op == .vsshll));
            },
            .dup, .dup_lane => {
                const x = if (i.op == .dup) c.r[i.a][0] else lane(c.r[i.a], ty.elem(), @intCast(i.imm));
                var r = zero;
                for (0..ty.lanes()) |k| put(&r, ty.elem(), @intCast(k), if (i.op == .dup and i.a == 31) 0 else x);
                try c.setV(i.d, ty, r);
            },
            .lane => try c.setV(i.d, ty.elem(), .{ lane(c.r[i.a], ty.elem(), @intCast(i.imm)), 0, 0, 0 }),
            .umov => try c.set(i.d, .i64, lane(c.r[i.a], ty.elem(), @intCast(i.imm))),
            .zero => c.r[i.d] = zero,
            .cnt => {
                var r = zero;
                for (0..8) |k| put(&r, .i8, @intCast(k), @popCount(lane(c.r[i.a], .i8, @intCast(k))));
                try c.setV(i.d, .f64, r);
            },
            .addv => {
                var n: u64 = 0;
                for (0..8) |k| n += lane(c.r[i.a], .i8, @intCast(k));
                try c.setV(i.d, .f64, .{ n & 0xff, 0, 0, 0 });
            },
            .fmadd => try c.setV(i.d, ty, try fused(ty, c.r[i.a], c.r[i.b], c.r[i.c], i.imm)),
            .fmla => try c.setV(i.d, ty, try fused(ty, c.r[i.a], c.r[i.b], c.r[i.d], i.imm)),
            .fneg, .fabs, .fsqrt, .fadd, .fsub, .fmul, .fdiv, .vadd, .vsub, .vmul, .vand, .vorr, .veor, .vshl, .vshr, .vsar, .vsmin, .vsmax, .vumin, .vumax => {
                const y: Val = switch (i.op) {
                    .vshl, .vshr, .vsar => blk: {
                        var r = zero;
                        for (0..ty.lanes()) |k| put(&r, ty.elem(), @intCast(k), imm);
                        break :blk r;
                    },
                    .fneg, .fabs, .fsqrt => zero,
                    else => c.r[i.b],
                };
                try c.setV(i.d, ty, try alu(switch (i.op) {
                    .fneg => .fneg,
                    .fabs => .fabs,
                    .fsqrt => .fsqrt,
                    .fadd => .fadd,
                    .fsub => .fsub,
                    .fmul => .fmul,
                    .fdiv => .fdiv,
                    .vadd => .add,
                    .vsub => .sub,
                    .vmul => .mul,
                    .vand => .@"and",
                    .vorr => .@"or",
                    .veor => .xor,
                    .vsmin => .smin,
                    .vsmax => .smax,
                    .vumin => .umin,
                    .vumax => .umax,
                    .vshl => .shl,
                    .vshr => .shr,
                    else => .sar,
                }, ty, c.r[i.a], y, zero));
            },
            .frint => return error.Unsupported,
            .machine => {
                var x: [3][2]u64 = undefined;
                for (&x, [_]u8{ i.a, i.b, i.c }) |*o, g| o.* = if (g < 32) .{ c.x(g, .i64)[0], 0 } else c.r[g][0..2].*;
                const kind = as.vector.describe(i.imm);
                if (kind.tied and i.a != i.d) return error.BadRegister;
                const y = try vector_sim.run(i.imm, i.shift, x);
                if (kind.result == .w or kind.result == .x) try c.set(i.d, ty, y[0]) else try c.setV(i.d, ty, .{ y[0], y[1], 0, 0 });
            },
        }
    }
}

/// The rest of the way of a function to ARM64, against what it did before.
pub fn checkArm(f: *ir.Func, s: *ir.Scratch, in: []const Inputs, want: []const Outcome, stats: *Stats, verbose: ?*std.Io.Writer, r: std.Random) !void {
    const conf: opt.arm64.Config = .{ .lse = r.boolean(), .varargs = r.uintLessThan(u32, 4) == 0, .adjacent = r.boolean(), .landing = r.boolean(), .twice = r.boolean(), .sign = r.enumValue(@FieldType(opt.arm64.Config, "sign")), .key_b = r.boolean() };
    var p: Program64 = .{
        .code = try s.take(as.M, 100000),
        .labels = try s.fill(u32, 4000, none),
        .words = .{
            .w = try s.take(u32, 100000),
            .labels = try s.fill(u32, 4000, none),
            .jumps = try s.take(opt.arm64.Words.Jump, 8000),
            .refs = try s.take(opt.arm64.Words.Ref, 8000),
            .sym_words = 2,
        },
        .big = f.big,
    };
    opt.arm64.select(f, s) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    if (verbose) |w| {
        try w.writeAll("== selected\n");
        try opt.print.write(f, w);
    }
    const ra = opt.regalloc.For(opt.arm64.Target).run(f, s, conf) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    try opt.arm64.run(f, s, conf, &ra, &p);
    try p.words.finish();
    if (verbose) |w| {
        try w.writeAll("== allocated\n");
        try opt.print.write(f, w);
        for (ra.reg[0..f.n], ra.slot[0..f.n], 0..) |g, sl, v| if (g != 0xff or sl != none) try w.print("%{d}: r{d} slot {d}\n", .{ v, g, @as(i32, @bitCast(sl)) });
        for (p.code[0..p.n], 0..) |m, k| {
            for (p.labels, 0..) |l, b| if (l == k) try w.print("b{d}:\n", .{b});
            try w.print("  {d}: {s}.{s} {s} d={d} a={d} b={d} c={d} {s} {d} imm={d} aux={d}\n", .{ k, @tagName(m.op), @tagName(m.ty), @tagName(m.cc), m.d, m.a, m.b, m.c, @tagName(m.sh), m.shift, m.imm, @as(i32, @bitCast(m.aux)) });
        }
        try w.flush();
    }
    for (in, want) |x, o| {
        const got = try simulate64(&p, s, conf, x, 4_000_000);
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            if (verbose != null) for (o.mem, got.mem, 0..) |a, b, k| if (a != b) std.debug.print("byte {d}: want {x} got {x}\n", .{ k, a, b });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

test "random functions do the same after every stage" {
    try many(false);
}
test "random functions do the same on ARM64" {
    try many(true);
}
test "random functions do the same on ARM64 with the most significant byte first" {
    var st: Stats = .{};
    for (0..200) |seed| checkOrder(&test_mem, seed, &st, null, true, true) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 120);
}
fn many(arm: bool) !void {
    var st: Stats = .{};
    for (0..300) |seed| check(&test_mem, seed, &st, null, arm) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    };
    try std.testing.expect(st.ran > 200);
}

test "variables are where the table says, and the code is the same without it" {
    for ([_]bool{ false, true }) |arm| {
        var good: u64 = 0;
        for (0..200) |seed| good += followed(&test_mem, seed, arm) catch |e| {
            std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
            return e;
        };
        try std.testing.expect(good > 1000);
    }
}
/// How often a variable was found.
fn followed(mem: []align(16) u8, seed: u64, arm: bool) !u32 {
    var s: ir.Scratch = .{ .mem = mem };
    var log: Log = .{ .data = try s.take(u8, 4 << 20) };
    const x86_conf: emit.Config = .{
        .regs = .{ .saved_gp = 0xf808, .avx = false, .bmi2 = false },
        .feat = .{ .sse41 = true },
        .in_align = 16,
        .call_align = 16,
    };
    const arm_conf: opt.arm64.Config = .{};
    var x86: [2]Program = undefined;
    var a64: [2]Program64 = undefined;
    var in: Inputs = undefined;
    const keep = try s.take(i64, 4000);
    for (0..2) |k| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        const f = &(try s.take(ir.Func, 1))[0];
        f.* = try .init(&s, .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 });
        var g: Gen = .{ .f = f, .r = r, .big = seed % 3 == 0, .arm = arm, .halves = arm };
        try g.run();
        try opt.cfg.analyze(f, &s);
        // Values that have a name but never were in memory.
        const said = try s.take(opt.variables.Said, 32);
        var ns: u32 = 0;
        for (0..200) |_| {
            const v = r.uintLessThan(u32, f.n);
            const i = &f.insts[v];
            if (ns == said.len) break;
            if (i.block == none or f.blocks[i.block].order == none or !f.typeOf(v).isInt()) continue;
            switch (i.op) {
                .load, .add, .sub, .mul, .@"and", .xor, .icmp, .zext, .call, .param => {},
                else => continue,
            }
            said[ns] = .{ .slot = opt.variables.no_memory + ns, .off = 0, .size = f.typeOf(v).size(), .at = v, .behind = true, .value = v };
            ns += 1;
        }
        if (k == 0) {
            log.said = said[0..ns];
            in = .{ @bitCast(base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, 2.5))), @bitCast(@as(f64, -7)), r.int(u64), r.int(u32) };
            _ = interpretLogged(f, &s, in, 400_000, arm, null, &log) catch |e| switch (e) {
                error.TooLong, error.Trap => return 0,
                else => return e,
            };
            // It lay in memory that the interpreter gave back.
            const at = keep[0..log.at.len];
            @memcpy(at, log.at);
            log.at = at;
        } else {
            f.vars.wanted = true;
            for (g.locals[0..g.nl], 1..) |l, n| f.slots[l.slot].name = @intCast(n);
            f.vars.said = said[0..ns];
        }
        try opt.optimize(f, &s, .{ .bytes = 16, .mul32 = true, .small = arm, .masks = true, .cmp64 = arm });
        const labels = try s.fill(u32, 4000, none);
        const points = try s.take(u32, 200_000);
        if (arm) {
            a64[k] = .{ .code = try s.take(as.M, 100000), .labels = labels, .points = points, .words = .{
                .w = try s.take(u32, 100000),
                .labels = try s.fill(u32, 4000, none),
                .jumps = try s.take(opt.arm64.Words.Jump, 8000),
                .refs = try s.take(opt.arm64.Words.Ref, 8000),
                .sym_words = 2,
            } };
        } else x86[k] = .{ .code = try s.take(emit.M, 100000), .labels = labels, .points = points };
        if (arm) {
            opt.arm64.generate(f, &s, arm_conf, &a64[k]) catch |e| return if (e == error.Unsupported) 0 else e;
        } else _ = opt.generate(f, &s, x86_conf, &x86[k]) catch |e| return if (e == error.Unsupported) 0 else e;
        log.f = f;
        log.points = points;
    }
    if (arm) {
        try std.testing.expectEqual(a64[0].n, a64[1].n);
        for (a64[0].code[0..a64[0].n], a64[1].code[0..a64[1].n]) |x, y| try std.testing.expectEqual(x, y);
        a64[1].log = &log;
        _ = try simulate64(&a64[1], &s, arm_conf, in, 4_000_000);
    } else {
        try std.testing.expectEqual(x86[0].n, x86[1].n);
        for (x86[0].code[0..x86[0].n], x86[1].code[0..x86[1].n]) |x, y| try std.testing.expectEqual(x, y);
        x86[1].log = &log;
        _ = try simulate(&x86[1], &s, x86_conf, in, 4_000_000);
    }
    return log.good;
}

/// A caller that only passes its arguments on does what its callee does, once that is inlined.
fn checkInline(mem: []align(16) u8, seed: u64) !bool {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    const sizes: ir.Caps = .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 };
    var g: ir.Func = try .init(&s, sizes);
    var gen: Gen = .{ .f = &g, .r = r, .big = seed % 3 == 0 };
    try gen.run();
    const in: Inputs = .{ @bitCast(base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, 2.5))), @bitCast(@as(f64, -7)), r.int(u64), r.int(u32) };
    var inner = opt.inliner.body(&g);
    const compact = r.boolean();
    var want: Outcome = undefined;
    if (compact) {
        try opt.cfg.analyze(&g, &s);
        want = interpret(&g, &s, in, 400_000, false) catch |e| switch (e) {
            error.TooLong, error.Trap => return false,
            else => return e,
        };
        inner = if (try opt.compact.run(&g, &s)) try opt.compact.body(&g, &s) else opt.inliner.body(&g);
    }
    var symbols: [64]u32 = undefined;
    for (&symbols, 0..) |*x, i| x.* = @intCast(i);

    var f: ir.Func = try .init(&s, sizes);
    const b = try f.newBlock();
    var ps: [params.len]V = undefined;
    for (params, &ps) |p, *v| v.* = try f.append(b, .{ .op = .param, .ty = p.ty, .aux = p.loc });
    const at = try f.newExtra(ir.Call.words + 2 * params.len);
    const v = try f.append(b, .{ .op = .call, .ty = .i64, .aux = 6, .info = at });
    f.call(v).* = .{ .gp_clobber = 0x07c7, .sse_clobber = 0xffff, .ret = .{ ir.Loc.gp(0), none }, .stack_size = 0, .noreturn_ = 0, .nargs = params.len };
    for (params, ps, 0..) |p, x, k| {
        f.args(v)[2 * k] = x;
        f.args(v)[2 * k + 1] = p.loc;
    }
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, v, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try std.testing.expect(opt.inliner.possible(&f, v, inner));
    try opt.inliner.expand(&f, v, inner, &symbols);

    if (!compact) {
        try opt.cfg.analyze(&g, &s);
        want = interpret(&g, &s, in, 400_000, false) catch |e| switch (e) {
            error.TooLong, error.Trap => return false,
            else => return e,
        };
    }
    try opt.cfg.analyze(&f, &s);
    try std.testing.expectEqual(want, try interpret(&f, &s, in, 2_000_000, false));
    try opt.optimize(&f, &s, .{});
    try std.testing.expectEqual(want, try interpret(&f, &s, in, 2_000_000, false));
    return true;
}

test "an inlined function does what the call did" {
    var ran: u32 = 0;
    for (0..200) |seed| ran += @intFromBool(checkInline(&test_mem, seed) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    });
    try std.testing.expect(ran > 150);
}

test "the arguments of a variadic function lie in a row on ARM64" {
    for (0..10) |k| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        const b = try f.newBlock();
        const a = try f.append(b, .{ .op = .frame, .ty = .i64, .imm = 2 });
        const v = try f.append(b, .{ .op = .load, .ty = .i64, .a = a, .imm = @intCast(8 * k) });
        const n = try f.newExtra(3);
        f.extra[n..][0..3].* = .{ 1, v, ir.Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = n });
        try opt.optimize(&f, &s, .{});
        var p: Program64 = .{
            .code = try s.take(as.M, 1000),
            .labels = try s.fill(u32, 100, none),
            .words = .{
                .w = try s.take(u32, 1000),
                .labels = try s.fill(u32, 100, none),
                .jumps = try s.take(opt.arm64.Words.Jump, 100),
                .refs = try s.take(opt.arm64.Words.Ref, 100),
                .sym_words = 2,
            },
        };
        const conf: opt.arm64.Config = .{ .varargs = true };
        try opt.arm64.generate(&f, &s, conf, &p);
        // x1 has the i8 of `params`: only its low byte is known. x8 and x9: the first two on the stack.
        var in: Inputs = @splat(0);
        in[0] = 0x1234_5678_9abc_def0;
        in[2] = 77;
        in[6] = 88;
        in[7] = 99;
        const got = (try simulate64(&p, &s, conf, in, 1000)).ret;
        switch (k) {
            1, 6 => {},
            2 => try std.testing.expectEqual(77, got),
            7 => try std.testing.expectEqual(0x1234_5678_9abc_def0, got),
            8 => try std.testing.expectEqual(88, got),
            9 => try std.testing.expectEqual(99, @as(u32, @truncate(got))),
            else => try std.testing.expectEqual(@as(u64, 0xdead_0000_beef_0001) *% (k + 3), got),
        }
    }
}
test "a large frame touches its pages on ARM64, its top slot is the highest, and an alignment does not make it smaller" {
    for ([_]bool{ false, true }) |adjacent| for ([_]bool{ false, true }) |probe| for ([_]u8{ 4, 6 }) |alignment| for ([_]u32{ 2000, 5000, 8224, 9000, 12288, 14000 }) |size| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = params[2].loc });
        const high = try f.newSlot(8, 3);
        f.slots[high].top = true;
        const low = try f.newSlot(size, alignment);
        for ([_]u32{ high, low }) |slot| {
            const a = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = slot });
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = a, .c = x, .flags = .{ .@"volatile" = true } });
        }
        const at = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = high });
        const v = try f.append(b, .{ .op = .load, .ty = .i64, .a = at, .flags = .{ .@"volatile" = true } });
        const n = try f.newExtra(3);
        f.extra[n..][0..3].* = .{ 1, v, ir.Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = n });
        try opt.optimize(&f, &s, .{});
        var p: Program64 = .{
            .code = try s.take(as.M, 1000),
            .labels = try s.fill(u32, 100, none),
            .words = .{
                .w = try s.take(u32, 1000),
                .labels = try s.fill(u32, 100, none),
                .jumps = try s.take(opt.arm64.Words.Jump, 100),
                .refs = try s.take(opt.arm64.Words.Ref, 100),
                .sym_words = 2,
            },
        };
        const conf: opt.arm64.Config = .{ .probe = probe, .adjacent = adjacent };
        try opt.arm64.generate(&f, &s, conf, &p);
        try std.testing.expect(f.slots[high].off >= f.slots[low].off + size);
        // The stack pointer is aligned when all of the frame has been taken off.
        for (p.code[0..p.n], 0..) |m, k| if (m.op == .and_imm and k + 1 < p.n) {
            const then = p.code[k + 1];
            try std.testing.expect(then.op != .sub_imm or then.d != m.a);
        };
        var in: Inputs = @splat(0);
        in[2] = 0x1234_5678_9abc_def0;
        try std.testing.expectEqual(0x1234_5678_9abc_def0, (try simulate64(&p, &s, conf, in, 1000)).ret);
    };
}
/// A function without arguments that stores twice, at two places, and returns 7.
fn placed(s: *ir.Scratch) !ir.Func {
    var g: ir.Func = try .init(s, .{ .insts = 100, .blocks = 10, .extra = 100, .slots = 10 });
    g.places = try s.take(ir.Place, 20);
    g.scopes = try s.take(ir.Scope, 10);
    const one = g.newPlace(.{ .line = 11, .column = 1 }).?;
    const in = g.newScope(.{ .parent = 0, .loc = one, .func = 300 }).?;
    const two = g.newPlace(.{ .line = 12, .column = 2, .scope = in }).?;
    const b = try g.newBlock();
    const slot = try g.append(b, .{ .op = .slot, .ty = .i64, .aux = try g.newSlot(8, 3) });
    const x = try g.append(b, .{ .op = .iconst, .ty = .i64, .imm = 7, .loc = one });
    _ = try g.append(b, .{ .op = .store, .ty = .i64, .a = slot, .c = x, .loc = two });
    const n = try g.newExtra(3);
    g.extra[n..][0..3].* = .{ 1, x, ir.Loc.gp(0) };
    _ = try g.append(b, .{ .op = .ret, .aux = n, .loc = one });
    return g;
}

fn placedCall(f: *ir.Func, b: ir.B, loc: u32) !V {
    const at = try f.newExtra(ir.Call.words);
    const v = try f.append(b, .{ .op = .call, .ty = .i64, .aux = 0, .info = at, .loc = loc });
    f.call(v).* = .{ .gp_clobber = 0x07c7, .sse_clobber = 0xffff, .ret = .{ ir.Loc.gp(0), none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
    return v;
}

test "an inlined function keeps its places and the calls around them" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    const g = try placed(&s);
    var inner = opt.inliner.body(&g);
    inner.func = 200;
    for ([_]usize{ 20, 2 }) |room| {
        var f: ir.Func = try .init(&s, .{ .insts = 200, .blocks = 20, .extra = 200, .slots = 20 });
        f.places = try s.take(ir.Place, room);
        f.scopes = try s.take(ir.Scope, 10);
        const at = f.newPlace(.{ .line = 5, .column = 9 }).?;
        const b = try f.newBlock();
        const v = try placedCall(&f, b, at);
        const n = try f.newExtra(3);
        f.extra[n..][0..3].* = .{ 1, v, ir.Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = n, .loc = at });
        const first = f.n;
        try opt.inliner.expand(&f, v, inner, &.{});
        const store = f.insts[first + 2];
        try std.testing.expectEqual(ir.Op.store, store.op);
        if (room == 2) {
            // No room: everything stands at the call.
            for (f.insts[first..][0..g.n]) |i| try std.testing.expectEqual(at, i.loc);
            try std.testing.expectEqual(0, f.nsc);
            continue;
        }
        // The slot had no place of its own.
        try std.testing.expectEqual(at, f.insts[first].loc);
        const p = f.places[store.loc - 1];
        try std.testing.expectEqual(12, p.line);
        const x = f.scopes[p.scope - 1];
        try std.testing.expectEqual(300, x.func);
        try std.testing.expectEqual(11, f.places[x.loc - 1].line);
        const y = f.scopes[x.parent - 1];
        try std.testing.expectEqual(200, y.func);
        try std.testing.expectEqual(0, y.parent);
        try std.testing.expectEqual(5, f.places[y.loc - 1].line);
        // From the function itself into both, and back.
        try std.testing.expectEqual(x.parent, f.nextScope(0, p.scope));
        try std.testing.expectEqual(p.scope, f.nextScope(x.parent, p.scope));
        try std.testing.expectEqual(x.parent, f.nextScope(p.scope, 0));
        try std.testing.expectEqual(0, f.nextScope(x.parent, 0));
        // To a second copy of the same function: out of the first, then in.
        const z = f.newScope(.{ .parent = 0, .loc = at, .func = 200 }).?;
        try std.testing.expectEqual(x.parent, f.nextScope(p.scope, z));
        try std.testing.expectEqual(0, f.nextScope(x.parent, z));
        try std.testing.expectEqual(z, f.nextScope(0, z));
    }
}

test "a tail call gives its frame back and jumps on ARM64" {
    for ([_]bool{ false, true }) |indirect| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(0) });
        const y = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(1) });
        const z = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.stack(0) });
        // The two registers and the place on the stack change places in a circle.
        const pairs: []const u32 = if (indirect)
            &.{ 4, x, ir.Loc.gp(1), y, ir.Loc.stack(0), z, ir.Loc.gp(0), z, ir.Loc.gp(30) }
        else
            &.{ 3, x, ir.Loc.gp(1), y, ir.Loc.stack(0), z, ir.Loc.gp(0) };
        const n = try f.newExtra(@intCast(pairs.len));
        @memcpy(f.extra[n..][0..pairs.len], pairs);
        _ = try f.append(b, .{ .op = .ret, .aux = n, .imm = if (indirect) 2 else 1, .info = if (indirect) none else 5 });
        try opt.optimize(&f, &s, .{});
        var w: opt.arm64.Words = .{
            .w = try s.take(u32, 200),
            .labels = try s.fill(u32, 40, none),
            .jumps = try s.take(opt.arm64.Words.Jump, 10),
            .refs = try s.take(opt.arm64.Words.Ref, 10),
            .sym_words = 2,
        };
        try opt.arm64.generate(&f, &s, .{}, &w);
        try w.finish();
        // ldp x29, x30, [sp], #16 is the end of the epilogue.
        try std.testing.expectEqual(0xa8c17bfd, w.w[w.n - 2]);
        if (indirect) {
            try std.testing.expectEqual(0xd61f0200, w.w[w.n - 1]);
        } else {
            try std.testing.expectEqual(1, w.nr);
            try std.testing.expectEqual(w.n - 1, w.refs[0].at);
            try std.testing.expectEqual(5, w.refs[0].m.aux);
        }
        var stores: u32 = 0;
        for (w.w[0..w.n]) |o| stores += @intFromBool(o & 0xffff_ffe0 == 0xf900_0ba0); // str x?, [x29, #16]
        try std.testing.expectEqual(1, stores);
    }
}
test "ARM64: jumps that do not reach their block go over a longer one" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    const n = 9000;
    var w: opt.arm64.Words = .{
        .w = try s.take(u32, n + 20),
        .labels = try s.fill(u32, 4, none),
        .jumps = try s.take(opt.arm64.Words.Jump, 10),
        .refs = try s.take(opt.arm64.Words.Ref, 10),
        .lines = try s.take(opt.arm64.Words.Line, 20),
        .sym_words = 2,
    };
    const nop: as.M = .{ .op = .hint, .imm = 0, .loc = 1 };
    try w.label(0);
    try w.inst(.{ .op = .tbz, .a = 3, .imm = 5, .aux = 2, .loc = 1 });
    try w.inst(.{ .op = .bcond, .cc = .eq, .aux = 2, .loc = 2 });
    // It reaches, until the one behind it grows.
    while (w.n < n - 8191) try w.inst(nop);
    try w.inst(.{ .op = .tbnz, .a = 4, .imm = 40, .aux = 2, .loc = 3 });
    try w.inst(.{ .op = .tbz, .a = 4, .imm = 41, .aux = 3, .loc = 1 });
    try w.label(1);
    try w.inst(.{ .op = .sym, .aux = 7, .loc = 4 });
    while (w.n < n) try w.inst(nop);
    try w.label(2);
    try w.inst(.{ .op = .tbnz, .a = 1, .imm = 0, .aux = 0, .loc = 5 });
    try w.label(3);
    try w.inst(.{ .op = .b, .aux = 1, .loc = 6 });
    try w.finish();
    const first = n - 8191 + 1;
    try std.testing.expectEqual(n + 2 + 4, w.n);
    try std.testing.expectEqual(first + 4, w.labels[1]);
    try std.testing.expectEqual(n + 3, w.labels[2]);
    try std.testing.expectEqual(w.labels[1], w.refs[0].at);
    try std.testing.expectEqual(w.labels[2] + 2, w.labels[3]);
    // tbnz w3, #5, over the next one, which goes all the way.
    try std.testing.expectEqual(0x3728_0043, w.w[0]);
    try std.testing.expectEqual(0x1400_0000 | (w.labels[2] - 1), w.w[1]);
    // b.eq
    try std.testing.expectEqual(0x5400_0000 | ((w.labels[2] - 2) << 5), w.w[2]);
    // tbz x4, #40
    try std.testing.expectEqual(0xb640_0044, w.w[first]);
    try std.testing.expectEqual(0x1400_0000 | (w.labels[2] - first - 1), w.w[first + 1]);
    try std.testing.expectEqual(0xb748_0044, w.w[first + 2]);
    try std.testing.expectEqual(0x1400_0000 | (w.labels[3] - first - 3), w.w[first + 3]);
    // tbz w1, #0, and back.
    try std.testing.expectEqual(0x3600_0041, w.w[n + 3]);
    try std.testing.expectEqual(0x17ff_ffff - (n + 3), w.w[n + 4]);
    try std.testing.expectEqual(0x17ff_ffff - (n + 4 - first - 4), w.w[n + 5]);
    for (w.lines[0..w.nl]) |x| if (x.loc == 4) try std.testing.expectEqual(w.labels[1], x.at);
}
test "a call has more constants on the stack than there are registers" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 4, .extra = 200, .slots = 40 });
    const b = try f.newBlock();
    const count = 24;
    var x: [count]V = undefined;
    for (&x, 0..) |*v, k| v.* = try f.append(b, .{ .op = .iconst, .ty = .f64, .imm = @bitCast(@as(f64, @floatFromInt(k + 1))) });
    const at = try f.newExtra(ir.Call.words + 2 * count);
    const v = try f.append(b, .{ .op = .call, .ty = .i64, .aux = 6, .info = at });
    f.call(v).* = .{ .gp_clobber = 0x07c7, .sse_clobber = 0xffff, .ret = .{ none, none }, .stack_size = 8 * count, .noreturn_ = 0, .nargs = count };
    for (x, 0..) |y, k| {
        f.args(v)[2 * k] = y;
        f.args(v)[2 * k + 1] = ir.Loc.stack(@intCast(8 * k));
    }
    f.has_call = true;
    const n = try f.newExtra(1);
    f.extra[n] = 0;
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    try opt.select.run(&f, &s, .{});
    _ = try opt.regalloc.run(&f, &s, .{ .saved_gp = 0xf808 });
}
test "a slot read whole and in halves becomes values" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = @bitCast(ir.Loc{ .kind = .gp, .n = 0 }) });
    const slot = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(8, 3) });
    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = slot, .c = x });
    const lo = try f.append(b, .{ .op = .load, .ty = .i32, .a = slot });
    const hi = try f.append(b, .{ .op = .load, .ty = .i32, .a = slot, .imm = 4 });
    const sum = try f.append(b, .{ .op = .add, .ty = .i32, .a = lo, .b = hi });
    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = slot, .c = sum });
    const whole = try f.append(b, .{ .op = .load, .ty = .i64, .a = slot });
    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = x, .c = whole });
    const n = try f.newExtra(1);
    f.extra[n] = 0;
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    try onlyStores(&f, 1);
}
test "how far apart two addresses are, and small bit fields" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = params[0].loc });
    const y = try f.append(b, .{ .op = .param, .ty = .i64, .aux = params[1].loc });
    const twice = try f.append(b, .{ .op = .shl, .ty = .i64, .a = y, .imm = 1 });
    // &table[2 * y], and two bytes behind it.
    const first = try f.append(b, .{ .op = .add, .ty = .i64, .a = x, .b = twice });
    const last = try f.append(b, .{ .op = .add, .ty = .i64, .a = first, .imm = 2 });
    const n = try f.append(b, .{ .op = .sub, .ty = .i64, .a = last, .b = first });
    const same = try f.append(b, .{ .op = .icmp, .ty = .i64, .cc = .eq, .a = first, .b = last });
    const same8 = try f.append(b, .{ .op = .zext, .ty = .i64, .from = .i8, .a = same });
    const odd = try f.append(b, .{ .op = .@"or", .ty = .i64, .a = x, .imm = 1 });
    const none_ = try f.append(b, .{ .op = .icmp, .ty = .i64, .cc = .eq, .a = odd, .imm = 0 });
    const zero8 = try f.append(b, .{ .op = .zext, .ty = .i64, .from = .i8, .a = none_ });
    const back = try f.append(b, .{ .op = .sub, .ty = .i64, .a = first, .b = x });
    const nothing = try f.append(b, .{ .op = .sub, .ty = .i64, .a = back, .b = twice });
    var sum = n;
    for ([_]V{ same8, zero8, nothing }) |v| sum = try f.append(b, .{ .op = .add, .ty = .i64, .a = sum, .b = v });
    // The lowest bit, as a bit field is read.
    const up = try f.append(b, .{ .op = .shl, .ty = .i64, .a = y, .imm = 61 });
    const bit = try f.append(b, .{ .op = .shr, .ty = .i64, .a = up, .imm = 63 });
    const e = try f.newExtra(5);
    f.extra[e..][0..5].* = .{ 2, sum, ir.Loc.gp(0), bit, ir.Loc.gp(2) };
    _ = try f.append(b, .{ .op = .ret, .aux = e });
    try opt.optimize(&f, &s, .{});
    const r = f.extra[f.insts[f.term(0)].aux..][0..5];
    try std.testing.expectEqual(2, f.constOf(r[1]));
    const field = &f.insts[r[3]];
    try std.testing.expectEqual(ir.Op.@"and", field.op);
    try std.testing.expectEqual(1, field.imm);
    try std.testing.expectEqual(2, f.insts[field.a].imm);
}
test "calls that copy or fill a few bytes become loads and stores" {
    for (0..33) |size| for ([_]bool{ false, true }) |fills| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        const b = try f.newBlock();
        const from = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(48, 3) });
        const to = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(48, 3) });
        for (0..6) |k| {
            const x = try f.append(b, .{ .op = .iconst, .ty = .i64, .imm = @bitCast(0x1122334455667788 *% @as(u64, k + 3)) });
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = from, .imm = @intCast(8 * k), .c = x });
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = to, .imm = @intCast(8 * k), .c = from });
        }
        const what = if (fills) try f.append(b, .{ .op = .iconst, .ty = .i32, .imm = 0xa5 }) else from;
        const n = try f.append(b, .{ .op = .iconst, .ty = .i64, .imm = @intCast(size) });
        const info = try f.newExtra(ir.Call.words + 6);
        f.extra[info..][0 .. ir.Call.words + 6].* = .{ 0xfff, 0, ir.Loc.gp(0), none, 0, 0, 0, none, none, none, none, none, none, 3, to, ir.Loc.gp(7), what, ir.Loc.gp(6), n, ir.Loc.gp(2) };
        f.has_call = true;
        const r = try f.append(b, .{ .op = .call, .ty = .i64, .aux = 9, .info = info });
        const e = try f.newExtra(3);
        f.extra[e..][0..3].* = .{ 1, r, ir.Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = e });
        try opt.cfg.analyze(&f, &s);
        try std.testing.expect(!try opt.copies.run(&f));
        f.copiers = if (fills) .{ .fill = .{ 9, none } } else .{ .copy = .{ none, 9, none, none } };
        try std.testing.expect(try opt.copies.run(&f));
        // Every byte of the size, and no other.
        var bytes: [48]bool = @splat(false);
        var seen = false;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            try std.testing.expect(i.op != .call);
            if (v == n) seen = true;
            if (i.op != .store or !seen) continue;
            try std.testing.expectEqual(to, i.a);
            for (0..i.ty.size()) |k| bytes[@as(usize, @intCast(i.imm)) + k] = true;
            const x = &f.insts[i.c];
            if (fills) try std.testing.expectEqual(@as(i64, ir.signExtend(@bitCast(@as(u64, 0xa5a5a5a5a5a5a5a5)), i.ty.bits())), x.imm) else try std.testing.expect(x.op == .load and x.a == from and x.imm == i.imm);
        }
        for (bytes, 0..) |x, k| try std.testing.expectEqual(k < size, x);
        try std.testing.expectEqual(to, f.insts[r].a);
        try opt.optimize(&f, &s, .{});
    };
}
test "a loop writes to an address that was computed twice" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 60, .extra = 2000, .slots = 40 });
    var prng: std.Random.DefaultPrng = .init(1);
    var g: Gen = .{ .f = &f, .r = prng.random(), .big = false };
    g.b = try f.newBlock();
    const start = try g.add(.{ .op = .param, .ty = .i64, .aux = params[0].loc });
    const pair = try f.newSlot(16, 3);
    const i = try f.newSlot(8, 3);
    try g.set(i, .i64, try g.con(.i64, 0));
    const first = try g.add(.{ .op = .slot, .ty = .i64, .aux = pair });
    _ = try g.add(.{ .op = .store, .ty = .i64, .a = first, .c = start });
    _ = try g.add(.{ .op = .store, .ty = .i64, .a = first, .imm = 8, .c = start });
    // The same address again: it is replaced when the loop has not been visited yet.
    const again = try g.add(.{ .op = .slot, .ty = .i64, .aux = pair });
    const head = try f.newBlock();
    const in = try f.newBlock();
    const end = try f.newBlock();
    try g.goto(head);
    g.b = head;
    try g.branch(try g.add(.{ .op = .icmp, .ty = .i64, .cc = .ult, .a = try g.get(i, .i64), .b = try g.con(.i64, 10) }), in, end);
    g.b = in;
    const x = try g.add(.{ .op = .load, .ty = .i64, .a = again, .imm = 8 });
    _ = try g.add(.{ .op = .store, .ty = .i64, .a = again, .imm = 8, .c = try g.add(.{ .op = .add, .ty = .i64, .a = x, .b = try g.con(.i64, 3) }) });
    // Keeps the slot in memory.
    _ = try g.add(.{ .op = .store, .ty = .i8, .a = again, .imm = 11, .c = try g.con(.i8, 1) });
    try g.set(i, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = try g.get(i, .i64), .b = try g.con(.i64, 1) }));
    try g.goto(head);
    g.b = end;
    const sum = try g.add(.{ .op = .add, .ty = .i64, .a = try g.add(.{ .op = .load, .ty = .i64, .a = first }), .b = try g.add(.{ .op = .load, .ty = .i64, .a = first, .imm = 8 }) });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, sum, ir.Loc.gp(0) };
    _ = try g.add(.{ .op = .ret, .aux = n });
    try opt.cfg.analyze(&f, &s);
    var values: Inputs = @splat(0);
    values[0] = 1000;
    const want = try interpret(&f, &s, values, 1000, false);
    try opt.optimize(&f, &s, .{});
    try std.testing.expectEqual(want, try interpret(&f, &s, values, 1000, false));
}
test "a product of the counter becomes a counter" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 60, .extra = 2000, .slots = 40 });
    var prng: std.Random.DefaultPrng = .init(1);
    var g: Gen = .{ .f = &f, .r = prng.random(), .big = false };
    g.b = try f.newBlock();
    const p = try g.add(.{ .op = .param, .ty = .i64, .aux = params[0].loc });
    const i = try f.newSlot(8, 3);
    const sum = try f.newSlot(8, 3);
    try g.set(i, .i64, try g.con(.i64, 0));
    try g.set(sum, .i64, try g.con(.i64, 0));
    const head = try f.newBlock();
    const in = try f.newBlock();
    const end = try f.newBlock();
    try g.goto(head);
    g.b = head;
    try g.branch(try g.add(.{ .op = .icmp, .ty = .i64, .cc = .ult, .a = try g.get(i, .i64), .b = try g.con(.i64, 10) }), in, end);
    g.b = in;
    // x[i].a + x[i].b, of 24 bytes each
    const at = try g.add(.{ .op = .add, .ty = .i64, .a = p, .b = try g.add(.{ .op = .mul, .ty = .i64, .a = try g.get(i, .i64), .b = try g.con(.i64, 24) }) });
    const x = try g.add(.{ .op = .load, .ty = .i64, .a = at });
    const y = try g.add(.{ .op = .load, .ty = .i64, .a = at, .imm = 8 });
    const both = try g.add(.{ .op = .add, .ty = .i64, .a = x, .b = y });
    try g.set(sum, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = try g.get(sum, .i64), .b = both }));
    try g.set(i, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = try g.get(i, .i64), .b = try g.con(.i64, 1) }));
    try g.goto(head);
    g.b = end;
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, try g.get(sum, .i64), ir.Loc.gp(0) };
    _ = try g.add(.{ .op = .ret, .aux = n });
    try opt.cfg.analyze(&f, &s);
    var values: Inputs = @splat(0);
    values[0] = @bitCast(base);
    const want = try interpret(&f, &s, values, 1000, false);
    try opt.optimize(&f, &s, .{});
    try std.testing.expectEqual(want, try interpret(&f, &s, values, 1000, false));
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) try std.testing.expect(f.insts[v].op != .mul);
    }
}
/// One loop over the globals, 40 rounds; what `body` makes of a round is written to `sum`.
fn checkLoop(ty: Ty, comptime body: anytype, o: opt.vector.Options, want: ir.Op) !void {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 6000, .blocks = 60, .extra = 2000, .slots = 80 });
    var prng: std.Random.DefaultPrng = .init(1);
    var g: Gen = .{ .f = &f, .r = prng.random(), .big = false };
    g.b = try f.newBlock();
    const p = try g.add(.{ .op = .param, .ty = .i64, .aux = params[0].loc });
    const i = try f.newSlot(8, 3);
    const sum = try f.newSlot(8, 3);
    try g.set(i, .i64, try g.con(.i64, 0));
    try g.set(sum, ty, try g.con(ty, 3));
    const head = try f.newBlock();
    const in = try f.newBlock();
    const end = try f.newBlock();
    try g.goto(head);
    g.b = head;
    try g.branch(try g.add(.{ .op = .icmp, .ty = .i64, .cc = .ult, .a = try g.get(i, .i64), .b = try g.con(.i64, 40) }), in, end);
    g.b = in;
    const at = try g.get(i, .i64);
    if (try body(&g, p, at, try g.get(sum, ty))) |x| try g.set(sum, ty, x);
    try g.set(i, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = at, .b = try g.con(.i64, 1) }));
    try g.goto(head);
    g.b = end;
    var x = try g.get(sum, ty);
    if (ty != .i64) x = try g.add(.{ .op = .zext, .ty = .i64, .from = ty, .a = x });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, x, ir.Loc.gp(0) };
    _ = try g.add(.{ .op = .ret, .aux = n });
    try opt.cfg.analyze(&f, &s);
    var values: Inputs = @splat(0);
    values[0] = @bitCast(base);
    const right = try interpret(&f, &s, values, 5000, false);
    try opt.optimize(&f, &s, o);
    try std.testing.expectEqual(right, try interpret(&f, &s, values, 5000, false));
    var found = false;
    for (f.rpo[0..f.nr]) |b| {
        // Not only in a loop: one that runs once is none.
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) found = found or (f.insts[v].op == want and f.insts[v].ty.isVec());
    }
    try std.testing.expect(found);
}
test "loops as C writes them run on vectors" {
    const sse2: opt.vector.Options = .{ .bytes = 16, .masks = true, .widen = true, .dot = true };
    const avx2: opt.vector.Options = .{ .bytes = 32, .masks = true, .widen = true, .mul32 = true, .small = true, .cmp64 = true };
    const loop = struct {
        // sum += (int)x[i], of bytes
        fn total(g: *Gen, p: V, i: V, sum: V) ir.Error!?V {
            const x = try g.add(.{ .op = .load, .ty = .i8, .a = p, .b = i });
            return try g.add(.{ .op = .add, .ty = .i32, .a = sum, .b = try g.add(.{ .op = .sext, .ty = .i32, .from = .i8, .a = x }) });
        }
        // sum += x[i] * y[i], of bytes
        fn dot(g: *Gen, p: V, i: V, sum: V) ir.Error!?V {
            const x = try g.add(.{ .op = .load, .ty = .i8, .a = p, .b = i });
            const y = try g.add(.{ .op = .load, .ty = .i8, .a = p, .b = i, .imm = 100 });
            const x4 = try g.add(.{ .op = .sext, .ty = .i32, .from = .i8, .a = x });
            const y4 = try g.add(.{ .op = .zext, .ty = .i32, .from = .i8, .a = y });
            return try g.add(.{ .op = .add, .ty = .i32, .a = sum, .b = try g.add(.{ .op = .mul, .ty = .i32, .a = x4, .b = y4 }) });
        }
        // if ((int)x[i] > 5) n += 1, with a count of 64 bits
        fn many_(g: *Gen, p: V, i: V, sum: V) ir.Error!?V {
            const x = try g.add(.{ .op = .load, .ty = .i16, .a = p, .b = i, .scale = 1 });
            const x4 = try g.add(.{ .op = .zext, .ty = .i32, .from = .i16, .a = x });
            const c = try g.add(.{ .op = .icmp, .ty = .i32, .cc = .sgt, .a = x4, .b = try g.con(.i32, 5000) });
            const more = try g.add(.{ .op = .add, .ty = .i64, .a = sum, .b = try g.con(.i64, 1) });
            return try g.add(.{ .op = .select, .ty = .i64, .a = c, .b = more, .c = sum });
        }
        // x[i] = (u8)((int)x[i] + (int)(signed char)x[i] - 3)
        fn bytes(g: *Gen, p: V, i: V, _: V) ir.Error!?V {
            const x = try g.add(.{ .op = .load, .ty = .i8, .a = p, .b = i });
            const x4 = try g.add(.{ .op = .zext, .ty = .i32, .from = .i8, .a = x });
            const y4 = try g.add(.{ .op = .sext, .ty = .i32, .from = .i8, .a = x });
            const z = try g.add(.{ .op = .add, .ty = .i32, .a = try g.add(.{ .op = .add, .ty = .i32, .a = x4, .b = y4 }), .b = try g.con(.i32, -3) });
            const c = try g.add(.{ .op = .trunc, .ty = .i8, .from = .i32, .a = z });
            _ = try g.add(.{ .op = .store, .ty = .i8, .a = p, .b = i, .c = c });
            return null;
        }
    };
    for ([_]opt.vector.Options{ sse2, avx2 }) |o| try checkLoop(.i32, loop.total, o, .lengthen);
    try checkLoop(.i32, loop.dot, avx2, .mul);
    var both = avx2;
    both.dot = true;
    for ([_]opt.vector.Options{ sse2, both }) |o| try checkLoop(.i32, loop.dot, o, .pairs);
    try checkLoop(.i64, loop.many_, avx2, .blend);
    try checkLoop(.i32, loop.bytes, avx2, .add);
}
/// `down`: while (n--) *q++ = *p++; else for (; p != end; p++) sum += *p.
fn checkWalk(down: bool) !void {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 6000, .blocks = 60, .extra = 2000, .slots = 80 });
    var prng: std.Random.DefaultPrng = .init(1);
    var g: Gen = .{ .f = &f, .r = prng.random(), .big = false };
    g.b = try f.newBlock();
    const from = try g.add(.{ .op = .param, .ty = .i64, .aux = params[0].loc });
    var slots: [4]u32 = undefined;
    for (&slots) |*x| x.* = try f.newSlot(8, 3);
    const p, const q, const n, const sum = slots;
    try g.set(p, .i64, from);
    try g.set(q, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = from, .b = try g.con(.i64, 128) }));
    try g.set(n, .i32, try g.con(.i32, 30));
    try g.set(sum, .i32, try g.con(.i32, 0));
    const last = try g.add(.{ .op = .add, .ty = .i64, .a = from, .b = try g.con(.i64, 120) });
    const head = try f.newBlock();
    const in = try f.newBlock();
    const end = try f.newBlock();
    try g.goto(head);
    g.b = head;
    if (down) {
        const x = try g.get(n, .i32);
        try g.set(n, .i32, try g.add(.{ .op = .add, .ty = .i32, .a = x, .b = try g.con(.i32, -1) }));
        try g.branch(try g.add(.{ .op = .icmp, .ty = .i32, .cc = .ne, .a = x, .b = try g.con(.i32, 0) }), in, end);
    } else try g.branch(try g.add(.{ .op = .icmp, .ty = .i64, .cc = .ne, .a = try g.get(p, .i64), .b = last }), in, end);
    g.b = in;
    const a = try g.get(p, .i64);
    const x = try g.add(.{ .op = .load, .ty = .i32, .a = a });
    if (down) {
        const b = try g.get(q, .i64);
        _ = try g.add(.{ .op = .store, .ty = .i32, .a = b, .c = x });
        try g.set(q, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = b, .b = try g.con(.i64, 4) }));
    } else try g.set(sum, .i32, try g.add(.{ .op = .add, .ty = .i32, .a = try g.get(sum, .i32), .b = x }));
    try g.set(p, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = a, .b = try g.con(.i64, 4) }));
    try g.goto(head);
    g.b = end;
    const r = try g.add(.{ .op = .zext, .ty = .i64, .from = .i32, .a = try g.get(sum, .i32) });
    const at = try f.newExtra(3);
    f.extra[at..][0..3].* = .{ 1, r, ir.Loc.gp(0) };
    _ = try g.add(.{ .op = .ret, .aux = at });
    try opt.cfg.analyze(&f, &s);
    var values: Inputs = @splat(0);
    values[0] = @bitCast(base);
    const right = try interpret(&f, &s, values, 5000, false);
    try opt.optimize(&f, &s, .{ .bytes = 16, .masks = true });
    try std.testing.expectEqual(right, try interpret(&f, &s, values, 5000, false));
    var found = false;
    for (f.rpo[0..f.nr]) |b| {
        // Not only in a loop: one that runs once is none.
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) found = found or (f.insts[v].op == .load and f.insts[v].ty == .v4i32);
    }
    try std.testing.expect(found);
}
test "loops that walk with pointers run on vectors" {
    try checkWalk(true);
    try checkWalk(false);
}
test "a step of insertion sort loads one element" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 60, .extra = 2000, .slots = 40 });
    var prng: std.Random.DefaultPrng = .init(1);
    var g: Gen = .{ .f = &f, .r = prng.random(), .big = false };
    g.b = try f.newBlock();
    const p = try g.add(.{ .op = .param, .ty = .i64, .aux = params[0].loc });
    const j = try f.newSlot(8, 3);
    try g.set(j, .i64, try g.con(.i64, 20));
    const head = try f.newBlock();
    const less = try f.newBlock();
    const in = try f.newBlock();
    const end = try f.newBlock();
    try g.goto(head);
    g.b = head;
    try g.branch(try g.add(.{ .op = .icmp, .ty = .i64, .cc = .ugt, .a = try g.get(j, .i64), .b = try g.con(.i64, 0) }), less, end);
    // The bytes of the globals grow, so that the greatest of them goes all the way down.
    for ([_]B{ less, in }) |b| {
        g.b = b;
        const k = try g.get(j, .i64);
        const x = try g.add(.{ .op = .load, .ty = .i64, .a = p, .b = k, .scale = 3 });
        const y = try g.add(.{ .op = .load, .ty = .i64, .a = p, .b = k, .scale = 3, .imm = -8 });
        if (b == less) {
            try g.branch(try g.add(.{ .op = .icmp, .ty = .i64, .cc = .ne, .a = x, .b = y }), in, end);
            continue;
        }
        _ = try g.add(.{ .op = .store, .ty = .i64, .a = p, .b = k, .scale = 3, .c = y });
        _ = try g.add(.{ .op = .store, .ty = .i64, .a = p, .b = k, .scale = 3, .imm = -8, .c = x });
        try g.set(j, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = k, .b = try g.con(.i64, -1) }));
        try g.goto(head);
    }
    g.b = end;
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, try g.get(j, .i64), ir.Loc.gp(0) };
    _ = try g.add(.{ .op = .ret, .aux = n });
    try opt.cfg.analyze(&f, &s);
    var values: Inputs = @splat(0);
    values[0] = @bitCast(base);
    const want = try interpret(&f, &s, values, 1000, false);
    try std.testing.expectEqual(0, want.ret);
    try opt.optimize(&f, &s, .{});
    try std.testing.expectEqual(want, try interpret(&f, &s, values, 1000, false));
    var loads: u32 = 0;
    for (f.rpo[0..f.nr]) |b| {
        if (f.blocks[b].depth == 0) continue;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) loads += @intFromBool(f.insts[v].op == .load);
    }
    try std.testing.expectEqual(1, loads);
}
test "lanes read from a vector in a slot" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = @bitCast(ir.Loc{ .kind = .gp, .n = 0 }) });
    const y = try f.append(b, .{ .op = .load, .ty = .v4f32, .a = x });
    const slot = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(16, 4) });
    _ = try f.append(b, .{ .op = .store, .ty = .v4f32, .a = slot, .c = y });
    const p = try f.append(b, .{ .op = .load, .ty = .f32, .a = slot, .imm = 4 });
    const q = try f.append(b, .{ .op = .load, .ty = .f32, .a = slot, .imm = 12 });
    const sum = try f.append(b, .{ .op = .fadd, .ty = .f32, .a = p, .b = q });
    _ = try f.append(b, .{ .op = .store, .ty = .f32, .a = x, .c = sum });
    const n = try f.newExtra(1);
    f.extra[n] = 0;
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.cfg.analyze(&f, &s);
    try opt.mem2reg.run(&f, &s);
    try onlyStores(&f, 1);
}
fn onlyStores(f: *const ir.Func, want: u32) !void {
    var stores: u32 = 0;
    var v = f.blocks[f.rpo[0]].first;
    while (v != none) : (v = f.insts[v].next) {
        const i = &f.insts[v];
        if (i.op == .load or i.op == .store) try std.testing.expect(f.insts[i.a].op != .slot);
        if (i.op == .store) stores += 1;
    }
    try std.testing.expectEqual(want, stores);
}

/// Quotient and remainder of a number in memory by the constant `d`, as written and simplified.
fn checkDivision(ty: Ty, d: i64) !void {
    for ([_]ir.Op{ .udiv, .urem, .sdiv, .srem }) |op| {
        if (d == -1 and (op == .sdiv or op == .srem)) continue;
        var s: ir.Scratch = .{ .mem = test_mem[0 .. 1 << 20] };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = params[2].loc });
        const y = if (ty == .i64) x else try f.append(b, .{ .op = .trunc, .ty = ty, .from = .i64, .a = x });
        const k = try f.append(b, .{ .op = .iconst, .ty = ty, .imm = d });
        const q = try f.append(b, .{ .op = op, .ty = ty, .a = y, .b = k });
        const n = try f.newExtra(3);
        f.extra[n..][0..3].* = .{ 1, q, ir.Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = n });
        try opt.optimize(&f, &s, .{});
        var v = f.blocks[f.rpo[0]].first;
        while (v != none) : (v = f.insts[v].next) try std.testing.expect(f.insts[v].op != op);

        const bits = ty.bits();
        const top = @as(u64, 1) << @intCast(bits - 1);
        const ud: u64 = @bitCast(ir.zeroExtend(d, bits));
        const ad: u64 = @abs(d);
        const near = [_]u64{ 0, top, 0 -% @as(u64, 1), (top / ad) *% ad, ((top - 1) / ad) *% ad, 0 -% (top / ad) *% ad, (((top - 1) *% 2 + 1) / ud) *% ud, ud, 0 -% ad };
        var prng: std.Random.DefaultPrng = .init(ud);
        for (0..near.len * 3 + 20) |j| {
            const a = if (j < near.len * 3) near[j / 3] +% (j % 3) -% 1 else prng.random().int(u64);
            var in: Inputs = @splat(0);
            in[0] = @bitCast(base);
            in[2] = a;
            const m = if (bits == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(bits)) - 1;
            const want = try laneOp(op, ty, a & m, ud, 0) & m;
            try std.testing.expectEqual(want, (try interpret(&f, &s, in, 1000, false)).ret);
        }
    }
}
test "division by a constant" {
    for ([_]Ty{ .i8, .i16, .i32, .i64 }) |ty| {
        const bits = ty.bits();
        const least = ir.signExtend(@as(i64, 1) << @intCast(bits - 1), bits);
        const most = ~least;
        for (1..40) |d| {
            const x: i64 = @intCast(d);
            if (x <= most) try checkDivision(ty, x);
            if (-x >= least) try checkDivision(ty, -x);
            if (ty == .i8) continue;
            try checkDivision(ty, least + x - 1);
            try checkDivision(ty, most - x + 1);
        }
        var prng: std.Random.DefaultPrng = .init(bits);
        for (0..200) |_| {
            const d = ir.signExtend(prng.random().int(i64) >> prng.random().int(u6), bits);
            if (d != 0) try checkDivision(ty, d);
        }
    }
}

/// Sums a slot and a parameter around a call; what `dynamic` promises is checked on its output.
fn dynamicFunc(s: *ir.Scratch, call_gp: u32, call_sse: u32) !ir.Func {
    var f: ir.Func = try .init(s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(1) });
    const slot = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(32, 4) });
    const info = try f.newExtra(ir.Call.words + 4);
    f.extra[info..][0..ir.Call.words].* = .{ call_gp, call_sse, ir.none, ir.none, 0, 0, 0, ir.none, ir.none, ir.none, ir.none, ir.none, ir.none, 2 };
    f.extra[info + ir.Call.words ..][0..4].* = .{ slot, ir.Loc.gp(1), x, ir.Loc.gp(2) };
    _ = try f.append(b, .{ .op = .call, .aux = 0, .info = info });
    f.has_call = true;
    const y = try f.append(b, .{ .op = .load, .ty = .i64, .a = slot, .imm = 8 });
    const sum = try f.append(b, .{ .op = .add, .ty = .i64, .a = x, .b = y });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, sum, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    return f;
}
test "slots of a function that moves the stack pointer are found from the frame pointer" {
    const X86 = struct {
        slots: *u32,
        size: *u32,
        pub fn begin(k: @This(), fr: opt.emit.Frame) !void {
            k.size.* = fr.size + 48 + 8 * @as(u32, @popCount(fr.saved_gp));
        }
        pub fn label(_: @This(), _: u32) !void {}
        pub fn inst(k: @This(), m: opt.emit.M) !void {
            if (m.b != .mem) return;
            try std.testing.expect(m.b.mem.base != 4);
            if (m.b.mem.base != 5) return;
            try std.testing.expect(m.b.mem.disp < 0 and -m.b.mem.disp <= k.size.*);
            k.slots.* += 1;
        }
    };
    var slots: u32 = 0;
    var size: u32 = 0;
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f = try dynamicFunc(&s, 0x0fc7, 0xffff);
    try opt.optimize(&f, &s, .{});
    _ = try opt.generate(&f, &s, .{
        .regs = .{ .saved_gp = 0xf008, .saved_sse = 0, .bmi2 = false, .avx = false },
        .feat = .{},
        .in_align = 16,
        .call_align = 16,
        .dynamic = true,
        .extra = 48,
    }, X86{ .slots = &slots, .size = &size });
    try std.testing.expect(slots >= 2);

    const Arm = struct {
        slots: *u32,
        pub fn label(_: @This(), _: u32) !void {}
        pub fn inst(k: @This(), m: opt.arm64.as.M) !void {
            if (m.op == .add_imm or m.op == .sub_imm or m.op == .ldr) if (m.a == 29 and m.d != opt.arm64.as.sp) {
                k.slots.* += 1;
            };
        }
    };
    slots = 0;
    s.pos = 0;
    f = try dynamicFunc(&s, 0x4007_ffff, 0xffff_00ff);
    try opt.optimize(&f, &s, .{});
    try opt.arm64.generate(&f, &s, .{ .dynamic = true }, Arm{ .slots = &slots });
    try std.testing.expect(slots >= 2);
}

/// Blocks that ask about the same number again and again, in any order, and go on further down.
fn checkTests(s: *ir.Scratch, r: std.Random) !void {
    s.pos = 0;
    var f: ir.Func = try .init(s, .{ .insts = 4000, .blocks = 300, .extra = 4000, .slots = 60 });
    const n = 6 + r.uintLessThan(u32, 16);
    for (0..n + 3) |_| _ = try f.newBlock();
    const x = try f.append(0, .{ .op = .param, .ty = .i64, .aux = params[2].loc });
    const p = try f.append(0, .{ .op = .param, .ty = .i64, .aux = params[6].loc });
    for (0..n + 3) |k| {
        const at: B = @intCast(k);
        if (k >= n) {
            const y = try f.append(at, .{ .op = .iconst, .ty = .i64, .imm = at });
            const e = try f.newExtra(3);
            f.extra[e..][0..3].* = .{ 1, y, ir.Loc.gp(0) };
            _ = try f.append(at, .{ .op = .ret, .aux = e });
            continue;
        }
        var v = x;
        var y = ([_]i64{ 4, 8, 20 })[r.uintLessThan(usize, 3)];
        var cc: ir.Cc = ([_]ir.Cc{ .ult, .uge, .ult, .uge, .eq })[r.uintLessThan(usize, 5)];
        if (r.uintLessThan(u32, 5) < 2) {
            const m = try f.append(at, .{ .op = .iconst, .ty = .i64, .imm = @as(i64, 1) << r.uintLessThan(u6, 3) });
            v = try f.append(at, .{ .op = .@"and", .ty = .i64, .a = p, .b = m });
            y = 0;
            cc = .ne;
        }
        const z = try f.append(at, .{ .op = .iconst, .ty = .i64, .imm = y });
        const c = try f.append(at, .{ .op = .icmp, .ty = .i64, .cc = cc, .a = v, .b = z });
        _ = try f.append(at, .{ .op = .cbr, .a = c });
        // Close ones more often: then ways meet.
        for (&f.blocks[at].succ) |*to| to.* = @min(at + 1 + @min(r.uintLessThan(u32, 4), r.uintLessThan(u32, 8)), n + r.uintLessThan(u32, 3));
    }
    const sizes = [_]u64{ 0, 3, 4, 7, 8, 19, 20, 21 };
    var want: [sizes.len * 8]u64 = undefined;
    for (0..2) |round| {
        for (&want, 0..) |*w, k| {
            var in: Inputs = @splat(0);
            in[2] = sizes[k / 8];
            in[6] = k % 8;
            const got = try interpret(&f, s, in, 1000, false);
            if (round == 0) w.* = got.ret else try std.testing.expectEqual(w.*, got.ret);
        }
        if (round == 0) try opt.optimize(&f, s, .{});
    }
}
test "tests that say how others go" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 16 << 20);
    defer std.testing.allocator.free(mem);
    var s: ir.Scratch = .{ .mem = mem };
    for (0..3000) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        checkTests(&s, prng.random()) catch |e| {
            std.debug.print("seed {d}: {t}\n", .{ seed, e });
            return e;
        };
    }
}
