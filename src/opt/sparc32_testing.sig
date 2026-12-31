//! The random functions of testing.sig on a simulated SPARC with addresses of 32 bits: V8, V8 with
//! LEON's compare and swap, and V8+. What V8 asks for between instructions is checked: %y is there
//! after three more, a comparison of floats after one.

const std = @import("std");
const opt = @import("opt.sig");
const t = @import("testing.sig");
const t32 = @import("testing32.sig");
const ir = opt.ir;
const z = opt.sparc64;
const as = z.as;
const Ty = ir.Ty;
const B = ir.B;
const none = ir.none;
const Failure = t.Failure;

const gp_clobber: u32 = 0xbf3e;
const sse_clobber: u32 = 0xffff;
/// The window, where a structure goes, and six arguments at the bottom of every frame.
const area = 92;

/// Where testing.sig puts parameters, arguments and results, as registers of this machine.
fn argument(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    if (loc == none) return none;
    return switch (l.kind) {
        .stack, .sse => loc,
        .gp => ir.Loc.gp(as.o0 + @as(u32, l.n)),
    };
}
fn conventions(f: *ir.Func) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => f.insts[v].aux = argument(f.insts[v].aux),
            .call => {
                const c = f.call(v);
                c.gp_clobber = gp_clobber;
                c.sse_clobber = sse_clobber;
                for (&c.ret) |*x| x.* = argument(x.*);
                const ar = f.args(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = argument(ar[k]);
            },
            .ret => {
                const ar = f.rets(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = argument(ar[k]);
            },
            else => {},
        };
    }
}

/// C's convention: everything in %o0 to %o5, upper halves first.
const halves: ir.Halves = blk: {
    const L = struct {
        fn helper(s: t32.Sym, comptime n: usize, at: [n]u32) ir.Halves.Helper {
            var r: [6]u32 = @splat(none);
            for (at, r[0..n]) |x, *o| o.* = ir.Loc.gp(as.o0 + x);
            return .{ .sym = @backingInt(s), .args = r, .ret = .{ ir.Loc.gp(as.o0 + 1), ir.Loc.gp(as.o0) } };
        }
    };
    const two = [4]u32{ 1, 0, 3, 2 };
    const value = [4]u32{ 0, 2, 1, 3 };
    break :blk .{
        .pack = true,
        .gp_clobber = gp_clobber,
        .sse_clobber = sse_clobber,
        .udiv = L.helper(.udiv, 4, two),
        .sdiv = L.helper(.sdiv, 4, two),
        .urem = L.helper(.urem, 4, two),
        .srem = L.helper(.srem, 4, two),
        .from_f32 = L.helper(.from_f32, 1, .{0}),
        .from_f64 = L.helper(.from_f64, 1, .{0}),
        .load = L.helper(.load, 2, .{ 0, 1 }),
        .store = L.helper(.store, 4, value),
        .swap = L.helper(.swap, 4, value),
        .fetchadd = L.helper(.fetchadd, 4, value),
        .cas = L.helper(.cas, 6, .{ 0, 1, 3, 2, 4, 5 }),
    };
};

/// What the last comparison has said, of 32 bits or of all 64.
const Order = struct {
    eq: bool,
    lt: bool,
    /// The borrow.
    ltu: bool,

    fn of(a: u32, b: u32) Order {
        return .{ .eq = a == b, .lt = @as(i32, @bitCast(a)) < @as(i32, @bitCast(b)), .ltu = a < b };
    }
    fn ofAll(a: u64, b: u64) Order {
        return .{ .eq = a == b, .lt = @as(i64, @bitCast(a)) < @as(i64, @bitCast(b)), .ltu = a < b };
    }
    fn holds(o: Order, c: u8) Failure!bool {
        const y = switch (c & 7) {
            1 => o.eq,
            2 => o.eq or o.lt,
            3 => o.lt,
            4 => o.eq or o.ltu,
            5 => o.ltu,
            else => return error.BadFlags,
        };
        return y != (c >= 8);
    }
};

const Cpu = struct {
    model: z.Model,
    leon: bool,
    /// V8: the upper halves are zeros. V8+: %g and %o keep 64 bits, the others only until the
    /// window goes to memory.
    r: [32]u64 = undefined,
    f: [32]u32 = undefined,
    outer: ?[16]u64 = null,
    icc: ?Order = null,
    xcc: ?Order = null,
    /// 0 equal, 1 less, 2 greater, 3 not a number.
    fcc: ?u2 = null,
    /// How many instructions were done when it was made.
    fcc_at: u64 = 0,
    y: ?u32 = null,
    y_at: u64 = 0,
    steps: u64 = 100,
    m: t.Mem = .{ .big = true },
    /// Something happened that the interpreter does differently, and the language does not define.
    odd: bool = false,

    fn set(c: *Cpu, d: u8, v: u64) Failure!void {
        if (d > 31) return error.BadRegister;
        if (d == 0) return;
        if (d == as.sp and v % 8 != 0) return error.BadStack;
        if (d == 6 or d == 7 or (d == as.fp and c.outer != null)) return error.BadRegister;
        c.r[d] = if (c.model == .v8) v & 0xffff_ffff else v;
    }
    fn general(c: *const Cpu, g: u8) Failure!u64 {
        if (g > 31) return error.BadRegister;
        return c.r[g];
    }
    fn second(c: *const Cpu, m: *const as.M) Failure!u64 {
        if (m.b != as.constant) return c.general(m.b);
        const x: u64 = @bitCast(m.imm);
        return if (c.model == .v8) x & 0xffff_ffff else x;
    }
    /// The bits of the float in `g`.
    fn float(c: *const Cpu, g: u8, ty: Ty) Failure!u64 {
        if (g < 32 or g > 63 or (ty == .f64 and g > 47)) return error.BadRegister;
        const n = 2 * @as(usize, (g - 32) & 15);
        if (ty == .f64) return (@as(u64, c.f[n]) << 32) | c.f[n + 1];
        return c.f[if (g > 47) n else n + 1];
    }
    fn setFloat(c: *Cpu, g: u8, ty: Ty, v: u64) Failure!void {
        if (g < 32 or g > 63 or (ty == .f64 and g > 47)) return error.BadRegister;
        const n = 2 * @as(usize, (g - 32) & 15);
        if (ty == .f64) {
            c.f[n] = @intCast(v >> 32);
            c.f[n + 1] = @truncate(v);
        } else c.f[if (g > 47) n else n + 1] = @truncate(v);
    }
    fn calc(c: *Cpu, op: ir.Op, d: u8, x: u64, y: u64) Failure!void {
        try c.set(d, try t.laneOp(op, .i64, x, y, 0));
    }
    fn above(c: *const Cpu) Failure!u32 {
        if (c.steps - c.y_at < 4) return error.BadFlags;
        return c.y orelse error.BadFlags;
    }
    fn holds(c: *const Cpu, float_: bool, cc: u8) Failure!bool {
        if (!float_) return (c.icc orelse return error.BadFlags).holds(cc);
        if (c.model == .v8 and c.steps - c.fcc_at < 2) return error.BadFlags;
        const x = c.fcc orelse return error.BadFlags;
        const e = as.cond;
        return switch (cc) {
            e.feq => x == 0,
            e.fne => x != 0,
            e.flt => x == 1,
            e.fgt => x == 2,
            e.fle => x == 0 or x == 1,
            e.fge => x == 0 or x == 2,
            e.flt ^ 8 => x != 1,
            e.fgt ^ 8 => x != 2,
            e.fle ^ 8 => x == 2 or x == 3,
            e.fge ^ 8 => x == 1 or x == 3,
            else => error.BadFlags,
        };
    }
    /// The window may have been in memory: nothing is above 32 bits there.
    fn spill(c: *Cpu) void {
        if (c.model == .v8) return;
        for (c.r[16..32]) |*x| x.* = (x.* & 0xffff_ffff) | (0x5a5a_a5a5 << 32);
    }
    /// What is at `loc` when a function is called.
    fn at(c: *Cpu, loc: u32, ty: Ty) Failure!u64 {
        const l: ir.Loc = @bitCast(loc);
        const lo: u64 = 0xffff_ffff;
        return switch (l.kind) {
            .gp => if (ty.size() == 8) (c.r[l.n] << 32) | (c.r[l.n + 1] & lo) else c.r[l.n] & lo,
            .sse => c.float(@intCast(as.vec + l.n), ty),
            .stack => (try c.m.load(@as(i64, @intCast(c.r[as.sp] & lo)) + area + l.n, if (ty.size() < 4) .i32 else ty))[0],
        };
    }
};

/// The result of a function of the run-time library; null: it is none.
fn library(c: *Cpu, sym: u32) Failure!?u64 {
    if (sym < 100) return null;
    const h = &halves;
    const list = [_]*const ir.Halves.Helper{ &h.udiv, &h.sdiv, &h.urem, &h.srem, &h.from_f32, &h.from_f64, &h.load, &h.store, &h.swap, &h.fetchadd, &h.cas };
    for (list) |x| if (x.sym == sym) {
        var args: [6]u32 = @splat(0);
        if (x == &h.from_f64) {
            args[0] = @truncate(c.r[as.o0 + 1]);
            args[1] = @truncate(c.r[as.o0]);
        } else for (x.args, &args) |loc, *o| if (loc != none) {
            o.* = @truncate(try c.at(loc, .i32));
        };
        return try t32.library(&c.m, sym, &args) orelse return error.Unsupported;
    };
    return error.Unsupported;
}

/// What happens once the instruction behind a jump is done.
const Pending = union(enum) { nothing, go: usize, call: u32, back };

/// Runs the instructions of `p`, whose `finish` has not failed. `odd`: see `Cpu.odd`. `high`: the
/// stack is no multiple of 16.
pub fn simulate(p: *const z.Code, s: *ir.Scratch, conf: z.Config, locs: []const u32, tys: []const Ty, in: []const u64, high: bool, budget: u32, odd: *bool) (Failure || ir.Error)!t.Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    c.* = .{ .model = conf.model, .leon = conf.leon };
    defer odd.* = c.odd;
    const lo: u64 = 0xffff_ffff;
    for (&c.r, 0..) |*x, i| {
        x.* = 0xdead_0000_beef_0001 *% (i + 3);
        if (conf.model == .v8) x.* &= lo;
    }
    for (&c.f, 0..) |*x, i| x.* = 0xbeef_0001 *% @as(u32, @intCast(i + 3));
    for (c.m.b[0..t.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[t.globals..], 0x55);
    c.r[0] = 0;
    const entry_sp: i64 = t.base + t.mem_size - 1024 - @as(i64, if (high) 8 else 0);
    c.r[as.sp] = @intCast(entry_sp);
    for (locs, tys, in) |loc, ty, x| {
        const l: ir.Loc = @bitCast(loc);
        // Nobody may count on what is above.
        const y: u64 = if (ty == .i8) x | 0x5500 else x;
        switch (l.kind) {
            .gp => if (ty.size() == 8) {
                c.r[l.n] = y >> 32;
                c.r[l.n + 1] = y & lo;
            } else {
                c.r[l.n] = y & lo;
            },
            .sse => try c.setFloat(@intCast(as.vec + l.n), ty, x),
            .stack => try c.m.store(if (l.n == z.hidden) entry_sp + 64 else entry_sp + area + l.n, if (ty.size() < 4) .i32 else ty, .{ y, 0, 0, 0 }),
        }
    }
    const entry = c.r;
    const back = (entry[as.o7] & lo) + @as(u64, if (conf.structure) 12 else 8);
    var trace: u64 = 1;
    var pc: usize = 0;
    var left = budget;
    var pending: Pending = .nothing;
    while (true) {
        if (left == 0) return error.TooLong;
        left -= 1;
        c.steps += 1;
        if (pc >= p.n) return error.BadAddress;
        const i = &p.m[pc];
        if (conf.model == .v8 and as.info(i.op).f != .pseudo and !as.isV8(i.op)) return error.Unsupported;
        const to: usize = if (i.aux != none) (if (i.aux < p.labels.len) p.labels[i.aux] else 0) else @intCast(@max(0, @as(i64, @intCast(pc)) +% i.to));
        pc += 1;
        const now = pending;
        pending = .nothing;
        if (now != .nothing and (as.isJump(i.op) or as.waits(i.op) or i.op == .gone or i.op == .sym)) return error.Unsupported;
        const f = as.info(i.op);
        const ty: Ty = if (f.a == .s) .f32 else .f64;
        const to_ty: Ty = if (f.d == .s) .f32 else .f64;
        switch (f.f) {
            .three => {
                const a = try c.general(i.a);
                const b = try c.second(i);
                const x: u32 = @truncate(a);
                const y: u32 = @truncate(b);
                switch (i.op) {
                    .add => try c.calc(.add, i.d, a, b),
                    .sub => try c.calc(.sub, i.d, a, b),
                    .addx => try c.set(i.d, a +% b +% @intFromBool((c.icc orelse return error.BadFlags).ltu)),
                    .subx => try c.set(i.d, a -% b -% @intFromBool((c.icc orelse return error.BadFlags).ltu)),
                    .@"and" => try c.set(i.d, a & b),
                    .andn => try c.set(i.d, a & ~b),
                    .@"or" => try c.set(i.d, a | b),
                    .orn => try c.set(i.d, a | ~b),
                    .xor => try c.set(i.d, a ^ b),
                    .xnor => try c.set(i.d, ~(a ^ b)),
                    .mulx => try c.calc(.mul, i.d, a, b),
                    .udivx => try c.calc(.udiv, i.d, a, b),
                    .sdivx => try c.calc(.sdiv, i.d, a, b),
                    .umul, .smul => {
                        const q: u64 = if (i.op == .umul) @as(u64, x) * y else @bitCast(@as(i64, @as(i32, @bitCast(x))) * @as(i32, @bitCast(y)));
                        c.y = @intCast(q >> 32);
                        // At once, unlike `wry`.
                        c.y_at = 0;
                        try c.set(i.d, q);
                    },
                    .udiv, .sdiv => {
                        const q = (@as(u64, try c.above()) << 32) | x;
                        if (y == 0) return error.Trap;
                        if (i.op == .udiv) {
                            try c.set(i.d, @min(q / y, lo));
                        } else {
                            const n: i64 = @bitCast(q);
                            const e = @as(i64, @as(i32, @bitCast(y)));
                            if (n == std.math.minInt(i64) and e == -1) return error.Unsupported;
                            const r = @divTrunc(n, e);
                            if (r > std.math.maxInt(i32)) c.odd = true;
                            try c.set(i.d, @bitCast(std.math.clamp(r, std.math.minInt(i32), std.math.maxInt(i32))));
                        }
                    },
                    .wry => {
                        c.y = x ^ y;
                        c.y_at = c.steps;
                    },
                    .subcc => {
                        c.icc = .of(x, y);
                        c.xcc = .ofAll(a, b);
                        try c.set(i.d, a -% b);
                    },
                    .andcc => {
                        // It never borrows.
                        c.icc = .of(x & y, 0);
                        c.xcc = .ofAll(a & b, 0);
                        try c.set(i.d, a & b);
                    },
                    .save => {
                        const new = (a +% b) & lo;
                        if (c.outer != null or i.d != as.sp or i.a != as.sp) return error.BadStack;
                        const old: i64 = @intCast(c.r[as.sp] & lo);
                        const low: i64 = @intCast(new);
                        if (low + area > old or @mod(low, 8) != 0) return error.BadStack;
                        c.outer = c.r[16..32].*;
                        @memcpy(c.r[24..32], c.r[8..16]);
                        for (8..24) |g| c.r[g] = (0xbad3_bad3_bad3_bad3 +% g) & (if (conf.model == .v8) lo else ~@as(u64, 0));
                        c.spill();
                        c.r[as.sp] = new;
                        // The window can go there whenever it likes.
                        @memset(try c.m.at(low, 64), 0x77);
                    },
                    .restore => {
                        if (i.d != 0) return error.Unsupported;
                        const outer = c.outer orelse return error.BadStack;
                        @memcpy(c.r[8..16], c.r[24..32]);
                        c.r[16..32].* = outer;
                        c.outer = null;
                    },
                    .jmpl => {
                        if (i.d == as.o7) {
                            pending = .{ .call = none };
                        } else if ((a +% b) & lo == back) {
                            pending = .back;
                        } else return error.BadReturn;
                        try c.set(i.d, 0xbad1);
                    },
                    else => return error.Unsupported,
                }
            },
            .unary => try c.set(i.d, @popCount(try c.general(i.a))),
            .shift => {
                const a = try c.general(i.a);
                const b = try c.second(i);
                const n: u6 = @intCast(b & 63);
                const n5: u6 = @intCast(b & 31);
                try c.set(i.d, switch (i.op) {
                    .sll => a << n5,
                    .srl => (a & lo) >> n5,
                    .sra => @bitCast(ir.signExtend(@bitCast(a), 32) >> n5),
                    .sllx => a << n,
                    .srlx => a >> n,
                    else => @bitCast(@as(i64, @bitCast(a)) >> n),
                });
            },
            .sethi => try c.set(i.d, @as(u64, @bitCast(i.imm)) << 10),
            .mem, .alt => {
                const alone = i.op == .cas or i.op == .casa_leon;
                const at: i64 = @intCast(((try c.general(i.a)) +% (if (alone) 0 else try c.second(i))) & lo);
                const l: Ty = switch (i.op) {
                    .ldub, .ldsb, .stb, .ldstub => .i8,
                    .lduh, .ldsh, .sth, .lduha_le, .stha_le => .i16,
                    .lduw, .ldsw, .stw, .lduwa_le, .stwa_le, .cas, .casa_leon, .swapw, .ld, .st => .i32,
                    .ldd, .std => .i64,
                    else => return error.Unsupported,
                };
                if (@mod(at, @as(i64, l.size())) != 0) return error.BadAddress;
                const by: u6 = @intCast(64 - l.bits());
                switch (i.op) {
                    .ldub, .lduh, .lduw => try c.set(i.d, (try c.m.load(at, l))[0]),
                    .ldsb, .ldsh, .ldsw => try c.set(i.d, @bitCast(ir.signExtend(@bitCast((try c.m.load(at, l))[0]), l.bits()))),
                    .lduha_le, .lduwa_le => try c.set(i.d, @byteSwap((try c.m.load(at, l))[0]) >> by),
                    .stb, .sth, .stw => try c.m.store(at, l, .{ try c.general(i.d), 0, 0, 0 }),
                    .stha_le, .stwa_le => try c.m.store(at, l, .{ @byteSwap(try c.general(i.d)) >> by, 0, 0, 0 }),
                    .ld, .ldd => try c.setFloat(i.d, to_ty, (try c.m.load(at, l))[0]),
                    .st, .std => try c.m.store(at, l, .{ try c.float(i.d, to_ty), 0, 0, 0 }),
                    .ldstub => {
                        const old = (try c.m.load(at, l))[0];
                        try c.m.store(at, l, .{ 0xff, 0, 0, 0 });
                        try c.set(i.d, old);
                    },
                    .swapw => {
                        const old = (try c.m.load(at, l))[0];
                        try c.m.store(at, l, .{ (try c.general(i.d)) & lo, 0, 0, 0 });
                        try c.set(i.d, old);
                    },
                    .cas, .casa_leon => {
                        if (i.op == .casa_leon and !c.leon) return error.Unsupported;
                        const old = (try c.m.load(at, l))[0];
                        if (old == (try c.general(i.b)) & lo) try c.m.store(at, l, .{ (try c.general(i.d)) & lo, 0, 0, 0 });
                        try c.set(i.d, old);
                    },
                    else => return error.Unsupported,
                }
            },
            .fun => {
                const x = if (f.a == .g) try c.general(i.a) else try c.float(i.a, ty);
                switch (i.op) {
                    .fmovs, .fmovd => try c.setFloat(i.d, to_ty, x),
                    .fnegs => try c.setFloat(i.d, .f32, x ^ (1 << 31)),
                    .fnegd => try c.setFloat(i.d, .f64, x ^ (1 << 63)),
                    .fabss => try c.setFloat(i.d, .f32, x & ~@as(u64, 1 << 31)),
                    .fabsd => try c.setFloat(i.d, .f64, x & ~@as(u64, 1 << 63)),
                    .fsqrts, .fsqrtd => try c.setFloat(i.d, ty, try t.laneOp(.fsqrt, ty, x, 0, 0)),
                    .fstod, .fdtos => try c.setFloat(i.d, to_ty, t.fromF(to_ty, t.toF(ty, x))),
                    .fitos => try c.setFloat(i.d, .f32, @as(u32, @bitCast(@as(f32, @floatFromInt(ir.signExtend(@bitCast(x), 32)))))),
                    .fitod => try c.setFloat(i.d, .f64, @bitCast(@as(f64, @floatFromInt(ir.signExtend(@bitCast(x), 32))))),
                    .fstoi, .fdtoi => {
                        const y = t.toF(ty, x);
                        // Not a number is one of the ends; the interpreter says 0.
                        if (y != y) c.odd = true;
                        try c.setFloat(i.d, to_ty, t.toInt(.i32, y, true));
                    },
                    .lzcnt => try c.set(i.d, @clz(x)),
                    .movstouw => try c.set(i.d, x),
                    .movwtos => try c.setFloat(i.d, .f32, x & lo),
                    else => return error.Unsupported,
                }
            },
            .fbin => {
                const op: ir.Op = switch (i.op) {
                    .fadds, .faddd => .fadd,
                    .fsubs, .fsubd => .fsub,
                    .fmuls, .fmuld => .fmul,
                    .fdivs, .fdivd => .fdiv,
                    else => return error.Unsupported,
                };
                try c.setFloat(i.d, ty, try t.laneOp(op, ty, try c.float(i.a, ty), try c.float(i.b, ty), 0));
            },
            .fma => try c.setFloat(i.d, ty, try t.laneOp(.fma, ty, try c.float(i.a, ty), try c.float(i.b, ty), try c.float(i.c, ty))),
            .fcmp => {
                const x = t.toF(ty, try c.float(i.a, ty));
                const y = t.toF(ty, try c.float(i.b, ty));
                c.fcc = if (x == y) 0 else if (x < y) 1 else if (x > y) 2 else 3;
                c.fcc_at = c.steps;
            },
            .movcc, .fmovcc, .bpcc, .fbcc => {
                // `fbcc` has no `cc`.
                const all = f.f != .fbcc and i.cc == .xcc;
                if (all and c.model == .v8) return error.Unsupported;
                const yes = if (all) try (c.xcc orelse return error.BadFlags).holds(i.c) else try c.holds(f.f == .fbcc or i.cc == .fcc, i.c);
                switch (f.f) {
                    .movcc => if (yes) try c.set(i.d, try c.second(i)),
                    .fmovcc => if (yes) try c.setFloat(i.d, ty, try c.float(i.a, ty)),
                    else => pending = .{ .go = if (yes) to else pc + 1 },
                }
            },
            .bicc => {
                const yes = try c.holds(i.op == .fbfcc or i.op == .fbfcc_a, i.c);
                const annul = i.op == .bicc_a or i.op == .fbfcc_a;
                if (yes) {
                    pending = .{ .go = to };
                } else if (annul) {
                    pc += 1;
                } else pending = .{ .go = pc + 1 };
            },
            .bpr => return error.Unsupported,
            .ba => if (i.op == .ba_a) {
                pc = to;
            } else {
                pending = .{ .go = to };
            },
            // Nobody runs into what stands behind a call.
            .ta, .unimp => return error.Trap,
            .fixed => switch (i.op) {
                .nop, .membar => {},
                .rdy => try c.set(i.d, try c.above()),
                else => return error.Unsupported,
            },
            .pseudo => switch (i.op) {
                .gone => {
                    left += 1;
                    c.steps -= 1;
                },
                .sym => {
                    c.r[5] = 0xbad5;
                    try c.set(i.d, @bitCast(t.base + i.imm));
                },
                .call => {
                    try c.set(as.o7, 0xbad1);
                    pending = .{ .call = i.aux };
                },
                else => return error.Unsupported,
            },
        }
        switch (now) {
            .nothing => {},
            .go => |where| pc = where,
            .call => |which| {
                const known = try library(c, which);
                var sum: u64 = which;
                if (known == null) for (0..t.callee_args) |k| {
                    const q = t.argument32(k);
                    const x = try c.at(argument(q.loc), q.ty);
                    sum = t.mix(sum, t.mask(.{ x, 0, 0, 0 }, q.ty)[0], q.ty.size() == 8);
                };
                const r = known orelse t.callee(&c.m, &trace, sum);
                for (1..32) |g| if ((gp_clobber >> @intCast(g)) & 1 != 0) {
                    c.r[g] = 0xbad0_bad0 +% g;
                };
                for (&c.f, 0..) |*x, g| x.* = 0xbad0_bad0 +% @as(u32, @intCast(g));
                c.icc = null;
                c.xcc = null;
                c.fcc = null;
                c.y = null;
                c.spill();
                // This function's window, and what it has left for the callee's arguments.
                @memset(try c.m.at(@intCast(c.r[as.sp] & lo), area), 0x77);
                c.r[as.o0] = r >> 32;
                c.r[as.o0 + 1] = r & lo;
                // One that gives back a structure goes past the word that says so.
                if (pc < p.n and p.m[pc].op == .unimp) pc += 1;
            },
            .back => {
                if (c.outer != null) return error.BadReturn;
                for (6..32) |g| if ((gp_clobber >> @intCast(g)) & 1 == 0 and (c.r[g] ^ entry[g]) & lo != 0) return error.BadReturn;
                return .{ .ret = (c.r[as.o0] << 32) | (c.r[as.o0 + 1] & lo), .trace = trace, .mem = c.m.b[0..t.globals].* };
            },
        }
    }
}

/// The bytes of `p` are its instructions.
fn reread(p: *const z.Code) !void {
    for (p.m[0..p.n], p.at[0..p.n]) |m0, at| {
        if (as.info(m0.op).f == .pseudo or as.isJump(m0.op)) continue;
        var m = m0;
        m.from = .void;
        m.loc = 0;
        m.keep = false;
        const back = as.decode(std.mem.readInt(u32, p.bytes[at..][0..4], .big)) orelse return error.WrongMachineCode;
        if (!std.meta.eql(m, back)) return error.WrongMachineCode;
    }
}

fn code(s: *ir.Scratch) ir.Error!z.Code {
    return .{
        .m = try s.take(as.M, 100000),
        .at = try s.take(u32, 100001),
        .size = try s.take(u16, 100001),
        .labels = try s.fill(u32, 4000, none),
        .bytes = try s.take(u8, 600000),
        .refs = try s.take(z.Code.Ref, 8000),
    };
}

/// One seed on one processor.
pub fn check(mem: []align(16) u8, model: z.Model, leon: bool, seed: u64, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = undefined;
    const c = try t32.makeFor(&f, &s, true, seed, stats, verbose) orelse return;
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x5eed);
    const r = prng.random();
    f.halves = &halves;
    f.strict = true;
    conventions(&f);
    stats.pass = "sparc";
    const plus = model == .v8plus;
    const conf: z.Config = .{
        .model = model,
        .leon = leon,
        .frame = r.uintLessThan(u32, 4) == 0,
        .structure = r.uintLessThan(u32, 8) == 0,
        .popc = plus and r.boolean(),
        .fmaf = plus and r.boolean(),
        .vis3 = plus and r.boolean(),
    };
    var p = try code(&s);
    z.generate(&f, &s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    try p.finish();
    try reread(&p);
    if (verbose) |w| {
        try w.writeAll("== generated\n");
        try opt.print.write(&f, w);
        for (p.m[0..p.n], 0..) |m, k| {
            for (p.labels, 0..) |l, b| if (l == k) try w.print("b{d}:\n", .{b});
            try w.print("  {d}: {x} {s} d={d} a={d} b={d} c={d} imm={d} aux={d} to={d}\n", .{ k, p.at[k], @tagName(m.op), m.d, m.a, m.b, m.c, m.imm, @as(i32, @bitCast(m.aux)), m.to });
        }
        try w.flush();
    }
    var locs: [t.params32.len]u32 = undefined;
    var tys: [t.params32.len]Ty = undefined;
    for (t.params32, &locs, &tys) |q, *l, *ty| {
        l.* = argument(q.loc);
        ty.* = q.ty;
    }
    for (c.in, c.want) |x, o| {
        var odd = false;
        const got = simulate(&p, &s, conf, &locs, &tys, &x, r.boolean(), 16_000_000, &odd) catch |e| {
            if (odd) break;
            return e;
        };
        if (odd) break;
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

fn many(model: z.Model, leon: bool, most: u32) !void {
    var st: t.Stats = .{};
    for (0..300) |seed| check(&test_mem, model, leon, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 100);
    try std.testing.expect(st.unsupported <= most);
}
// Without a compare and swap many of them are refused.
test "random functions do the same on SPARC V8" {
    try many(.v8, false, 200);
}
test "random functions do the same on a LEON" {
    try many(.v8, true, 40);
}
test "random functions do the same on SPARC V8+" {
    try many(.v8plus, false, 40);
}

const Body = *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V;
const machines = [_]z.Config{ .{ .model = .v8 }, .{ .model = .v8, .leon = true, .frame = true }, .{ .model = .v8plus }, .{ .model = .v8plus, .popc = true, .fmaf = true, .vis3 = true } };

/// One block of `body` between parameters and a result, run on `in`: numbers of 64 bits take two
/// registers from %o0 on, floats their own.
fn small(conf: z.Config, tys: []const Ty, in: []const u64, out: Ty, body: Body) !u64 {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 4000, .blocks = 40, .extra = 2000, .slots = 400 });
    f.big = true;
    f.strict = true;
    f.ptr = .i32;
    f.halves = &halves;
    const b = try f.newBlock();
    var x: [8]ir.V = undefined;
    var locs: [8]u32 = undefined;
    var g: u32 = as.o0;
    for (tys, x[0..tys.len], locs[0..tys.len], 0..) |ty, *v, *l, k| {
        l.* = if (ty.isSse()) ir.Loc.sse(@intCast(k)) else ir.Loc.gp(g);
        if (!ty.isSse()) g += if (ty.size() == 8) 2 else 1;
        v.* = try f.append(b, .{ .op = .param, .ty = ty, .aux = l.* });
    }
    var r = try body(&f, b, x[0..tys.len]);
    if (out.isSse()) r = try f.append(b, .{ .op = .bitcast, .ty = Ty.int(out.size()), .from = out, .a = r });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, r, ir.Loc.gp(if (out.size() == 8) as.o0 else as.o0 + 1) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{ .bytes = 0 });
    var p = try code(&s);
    try z.generate(&f, &s, conf, &p);
    try p.finish();
    try reread(&p);
    var odd = false;
    const got = (try simulate(&p, &s, conf, locs[0..tys.len], tys, in, false, 100_000, &odd)).ret;
    return if (out.size() == 8) got else @as(u32, @truncate(got));
}

test "products, quotients and bytes" {
    const F = struct {
        fn all(comptime op: ir.Op) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    return f.append(b, .{ .op = op, .ty = .i32, .a = x[0], .b = x[1] });
                }
            }.body;
        }
        fn turn(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const y = try f.append(b, .{ .op = .bswap, .ty = .i32, .a = x[0] });
            const h = try f.append(b, .{ .op = .trunc, .ty = .i16, .from = .i32, .a = x[1] });
            const k = try f.append(b, .{ .op = .bswap, .ty = .i16, .a = h });
            const w = try f.append(b, .{ .op = .zext, .ty = .i32, .from = .i16, .a = k });
            return f.append(b, .{ .op = .xor, .ty = .i32, .a = y, .b = w });
        }
    };
    const ab = [_][2]u32{ .{ 100, 7 }, .{ 0xffff_ff9c, 7 }, .{ 0xffff_ffff, 0xffff_fffe }, .{ 0x8000_0000, 3 }, .{ 0x1234_5678, 0x9abc_def0 }, .{ 7, 7 } };
    for (ab) |x| for (machines) |conf| {
        const in = [_]u64{ x[0], x[1] };
        const tys = [_]Ty{ .i32, .i32 };
        inline for ([_]ir.Op{ .mul, .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem }) |op|
            try std.testing.expectEqual((try t.laneOp(op, .i32, x[0], x[1], 0)) & 0xffff_ffff, try small(conf, &tys, &in, .i32, F.all(op)));
        try std.testing.expectEqual(@byteSwap(x[0]) ^ @byteSwap(@as(u16, @truncate(x[1]))), try small(conf, &tys, &in, .i32, F.turn));
    };
}
test "every comparison as a value, as a choice and of two registers" {
    const F = struct {
        fn all(comptime ty: Ty, comptime cc: ir.Cc, comptime choice: ?Ty) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const c = try f.append(b, .{ .op = if (ty.isInt()) .icmp else .fcmp, .ty = ty, .cc = cc, .a = x[0], .b = x[1] });
                    const to = choice orelse return f.append(b, .{ .op = .zext, .ty = .i32, .from = .i8, .a = c });
                    const y = try f.append(b, .{ .op = .iconst, .ty = to, .imm = if (to == .f64) @bitCast(@as(f64, 1)) else 1 });
                    const n = try f.append(b, .{ .op = .iconst, .ty = to, .imm = 0 });
                    const r = try f.append(b, .{ .op = .select, .ty = to, .a = c, .b = y, .c = n });
                    if (to == .i32) return r;
                    return f.append(b, .{ .op = .fptosi, .ty = .i32, .from = .f64, .a = r });
                }
            }.body;
        }
    };
    const nan: u64 = @bitCast(std.math.nan(f64));
    const one: u64 = @bitCast(@as(f64, 1));
    const two: u64 = @bitCast(@as(f64, 2));
    inline for ([_]Ty{ .i8, .i32, .i64, .f64 }) |ty| inline for (std.enums.values(ir.Cc)) |cc| {
        if (ty.isInt() or !cc.isSigned()) inline for ([_]?Ty{ null, .i32, .f64 }) |choice| {
            const ints = [_][2]u64{ .{ 1, 1 }, .{ 1, 2 }, .{ 2, 1 }, .{ ~@as(u64, 0), 1 }, .{ 1, ~@as(u64, 0) }, .{ 1 << 32, 1 } };
            const floats = [_][2]u64{ .{ one, one }, .{ one, two }, .{ two, one }, .{ nan, one }, .{ one, nan }, .{ nan, nan } };
            for (if (ty.isInt()) ints else floats) |x| {
                const p: f64 = @bitCast(x[0]);
                const q: f64 = @bitCast(x[1]);
                const want = if (ty.isInt()) cc.eval(@bitCast(x[0]), @bitCast(x[1]), ty.bits()) else switch (cc) {
                    .eq => p == q,
                    .ne => p != q,
                    .ult => p < q,
                    .ule => p <= q,
                    .ugt => p > q,
                    else => p >= q,
                };
                for (machines) |conf| try std.testing.expectEqual(@as(u64, @intFromBool(want)), try small(conf, &.{ ty, ty }, &x, .i32, F.all(ty, cc, choice)));
            }
        };
    };
}
test "doubles between registers" {
    const F = struct {
        fn sum(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const k = try f.append(b, .{ .op = .iconst, .ty = .f64, .imm = @bitCast(@as(f64, -1234.56789)) });
            const y = try f.append(b, .{ .op = .fmul, .ty = .f64, .a = x[0], .b = k });
            const n = try f.append(b, .{ .op = .fneg, .ty = .f64, .a = y });
            const a = try f.append(b, .{ .op = .fabs, .ty = .f64, .a = x[1] });
            return f.append(b, .{ .op = .fadd, .ty = .f64, .a = n, .b = a });
        }
        /// To a whole number of 64 bits, which the library does, and its bits as a double.
        fn there(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const n = try f.append(b, .{ .op = .fptosi, .ty = .i64, .from = .f64, .a = x[0] });
            const y = try f.append(b, .{ .op = .bitcast, .ty = .i64, .from = .f64, .a = x[1] });
            const s = try f.append(b, .{ .op = .add, .ty = .i64, .a = n, .b = y });
            return f.append(b, .{ .op = .bitcast, .ty = .f64, .from = .i64, .a = s });
        }
    };
    const p: f64 = 3.5e10;
    const q: f64 = -2.25;
    const in = [_]u64{ @bitCast(p), @bitCast(q) };
    for (machines) |conf| {
        try std.testing.expectEqual(@as(u64, @bitCast(-(p * -1234.56789) + 2.25)), try small(conf, &.{ .f64, .f64 }, &in, .f64, F.sum));
        try std.testing.expectEqual(in[1] +% 35_000_000_000, try small(conf, &.{ .f64, .f64 }, &in, .f64, F.there));
    }
}
test "a structure comes back in memory" {
    // This function writes one where its caller says, and calls another that does the same.
    for (machines) |conf0| {
        var conf = conf0;
        conf.structure = true;
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 40, .extra = 400, .slots = 40 });
        f.big = true;
        f.strict = true;
        f.ptr = .i32;
        f.halves = &halves;
        const b = try f.newBlock();
        const hidden = ir.Loc.stack(z.hidden);
        const to = try f.append(b, .{ .op = .param, .ty = .i32, .aux = hidden });
        const x = try f.append(b, .{ .op = .param, .ty = .i32, .aux = ir.Loc.gp(8) });
        const at = try f.newExtra(ir.Call.words + 2);
        const v = try f.append(b, .{ .op = .call, .ty = .i32, .aux = 5, .info = at });
        f.call(v).* = .{ .gp_clobber = gp_clobber, .sse_clobber = sse_clobber, .ret = .{ ir.Loc.gp(8), none }, .stack_size = 0, .noreturn_ = 0, .nargs = 1, .pop = 12 };
        f.args(v)[0] = to;
        f.args(v)[1] = hidden;
        f.has_call = true;
        _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = to, .imm = 8, .c = x });
        const n = try f.newExtra(3);
        f.extra[n..][0..3].* = .{ 1, to, ir.Loc.gp(8) };
        _ = try f.append(b, .{ .op = .ret, .aux = n });
        try opt.optimize(&f, &s, .{ .bytes = 0 });
        var p = try code(&s);
        try z.generate(&f, &s, conf, &p);
        try p.finish();
        try reread(&p);
        var words: u32 = 0;
        var stores: u32 = 0;
        for (p.m[0..p.n], 0..) |m, k| {
            if (m.op == .unimp) {
                words += 1;
                try std.testing.expectEqual(12, m.imm);
                try std.testing.expectEqual(as.Op.call, p.m[k - 2].op);
            }
            stores += @intFromBool(m.op == .stw and m.a == as.sp and m.imm == 64);
        }
        try std.testing.expectEqual(1, words);
        try std.testing.expectEqual(1, stores);
    }
}
test "the arguments of a variadic function lie where its caller left room" {
    const F = struct {
        fn third(f: *ir.Func, b: B, _: []const ir.V) ir.Error!ir.V {
            const a = try f.append(b, .{ .op = .frame, .ty = .i32, .imm = 2 });
            const x = try f.append(b, .{ .op = .load, .ty = .i32, .a = a, .imm = 8 });
            const y = try f.append(b, .{ .op = .load, .ty = .i32, .a = a, .imm = 12 });
            return f.append(b, .{ .op = .add, .ty = .i32, .a = x, .b = y });
        }
    };
    for ([_]z.Model{ .v8, .v8plus }) |model|
        try std.testing.expectEqual(99 + 7, try small(.{ .model = model, .varargs = true }, &.{ .i32, .i32, .i32, .i32 }, &.{ 5, 6, 99, 7 }, .i32, F.third));
}
test "a large frame touches its pages" {
    const F = struct {
        fn far(comptime size: u32) *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const a = try f.append(b, .{ .op = .slot, .ty = f.ptr, .aux = try f.newSlot(size, 3) });
                    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = a, .c = x[0], .flags = .{ .@"volatile" = true } });
                    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = a, .c = x[1], .imm = size - 8, .flags = .{ .@"volatile" = true } });
                    return f.append(b, .{ .op = .load, .ty = .i32, .a = a, .flags = .{ .@"volatile" = true } });
                }
            }.body;
        }
    };
    inline for (.{ 2000, 4096, 5000, 9000, 12288, 14000 }) |size| {
        for (machines) |c| {
            var conf = c;
            conf.probe = true;
            try std.testing.expectEqual(77, try small(conf, &.{ .i32, .i32 }, &.{ 77, 5 }, .i32, F.far(size)));
        }
    }
}
test "a frame that a constant does not reach across" {
    const F = struct {
        fn far(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const low = try f.newSlot(8, 3);
            const big = try f.newSlot(12000, 3);
            const wide = try f.newSlot(64, 6);
            var sum = x[1];
            for ([_]u32{ low, big, wide, big }, 0..) |slot, k| {
                const off: i64 = if (k == 3) 11992 else 0;
                const a = try f.append(b, .{ .op = .slot, .ty = .i32, .aux = slot, .imm = off });
                const y = try f.append(b, .{ .op = .add, .ty = .i32, .a = x[0], .imm = @intCast(k) });
                _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = a, .c = y, .flags = .{ .@"volatile" = true } });
            }
            for ([_]u32{ low, big, wide, big }, 0..) |slot, k| {
                const a = try f.append(b, .{ .op = .slot, .ty = .i32, .aux = slot, .imm = if (k == 3) 11992 else 0 });
                const y = try f.append(b, .{ .op = .load, .ty = .i32, .a = a, .flags = .{ .@"volatile" = true } });
                sum = try f.append(b, .{ .op = .add, .ty = .i32, .a = sum, .b = y });
            }
            return sum;
        }
    };
    for (machines) |conf| try std.testing.expectEqual(4 * 1000 + 6 + 77, try small(conf, &.{ .i32, .i32 }, &.{ 1000, 77 }, .i32, F.far));
}
test "atomic operations of every size" {
    const F = struct {
        fn all(comptime op: ir.Op, comptime ty: Ty, comptime ordered: bool) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    // Small ones in the lower half of a word.
                    const p = if (ty.size() < 4) try f.append(b, .{ .op = .add, .ty = .i32, .a = x[0], .imm = 6 }) else x[0];
                    var i: ir.Inst = .{ .op = op, .ty = ty, .a = p, .c = x[1], .flags = .{ .ordered = ordered } };
                    if (op == .cas) {
                        i.b = x[1];
                        i.c = x[2];
                    }
                    const old = try f.append(b, i);
                    const n = try f.append(b, .{ .op = .load, .ty = ty, .a = p, .flags = .{ .@"volatile" = true } });
                    if (ty.size() >= 4) return f.append(b, .{ .op = .xor, .ty = ty, .a = old, .b = n });
                    const y = try f.append(b, .{ .op = .zext, .ty = .i32, .from = ty, .a = old });
                    const x2 = try f.append(b, .{ .op = .zext, .ty = .i32, .from = ty, .a = n });
                    return f.append(b, .{ .op = .xor, .ty = .i32, .a = y, .b = x2 });
                }
            }.body;
        }
    };
    inline for ([_]Ty{ .i8, .i16, .i32 }) |ty| inline for ([_]ir.Op{ .swap, .fetchadd, .cas }) |op| inline for ([_]bool{ false, true }) |ordered| {
        // As `simulate` fills the memory.
        var old: u64 = 0;
        const from: usize = if (ty.size() < 4) 6 else 0;
        for (0..ty.size()) |k| old |= @as(u64, @as(u8, @truncate((from + k) *% 37 +% 11))) << @intCast(8 * (ty.size() - 1 - k));
        for ([_]u64{ old, old +% 1 }) |expected| for (machines) |conf| {
            const new: u64 = 0x5566_7788;
            const after: i64 = ir.zeroExtend(@bitCast(switch (op) {
                .swap => new,
                .fetchadd => old +% new,
                else => if (expected == old) new else old,
            }), ty.bits());
            const in = [_]u64{ @bitCast(t.base), new, expected };
            const tys = [_]Ty{ .i32, ty, ty };
            if (conf.model == .v8 and !conf.leon and !(op == .swap and ty == .i32)) {
                try std.testing.expectError(error.Unsupported, small(conf, &tys, &in, .i32, F.all(op, ty, ordered)));
                continue;
            }
            const want = ir.zeroExtend(@as(i64, @bitCast(old)) ^ after, 32);
            try std.testing.expectEqual(@as(u64, @bitCast(want)), try small(conf, &tys, &in, .i32, F.all(op, ty, ordered)));
        };
    };
}
