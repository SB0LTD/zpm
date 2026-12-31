//! The random functions of testing.sig on a simulated PowerPC, of 64 and of 32 bits, with either
//! end of a number first in memory.

const std = @import("std");
const opt = @import("opt.sig");
const t = @import("testing.sig");
const t32 = @import("testing32.sig");
const ir = opt.ir;
const ppc = opt.ppc64;
const as = ppc.as;
const Ty = ir.Ty;
const B = ir.B;
const none = ir.none;
const Failure = t.Failure;

/// Where testing.sig puts parameters and arguments, as registers of this machine.
fn argument(loc: u32, x32: bool) u32 {
    const l: ir.Loc = @bitCast(loc);
    return switch (l.kind) {
        .stack => loc,
        .sse => ir.Loc.sse(1 + @as(u32, l.n)),
        .gp => ir.Loc.gp(if (x32) 3 + @as(u32, l.n) else switch (l.n) {
            7 => 3,
            6 => 4,
            2 => 5,
            1 => 6,
            8 => 7,
            else => 8,
        }),
    };
}
const gp_clobber: u32 = 0x0000_1ff9;
const sse_clobber: u32 = 0x0000_3fff;

fn conventions(f: *ir.Func) void {
    const x32 = f.ptr == .i32;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => f.insts[v].aux = argument(f.insts[v].aux, x32),
            .call => {
                const c = f.call(v);
                c.gp_clobber = gp_clobber;
                c.sse_clobber = sse_clobber;
                // Halves of one integer: split64 knows which comes first.
                c.ret = .{ ir.Loc.gp(3), if (x32 and f.insts[v].ty == .i64) none else ir.Loc.gp(4) };
                const ar = f.args(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = argument(ar[k], x32);
            },
            .ret => {
                const ar = f.rets(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = ir.Loc.gp(if (@as(ir.Loc, @bitCast(ar[k])).n == 0) 3 else 4);
            },
            else => {},
        };
    }
}

/// The library's functions on 32 bits. Of a pair of registers the first has the end of the number
/// that is first in memory.
fn helpers(comptime big: bool) ir.Halves {
    const lo = @as(u32, if (big) 1 else 0);
    const r = ir.Loc.gp;
    const back = [2]u32{ r(3 + lo), r(4 - lo) };
    const four = [6]u32{ r(3 + lo), r(4 - lo), r(5 + lo), r(6 - lo), none, none };
    const value = [6]u32{ r(3), r(5 + lo), r(6 - lo), r(7), none, none };
    const float = [6]u32{ ir.Loc.sse(1), none, none, none, none, none };
    const S = struct {
        fn of(s: t32.Sym, args: [6]u32, ret: [2]u32) ir.Halves.Helper {
            return .{ .sym = @backingInt(s), .args = args, .ret = ret };
        }
    };
    return .{
        .gp_clobber = gp_clobber,
        .sse_clobber = sse_clobber,
        .udiv = S.of(.udiv, four, back),
        .sdiv = S.of(.sdiv, four, back),
        .urem = S.of(.urem, four, back),
        .srem = S.of(.srem, four, back),
        .from_f32 = S.of(.from_f32, float, back),
        .from_f64 = S.of(.from_f64, float, back),
        .load = S.of(.load, .{ r(3), r(4), none, none, none, none }, back),
        .store = S.of(.store, value, .{ none, none }),
        .swap = S.of(.swap, value, back),
        .fetchadd = S.of(.fetchadd, value, back),
        .cas = S.of(.cas, .{ r(3), r(4), r(5 + lo), r(6 - lo), r(7), r(8) }, .{ none, none }),
    };
}
const halves = [2]ir.Halves{ helpers(false), helpers(true) };
fn helperOf(h: *const ir.Halves, sym: u32) ?ir.Halves.Helper {
    for ([_]ir.Halves.Helper{ h.udiv, h.sdiv, h.urem, h.srem, h.from_f32, h.from_f64, h.load, h.store, h.swap, h.fetchadd, h.cas }) |x| {
        if (x.sym == sym) return x;
    }
    return null;
}

/// An f32 as its register has it, and back, bit for bit.
fn widen(x: u32) u64 {
    if ((x >> 23) & 0xff == 0xff) return (@as(u64, x >> 31) << 63) | (@as(u64, 0x7ff) << 52) | (@as(u64, x & 0x7f_ffff) << 29);
    return @bitCast(@as(f64, @as(f32, @bitCast(x))));
}
fn narrow(x: u64) u32 {
    if ((x >> 52) & 0x7ff == 0x7ff) return @intCast(((x >> 63) << 31) | (0xff << 23) | ((x >> 29) & 0x7f_ffff));
    return @bitCast(@as(f32, @floatCast(@as(f64, @bitCast(x)))));
}
fn rotated(x: u32, n: u32) u64 {
    return std.math.rotl(u32, x, @as(u5, @intCast(n)));
}

const Cpu = struct {
    /// 0-31 general, 32-63 floating.
    r: [64]u64 = undefined,
    lr: u64 = 0x1111_2220,
    ctr: u64 = 0,
    /// cr0, when something has written it, and the carry.
    cr: ?[4]bool = null,
    ca: ?bool = null,
    m: t.Mem = .{},
    x32: bool = false,

    const junk: u64 = 0xdead_1234_0000_0000;

    fn set(c: *Cpu, d: u8, v: u64) Failure!void {
        if (d == as.toc or d == as.tp or d > 31) return error.BadRegister;
        if (d == as.sp and v % 16 != 0) return error.BadStack;
        c.r[d] = c.fit(v);
    }
    /// What only says something about the lower half.
    fn set32(c: *Cpu, d: u8, v: u64) Failure!void {
        try c.set(d, (v & 0xffff_ffff) | junk);
    }
    fn fit(c: *const Cpu, v: u64) u64 {
        return if (c.x32) v & 0xffff_ffff else v;
    }
    fn general(c: *const Cpu, g: u8) Failure!u64 {
        if (g > 31) return error.BadRegister;
        return c.r[g];
    }
    /// As a base, where register 0 is nothing.
    fn from(c: *const Cpu, g: u8) Failure!u64 {
        return if (g == 0) 0 else c.general(g);
    }
    fn float(c: *const Cpu, g: u8) Failure!u64 {
        if (g < 32 or g > 63) return error.BadRegister;
        return c.r[g];
    }
    fn setFloat(c: *Cpu, g: u8, v: u64) Failure!void {
        if (g < 32 or g > 63) return error.BadRegister;
        c.r[g] = v;
    }
    fn flag(c: *const Cpu, n: u8) Failure!bool {
        if (n > 3) return error.BadRegister;
        return (c.cr orelse return error.BadFlags)[n];
    }
    fn calc(c: *Cpu, op: ir.Op, d: u8, x: u64, y: u64) Failure!void {
        try c.set(d, try t.laneOp(op, .i64, x, y, 0));
    }
    fn calc32(c: *Cpu, op: ir.Op, d: u8, x: u64, y: u64) Failure!void {
        try c.set32(d, try t.laneOp(op, .i32, x & 0xffff_ffff, y & 0xffff_ffff, 0));
    }
    fn compare(c: *Cpu, signed: bool, x: u64, y: u64, bits: u32) void {
        const a: i64 = @bitCast(x);
        const b: i64 = @bitCast(y);
        c.cr = .{ (if (signed) ir.Cc.slt else ir.Cc.ult).eval(a, b, bits), (if (signed) ir.Cc.sgt else ir.Cc.ugt).eval(a, b, bits), ir.Cc.eq.eval(a, b, bits), false };
    }
    /// ~x + y + carry, or x + y + carry.
    fn sum(c: *Cpu, d: u8, x: u64, y: u64, carry: bool) Failure!void {
        const all = @as(u128, c.fit(x)) + c.fit(y) + @intFromBool(carry);
        c.ca = (all >> (if (c.x32) 32 else 64)) & 1 != 0;
        try c.set(d, @truncate(all));
    }
    /// The bits `mb` to `me` of the lower word, counted from its top; from me to mb those outside,
    /// and the upper word.
    fn bits32(imm: i64) u64 {
        const mb: u5 = @intCast((imm >> 6) & 31);
        const me: u5 = @intCast((imm >> 12) & 31);
        const x = @as(u32, 0xffff_ffff) >> mb;
        const y = @as(u32, 0xffff_ffff) << (31 - me);
        return if (mb <= me) x & y else (@as(u64, 0xffff_ffff) << 32) | (x | y);
    }
};

/// Runs the instructions of `p`, whose `finish` has not failed.
pub fn simulate(p: *const ppc.Code, s: *ir.Scratch, conf: ppc.Config, locs: []const u32, tys: []const Ty, in: []const u64, budget: u32) (Failure || ir.Error)!t.Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    const x32 = conf.ppc32;
    c.* = .{ .x32 = x32 };
    c.m.big = p.big;
    for (&c.r, 0..) |*x, i| x.* = 0xdead_0000_beef_0001 *% (i + 3);
    for (c.r[0..32]) |*x| x.* = c.fit(x.*);
    for (c.m.b[0..t.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[t.globals..], 0x55);
    const entry_sp: i64 = t.base + t.mem_size - 1024;
    const header: i64 = conf.header();
    c.r[as.sp] = @bitCast(entry_sp);
    for (locs, tys, in) |loc, ty, x| {
        const l: ir.Loc = @bitCast(loc);
        const y: u64 = switch (ty) {
            .i32 => x | Cpu.junk,
            .i8 => x | 0x5500,
            .f32 => widen(@truncate(x)),
            else => x,
        };
        switch (l.kind) {
            .gp => {
                c.r[l.n] = c.fit(y);
                if (x32 and ty == .i64) {
                    c.r[l.n] = if (p.big) y >> 32 else y & 0xffff_ffff;
                    c.r[l.n + 1] = if (p.big) y & 0xffff_ffff else y >> 32;
                }
            },
            .sse => c.r[32 + l.n] = y,
            .stack => try c.m.store(entry_sp + header + l.n, if (x32 and ty.size() < 8) .i32 else .i64, .{ y, 0, 0, 0 }),
        }
    }
    const entry = c.r;
    const back = c.lr;
    var trace: u64 = 1;
    var pc: usize = 0;
    var left = budget;
    // What a reservation was made for, while nothing has disturbed it.
    var mine: ?i64 = null;
    var tries: u32 = 0;
    while (true) {
        if (left == 0) return error.TooLong;
        left -= 1;
        if (pc >= p.n) return error.BadAddress;
        const i = &p.m[pc];
        const to: usize = if (i.aux != none) (if (i.aux < p.labels.len) p.labels[i.aux] else 0) else @intCast(@max(0, @as(i64, @intCast(pc)) +% i.imm));
        pc += 1;
        const a = c.r[i.a];
        const b = c.r[i.b];
        const imm: u64 = @bitCast(i.imm);
        const f = as.info(i.op).f;
        // Where memory is read or written.
        const at: i64 = switch (f) {
            .lo, .lo4, .st, .st4 => @bitCast(c.fit(try c.from(i.a) +% imm)),
            .lx, .sx => @bitCast(c.fit(try c.from(i.a) +% try c.general(i.c))),
            .rr, .rc => @bitCast(try c.general(i.a)),
            else => 0,
        };
        switch (i.op) {
            .addi => try c.set(i.d, try c.from(i.a) +% imm),
            .addis => try c.set(i.d, try c.from(i.a) +% (imm << 16)),
            .addic => try c.sum(i.d, a, imm, false),
            .subfic => try c.sum(i.d, ~a, imm, true),
            .mulli => try c.calc(.mul, i.d, a, imm),
            .ori => try c.set(i.d, a | imm),
            .oris => try c.set(i.d, a | (imm << 16)),
            .xori => try c.set(i.d, a ^ imm),
            .xoris => try c.set(i.d, a ^ (imm << 16)),
            .andi_, .andis_ => {
                const x = a & (if (i.op == .andi_) imm else imm << 16);
                try c.set(i.d, x);
                c.compare(true, x, 0, if (x32) 32 else 64);
            },
            .add => try c.set(i.d, a +% b),
            .subf => try c.set(i.d, b -% a),
            .neg => try c.set(i.d, 0 -% a),
            .mullw => try c.set(i.d, @bitCast(ir.signExtend(@bitCast(a), 32) *% ir.signExtend(@bitCast(b), 32))),
            .mulhw => try c.calc32(.mulhs, i.d, a, b),
            .mulhwu => try c.calc32(.mulhu, i.d, a, b),
            .mulld => try c.calc(.mul, i.d, a, b),
            .mulhd => try c.calc(.mulhs, i.d, a, b),
            .mulhdu => try c.calc(.mulhu, i.d, a, b),
            .divw => try c.calc32(.sdiv, i.d, a, b),
            .divwu => try c.calc32(.udiv, i.d, a, b),
            .divd => try c.calc(.sdiv, i.d, a, b),
            .divdu => try c.calc(.udiv, i.d, a, b),
            .modsw => try c.calc32(.srem, i.d, a, b),
            .moduw => try c.calc32(.urem, i.d, a, b),
            .modsd => try c.calc(.srem, i.d, a, b),
            .modud => try c.calc(.urem, i.d, a, b),
            .subfe => try c.sum(i.d, ~a, b, c.ca orelse return error.BadFlags),
            .@"and" => try c.set(i.d, a & b),
            .@"or" => try c.set(i.d, a | b),
            .xor => try c.set(i.d, a ^ b),
            .nor => try c.set(i.d, ~(a | b)),
            .andc => try c.set(i.d, a & ~b),
            .orc => try c.set(i.d, a | ~b),
            .extsb => try c.set(i.d, @bitCast(ir.signExtend(@bitCast(a), 8))),
            .extsh => try c.set(i.d, @bitCast(ir.signExtend(@bitCast(a), 16))),
            .extsw => try c.set(i.d, @bitCast(ir.signExtend(@bitCast(a), 32))),
            .cntlzw => try c.set(i.d, @clz(@as(u32, @truncate(a)))),
            .cntlzd => try c.set(i.d, @clz(a)),
            .cnttzw => try c.set(i.d, @ctz(@as(u32, @truncate(a)))),
            .cnttzd => try c.set(i.d, @ctz(a)),
            // Each word by itself.
            .popcntw => try c.set(i.d, @popCount(a & 0xffff_ffff) | (@as(u64, @popCount(a >> 32)) << 32)),
            .popcntd => try c.set(i.d, @popCount(a)),
            .slw, .srw => {
                const n = b & 63;
                const x = a & 0xffff_ffff;
                try c.set(i.d, if (n > 31) 0 else if (i.op == .slw) (x << @intCast(n)) & 0xffff_ffff else x >> @intCast(n));
            },
            .sld, .srd => {
                const n = b & 127;
                try c.set(i.d, if (n > 63) 0 else if (i.op == .sld) a << @intCast(n) else a >> @intCast(n));
            },
            .sraw, .srawi => {
                const n = if (i.op == .sraw) b & 63 else imm;
                try c.set(i.d, @bitCast(ir.signExtend(@bitCast(a), 32) >> @intCast(n)));
            },
            .srad, .sradi => {
                const n = @min(63, if (i.op == .srad) b & 127 else imm);
                try c.set(i.d, @bitCast(@as(i64, @bitCast(a)) >> @intCast(n)));
            },
            .rlwinm, .rlwimi => {
                const x = rotated(@truncate(a), @intCast(i.imm & 31));
                const m = Cpu.bits32(i.imm);
                const y = (x | (x << 32)) & m;
                try c.set(i.d, if (i.op == .rlwinm) y else y | (c.r[i.d] & ~m));
            },
            .rldicl, .rldicr, .rldimi => {
                const n: u6 = @intCast(i.imm & 63);
                const k: u6 = @intCast((i.imm >> 6) & 63);
                const x = std.math.rotl(u64, a, n);
                const all = ~@as(u64, 0);
                switch (i.op) {
                    .rldicl => try c.set(i.d, x & (all >> k)),
                    .rldicr => try c.set(i.d, x & (all << (63 - k))),
                    else => {
                        const m = (all >> k) & (all << n);
                        try c.set(i.d, (x & m) | (c.r[i.d] & ~m));
                    },
                }
            },
            .isel => try c.set(i.d, if (try c.flag(i.c)) try c.from(i.a) else b),
            .cmpw => c.compare(true, a, b, 32),
            .cmplw => c.compare(false, a, b, 32),
            .cmpd => c.compare(true, a, b, 64),
            .cmpld => c.compare(false, a, b, 64),
            .cmpwi => c.compare(true, a, imm, 32),
            .cmplwi => c.compare(false, a, imm, 32),
            .cmpdi => c.compare(true, a, imm, 64),
            .cmpldi => c.compare(false, a, imm, 64),
            .fcmpu => {
                const x: f64 = @bitCast(try c.float(i.a));
                const y: f64 = @bitCast(try c.float(i.b));
                c.cr = .{ x < y, x > y, x == y, x != x or y != y };
            },
            .cror => {
                const x = try c.flag(i.a) or try c.flag(i.b);
                if (i.d > 3) return error.BadRegister;
                c.cr.?[i.d] = x;
            },
            .mfocrf => {
                // Only its own field means something.
                var x: u64 = 0xdead_beef_0bad_f00d;
                for (0..4) |k| x |= @as(u64, @intFromBool(try c.flag(@intCast(k)))) << @intCast(31 - k);
                try c.set(i.d, x);
            },
            .mflr => try c.set(i.d, c.lr),
            .mtlr => c.lr = a,
            .mfctr => try c.set(i.d, c.ctr),
            .mtctr => c.ctr = a,
            .lbz, .lbzx => try c.set(i.d, (try c.m.load(at, .i8))[0]),
            .lhz, .lhzx => try c.set(i.d, (try c.m.load(at, .i16))[0]),
            .lha, .lhax => try c.set(i.d, @bitCast(ir.signExtend(@bitCast((try c.m.load(at, .i16))[0]), 16))),
            .lwz, .lwzx => try c.set(i.d, (try c.m.load(at, .i32))[0]),
            .lwa, .lwax => try c.set(i.d, @bitCast(ir.signExtend(@bitCast((try c.m.load(at, .i32))[0]), 32))),
            .ld, .ldx => {
                const x = (try c.m.load(at, .i64))[0];
                // The table of contents comes back as it was.
                if (i.d == as.toc and x == entry[as.toc]) continue;
                try c.set(i.d, x);
            },
            .lhbrx => try c.set(i.d, @byteSwap(@as(u16, @truncate((try c.m.load(at, .i16))[0])))),
            .lwbrx => try c.set(i.d, @byteSwap(@as(u32, @truncate((try c.m.load(at, .i32))[0])))),
            .ldbrx => try c.set(i.d, @byteSwap((try c.m.load(at, .i64))[0])),
            .stb, .stbx => try c.m.store(at, .i8, .{ try c.general(i.b), 0, 0, 0 }),
            .sth, .sthx => try c.m.store(at, .i16, .{ try c.general(i.b), 0, 0, 0 }),
            .stw, .stwx => try c.m.store(at, .i32, .{ try c.general(i.b), 0, 0, 0 }),
            .std, .stdx => try c.m.store(at, .i64, .{ try c.general(i.b), 0, 0, 0 }),
            .sthbrx => try c.m.store(at, .i16, .{ @byteSwap(@as(u16, @truncate(try c.general(i.b)))), 0, 0, 0 }),
            .stwbrx => try c.m.store(at, .i32, .{ @byteSwap(@as(u32, @truncate(try c.general(i.b)))), 0, 0, 0 }),
            .stdbrx => try c.m.store(at, .i64, .{ @byteSwap(try c.general(i.b)), 0, 0, 0 }),
            .stwu, .stdu, .stwux, .stdux => {
                if (i.a == 0) return error.BadRegister;
                try c.m.store(at, if (i.op == .stwu or i.op == .stwux) .i32 else .i64, .{ b, 0, 0, 0 });
                try c.set(i.a, @bitCast(at));
            },
            .lbarx, .lharx, .lwarx, .ldarx => {
                const ty: Ty = switch (i.op) {
                    .lbarx => .i8,
                    .lharx => .i16,
                    .lwarx => .i32,
                    else => .i64,
                };
                if (@mod(at, @as(i64, ty.size())) != 0) return error.BadAddress;
                try c.set(i.d, (try c.m.load(at, ty))[0]);
                mine = at;
            },
            .stbcx_, .sthcx_, .stwcx_, .stdcx_ => {
                // Now and then somebody was in between.
                tries +%= 1;
                const ok = mine != null and mine.? == at and tries % 7 != 0;
                if (ok) try c.m.store(at, switch (i.op) {
                    .stbcx_ => .i8,
                    .sthcx_ => .i16,
                    .stwcx_ => .i32,
                    else => .i64,
                }, .{ b, 0, 0, 0 });
                c.cr = .{ false, false, ok, false };
                mine = null;
            },
            .sync, .lwsync, .isync, .nop => {},
            .b => pc = to,
            .bt => if (try c.flag(i.a)) {
                pc = to;
            },
            .bf => if (!try c.flag(i.a)) {
                pc = to;
            },
            .lfs, .lfsx => try c.setFloat(i.d, widen(@truncate((try c.m.load(at, .i32))[0]))),
            .lfd, .lfdx => try c.setFloat(i.d, (try c.m.load(at, .i64))[0]),
            .stfs, .stfsx => try c.m.store(at, .i32, .{ narrow(try c.float(i.b)), 0, 0, 0 }),
            .stfd, .stfdx => try c.m.store(at, .i64, .{ try c.float(i.b), 0, 0, 0 }),
            .fadds, .fsubs, .fmuls, .fdivs, .fmadds, .fsqrts => {
                const y = if (i.op == .fsqrts) 0 else narrow(try c.float(i.b));
                const z = if (i.op == .fmadds) narrow(try c.float(i.c)) else 0;
                try c.setFloat(i.d, widen(@truncate(try t.laneOp(switch (i.op) {
                    .fadds => .fadd,
                    .fsubs => .fsub,
                    .fmuls => .fmul,
                    .fdivs => .fdiv,
                    .fmadds => .fma,
                    else => .fsqrt,
                }, .f32, narrow(try c.float(i.a)), y, z))));
            },
            .fadd, .fsub, .fmul, .fdiv, .fmadd, .fsqrt, .fneg, .fabs => {
                const y = if (f == .f1) 0 else try c.float(i.b);
                const z = if (i.op == .fmadd) try c.float(i.c) else 0;
                try c.setFloat(i.d, try t.laneOp(switch (i.op) {
                    .fadd => .fadd,
                    .fsub => .fsub,
                    .fmul => .fmul,
                    .fdiv => .fdiv,
                    .fmadd => .fma,
                    .fsqrt => .fsqrt,
                    .fneg => .fneg,
                    else => .fabs,
                }, .f64, try c.float(i.a), y, z));
            },
            .fmr => try c.setFloat(i.d, try c.float(i.a)),
            .frsp => try c.setFloat(i.d, widen(@truncate(t.fromF(.f32, @bitCast(try c.float(i.a)))))),
            .frim => try c.setFloat(i.d, @bitCast(@floor(@as(f64, @bitCast(try c.float(i.a)))))),
            .frip => try c.setFloat(i.d, @bitCast(@ceil(@as(f64, @bitCast(try c.float(i.a)))))),
            .friz => try c.setFloat(i.d, @bitCast(@trunc(@as(f64, @bitCast(try c.float(i.a)))))),
            // Of what is not a number the processor makes the least one; the interpreter says 0,
            // and no program may ask.
            .fctidz => try c.setFloat(i.d, t.toInt(.i64, @bitCast(try c.float(i.a)), true)),
            .fctiwz => try c.setFloat(i.d, (t.toInt(.i32, @bitCast(try c.float(i.a)), true) & 0xffff_ffff) | Cpu.junk),
            .fcfid => try c.setFloat(i.d, @bitCast(@as(f64, @floatFromInt(@as(i64, @bitCast(try c.float(i.a))))))),
            .fcfids => try c.setFloat(i.d, widen(@bitCast(@as(f32, @floatFromInt(@as(i64, @bitCast(try c.float(i.a)))))))),
            .mtvsrd => try c.setFloat(i.d, try c.general(i.a)),
            .mfvsrd => try c.set(i.d, try c.float(i.a)),
            .xscvspdpn => try c.setFloat(i.d, widen(@truncate(try c.float(i.a) >> 32))),
            .xscvdpspn => try c.setFloat(i.d, (@as(u64, narrow(try c.float(i.a))) << 32) | 0x1234_5678),
            .sym => {
                try c.set(i.d, @bitCast(t.base + i.imm));
                c.r[0] = c.fit(0xbad0);
            },
            .call => {
                const h = if (x32) helperOf(&halves[@intFromBool(p.big)], i.aux) else null;
                var known: ?u64 = null;
                if (h) |x| {
                    var words: [8]u32 = undefined;
                    var n: usize = 0;
                    for (x.args) |loc| if (loc != none) {
                        const l: ir.Loc = @bitCast(loc);
                        if (l.kind == .gp) {
                            words[n] = @truncate(c.r[l.n]);
                            n += 1;
                        } else {
                            const y = c.r[32 + @as(usize, l.n)];
                            const single = i.aux == @backingInt(t32.Sym.from_f32);
                            words[0..2].* = if (single) .{ narrow(y), 0 } else .{ @truncate(y), @truncate(y >> 32) };
                            n = if (single) 1 else 2;
                        }
                    };
                    known = try t32.library(&c.m, i.aux, words[0..n]) orelse return error.Unsupported;
                }
                var sum: u64 = i.aux;
                if (known == null) for (0..t.callee_args) |k| {
                    const q = if (x32) t.argument32(k) else t.argument(k);
                    const l: ir.Loc = @bitCast(argument(q.loc, x32));
                    const two = x32 and q.ty.size() == 8;
                    const x = switch (l.kind) {
                        .gp => if (two)
                            (if (p.big) (c.r[l.n] << 32) | c.r[l.n + 1] else c.r[l.n] | (c.r[l.n + 1] << 32))
                        else
                            c.r[l.n],
                        .sse => if (q.ty == .f32) narrow(c.r[32 + @as(usize, l.n)]) else c.r[32 + @as(usize, l.n)],
                        .stack => (try c.m.load(@as(i64, @bitCast(c.r[as.sp])) + header + l.n, if (x32 and !two) .i32 else .i64))[0],
                    };
                    sum = t.mix(sum, t.mask(.{ x, 0, 0, 0 }, q.ty)[0], two);
                };
                const r = known orelse t.callee(&c.m, &trace, sum);
                for (0..32) |g| if ((gp_clobber >> @intCast(g)) & 1 != 0) {
                    c.r[g] = c.fit(0xbad0_bad0_bad0_bad0 +% g);
                };
                for (0..32) |g| if ((sse_clobber >> @intCast(g)) & 1 != 0) {
                    c.r[32 + g] = 0xbad0_bad0_bad0_bad0 +% g;
                };
                c.cr = null;
                c.ca = null;
                c.lr = 0xbad1;
                c.r[3] = r;
                c.r[4] = ~r;
                if (x32) {
                    c.r[3] = if (p.big) r >> 32 else r & 0xffff_ffff;
                    c.r[4] = if (p.big) r & 0xffff_ffff else r >> 32;
                }
            },
            .blr => {
                if (c.lr != back) return error.BadReturn;
                for ([_]u8{ as.sp, as.toc, as.tp }) |g| if (c.r[g] != entry[g]) return error.BadReturn;
                for (0..32) |g| {
                    if ((conf.saved_gp >> @intCast(g)) & 1 != 0 and c.r[g] != entry[g]) return error.BadReturn;
                    if ((conf.saved_sse >> @intCast(g)) & 1 != 0 and c.r[32 + g] != entry[32 + g]) return error.BadReturn;
                }
                const ret = if (!x32) c.r[3] else if (p.big) (c.r[3] << 32) | c.r[4] else c.r[3] | (c.r[4] << 32);
                return .{ .ret = ret, .trace = trace, .mem = c.m.b[0..t.globals].* };
            },
            .trap => return error.Trap,
            else => return error.Unsupported,
        }
    }
}

/// The bytes of `p` are its instructions.
fn reread(p: *const ppc.Code) !void {
    for (p.m[0..p.n], p.at[0..p.n]) |m0, at| {
        if (as.info(m0.op).f == .pseudo or as.isJump(m0.op)) continue;
        var m = m0;
        m.loc = 0;
        for ([_]*u8{ &m.d, &m.a, &m.b, &m.c }) |g| g.* &= 31;
        const back = as.decode(std.mem.readInt(u32, p.bytes[at..][0..4], if (p.big) .big else .little)) orelse return error.WrongMachineCode;
        if (!std.meta.eql(m, back)) return error.WrongMachineCode;
    }
}

fn code(s: *ir.Scratch, big: bool) ir.Error!ppc.Code {
    return .{
        .m = try s.take(as.M, 100000),
        .at = try s.take(u32, 100001),
        .size = try s.take(u16, 100000),
        .labels = try s.fill(u32, 4000, none),
        .bytes = try s.take(u8, 400000),
        .refs = try s.take(ppc.Code.Ref, 8000),
        .unwind = try s.take(ppc.Unwind, 4000),
        .big = big,
    };
}

/// One seed, as `testing.check`.
pub fn check(mem: []align(16) u8, seed: u64, x32: bool, big: bool, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 200000, .blocks = 2000, .extra = 200000, .slots = 8000 });
    f.big = big;
    var g: t.Gen = .{ .f = &f, .r = r, .big = seed % 3 == 0, .arm = true, .scalar = true };
    if (x32) {
        f.ptr = .i32;
        f.halves = &halves[@intFromBool(big)];
        g.ptr = .i32;
    }
    try g.run();
    try opt.cfg.analyze(&f, &s);
    var in: [3]t.Inputs = undefined;
    var want: [3]t.Outcome = undefined;
    for (&in, &want, 0..) |*x, *o, k| {
        x.* = .{ @bitCast(t.base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, @floatFromInt(r.int(i8))))), @bitCast(@as(f64, @floatFromInt(r.int(i16))) / 3), r.int(u64), r.int(u32) };
        if (k == 1) x[1] = 3;
        o.* = t.interpret(&f, &s, x.*, 400_000, true) catch |e| switch (e) {
            error.TooLong, error.Trap => {
                stats.skipped += 1;
                return;
            },
            else => return e,
        };
    }
    try opt.optimize(&f, &s, .{ .bytes = 0 });
    for (in, want) |x, o| if (!std.meta.eql(try t.interpret(&f, &s, x, 2_000_000, true), o)) return error.WrongAfterPass;
    conventions(&f);
    var conf: ppc.Config = .{ .ppc32 = x32, .isel = r.boolean(), .frame = r.boolean(), .fsqrt = true };
    if (!x32) {
        conf.direct = r.boolean();
        conf.fpcvt = r.boolean();
        conf.ldbrx = r.boolean();
        conf.popcnt = r.boolean();
        conf.part = r.boolean();
        conf.p9 = r.uintLessThan(u32, 4) == 0;
    } else {
        try opt.split64.run(&f, &s);
        try opt.split64.simple(&f, &s);
    }
    if (verbose) |w| {
        try w.writeAll("== optimized\n");
        try opt.print.write(&f, w);
        try w.flush();
    }
    var p = try code(&s, big);
    ppc.generate(&f, &s, conf, &p) catch |e| {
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
            try w.print("  {d}: {x} {s} d={d} a={d} b={d} c={d} imm={d} aux={d}\n", .{ k, p.at[k], @tagName(m.op), m.d, m.a, m.b, m.c, m.imm, @as(i32, @bitCast(m.aux)) });
        }
        try w.flush();
    }
    var locs: [t.params.len]u32 = undefined;
    var tys: [t.params.len]Ty = undefined;
    for (if (x32) t.params32 else t.params, &locs, &tys) |q, *l, *ty| {
        l.* = argument(q.loc, x32);
        ty.* = q.ty;
    }
    for (in, want) |x, o| {
        const got = try simulate(&p, &s, conf, &locs, &tys, &x, 16_000_000);
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

fn many(x32: bool, big: bool) !void {
    var st: t.Stats = .{};
    for (0..300) |seed| check(&test_mem, seed, x32, big, &st, null) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    };
    try std.testing.expect(st.ran > 200);
}
test "random functions do the same on PowerPC, little-endian" {
    try many(false, false);
}
test "random functions do the same on PowerPC, big-endian" {
    try many(false, true);
}
test "random functions do the same on PowerPC of 32 bits, big-endian" {
    try many(true, true);
}
test "random functions do the same on PowerPC of 32 bits, little-endian" {
    try many(true, false);
}

/// One block of `body` between parameters and a result, run on `in`.
fn small(conf: ppc.Config, big: bool, tys: []const Ty, in: []const u64, out: Ty, body: *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V) !u64 {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 4000, .blocks = 40, .extra = 2000, .slots = 400 });
    f.big = big;
    if (conf.ppc32) {
        f.ptr = .i32;
        f.halves = &halves[@intFromBool(big)];
    }
    const b = try f.newBlock();
    var x: [8]ir.V = undefined;
    var locs: [8]u32 = undefined;
    for (tys, x[0..tys.len], locs[0..tys.len], 0..) |ty, *v, *l, k| {
        const n: u32 = @intCast(k);
        l.* = if (ty.isSse()) ir.Loc.sse(1 + n) else ir.Loc.gp(3 + if (conf.ppc32) 2 * n else n);
        v.* = try f.append(b, .{ .op = .param, .ty = ty, .aux = l.* });
    }
    var r = try body(&f, b, x[0..tys.len]);
    if (out.isSse()) r = try f.append(b, .{ .op = .bitcast, .ty = Ty.int(out.size()), .from = out, .a = r });
    const it = Ty.int(out.size());
    if (it != .i64) r = try f.append(b, .{ .op = .zext, .ty = .i64, .from = it, .a = r });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, r, ir.Loc.gp(3) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{ .bytes = 0 });
    if (conf.ppc32) {
        try opt.split64.run(&f, &s);
        try opt.split64.simple(&f, &s);
    }
    var p = try code(&s, big);
    try ppc.generate(&f, &s, conf, &p);
    try p.finish();
    try reread(&p);
    return (try simulate(&p, &s, conf, locs[0..tys.len], tys, in, 100_000)).ret;
}
/// What the tests below run on.
const machines = [_]ppc.Config{ ppc.power8, .{}, .{ .direct = true, .p9 = true, .popcnt = true, .fprnd = true, .part = true }, .{ .ppc32 = true }, .{ .ppc32 = true, .isel = true } };

test "rounding" {
    const F = struct {
        fn floor(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .fround, .ty = .f64, .a = x[0], .imm = 1 });
        }
        fn ceil(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .fround, .ty = .f32, .a = x[0], .imm = 2 });
        }
    };
    for ([_]f64{ 1.5, -1.5, 0.25, -0.25, 0, -0.0, 1e300, -4503599627370497, 4503599627370495.5, std.math.inf(f64) }) |x| {
        try std.testing.expectEqual(@as(u64, @bitCast(@floor(x))), try small(ppc.power8, false, &.{.f64}, &.{@bitCast(x)}, .f64, F.floor));
        const y: f32 = @floatCast(x);
        try std.testing.expectEqual(@as(u32, @bitCast(@ceil(y))), try small(ppc.power8, true, &.{.f32}, &.{@as(u32, @bitCast(y))}, .f32, F.ceil));
        try std.testing.expectError(error.Unsupported, small(.{}, true, &.{.f32}, &.{@as(u32, @bitCast(y))}, .f32, F.ceil));
    }
}
test "integers and floats" {
    const F = struct {
        fn single(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .sitofp, .ty = .f32, .from = .i64, .a = x[0] });
        }
        fn double(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const w = try f.append(b, .{ .op = .trunc, .ty = .i32, .from = .i64, .a = x[0] });
            return f.append(b, .{ .op = .sitofp, .ty = .f64, .from = .i32, .a = w });
        }
        fn back(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const c = try f.append(b, .{ .op = .iconst, .ty = .f32, .imm = @as(u32, @bitCast(@as(f32, 0.5))) });
            const y = try f.append(b, .{ .op = .fmul, .ty = .f32, .a = x[0], .b = c });
            return f.append(b, .{ .op = .fptosi, .ty = .i32, .from = .f32, .a = y });
        }
    };
    const xs = [_]i64{ 0, 1, -1, 5, std.math.maxInt(i32), std.math.minInt(i32), std.math.maxInt(i64), std.math.minInt(i64), (1 << 53) + 1, (1 << 60) + (1 << 36) + 1, (1 << 60) + (1 << 36), -((1 << 60) + (1 << 36) + 1), 0x1234_5678_9abc_def0, (1 << 24) + 1 };
    for (machines) |conf| for ([_]bool{ false, true }) |big| {
        for (xs) |x| {
            const in = [_]u64{@bitCast(x)};
            try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, @floatFromInt(x)))), try small(conf, big, &.{.i64}, &in, .f32, F.single));
            const w: i32 = @truncate(x);
            try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, @floatFromInt(w)))), try small(conf, big, &.{.i64}, &in, .f64, F.double));
        }
        for ([_]f32{ 0, 1, 3, -3, 1000001, -7.75 }) |x| {
            try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, @trunc(x * 0.5)))), try small(conf, big, &.{.f32}, &.{@as(u32, @bitCast(x))}, .i32, F.back));
        }
    };
}
test "comparisons as values and as choices" {
    @setEvalBranchQuota(100_000);
    const F = struct {
        fn value(comptime cc: ir.Cc, comptime ty: Ty, comptime k: ?i64) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const c = try f.append(b, .{ .op = .icmp, .ty = ty, .cc = cc, .a = x[0], .b = if (k == null) x[1] else none, .imm = k orelse 0 });
                    const y = try f.append(b, .{ .op = .select, .ty = ty, .a = c, .b = x[1], .c = x[0] });
                    const z = try f.append(b, .{ .op = .zext, .ty = .i64, .from = .i8, .a = c });
                    const w = if (ty == .i64) y else try f.append(b, .{ .op = .zext, .ty = .i64, .from = ty, .a = y });
                    const n = try f.append(b, .{ .op = .shl, .ty = .i64, .a = w, .imm = 1 });
                    return f.append(b, .{ .op = .xor, .ty = .i64, .a = n, .b = z });
                }
            }.body;
        }
    };
    const xs = [_]i64{ 0, 1, -1, 0x7fff, 0x8000, -0x8000, 0xffff, 0x7fff_ffff, -0x8000_0000, 0x1234_5678 };
    inline for ([_]Ty{ .i8, .i16, .i32, .i64 }) |ty| inline for (std.enums.values(ir.Cc)) |cc| inline for ([_]?i64{ null, 0, 1, -1, 100, 0x8000, -0x8000 }) |k| {
        const c: ?i64 = comptime if (k) |q| ir.signExtend(q, ty.bits()) else null;
        for (machines[0..4], 0..) |conf, m| for (xs, 0..) |x, n| {
            const y = xs[(n + m + 3) % xs.len];
            const yes = cc.eval(x, c orelse y, ty.bits());
            const w: u64 = @bitCast(ir.zeroExtend(if (yes) y else x, ty.bits()));
            const got = try small(conf, m & 1 != 0, &.{ ty, ty }, &.{ @bitCast(ir.zeroExtend(x, ty.bits())), @bitCast(ir.zeroExtend(y, ty.bits())) }, .i64, F.value(cc, ty, c));
            try std.testing.expectEqual((w << 1) ^ @intFromBool(yes), got);
        };
    };
}
test "bits" {
    const xs = [_]u64{ 0, 1, 2, 0x8000_0000, 0xffff_ffff, 0x1_0000_0000, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff, 0x1234_5678_9abc_def0, 0x0f00 };
    const F = struct {
        fn one(comptime op: ir.Op, comptime ty: Ty) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    return f.append(b, .{ .op = op, .ty = ty, .a = x[0], .b = if (op == .shl or op == .shr or op == .sar) x[1] else none });
                }
            }.body;
        }
    };
    inline for ([_]Ty{ .i16, .i32, .i64 }) |ty| inline for ([_]ir.Op{ .clz, .ctz, .popcnt, .bswap, .shl, .shr, .sar, .not, .neg }) |op| {
        if (ty == .i16 and op != .bswap) continue;
        for (machines[0..4], 0..) |conf, m| for (xs) |x0| for ([_]u64{ 0, 5, 31, 32, 63 }) |n| {
            if (n >= ty.bits()) continue;
            const x: u64 = @bitCast(ir.zeroExtend(@bitCast(x0), ty.bits()));
            const want: u64 = @bitCast(ir.zeroExtend(@bitCast(try t.laneOp(op, ty, x, n, 0)), ty.bits()));
            try std.testing.expectEqual(want, try small(conf, m & 1 == 0, &.{ ty, ty }, &.{ x, n }, ty, F.one(op, ty)));
        };
    };
}
test "the frame, small, aligned and large" {
    const F = struct {
        fn slots(comptime size: u32, comptime lg: u8) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const a = try f.append(b, .{ .op = .slot, .ty = f.ptr, .aux = try f.newSlot(size, lg) });
                    const z = try f.append(b, .{ .op = .slot, .ty = f.ptr, .aux = try f.newSlot(8, 3) });
                    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = a, .imm = size - 4, .c = x[0], .flags = .{ .@"volatile" = true } });
                    _ = try f.append(b, .{ .op = .store, .ty = f.ptr, .a = z, .c = a, .flags = .{ .@"volatile" = true } });
                    // From another place on the stack, with what the frame keeps for its caller.
                    const p = try f.append(b, .{ .op = .load, .ty = f.ptr, .a = z, .flags = .{ .@"volatile" = true } });
                    const u = try f.append(b, .{ .op = .load, .ty = .i32, .a = p, .imm = size - 4 });
                    const w = if (f.ptr == .i32) p else try f.append(b, .{ .op = .trunc, .ty = .i32, .from = .i64, .a = p });
                    const low = try f.append(b, .{ .op = .@"and", .ty = .i32, .a = w, .imm = (1 << lg) - 1 });
                    const s = try f.append(b, .{ .op = .param, .ty = .i32, .aux = ir.Loc.stack(8) });
                    return f.append(b, .{ .op = .add, .ty = .i32, .a = try f.append(b, .{ .op = .add, .ty = .i32, .a = u, .b = low }), .b = s });
                }
            }.body;
        }
    };
    for (machines, 0..) |conf, m| inline for ([_]struct { u32, u8 }{ .{ 16, 4 }, .{ 100, 6 }, .{ 5000, 7 }, .{ 9000, 3 } }) |x| {
        // What the simulator has in the caller's frame.
        const got = try small(conf, m & 1 != 0, &.{.i32}, &.{77}, .i32, F.slots(x[0], x[1]));
        try std.testing.expectEqual(77 +% 0x5555_5555, got);
    };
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
        for (machines, 0..) |c, k| {
            var conf = c;
            conf.probe = true;
            try std.testing.expectEqual(77, try small(conf, k & 1 != 0, &.{ .i32, .i32 }, &.{ 77, 5 }, .i32, F.far(size)));
        }
    }
}
test "a tail call gives its frame back and jumps" {
    for ([_]bool{ false, true }) |indirect| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(3) });
        const y = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(4) });
        const at = try f.newExtra(7);
        // The arguments change places, and one goes where this function's own ones came.
        f.extra[at..][0..7].* = .{ 3, y, ir.Loc.gp(3), x, ir.Loc.stack(0), x, ir.Loc.gp(12) };
        if (!indirect) f.extra[at] = 2;
        _ = try f.append(b, .{ .op = .ret, .aux = at, .imm = if (indirect) 2 else 1, .info = if (indirect) none else 5 });
        try opt.optimize(&f, &s, .{ .bytes = 0 });
        var p = try code(&s, false);
        try ppc.generate(&f, &s, ppc.power8, &p);
        try p.finish();
        const last = p.m[p.n - 1];
        if (indirect) {
            try std.testing.expectEqual(as.Op.bctr, last.op);
        } else {
            try std.testing.expectEqual(1, p.nr);
            try std.testing.expectEqual(as.Op.tail, last.op);
            try std.testing.expectEqual(5, last.aux);
            try std.testing.expectEqual(p.len - 8, p.refs[0].at);
        }
        var stores: u32 = 0;
        for (p.m[0..p.n]) |m| stores += @intFromBool(m.op == .std and m.a == as.sp and m.imm == 32);
        try std.testing.expectEqual(1, stores);
    }
}
test "a naked function is its body" {
    for ([_]bool{ true, true, false }, [_]bool{ false, true, false }) |good, elfv1| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 40, .extra = 200, .slots = 40 });
        const b = try f.newBlock();
        if (good) {
            const at = try f.newExtra(ir.Call.words);
            const v = try f.append(b, .{ .op = .call, .aux = 3, .info = at });
            // It writes to r14, and still nothing is saved.
            f.call(v).* = .{ .gp_clobber = 1 << 14, .sse_clobber = 0, .ret = .{ none, none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
            f.has_call = true;
        } else {
            const v = try f.append(b, .{ .op = .frame, .ty = .i64, .imm = 1 });
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = v, .c = v });
        }
        _ = try f.append(b, .{ .op = .unreach });
        try opt.optimize(&f, &s, .{ .bytes = 0 });
        var p = try code(&s, false);
        const r = ppc.generate(&f, &s, .{ .naked = true, .elfv1 = elfv1 }, &p);
        if (!good) {
            try std.testing.expectError(error.Unsupported, r);
            continue;
        }
        try r;
        try std.testing.expectEqual(1, p.n);
        try std.testing.expectEqual(as.Op.call, p.m[0].op);
    }
}

test "a function with variable arguments hears about floats" {
    for ([_]?as.Op{ null, .crxor, .creqv }, 0..) |want, pop| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 40, .extra = 200, .slots = 40 });
        f.ptr = .i32;
        const b = try f.newBlock();
        const at = try f.newExtra(ir.Call.words);
        const v = try f.append(b, .{ .op = .call, .aux = 3, .info = at });
        f.call(v).* = .{ .gp_clobber = 0, .sse_clobber = 0, .ret = .{ none, none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0, .pop = @intCast(pop) };
        f.has_call = true;
        _ = try f.append(b, .{ .op = .unreach });
        try opt.optimize(&f, &s, .{ .bytes = 0 });
        var p = try code(&s, true);
        try ppc.generate(&f, &s, .{ .ppc32 = true, .naked = true }, &p);
        if (want) |op| {
            try std.testing.expectEqual(2, p.n);
            try std.testing.expectEqual(op, p.m[0].op);
            try std.testing.expectEqual(6, p.m[0].d);
        } else try std.testing.expectEqual(1, p.n);
    }
}

const Body = *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V;

test "atomic operations of every size" {
    const F = struct {
        fn all(comptime op: ir.Op, comptime ty: Ty, comptime ordered: bool) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    // Small ones in the second half of a word.
                    const p = try f.append(b, .{ .op = .sym, .ty = f.ptr, .aux = 1, .imm = if (ty.size() < 4) 6 else 0 });
                    var i: ir.Inst = .{ .op = op, .ty = ty, .a = p, .c = x[0], .flags = .{ .ordered = ordered } };
                    if (op == .cas) {
                        i.b = x[0];
                        i.c = x[1];
                    }
                    const old = try f.append(b, i);
                    const n = try f.append(b, .{ .op = .load, .ty = ty, .a = p, .flags = .{ .@"volatile" = true, .ordered = ordered } });
                    if (ty == .i64) return f.append(b, .{ .op = .xor, .ty = ty, .a = old, .b = n });
                    const y = try f.append(b, .{ .op = .zext, .ty = .i64, .from = ty, .a = old });
                    const z = try f.append(b, .{ .op = .zext, .ty = .i64, .from = ty, .a = n });
                    return f.append(b, .{ .op = .xor, .ty = .i64, .a = y, .b = z });
                }
            }.body;
        }
    };
    @setEvalBranchQuota(10000);
    inline for ([_]Ty{ .i8, .i16, .i32, .i64 }) |ty| inline for ([_]ir.Op{ .swap, .fetchadd, .cas }) |op| inline for ([_]bool{ false, true }) |ordered| {
        for (machines) |conf| for ([_]bool{ false, true }) |big| {
            // As `simulate` fills the memory.
            var old: u64 = 0;
            const from: usize = if (ty.size() < 4) 6 else 0;
            for (0..ty.size()) |k| {
                const byte: u8 = @truncate((from + k) *% 37 +% 11);
                old |= @as(u64, byte) << @intCast(8 * (if (big) ty.size() - 1 - k else k));
            }
            for ([_]u64{ old, old +% 1 }) |expected| {
                const new: u64 = 0x1122_3344_5566_7788;
                const after: i64 = ir.zeroExtend(@bitCast(switch (op) {
                    .swap => new,
                    .fetchadd => old +% new,
                    else => if (expected == old) new else old,
                }), ty.bits());
                const got = try small(conf, big, &.{ ty, ty }, &.{ new, expected }, .i64, F.all(op, ty, ordered));
                try std.testing.expectEqual(old ^ @as(u64, @bitCast(after)), got);
            }
        };
    };
}
