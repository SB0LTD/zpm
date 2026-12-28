//! How the optimizer is tested: random functions run three ways, as written, after the
//! machine-independent passes, and as machine instructions, and must do the same.

const std = @import("std");
const opt = @import("opt.sig");
const ir = opt.ir;
const emit = opt.emit;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const none = ir.none;

const base: i64 = 0x10000;
const globals = 256;
const mem_size = 16384;
const Val = [4]u64;
const zero: Val = @splat(0);

pub const Failure = error{ BadAddress, BadFlags, TooLong, Trap, BadRegister, BadReturn, BadStack, Unsupported };

fn mask(x: Val, ty: Ty) Val {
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
fn lane(x: Val, e: Ty, k: u32) u64 {
    const bits = e.bits();
    const at = k * bits;
    const w = x[at / 64] >> @intCast(at % 64);
    return if (bits == 64) w else w & ((@as(u64, 1) << @intCast(bits)) - 1);
}
fn put(x: *Val, e: Ty, k: u32, v: u64) void {
    const bits = e.bits();
    const at = k * bits;
    const m: u64 = if (bits == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(bits)) - 1;
    const sh: u6 = @intCast(at % 64);
    x[at / 64] = (x[at / 64] & ~(m << sh)) | ((v & m) << sh);
}
fn floatOp(comptime F: type, op: ir.Op, a: F, b: F, c: F) ?F {
    const r = switch (op) {
        .fadd => a + b,
        .fsub => a - b,
        .fmul => a * b,
        .fdiv => a / b,
        .fmin => if (a < b) a else b,
        .fmax => if (a > b) a else b,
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
fn laneOp(op: ir.Op, e: Ty, a: u64, b: u64, c: u64) Failure!u64 {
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
        else => error.Unsupported,
    };
}
fn alu(op: ir.Op, ty: Ty, a: Val, b: Val, c: Val) Failure!Val {
    var r = zero;
    for (0..ty.lanes()) |k| {
        const i: u32 = @intCast(k);
        put(&r, ty.elem(), i, try laneOp(op, ty.elem(), lane(a, ty.elem(), i), lane(b, ty.elem(), i), lane(c, ty.elem(), i)));
    }
    return r;
}
fn toF(ty: Ty, x: u64) f64 {
    return if (ty == .f32) @as(f32, @bitCast(@as(u32, @truncate(x)))) else @bitCast(x);
}
fn fromF(ty: Ty, x: f64) u64 {
    if (ty == .f32) {
        const y: f32 = @floatCast(x);
        return @as(u32, @bitCast(if (y != y) std.math.nan(f32) else y));
    }
    return @bitCast(if (x != x) std.math.nan(f64) else x);
}
fn fcompare(cc: ir.Cc, x: f64, y: f64) bool {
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
fn toInt(ty: Ty, x: f64) u64 {
    const lim: f64 = if (ty == .i64) 0x1p63 else 0x1p31;
    if (!(x > -lim and x < lim)) return @as(u64, 1) << @intCast(ty.bits() - 1);
    return @bitCast(@as(i64, @trunc(x)));
}

const Mem = struct {
    b: [mem_size]u8 = @splat(0),

    fn at(m: *Mem, a: i64, n: u32) Failure![]u8 {
        const o = a -% base;
        if (o < 0 or o > mem_size - @as(i64, n)) return error.BadAddress;
        return m.b[@intCast(o)..][0..n];
    }
    fn load(m: *Mem, a: i64, ty: Ty) Failure!Val {
        var r = zero;
        @memcpy(std.mem.asBytes(&r)[0..ty.size()], try m.at(a, ty.size()));
        return r;
    }
    fn store(m: *Mem, a: i64, ty: Ty, v: Val) Failure!void {
        @memcpy(try m.at(a, ty.size()), std.mem.asBytes(&v)[0..ty.size()]);
    }
};

/// Callee `aux`: takes what `sig` says, writes one global, gives back a mix.
const callee_args = 11;
fn callee(m: *Mem, trace: *u64, sum: u64) u64 {
    trace.* = (trace.* ^ sum) *% 0x100000001b3 +% 7;
    m.b[@intCast(trace.* >> 56)] ^= @truncate(trace.* >> 20);
    return trace.* *% 0x9e3779b97f4a7c15;
}

pub const Outcome = struct { ret: u64, trace: u64, mem: [globals]u8 };

pub const params = [_]struct { ty: Ty, loc: u32 }{
    .{ .ty = .i64, .loc = ir.Loc.gp(7) }, // the globals
    .{ .ty = .i32, .loc = ir.Loc.gp(6) },
    .{ .ty = .i64, .loc = ir.Loc.gp(2) },
    .{ .ty = .i8, .loc = ir.Loc.gp(1) },
    .{ .ty = .f32, .loc = ir.Loc.sse(0) },
    .{ .ty = .f64, .loc = ir.Loc.sse(1) },
    .{ .ty = .i64, .loc = ir.Loc.stack(0) },
    .{ .ty = .i32, .loc = ir.Loc.stack(8) },
};
pub const Inputs = [params.len]u64;

/// Runs the IR.
pub fn interpret(f: *const ir.Func, s: *ir.Scratch, in: Inputs, budget: u32) (Failure || ir.Error)!Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const val = try s.fill(Val, f.n, zero);
    const tmp = try s.take(Val, f.n);
    const m = &(try s.take(Mem, 1))[0];
    m.* = .{};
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
            const addr: i64 = @as(i64, @bitCast(a[0])) +% (if (i.b != none) @as(i64, @bitCast(val[i.b][0])) << @intCast(i.scale) else 0) +% i.imm;
            var r = zero;
            switch (i.op) {
                .nop, .phi => continue,
                .param => for (params, in) |p, x| if (p.loc == i.aux) {
                    r[0] = x;
                },
                .iconst => for (0..i.ty.lanes()) |k| put(&r, i.ty.elem(), @intCast(k), @bitCast(i.imm)),
                .sym => r[0] = @bitCast(base + i.imm),
                .slot => r[0] = @bitCast(soff[i.aux] + i.imm),
                .icmp => r[0] = @intFromBool(i.cc.eval(@bitCast(a[0]), @bitCast(y[0]), i.ty.bits())),
                .fcmp => r[0] = @intFromBool(fcompare(i.cc, toF(i.ty, a[0]), toF(i.ty, y[0]))),
                .select => r = if (@as(u8, @truncate(a[0])) != 0) y else c,
                .zext => r = mask(a, i.from),
                .sext => r[0] = @bitCast(ir.signExtend(@bitCast(a[0]), i.from.bits())),
                .trunc, .bitcast, .copy => r = a,
                .sitofp => r[0] = if (i.ty == .f32) @as(u32, @bitCast(@as(f32, @floatFromInt(ir.signExtend(@bitCast(a[0]), i.from.bits()))))) else @bitCast(@as(f64, @floatFromInt(ir.signExtend(@bitCast(a[0]), i.from.bits())))),
                .fptosi => r[0] = toInt(i.ty, toF(i.from, a[0])),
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
                    const at: i64 = @bitCast(a[0]);
                    r = try m.load(at, i.ty);
                    if (i.op == .swap) try m.store(at, i.ty, c);
                    if (i.op == .fetchadd) try m.store(at, i.ty, .{ r[0] +% c[0], 0, 0, 0 });
                    if (i.op == .cas and mask(c, i.ty)[0] == r[0]) try m.store(at, i.ty, y);
                },
                .call => {
                    const ar = f.args(v);
                    var sum: u64 = i.aux;
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) sum = (sum ^ mask(val[ar[k]], f.insts[ar[k]].ty)[0]) *% 0x100000001b3;
                    r[0] = callee(m, &trace, sum);
                },
                .callres => r[0] = ~val[i.a][0],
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
                .ret => {
                    const x = f.rets(v)[0];
                    return .{ .ret = mask(val[x], f.insts[x].ty)[0], .trace = trace, .mem = m.b[0..globals].* };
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
            .jcc => if (try c.test_(i.cc, i.float)) {
                pc = p.labels[i.aux];
            },
            .call_sym, .call_reg => {
                if (@mod(rsp, conf.call_align) != 0) return error.BadStack;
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
            .fmov => c.r[i.d] = c.r[i.b.reg],
            .fload => c.r[i.d] = try c.m.load(c.addr(i.b.mem), i.ty),
            .fstore => try c.m.store(c.addr(i.b.mem), i.ty, c.r[i.a]),
            .gp_to_sse => c.r[i.d] = mask(c.r[i.b.reg], i.ty),
            .sse_to_gp => try c.gp(i.d, i.ty, c.r[i.a][0]),
            .zero => c.r[i.d] = zero,
            .fsqrt => c.r[i.d] = try alu(.fsqrt, i.ty, c.r[i.b.reg], zero, zero),
            .fma213 => c.r[i.d] = try alu(.fma, i.ty, c.r[i.d], c.r[i.a], c.r[i.b.reg]),
            .fcmp => c.flags = .{ .float = .{ .a = toF(i.ty, c.r[i.a][0]), .b = toF(i.ty, (try c.arg(i.b, i.ty))[0]) } },
            .cvt_int_float => c.r[i.d][0] = if (i.ty == .f32) @as(u32, @bitCast(@as(f32, @floatFromInt(ir.signExtend(@bitCast(c.r[i.b.reg][0]), i.from.bits()))))) else @bitCast(@as(f64, @floatFromInt(ir.signExtend(@bitCast(c.r[i.b.reg][0]), i.from.bits())))),
            .cvt_float_int => try c.gp(i.d, i.ty, toInt(i.ty, toF(i.from, c.r[i.b.reg][0]))),
            .cvt_float => c.r[i.d][0] = fromF(i.ty, toF(i.from, c.r[i.b.reg][0])),
            .splat => {
                const x = c.r[i.b.reg][0];
                c.r[i.d] = zero;
                for (0..i.ty.lanes()) |k| put(&c.r[i.d], i.ty.elem(), @intCast(k), x);
            },
            .extract_half => c.r[i.d] = .{ c.r[i.a][2], c.r[i.a][3], 0, 0 },
            .shuffle => {
                const x = c.r[i.b.reg];
                var y = zero;
                for (0..4) |k| put(&y, .i32, @intCast(k), lane(x, .i32, @intCast((@as(u64, @bitCast(i.imm)) >> @intCast(2 * k)) & 3)));
                c.r[i.d] = y;
            },
            else => {
                const op: ir.Op = switch (i.op) {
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
                    .fand, .fxor => {
                        for (&c.r[i.d], c.r[i.a], c.r[i.b.reg]) |*d, x, y| d.* = if (i.op == .fand) x & y else x ^ y;
                        const z = toF(i.ty, c.r[i.d][0]);
                        if (z != z) c.r[i.d][0] = fromF(i.ty, z);
                        continue;
                    },
                    else => return error.Unsupported,
                };
                if (!conf.feat.avx and i.a != i.d) return error.BadRegister;
                c.r[i.d] = try alu(op, i.ty, c.r[i.a], try c.arg(i.b, i.ty), zero);
            },
        }
    }
}

fn argument(k: usize) struct { ty: Ty, loc: u32 } {
    const t = [_]Ty{ .i64, .i32, .f64, .i8, .i64, .f32, .i32, .i64, .i64, .f64, .i16 };
    const l = [callee_args]u32{ ir.Loc.gp(7), ir.Loc.gp(6), ir.Loc.sse(0), ir.Loc.gp(2), ir.Loc.gp(1), ir.Loc.sse(1), ir.Loc.gp(8), ir.Loc.gp(9), ir.Loc.stack(0), ir.Loc.stack(8), ir.Loc.stack(16) };
    return .{ .ty = t[k], .loc = l[k] };
}

/// Makes a random function: local variables in slots, arithmetic, memory, calls, branches, loops.
const Gen = struct {
    f: *ir.Func,
    r: std.Random,
    b: B = 0,
    locals: [40]struct { slot: u32, ty: Ty } = undefined,
    nl: usize = 0,
    glob: V = none,
    fixed: usize = 0, // locals that only loops write
    big: bool,

    const types = [_]Ty{ .i8, .i16, .i32, .i32, .i64, .i64, .f32, .f64, .v4f32, .v4i32, .v8f32 };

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
        return g.add(.{ .op = .slot, .ty = .i64, .aux = s });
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
        const x = try g.expr(.i64, 0);
        const m = try g.add(.{ .op = .@"and", .ty = .i64, .a = x, .b = try g.con(.i64, 15) });
        const sc: u8 = @intCast(@min(@ctz(ty.size()), 3));
        return .{ .a = g.glob, .i = m, .s = sc, .o = g.r.uintLessThan(u32, 8) * 8 };
    }
    fn cond(g: *Gen, d: u32) ir.Error!V {
        const ty = ([_]Ty{ .i8, .i16, .i32, .i64, .f32, .f64 })[g.r.uintLessThan(usize, 6)];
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
                a = try g.add(.{ .op = .lea, .ty = .i64, .a = p.a, .b = p.i, .scale = p.s, .imm = p.o });
            }
            return g.add(.{ .op = op, .ty = ty, .a = a, .b = b, .c = c });
        }
        const pick = g.r.uintLessThan(u32, 16);
        if (pick < 2) return g.leaf(ty);
        if (pick == 2) {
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
                    return g.add(.{ .op = if (ty == .f32) .fptrunc else .fpext, .ty = ty, .from = o, .a = try g.expr(o, n) });
                },
                6 => return g.add(.{ .op = ([_]ir.Op{ .fneg, .fabs, .fsqrt })[g.r.uintLessThan(usize, 3)], .ty = ty, .a = try g.expr(ty, n) }),
                7 => if (ty == .f32) {
                    const vt: Ty = if (g.r.boolean()) .v4f32 else .v8f32;
                    return g.add(.{ .op = .extract, .ty = ty, .from = vt, .a = try g.expr(vt, n), .imm = g.r.uintLessThan(u32, vt.lanes()) });
                },
                else => {},
            }
            const ops = [_]ir.Op{ .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax };
            return g.add(.{ .op = ops[g.r.uintLessThan(usize, 6)], .ty = ty, .a = try g.expr(ty, n), .b = try g.expr(ty, n) });
        }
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
                const ops = [_]ir.Op{ .neg, .not, .clz, .ctz, .popcnt, .bswap };
                return g.add(.{ .op = ops[g.r.uintLessThan(usize, 6)], .ty = ty, .a = try g.expr(ty, n) });
            },
            11 => if (ty.size() >= 4) {
                const from: Ty = if (g.r.boolean()) .f32 else .f64;
                return g.add(.{ .op = .fptosi, .ty = ty, .from = from, .a = try g.expr(from, n) });
            },
            else => {},
        }
        const ops = [_]ir.Op{ .add, .add, .sub, .mul, .@"and", .@"or", .xor };
        return g.add(.{ .op = ops[g.r.uintLessThan(usize, ops.len)], .ty = ty, .a = try g.expr(ty, n), .b = try g.expr(ty, n) });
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
        switch (g.r.uintLessThan(u32, if (depth == 0) 7 else 13)) {
            11, 12 => try g.array(),
            0...3 => try g.assign(3),
            4, 5 => {
                const ty = types[g.r.uintLessThan(usize, types.len)];
                const v = try g.expr(ty, 2);
                const p = try g.place(ty);
                _ = try g.add(.{ .op = .store, .ty = ty, .a = p.a, .b = p.i, .scale = p.s, .imm = p.o, .c = v });
            },
            6 => {
                var a: [callee_args]V = undefined;
                for (&a, 0..) |*x, k| x.* = try g.expr(argument(k).ty, 1);
                const at = try g.f.newExtra(ir.Call.words + 2 * callee_args);
                const v = try g.add(.{ .op = .call, .ty = .i64, .aux = 5, .info = at });
                g.f.call(v).* = .{ .gp_clobber = 0x07c7, .sse_clobber = 0xffff, .ret = .{ ir.Loc.gp(0), ir.Loc.gp(2) }, .stack_size = 24, .noreturn_ = 0, .nargs = callee_args };
                for (a, 0..) |x, k| {
                    g.f.args(v)[2 * k] = x;
                    g.f.args(v)[2 * k + 1] = argument(k).loc;
                }
                var x = v;
                if (g.r.boolean()) x = try g.add(.{ .op = .callres, .ty = .i64, .a = v });
                for (g.fixed..g.nl) |k| if (g.locals[k].ty == .i64) return g.set(g.locals[k].slot, .i64, x);
            },
            7, 8 => {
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
                try g.set(c.slot, c.ty, try g.add(.{ .op = .add, .ty = c.ty, .a = try g.get(c.slot, c.ty), .b = try g.con(c.ty, 1) }));
                try g.goto(head);
                g.b = end;
            },
        }
    }
    /// for (from..to) |i| x[i] = ... y[i] ..., over arrays that may overlap; sums on the side.
    fn array(g: *Gen) ir.Error!void {
        if (g.fixed == 3) return;
        const ty = ([_]Ty{ .i8, .i16, .i32, .i32, .i64, .f32, .f64 })[g.r.uintLessThan(usize, 7)];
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
                const m = try g.add(.{ .op = .@"and", .ty = .i64, .a = try g.expr(.i64, 1), .b = try g.con(.i64, 0x78) });
                a.* = try g.add(.{ .op = .add, .ty = .i64, .a = g.glob, .b = m });
            }
        }
        // Loop bodies read variables that are written nowhere inside.
        const other = try g.leaf(ty);
        const from = g.r.uintLessThan(u32, 3);
        const most = (globals - 128 - 16) / size;
        const to = if (g.r.boolean()) try g.con(.i64, from + 1 + g.r.uintLessThan(u32, most - from)) else blk: {
            const m = try g.add(.{ .op = .@"and", .ty = .i64, .a = try g.expr(.i64, 1), .b = try g.con(.i64, (std.math.floorPowerOfTwo(u32, most) - 1)) });
            break :blk m;
        };
        const head = try g.f.newBlock();
        const in = try g.f.newBlock();
        const end = try g.f.newBlock();
        try g.set(s, .i64, try g.con(.i64, from));
        try g.goto(head);
        g.b = head;
        try g.branch(try g.add(.{ .op = .icmp, .ty = .i64, .cc = .ult, .a = try g.get(s, .i64), .b = to }), in, end);
        g.b = in;
        const i = try g.get(s, .i64);
        const sc: u8 = @intCast(@ctz(size));
        const ops: []const ir.Op = if (ty.isInt()) &.{ .add, .sub, .xor, .@"and", .@"or", .mul } else &.{ .fadd, .fsub, .fmul };
        for (0..1 + g.r.uintLessThan(usize, 2)) |_| {
            var x = other;
            for (0..1 + g.r.uintLessThan(usize, 3)) |_| {
                const y = switch (g.r.uintLessThan(u32, 4)) {
                    0 => try g.con(ty, g.number(ty)),
                    else => try g.add(.{ .op = .load, .ty = ty, .a = at[g.r.uintLessThan(usize, 3)], .b = i, .scale = sc, .imm = if (g.r.boolean()) 0 else g.r.uintLessThan(u32, 16 / size) * size }),
                };
                x = try g.add(.{ .op = ops[g.r.uintLessThan(usize, ops.len)], .ty = ty, .a = x, .b = y });
            }
            if (g.r.uintLessThan(u32, 3) != 0) {
                _ = try g.add(.{ .op = .store, .ty = ty, .a = at[g.r.uintLessThan(usize, 3)], .b = i, .scale = sc, .imm = if (g.r.boolean()) 0 else g.r.uintLessThan(u32, 16 / size) * size, .c = x });
            } else if (sum != none and ty.isInt()) {
                const all = [_]ir.Op{ .add, .xor, .@"or", .@"and" };
                try g.set(sum, ty, try g.add(.{ .op = all[g.r.uintLessThan(usize, 4)], .ty = ty, .a = try g.get(sum, ty), .b = x }));
            }
        }
        try g.set(s, .i64, try g.add(.{ .op = .add, .ty = .i64, .a = i, .b = try g.con(.i64, 1) }));
        try g.goto(head);
        g.b = end;
    }
    fn body(g: *Gen, depth: u32) ir.Error!void {
        for (0..1 + g.r.uintLessThan(usize, if (g.big) 6 else 3)) |_| try g.stmt(depth);
    }
    fn run(g: *Gen) ir.Error!void {
        g.b = try g.f.newBlock();
        var ps: [params.len]V = undefined;
        for (params, &ps) |p, *v| v.* = try g.add(.{ .op = .param, .ty = p.ty, .aux = p.loc });
        g.glob = ps[0];
        for ([_]Ty{ .i64, .i32, .i8 }) |ty| try g.set(try g.local(ty), ty, try g.con(ty, 0));
        g.fixed = 0;
        for (params[1..], ps[1..]) |p, v| try g.set(try g.local(p.ty), p.ty, v);
        for (0..if (g.big) 24 else 5) |_| {
            const ty = types[g.r.uintLessThan(usize, types.len)];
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
pub fn check(mem: []align(16) u8, seed: u64, stats: *Stats, verbose: ?*std.Io.Writer) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 });
    var g: Gen = .{ .f = &f, .r = r, .big = seed % 3 == 0 };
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
        o.* = interpret(&f, &s, x.*, 400_000) catch |e| switch (e) {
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
        pub fn after(t: @This(), name: []const u8) !void {
            t.stats.pass = name;
            if (t.w) |w| {
                try w.print("== after {s}\n", .{name});
                try opt.print.write(t.f, w);
                try w.flush();
            }
            for (t.in, t.want) |x, o| {
                const got = try interpret(t.f, t.s, x, 2_000_000);
                if (!std.meta.eql(got, o)) return error.WrongAfterPass;
            }
        }
    };
    const avx = r.boolean();
    try opt.optimizeWith(&f, &s, .{ .bytes = if (avx) 32 else 16, .mul32 = true, .small = avx }, Watch{ .f = &f, .s = &s, .in = &in, .want = &want, .w = verbose, .stats = stats });
    stats.pass = "code generation";
    for (f.insts[0..f.n]) |*i| if (i.op == .load and i.ty.isVec() and i.b != none and i.block != none) {
        stats.vectors += 1;
        break;
    };
    const conf: emit.Config = .{
        .regs = .{ .saved_gp = 0xf808, .avx = avx, .bmi2 = avx },
        .feat = .{ .avx = avx, .avx2 = avx, .fma = avx, .bmi2 = avx, .sse41 = true, .popcnt = true, .lzcnt = true, .bmi = true },
        .in_align = 16,
        .call_align = if (avx) 32 else 16,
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

var test_mem: [96 << 20]u8 align(16) = undefined;

test "random functions do the same after every stage" {
    var st: Stats = .{};
    for (0..300) |seed| check(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    };
    try std.testing.expect(st.ran > 200);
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
    const inner = opt.inliner.body(&g);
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

    const in: Inputs = .{ @bitCast(base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, 2.5))), @bitCast(@as(f64, -7)), r.int(u64), r.int(u32) };
    try opt.cfg.analyze(&g, &s);
    const want = interpret(&g, &s, in, 400_000) catch |e| switch (e) {
        error.TooLong, error.Trap => return false,
        else => return e,
    };
    try opt.cfg.analyze(&f, &s);
    try std.testing.expectEqual(want, try interpret(&f, &s, in, 2_000_000));
    try opt.optimize(&f, &s, .{});
    try std.testing.expectEqual(want, try interpret(&f, &s, in, 2_000_000));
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
