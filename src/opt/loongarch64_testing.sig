//! The random functions of testing.sig on a simulated LoongArch processor.

const std = @import("std");
const opt = @import("opt.sig");
const t = @import("testing.sig");
const t32 = @import("testing32.sig");
const ir = opt.ir;
const loong = opt.loongarch64;
const as = loong.as;
const Ty = ir.Ty;
const B = ir.B;
const none = ir.none;
const Failure = t.Failure;

/// Where testing.sig puts parameters and arguments, as registers of this machine.
fn argument(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return switch (l.kind) {
        .stack => loc,
        .sse => ir.Loc.sse(l.n),
        .gp => ir.Loc.gp(switch (l.n) {
            7 => 4,
            6 => 5,
            2 => 6,
            1 => 7,
            8 => 8,
            else => 9,
        }),
    };
}
/// The two results.
fn result(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return if (loc == none) none else ir.Loc.gp(if (l.n == 0) 4 else 5);
}
const gp_clobber: u32 = 0x001f_fff2;
const sse_clobber: u32 = 0x00ff_ffff;

fn conventions(f: *ir.Func) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => f.insts[v].aux = argument(f.insts[v].aux),
            .call => {
                const c = f.call(v);
                c.gp_clobber = gp_clobber;
                c.sse_clobber = sse_clobber;
                for (&c.ret) |*x| x.* = result(x.*);
                const ar = f.args(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = argument(ar[k]);
            },
            .ret => {
                const ar = f.rets(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = result(ar[k]);
            },
            else => {},
        };
    }
}

// 32 bits. Values start in a0 and fa0 and go on from there, as testing.sig counts them.

fn argument32(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return if (l.kind == .gp) ir.Loc.gp(4 + @as(u32, l.n)) else loc;
}
fn conventions32(f: *ir.Func) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => f.insts[v].aux = argument32(f.insts[v].aux),
            .call, .ret => |op| {
                if (op == .call) {
                    const c = f.call(v);
                    c.gp_clobber = gp_clobber;
                    c.sse_clobber = sse_clobber;
                    for (&c.ret) |*x| if (x.* != none) {
                        x.* = argument32(x.*);
                    };
                }
                const ar = if (op == .call) f.args(v) else f.rets(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = argument32(ar[k]);
            },
            else => {},
        };
    }
}
/// `n` registers from a0 on.
fn inRow(n: usize) [6]u32 {
    var r: [6]u32 = @splat(none);
    for (r[0..n], 0..) |*x, k| x.* = ir.Loc.gp(@intCast(4 + k));
    return r;
}
fn helper(s: t32.Sym, args: [6]u32) ir.Halves.Helper {
    return .{ .sym = @backingInt(s), .args = args, .ret = .{ ir.Loc.gp(4), ir.Loc.gp(5) } };
}
const halves32: ir.Halves = .{
    .pack = true,
    .gp_clobber = gp_clobber,
    .sse_clobber = sse_clobber,
    .udiv = helper(.udiv, inRow(4)),
    .sdiv = helper(.sdiv, inRow(4)),
    .urem = helper(.urem, inRow(4)),
    .srem = helper(.srem, inRow(4)),
    .from_f32 = helper(.from_f32, .{ ir.Loc.sse(0), none, none, none, none, none }),
    .from_f64 = helper(.from_f64, .{ ir.Loc.sse(0), none, none, none, none, none }),
    .load = helper(.load, inRow(2)),
    .store = helper(.store, inRow(4)),
    .swap = helper(.swap, inRow(4)),
    .fetchadd = helper(.fetchadd, inRow(4)),
    .cas = helper(.cas, inRow(6)),
};
/// The result of a function of the run-time library, all its bits; null: it is none.
fn library(c: *Cpu, sym: u32) (Failure || ir.Error)!?[2]u64 {
    if (sym < 100) return null;
    var args: [6]u32 = undefined;
    for (&args, c.r[4..10]) |*o, x| o.* = @truncate(x);
    if (sym == halves32.from_f32.sym) args[0] = @truncate(try c.float(32, .f32));
    if (sym == halves32.from_f64.sym) {
        const x = try c.float(32, .f64);
        args[0] = @truncate(x);
        args[1] = @truncate(x >> 32);
    }
    const x = try t32.library(&c.m, sym, &args) orelse return error.Unsupported;
    return .{ x, x >> 32 };
}
/// Two registers of 32 bits as one number.
fn two(lo: u64, hi: u64) u64 {
    return (lo & 0xffff_ffff) | (hi << 32);
}

const Cpu = struct {
    la32: bool = false,
    /// Registers of 32 bits hold their values sign-extended: comparisons come out the same.
    /// 0-31 general, 32-63 floating; above an f32 lies anything.
    r: [64]u64 = undefined,
    /// fcc0 to fcc7, where something has been compared since the last jump.
    flags: [8]?bool = @splat(null),
    m: t.Mem = .{},

    const junk: u64 = 0xdead_1234_0000_0000;

    fn set(c: *Cpu, d: u8, v: u64) Failure!void {
        if (d == 2 or d == 21 or d > 31) return error.BadRegister;
        if (d == 3 and v % 16 != 0) return error.BadStack;
        if (d != 0) c.r[d] = c.fit(v);
    }
    fn fit(c: *const Cpu, v: u64) u64 {
        return if (c.la32) extended(v) else v;
    }
    fn set32(c: *Cpu, d: u8, v: u64) Failure!void {
        try c.set(d, extended(v));
    }
    fn extended(v: u64) u64 {
        return @bitCast(ir.signExtend(@bitCast(v), 32));
    }
    fn general(c: *const Cpu, g: u8) Failure!u64 {
        if (g > 31) return error.BadRegister;
        return c.r[g];
    }
    /// The bits of the float in `g`.
    fn float(c: *const Cpu, g: u8, ty: Ty) Failure!u64 {
        if (g < 32 or g > 63) return error.BadRegister;
        return if (ty == .f64) c.r[g] else c.r[g] & 0xffff_ffff;
    }
    fn setFloat(c: *Cpu, g: u8, ty: Ty, v: u64) Failure!void {
        if (g < 32 or g > 63) return error.BadRegister;
        c.r[g] = if (ty == .f64) v else (v & 0xffff_ffff) | junk;
    }
    fn flag(c: *const Cpu, g: u8) Failure!bool {
        if (g > 7) return error.BadRegister;
        return c.flags[g] orelse error.BadFlags;
    }
    /// Every NaN as the same one, as the interpreter computes.
    fn plain(c: *Cpu, g: u8, ty: Ty) Failure!void {
        if (ty == .void) return;
        try c.setFloat(g, ty, t.fromF(ty, t.toF(ty, try c.float(g, ty))));
    }
    fn calc(c: *Cpu, op: ir.Op, i: *const as.M, y: u64) Failure!void {
        try c.set(i.d, try t.laneOp(op, .i64, c.r[i.a], y, 0));
    }
    fn calc32(c: *Cpu, op: ir.Op, i: *const as.M, y: u64) Failure!void {
        try c.set32(i.d, try t.laneOp(op, .i32, c.r[i.a] & 0xffff_ffff, y & 0xffff_ffff, 0));
    }
    /// Divisions of 32 bits want both operands sign-extended.
    fn divide32(c: *Cpu, op: ir.Op, i: *const as.M) Failure!void {
        if (extended(c.r[i.a]) != c.r[i.a] or extended(c.r[i.b]) != c.r[i.b]) return error.BadRegister;
        try c.calc32(op, i, c.r[i.b]);
    }
    /// [a], which is a multiple of the size; the operands are three registers.
    fn step(c: *Cpu, op: ir.Op, ty: Ty, i: *const as.M) Failure!void {
        const at: i64 = @bitCast(c.r[i.a]);
        if (i.d == i.a or i.d == i.b) return error.BadRegister;
        if (@mod(at, @as(i64, ty.size())) != 0) return error.BadAddress;
        const x = (try c.m.load(at, ty))[0];
        const y = try c.general(i.b);
        try c.m.store(at, ty, .{ if (op == .swap) y else x +% y, 0, 0, 0 });
        if (ty == .i32) try c.set32(i.d, x) else try c.set(i.d, x);
    }
};

/// Runs the instructions of `p`, whose `finish` has not failed.
pub fn simulate(p: *const loong.Code, s: *ir.Scratch, conf: loong.Config, locs: []const u32, tys: []const Ty, in: []const u64, budget: u32) (Failure || ir.Error)!t.Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    c.* = .{ .la32 = conf.la32 };
    for (&c.r, 0..) |*x, i| x.* = 0xdead_0000_beef_0001 *% (i + 3);
    for (c.r[0..32]) |*x| x.* = c.fit(x.*);
    c.r[0] = 0;
    for (c.m.b[0..t.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[t.globals..], 0x55);
    const entry_sp: i64 = t.base + t.mem_size - 1024;
    c.r[3] = @bitCast(entry_sp);
    for (locs, tys, in) |loc, ty, x| {
        const l: ir.Loc = @bitCast(loc);
        const y: u64 = switch (ty) {
            .i32 => @bitCast(ir.signExtend(@bitCast(x), 32)),
            .i8 => x | 0x5500,
            .f32 => x | Cpu.junk,
            else => x,
        };
        switch (l.kind) {
            .gp => {
                c.r[l.n] = c.fit(y);
                if (conf.la32 and ty == .i64) c.r[l.n + 1] = c.fit(y >> 32);
            },
            .sse => c.r[32 + l.n] = y,
            .stack => try c.m.store(entry_sp + l.n, if (conf.la32 and ty.size() < 8) .i32 else .i64, .{ y, 0, 0, 0 }),
        }
    }
    const entry = c.r;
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
        if (conf.la32 and as.narrow(i.op) != i.op) return error.Unsupported;
        if (!conf.s and !as.inReduced(i.op)) return error.Unsupported;
        const to: usize = if (i.aux != none) (if (i.aux < p.labels.len) p.labels[i.aux] else 0) else @intCast(@max(0, @as(i64, @intCast(pc)) +% i.imm));
        pc += 1;
        const a = c.r[i.a];
        const b = c.r[i.b];
        const sa: i64 = @bitCast(a);
        const sb: i64 = @bitCast(b);
        const imm: u64 = @bitCast(i.imm);
        const off: i64 = switch (as.info(i.op).f) {
            .rx, .sx => @bitCast(try c.general(i.c)),
            else => i.imm,
        };
        switch (i.op) {
            .lu12i_w => try c.set32(i.d, imm << 12),
            .lu32i_d => try c.set(i.d, (@as(u64, @bitCast(ir.signExtend(i.imm, 20))) << 32) | (c.r[i.d] & 0xffff_ffff)),
            .lu52i_d => try c.set(i.d, (imm << 52) | (a & 0xf_ffff_ffff_ffff)),
            .addi_d => try c.calc(.add, i, imm),
            .addi_w => try c.calc32(.add, i, imm),
            .slti => try c.set(i.d, @intFromBool(sa < i.imm)),
            .sltui => try c.set(i.d, @intFromBool(a < imm)),
            .slt => try c.set(i.d, @intFromBool(sa < sb)),
            .sltu => try c.set(i.d, @intFromBool(a < b)),
            .xori => try c.calc(.xor, i, imm),
            .ori => try c.calc(.@"or", i, imm),
            .andi => try c.calc(.@"and", i, imm),
            .slli_d => try c.calc(.shl, i, imm),
            .srli_d => try c.calc(.shr, i, imm),
            .srai_d => try c.calc(.sar, i, imm),
            .slli_w => try c.calc32(.shl, i, imm),
            .srli_w => try c.calc32(.shr, i, imm),
            .srai_w => try c.calc32(.sar, i, imm),
            .rotri_d => try c.set(i.d, std.math.rotr(u64, a, @as(u6, @intCast(i.imm)))),
            .rotri_w => try c.set32(i.d, std.math.rotr(u32, @as(u32, @truncate(a)), @as(u5, @intCast(i.imm)))),
            .bstrins_d, .bstrpick_d => {
                const lo: u6 = @intCast(i.imm & 63);
                const n = (i.imm >> 6) - lo + 1;
                const ones = if (n == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n)) - 1;
                try c.set(i.d, if (i.op == .bstrpick_d) (a >> lo) & ones else (c.r[i.d] & ~(ones << lo)) | ((a & ones) << lo));
            },
            .bstrins_w, .bstrpick_w => {
                const lo: u5 = @intCast(i.imm & 63);
                const n: u6 = @intCast((i.imm >> 6) - lo + 1);
                const ones = (@as(u64, 1) << n) - 1;
                try c.set32(i.d, if (i.op == .bstrpick_w) (a >> lo) & ones else (c.r[i.d] & ~(ones << lo)) | ((a & ones) << lo));
            },
            .add_d => try c.calc(.add, i, b),
            .sub_d => try c.calc(.sub, i, b),
            .xor => try c.calc(.xor, i, b),
            .@"or" => try c.calc(.@"or", i, b),
            .@"and" => try c.calc(.@"and", i, b),
            .nor => try c.set(i.d, ~(a | b)),
            .andn => try c.set(i.d, a & ~b),
            .orn => try c.set(i.d, a | ~b),
            .maskeqz => try c.set(i.d, if (b == 0) 0 else a),
            .masknez => try c.set(i.d, if (b != 0) 0 else a),
            .sll_d => try c.calc(.shl, i, b),
            .srl_d => try c.calc(.shr, i, b),
            .sra_d => try c.calc(.sar, i, b),
            .add_w => try c.calc32(.add, i, b),
            .sub_w => try c.calc32(.sub, i, b),
            .sll_w => try c.calc32(.shl, i, b),
            .srl_w => try c.calc32(.shr, i, b),
            .sra_w => try c.calc32(.sar, i, b),
            .mul_d => try c.calc(.mul, i, b),
            .mulh_d => try c.calc(.mulhs, i, b),
            .mulh_du => try c.calc(.mulhu, i, b),
            .div_d => try c.calc(.sdiv, i, b),
            .div_du => try c.calc(.udiv, i, b),
            .mod_d => try c.calc(.srem, i, b),
            .mod_du => try c.calc(.urem, i, b),
            .mul_w => try c.calc32(.mul, i, b),
            .mulh_w => try c.calc32(.mulhs, i, b),
            .mulh_wu => try c.calc32(.mulhu, i, b),
            .div_w => try c.divide32(.sdiv, i),
            .div_wu => try c.divide32(.udiv, i),
            .mod_w => try c.divide32(.srem, i),
            .mod_wu => try c.divide32(.urem, i),
            .sladd_d => try c.set(i.d, (a << @intCast(i.imm)) +% b),
            .sladd_w => try c.set32(i.d, (a << @intCast(i.imm)) +% b),
            .sladd_wu => try c.set(i.d, ((a << @intCast(i.imm)) +% b) & 0xffff_ffff),
            .clz_d => try c.calc(.clz, i, 0),
            .ctz_d => try c.calc(.ctz, i, 0),
            .clz_w => try c.calc32(.clz, i, 0),
            .ctz_w => try c.calc32(.ctz, i, 0),
            .revb_d => try c.calc(.bswap, i, 0),
            // Each word stays in its half.
            .revb_2w => try c.set(i.d, std.math.rotl(u64, @byteSwap(a), @as(u6, 32))),
            .revb_2h => try c.set32(i.d, ((a & 0x00ff_00ff) << 8) | ((a >> 8) & 0x00ff_00ff)),
            .sext_b => try c.set(i.d, @bitCast(ir.signExtend(sa, 8))),
            .sext_h => try c.set(i.d, @bitCast(ir.signExtend(sa, 16))),
            .ld_b, .ld_h, .ld_w, .ld_d, .ld_bu, .ld_hu, .ld_wu, .ldx_b, .ldx_h, .ldx_w, .ldx_d, .ldx_bu, .ldx_hu, .ldx_wu => {
                const ty: Ty = switch (i.op) {
                    .ld_b, .ld_bu, .ldx_b, .ldx_bu => .i8,
                    .ld_h, .ld_hu, .ldx_h, .ldx_hu => .i16,
                    .ld_w, .ld_wu, .ldx_w, .ldx_wu => .i32,
                    else => .i64,
                };
                const x = (try c.m.load(sa +% off, ty))[0];
                try c.set(i.d, switch (i.op) {
                    .ld_b, .ld_h, .ld_w, .ldx_b, .ldx_h, .ldx_w => @bitCast(ir.signExtend(@bitCast(x), ty.bits())),
                    else => x,
                });
            },
            .st_b, .st_h, .st_w, .st_d, .stx_b, .stx_h, .stx_w, .stx_d => try c.m.store(sa +% off, switch (i.op) {
                .st_b, .stx_b => .i8,
                .st_h, .stx_h => .i16,
                .st_w, .stx_w => .i32,
                else => .i64,
            }, .{ try c.general(i.b), 0, 0, 0 }),
            .fld_s, .fldx_s => try c.setFloat(i.d, .f32, (try c.m.load(sa +% off, .i32))[0]),
            .fld_d, .fldx_d => try c.setFloat(i.d, .f64, (try c.m.load(sa +% off, .i64))[0]),
            .fst_s, .fstx_s => try c.m.store(sa +% off, .i32, .{ try c.float(i.b, .f32), 0, 0, 0 }),
            .fst_d, .fstx_d => try c.m.store(sa +% off, .i64, .{ try c.float(i.b, .f64), 0, 0, 0 }),
            .beq, .bne, .blt, .bge, .bltu, .bgeu, .beqz, .bnez, .bceqz, .bcnez => {
                const yes = switch (i.op) {
                    .beq => a == b,
                    .bne => a != b,
                    .blt => sa < sb,
                    .bge => sa >= sb,
                    .bltu => a < b,
                    .bgeu => a >= b,
                    .beqz => a == 0,
                    .bnez => a != 0,
                    .bceqz => !(try c.flag(i.a)),
                    else => try c.flag(i.a),
                };
                c.flags = @splat(null);
                if (yes) pc = to;
            },
            .b => {
                c.flags = @splat(null);
                pc = to;
            },
            .dbar => {},
            .ll_w, .ll_d => {
                const ty: Ty = if (i.op == .ll_w) .i32 else .i64;
                if (@mod(sa, @as(i64, ty.size())) != 0) return error.BadAddress;
                const x = (try c.m.load(sa, ty))[0];
                if (ty == .i32) try c.set32(i.d, x) else try c.set(i.d, x);
                mine = sa;
            },
            .sc_w, .sc_d => {
                // Now and then somebody was in between.
                tries +%= 1;
                const ok = mine != null and mine.? == sa and tries % 7 != 0;
                if (ok) try c.m.store(sa, if (i.op == .sc_w) .i32 else .i64, .{ c.r[i.d], 0, 0, 0 });
                try c.set(i.d, @intFromBool(ok));
                mine = null;
            },
            .amswap_w, .amswap_db_w => try c.step(.swap, .i32, i),
            .amswap_d, .amswap_db_d => try c.step(.swap, .i64, i),
            .amadd_w, .amadd_db_w => try c.step(.add, .i32, i),
            .amadd_d, .amadd_db_d => try c.step(.add, .i64, i),
            .fadd_s, .fsub_s, .fmul_s, .fdiv_s, .fsqrt_s, .fneg_s, .fabs_s, .fmadd_s, .fadd_d, .fsub_d, .fmul_d, .fdiv_d, .fsqrt_d, .fneg_d, .fabs_d, .fmadd_d => {
                const ty: Ty = switch (i.op) {
                    .fadd_s, .fsub_s, .fmul_s, .fdiv_s, .fsqrt_s, .fneg_s, .fabs_s, .fmadd_s => .f32,
                    else => .f64,
                };
                const op: ir.Op = switch (i.op) {
                    .fadd_s, .fadd_d => .fadd,
                    .fsub_s, .fsub_d => .fsub,
                    .fmul_s, .fmul_d => .fmul,
                    .fdiv_s, .fdiv_d => .fdiv,
                    .fsqrt_s, .fsqrt_d => .fsqrt,
                    .fneg_s, .fneg_d => .fneg,
                    .fabs_s, .fabs_d => .fabs,
                    else => .fma,
                };
                const y = if (op == .fsqrt or op == .fneg or op == .fabs) 0 else try c.float(i.b, ty);
                const z = if (op == .fma) try c.float(i.c, ty) else 0;
                try c.setFloat(i.d, ty, try t.laneOp(op, ty, try c.float(i.a, ty), y, z));
            },
            .fcopysign_s, .fcopysign_d => {
                const ty: Ty = if (i.op == .fcopysign_s) .f32 else .f64;
                const top = @as(u64, 1) << @intCast(ty.bits() - 1);
                const x = try c.float(i.a, ty);
                const y = try c.float(i.b, ty);
                try c.setFloat(i.d, ty, (x & ~top) | (y & top));
            },
            .fcmp_clt_s, .fcmp_ceq_s, .fcmp_cle_s, .fcmp_cune_s, .fcmp_clt_d, .fcmp_ceq_d, .fcmp_cle_d, .fcmp_cune_d => {
                const ty: Ty = switch (i.op) {
                    .fcmp_clt_s, .fcmp_ceq_s, .fcmp_cle_s, .fcmp_cune_s => .f32,
                    else => .f64,
                };
                const x = t.toF(ty, try c.float(i.a, ty));
                const y = t.toF(ty, try c.float(i.b, ty));
                if (i.d > 7) return error.BadRegister;
                c.flags[i.d] = switch (i.op) {
                    .fcmp_clt_s, .fcmp_clt_d => x < y,
                    .fcmp_ceq_s, .fcmp_ceq_d => x == y,
                    .fcmp_cle_s, .fcmp_cle_d => x <= y,
                    else => x != y,
                };
            },
            .fsel => {
                const x = if (try c.flag(i.c)) i.b else i.a;
                if (i.d < 32 or x < 32) return error.BadRegister;
                c.r[i.d] = c.r[x];
            },
            .movgr2fcc => {
                if (i.d > 7) return error.BadRegister;
                c.flags[i.d] = (try c.general(i.a)) & 1 != 0;
            },
            .movfcc2gr => try c.set(i.d, @intFromBool(try c.flag(i.a))),
            .fmov_s => try c.setFloat(i.d, .f32, try c.float(i.a, .f32)),
            .fmov_d => try c.setFloat(i.d, .f64, try c.float(i.a, .f64)),
            .movfr2gr_s => try c.set32(i.d, try c.float(i.a, .f32)),
            .movfr2gr_d => try c.set(i.d, try c.float(i.a, .f64)),
            .movgr2fr_w => try c.setFloat(i.d, .f32, try c.general(i.a)),
            .movgr2fr_d => try c.setFloat(i.d, .f64, try c.general(i.a)),
            .movgr2frh_w => try c.setFloat(i.d, .f64, two(try c.float(i.d, .f64), try c.general(i.a))),
            .movfrh2gr_s => try c.set32(i.d, (try c.float(i.a, .f64)) >> 32),
            .fcvt_d_s => try c.setFloat(i.d, .f64, t.fromF(.f64, t.toF(.f32, try c.float(i.a, .f32)))),
            .fcvt_s_d => try c.setFloat(i.d, .f32, t.fromF(.f32, t.toF(.f64, try c.float(i.a, .f64)))),
            .ftintrm_w_s, .ftintrp_w_s, .ftintrz_w_s, .ftintrz_w_d, .ftintrz_l_s, .ftintrm_l_d, .ftintrp_l_d, .ftintrz_l_d => {
                const from: Ty = switch (i.op) {
                    .ftintrm_w_s, .ftintrp_w_s, .ftintrz_w_s, .ftintrz_l_s => .f32,
                    else => .f64,
                };
                const word = switch (i.op) {
                    .ftintrm_w_s, .ftintrp_w_s, .ftintrz_w_s, .ftintrz_w_d => true,
                    else => false,
                };
                var x = t.toF(from, try c.float(i.a, from));
                switch (i.op) {
                    .ftintrm_w_s, .ftintrm_l_d => x = @floor(x),
                    .ftintrp_w_s, .ftintrp_l_d => x = @ceil(x),
                    else => {},
                }
                // Too large: the nearest integer; not a number: 0.
                try c.setFloat(i.d, if (word) .f32 else .f64, t.toInt(if (word) .i32 else .i64, x, true));
            },
            .ffint_s_w, .ffint_s_l, .ffint_d_w, .ffint_d_l => {
                const word = i.op == .ffint_s_w or i.op == .ffint_d_w;
                const x = try c.float(i.a, if (word) .f32 else .f64);
                const y = ir.signExtend(@bitCast(x), if (word) 32 else 64);
                if (i.op == .ffint_s_w or i.op == .ffint_s_l) {
                    try c.setFloat(i.d, .f32, @as(u32, @bitCast(@as(f32, @floatFromInt(y)))));
                } else try c.setFloat(i.d, .f64, @bitCast(@as(f64, @floatFromInt(y))));
            },
            .sym => try c.set(i.d, @bitCast(t.base + i.imm)),
            .call => {
                const known = if (conf.la32) try library(c, i.aux) else null;
                var sum: u64 = i.aux;
                if (known == null) for (0..t.callee_args) |k| {
                    if (conf.la32) {
                        const q = t.argument32(k);
                        const l: ir.Loc = @bitCast(argument32(q.loc));
                        const x = switch (l.kind) {
                            .gp => if (q.ty == .i64) two(c.r[l.n], c.r[l.n + 1]) else c.r[l.n],
                            .sse => try c.float(@intCast(32 + l.n), q.ty),
                            .stack => (try c.m.load(@as(i64, @bitCast(c.r[3])) + l.n, if (q.ty.size() == 8) .i64 else .i32))[0],
                        };
                        sum = t.mix(sum, t.mask(.{ x, 0, 0, 0 }, q.ty)[0], q.ty.size() == 8);
                        continue;
                    }
                    const q = t.argument(k);
                    const l: ir.Loc = @bitCast(argument(q.loc));
                    var x = switch (l.kind) {
                        .gp => c.r[l.n],
                        .sse => try c.float(@intCast(32 + l.n), q.ty),
                        .stack => (try c.m.load(@as(i64, @bitCast(c.r[3])) + l.n, .i64))[0],
                    };
                    // The callee may count on the extension.
                    if (q.ty == .i32 and @as(u64, @bitCast(ir.signExtend(@bitCast(x), 32))) != x) return error.BadRegister;
                    x = t.mask(.{ x, 0, 0, 0 }, q.ty)[0];
                    sum = (sum ^ x) *% 0x100000001b3;
                };
                const r = if (known) |x| x[0] else t.callee(&c.m, &trace, sum);
                for (1..32) |g| if (g != 1 and (gp_clobber >> @intCast(g)) & 1 != 0) {
                    c.r[g] = 0xbad0_bad0_bad0_bad0 +% g;
                };
                for (c.r[4..32]) |*x| x.* = c.fit(x.*);
                c.r[1] = 0xbad1;
                for (0..32) |g| if ((sse_clobber >> @intCast(g)) & 1 != 0) {
                    c.r[32 + g] = 0xbad0_bad0_bad0_bad0 +% g;
                };
                c.flags = @splat(null);
                c.r[4] = c.fit(r);
                c.r[5] = if (known) |x| c.fit(x[1]) else if (conf.la32) c.fit(r >> 32) else ~r;
            },
            .jirl => {
                if (i.d != 0 or i.a != 1 or i.imm != 0) return error.Unsupported;
                if (c.r[1] != entry[1] or c.r[3] != entry[3] or c.r[22] != entry[22]) return error.BadReturn;
                for (0..32) |g| {
                    if ((conf.saved_gp >> @intCast(g)) & 1 != 0 and c.r[g] != entry[g]) return error.BadReturn;
                    if ((conf.saved_sse >> @intCast(g)) & 1 != 0 and c.r[32 + g] != entry[32 + g]) return error.BadReturn;
                }
                return .{ .ret = if (conf.la32) two(c.r[4], c.r[5]) else c.r[4], .trace = trace, .mem = c.m.b[0..t.globals].* };
            },
            .@"break" => return error.Trap,
            else => return error.Unsupported,
        }
    }
}

/// The bytes of `p` are its instructions.
fn reread(p: *const loong.Code) !void {
    for (p.m[0..p.n], p.at[0..p.n]) |m0, at| {
        if (as.info(m0.op).f == .pseudo or as.isJump(m0.op)) continue;
        var m = m0;
        m.from = .void;
        m.loc = 0;
        for ([_]*u8{ &m.d, &m.a, &m.b, &m.c }) |g| g.* &= 31;
        const back = as.decode(std.mem.readInt(u32, p.bytes[at..][0..4], .little)) orelse return error.WrongMachineCode;
        if (!std.meta.eql(m, back)) return error.WrongMachineCode;
    }
}

fn code(s: *ir.Scratch) ir.Error!loong.Code {
    return .{
        .m = try s.take(as.M, 100000),
        .at = try s.take(u32, 100001),
        .size = try s.take(u16, 100000),
        .labels = try s.fill(u32, 4000, none),
        .bytes = try s.take(u8, 400000),
        .refs = try s.take(loong.Code.Ref, 8000),
    };
}

fn show(f: *ir.Func, p: *const loong.Code, w: *std.Io.Writer) !void {
    try w.writeAll("== generated\n");
    try opt.print.write(f, w);
    for (p.m[0..p.n], 0..) |m, k| {
        for (p.labels, 0..) |l, b| if (l == k) try w.print("b{d}:\n", .{b});
        try w.print("  {d}: {x} {s} d={d} a={d} b={d} c={d} imm={d} aux={d}\n", .{ k, p.at[k], @tagName(m.op), m.d, m.a, m.b, m.c, m.imm, @as(i32, @bitCast(m.aux)) });
    }
    try w.flush();
}

/// One seed on a processor of 32 bits.
pub fn check32(mem: []align(16) u8, seed: u64, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = undefined;
    const c = try t32.make(&f, &s, seed, stats, verbose) orelse return;
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x5eed);
    const r = prng.random();
    f.halves = &halves32;
    conventions32(&f);
    stats.pass = "loongarch32";
    const conf: loong.Config = .{ .la32 = true, .s = r.boolean(), .frame = r.boolean(), .in_order = r.boolean() };
    try opt.split64.run(&f, &s);
    try opt.split64.simple(&f, &s);
    var p = try code(&s);
    loong.generate(&f, &s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    try p.finish();
    try reread(&p);
    if (verbose) |w| try show(&f, &p, w);
    var locs: [t.params32.len]u32 = undefined;
    var tys: [t.params32.len]Ty = undefined;
    for (t.params32, &locs, &tys) |q, *l, *ty| {
        l.* = argument32(q.loc);
        ty.* = q.ty;
    }
    for (c.in, c.want) |x, o| {
        const got = try simulate(&p, &s, conf, &locs, &tys, &x, 16_000_000);
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

/// One seed, as `testing.check`.
pub fn check(mem: []align(16) u8, seed: u64, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 });
    var g: t.Gen = .{ .f = &f, .r = r, .big = seed % 3 == 0, .arm = true, .scalar = true };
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
    try opt.optimize(&f, &s, .{});
    for (in, want) |x, o| if (!std.meta.eql(try t.interpret(&f, &s, x, 2_000_000, true), o)) return error.WrongAfterPass;
    conventions(&f);
    if (verbose) |w| {
        try w.writeAll("== optimized\n");
        try opt.print.write(&f, w);
        try w.flush();
    }
    const conf: loong.Config = .{ .frame = r.boolean(), .in_order = r.boolean() };
    var p = try code(&s);
    loong.generate(&f, &s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    try p.finish();
    try reread(&p);
    if (verbose) |w| try show(&f, &p, w);
    var locs: [t.params.len]u32 = undefined;
    var tys: [t.params.len]Ty = undefined;
    for (t.params, &locs, &tys) |q, *l, *ty| {
        l.* = argument(q.loc);
        ty.* = q.ty;
    }
    for (in, want) |x, o| {
        const got = try simulate(&p, &s, conf, &locs, &tys, &x, 4_000_000);
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

test "random functions do the same on LoongArch" {
    var st: t.Stats = .{};
    for (0..300) |seed| check(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    };
    try std.testing.expect(st.ran > 200);
}
test "random functions do the same on 32-bit LoongArch" {
    var st: t.Stats = .{};
    for (0..400) |seed| check32(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 250);
    try std.testing.expect(st.unsupported < 40);
}

/// 64 bits, 32, and the smallest processor of 32.
const kinds = [_]loong.Config{ .{}, .{ .la32 = true }, .{ .la32 = true, .s = false } };

/// One block of `body` between parameters and a result, run on `in`.
fn small(conf: loong.Config, tys: []const Ty, in: []const u64, out: Ty, body: *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V) !u64 {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 4000, .blocks = 40, .extra = 2000, .slots = 400 });
    if (conf.la32) {
        f.ptr = .i32;
        f.halves = &halves32;
    }
    const b = try f.newBlock();
    var x: [8]ir.V = undefined;
    var locs: [8]u32 = undefined;
    for (tys, x[0..tys.len], locs[0..tys.len], 0..) |ty, *v, *l, k| {
        l.* = if (ty.isSse()) ir.Loc.sse(@intCast(k)) else ir.Loc.gp(@intCast(4 + k));
        v.* = try f.append(b, .{ .op = .param, .ty = ty, .aux = l.* });
    }
    var r = try body(&f, b, x[0..tys.len]);
    if (out.isSse()) r = try f.append(b, .{ .op = .bitcast, .ty = Ty.int(out.size()), .from = out, .a = r });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, r, ir.Loc.gp(4) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    if (conf.la32) {
        try opt.split64.run(&f, &s);
        try opt.split64.simple(&f, &s);
    }
    var p = try code(&s);
    try loong.generate(&f, &s, conf, &p);
    try p.finish();
    try reread(&p);
    const o = try simulate(&p, &s, conf, locs[0..tys.len], tys, in, 100_000);
    // Of a small result the second register means nothing.
    return if (conf.la32 and out.size() < 8) Cpu.extended(o.ret) else o.ret;
}

test "rounding" {
    const F = struct {
        fn floor(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .fround, .ty = .f64, .a = x[0], .imm = 1 });
        }
        fn ceil(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .fround, .ty = .f32, .a = x[0], .imm = 2 });
        }
        fn up(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .fround, .ty = .f64, .a = x[0], .imm = 2 });
        }
        fn trunc(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .fround, .ty = .f64, .a = x[0], .imm = 3 });
        }
    };
    for (kinds) |conf| for ([_]f64{ 1.5, -1.5, 0.25, -0.25, 0, -0.0, 1e300, -4503599627370497, 4503599627370495.5, std.math.inf(f64), 2.5, -2.5, 0.75, -0.75, 7, -7, 2251799813685248.5, -2251799813685249.5 }) |x| {
        try std.testing.expectEqual(@as(u64, @bitCast(@floor(x))), try small(conf, &.{.f64}, &.{@bitCast(x)}, .f64, F.floor));
        try std.testing.expectEqual(@as(u64, @bitCast(@ceil(x))), try small(conf, &.{.f64}, &.{@bitCast(x)}, .f64, F.up));
        try std.testing.expectEqual(@as(u64, @bitCast(@trunc(x))), try small(conf, &.{.f64}, &.{@bitCast(x)}, .f64, F.trunc));
        const y: f32 = @floatCast(x);
        const got = try small(conf, &.{.f32}, &.{@as(u32, @bitCast(y))}, .f32, F.ceil);
        try std.testing.expectEqual(@as(u32, @bitCast(@ceil(y))), @as(u32, @truncate(got)));
    };
}
test "floats of 64 bits in two halves" {
    const xs = [_]f64{ 0, 1, -0.5, 1.1, 1e300, 0x1p-1040 };
    const F = struct {
        fn sums(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            var r = x[0];
            for (xs) |y| r = try f.append(b, .{ .op = .fadd, .ty = .f64, .a = r, .b = try f.append(b, .{ .op = .iconst, .ty = .f64, .imm = @bitCast(y) }) });
            return r;
        }
        fn negated(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const y = try f.append(b, .{ .op = .bitcast, .ty = .f64, .from = .i64, .a = x[0] });
            return f.append(b, .{ .op = .fneg, .ty = .f64, .a = y });
        }
    };
    for (kinds) |conf| {
        var want: f64 = 3;
        for (xs) |y| want += y;
        try std.testing.expectEqual(@as(u64, @bitCast(want)), try small(conf, &.{.f64}, &.{@bitCast(@as(f64, 3))}, .f64, F.sums));
        try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -1.1))), try small(conf, &.{.i64}, &.{@bitCast(@as(f64, 1.1))}, .f64, F.negated));
    }
}
test "single bits and bytes" {
    const Body = *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V;
    const F = struct {
        fn one(comptime op: ir.Op) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    return f.append(b, .{ .op = op, .ty = .i32, .a = x[0] });
                }
            }.body;
        }
        fn swapped(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const y = try f.append(b, .{ .op = .trunc, .ty = .i16, .from = .i32, .a = x[0] });
            const z = try f.append(b, .{ .op = .bswap, .ty = .i16, .a = y });
            return f.append(b, .{ .op = .zext, .ty = .i32, .from = .i16, .a = z });
        }
        /// Bits of the middle stay, or go.
        fn masks(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const y = try f.append(b, .{ .op = .@"and", .ty = .i32, .a = x[0], .imm = ir.signExtend(0xff00_00ff, 32) });
            const z = try f.append(b, .{ .op = .shr, .ty = .i32, .a = x[0], .imm = 5 });
            const w = try f.append(b, .{ .op = .@"and", .ty = .i32, .a = z, .imm = 0xf_ffff });
            return f.append(b, .{ .op = .xor, .ty = .i32, .a = y, .b = w });
        }
    };
    for (kinds) |conf| for ([_]u32{ 1, 0x8000_0000, 0x1234_5678, 0xffff_ffff, 0x00f0_0000, 0x8765_4321 }) |x| {
        const want = [_]u32{
            @popCount(x),                                @clz(x), @ctz(x), @byteSwap(x),
            @byteSwap(@as(u16, @truncate(x))),
            (x & 0xff00_00ff) ^ ((x >> 5) & 0xf_ffff),
        };
        for (want, [_]Body{ F.one(.popcnt), F.one(.clz), F.one(.ctz), F.one(.bswap), F.swapped, F.masks }) |w, body| {
            try std.testing.expectEqual(w, @as(u32, @truncate(try small(conf, &.{.i32}, &.{x}, .i32, body))));
        }
    };
}
test "upper halves, bits and choices" {
    const F = struct {
        fn high(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const u = try f.append(b, .{ .op = .mulhu, .ty = .i32, .a = x[0], .b = x[1] });
            const i = try f.append(b, .{ .op = .mulhs, .ty = .i32, .a = x[0], .b = x[1] });
            return f.append(b, .{ .op = .xor, .ty = .i32, .a = u, .b = i });
        }
        fn least(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const c = try f.append(b, .{ .op = .icmp, .ty = .i32, .cc = .ult, .a = x[0], .b = x[1] });
            return f.append(b, .{ .op = .select, .ty = .i32, .a = c, .b = x[0], .c = x[1] });
        }
        fn bit(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const m = try f.append(b, .{ .op = .@"and", .ty = .i32, .a = x[0], .imm = 1 << 20 });
            const c = try f.append(b, .{ .op = .icmp, .ty = .i32, .cc = .ne, .a = m, .imm = 0 });
            const o = try f.append(b, .{ .op = .@"or", .ty = .i32, .a = x[1], .imm = 1 << 20 });
            return f.append(b, .{ .op = .select, .ty = .i32, .a = c, .b = o, .c = x[0] });
        }
        fn turn(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const l = try f.append(b, .{ .op = .shl, .ty = .i32, .a = x[0], .imm = 7 });
            const h = try f.append(b, .{ .op = .shr, .ty = .i32, .a = x[0], .imm = 25 });
            return f.append(b, .{ .op = .@"or", .ty = .i32, .a = l, .b = h });
        }
    };
    const ab = [_][2]u32{ .{ 1, 2 }, .{ 0xffff_ffff, 0xffff_fffe }, .{ 0x8000_0000, 3 }, .{ 0x1234_5678, 0x9abc_def0 }, .{ 7, 7 } };
    for (kinds) |conf| for (ab) |x| {
        const in = [_]u64{ x[0], x[1] };
        const tys = [_]Ty{ .i32, .i32 };
        const u: u32 = @truncate((@as(u64, x[0]) * x[1]) >> 32);
        const i: u32 = @truncate(@as(u64, @bitCast(@as(i64, @as(i32, @bitCast(x[0]))) * @as(i32, @bitCast(x[1])))) >> 32);
        const want = [_]u32{ u ^ i, @min(x[0], x[1]), if (x[0] & (1 << 20) != 0) x[1] | (1 << 20) else x[0], std.math.rotl(u32, x[0], @as(u5, 7)) };
        for (want, [_]*const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V{ F.high, F.least, F.bit, F.turn }) |w, body| {
            // Sign-extended, as every i32.
            try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, @as(i32, @bitCast(w))))), try small(conf, &tys, &in, .i32, body));
        }
    };
}
test "the arguments of a variadic function lie in a row" {
    const F = struct {
        fn third(f: *ir.Func, b: B, _: []const ir.V) ir.Error!ir.V {
            const a = try f.append(b, .{ .op = .frame, .ty = .i64, .imm = 2 });
            return f.append(b, .{ .op = .load, .ty = .i64, .a = a, .imm = 16 });
        }
        fn third32(f: *ir.Func, b: B, _: []const ir.V) ir.Error!ir.V {
            const a = try f.append(b, .{ .op = .frame, .ty = .i32, .imm = 2 });
            return f.append(b, .{ .op = .load, .ty = .i32, .a = a, .imm = 8 });
        }
    };
    for (kinds[1..]) |c| {
        var conf = c;
        conf.varargs = true;
        try std.testing.expectEqual(99, try small(conf, &.{ .i32, .i32, .i32 }, &.{ 5, 6, 99 }, .i32, F.third32));
    }
    try std.testing.expectEqual(99, try small(.{ .varargs = true }, &.{ .i64, .i64, .i64 }, &.{ 5, 6, 99 }, .i64, F.third));
}
test "a large frame touches its pages" {
    const F = struct {
        fn far(comptime size: u32) *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const ty = f.ptr;
                    const a = try f.append(b, .{ .op = .slot, .ty = ty, .aux = try f.newSlot(size, 3) });
                    _ = try f.append(b, .{ .op = .store, .ty = ty, .a = a, .c = x[0], .flags = .{ .@"volatile" = true } });
                    _ = try f.append(b, .{ .op = .store, .ty = ty, .a = a, .c = x[1], .imm = size - 8, .flags = .{ .@"volatile" = true } });
                    return f.append(b, .{ .op = .load, .ty = ty, .a = a, .flags = .{ .@"volatile" = true } });
                }
            }.body;
        }
    };
    inline for (.{ 2000, 4096, 5000, 9000, 12288, 14000 }) |size| {
        for (kinds) |c| {
            var conf = c;
            conf.probe = true;
            const ty: Ty = if (c.la32) .i32 else .i64;
            try std.testing.expectEqual(77, try small(conf, &.{ ty, ty }, &.{ 77, 5 }, ty, F.far(size)));
        }
    }
}
test "a slot with more alignment than the stack" {
    const F = struct {
        fn slot(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const a = try f.append(b, .{ .op = .slot, .ty = f.ptr, .aux = try f.newSlot(64, 6) });
            _ = try f.append(b, .{ .op = .store, .ty = f.ptr, .a = a, .c = x[0], .flags = .{ .@"volatile" = true } });
            // Its address, by way of memory.
            _ = try f.append(b, .{ .op = .store, .ty = f.ptr, .a = a, .c = a, .imm = 8, .flags = .{ .@"volatile" = true } });
            const at = try f.append(b, .{ .op = .load, .ty = f.ptr, .a = a, .imm = 8, .flags = .{ .@"volatile" = true } });
            const low = try f.append(b, .{ .op = .@"and", .ty = f.ptr, .a = at, .imm = 63 });
            const y = try f.append(b, .{ .op = .load, .ty = f.ptr, .a = a, .flags = .{ .@"volatile" = true } });
            return f.append(b, .{ .op = .add, .ty = f.ptr, .a = low, .b = y });
        }
    };
    for (kinds) |conf| {
        const ty: Ty = if (conf.la32) .i32 else .i64;
        try std.testing.expectEqual(77, try small(conf, &.{ty}, &.{77}, ty, F.slot));
    }
}
test "a tail call gives its frame back and jumps" {
    for ([_]bool{ false, true }) |indirect| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(4) });
        const y = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(5) });
        const at = try f.newExtra(7);
        // The arguments change places, and one goes where this function's own ones came.
        f.extra[at..][0..7].* = .{ 3, y, ir.Loc.gp(4), x, ir.Loc.stack(0), x, ir.Loc.gp(1) };
        if (!indirect) f.extra[at] = 2;
        _ = try f.append(b, .{ .op = .ret, .aux = at, .imm = if (indirect) 2 else 1, .info = if (indirect) none else 5 });
        try opt.optimize(&f, &s, .{});
        var p = try code(&s);
        try loong.generate(&f, &s, .{}, &p);
        try p.finish();
        const last = p.m[p.n - 1];
        if (indirect) {
            try std.testing.expectEqual(as.M{ .op = .jirl, .a = 20 }, last);
        } else {
            try std.testing.expectEqual(1, p.nr);
            try std.testing.expectEqual(as.Op.tail, last.op);
            try std.testing.expectEqual(5, last.aux);
            try std.testing.expectEqual(p.len - 8, p.refs[0].at);
        }
        // The frame is gone.
        const step = p.m[p.n - 2];
        try std.testing.expectEqual(as.Op.addi_d, step.op);
        try std.testing.expectEqual(3, step.d);
        try std.testing.expectEqual(-p.m[0].imm, step.imm);
        var stores: u32 = 0;
        for (p.m[0..p.n]) |m| stores += @intFromBool(m.op == .st_d and m.a == 22 and m.imm == 0);
        try std.testing.expectEqual(1, stores);
    }
}
test "a naked function is its body" {
    for ([_]bool{ true, false }) |good| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 40, .extra = 200, .slots = 40 });
        const b = try f.newBlock();
        if (good) {
            const at = try f.newExtra(ir.Call.words);
            const v = try f.append(b, .{ .op = .call, .aux = 3, .info = at });
            // It writes to s0, and still nothing is saved.
            f.call(v).* = .{ .gp_clobber = 1 << 23, .sse_clobber = 0, .ret = .{ none, none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
            f.has_call = true;
        } else {
            const v = try f.append(b, .{ .op = .frame, .ty = .i64, .imm = 1 });
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = v, .c = v });
        }
        _ = try f.append(b, .{ .op = .unreach });
        try opt.optimize(&f, &s, .{});
        var p = try code(&s);
        const r = loong.generate(&f, &s, .{ .naked = true }, &p);
        if (!good) {
            try std.testing.expectError(error.Unsupported, r);
            continue;
        }
        try r;
        try std.testing.expectEqual(1, p.n);
        try std.testing.expectEqual(as.Op.call, p.m[0].op);
    }
}
test "atomic operations of every size" {
    const Body = *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V;
    const F = struct {
        fn all(comptime op: ir.Op, comptime ty: Ty, comptime ordered: bool) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    // Small ones in the upper half of a word.
                    const p = if (ty.size() < 4) try f.append(b, .{ .op = .add, .ty = f.ptr, .a = x[0], .imm = 6 }) else x[0];
                    var i: ir.Inst = .{ .op = op, .ty = ty, .a = p, .c = x[1], .flags = .{ .ordered = ordered } };
                    if (op == .cas) {
                        i.b = x[1];
                        i.c = x[2];
                    }
                    const old = try f.append(b, i);
                    const n = try f.append(b, .{ .op = .load, .ty = ty, .a = p, .flags = .{ .@"volatile" = true, .ordered = ordered } });
                    if (ty.size() >= 4) return f.append(b, .{ .op = .xor, .ty = ty, .a = old, .b = n });
                    const y = try f.append(b, .{ .op = .zext, .ty = .i32, .from = ty, .a = old });
                    const z = try f.append(b, .{ .op = .zext, .ty = .i32, .from = ty, .a = n });
                    return f.append(b, .{ .op = .xor, .ty = .i32, .a = y, .b = z });
                }
            }.body;
        }
    };
    inline for ([_]Ty{ .i8, .i16, .i32, .i64 }) |ty| inline for ([_]ir.Op{ .swap, .fetchadd, .cas }) |op| inline for ([_]bool{ false, true }) |ordered| {
        // As `simulate` fills the memory.
        var old: u64 = 0;
        const from: usize = if (ty.size() < 4) 6 else 0;
        for (0..ty.size()) |k| old |= @as(u64, @as(u8, @truncate((from + k) *% 37 +% 11))) << @intCast(8 * k);
        for ([_]u64{ old, old +% 1 }) |expected| {
            const new: u64 = 0x1122_3344_5566_7788;
            const after: i64 = ir.zeroExtend(@bitCast(switch (op) {
                .swap => new,
                .fetchadd => old +% new,
                else => if (expected == old) new else old,
            }), ty.bits());
            const w: Ty = if (ty == .i64) .i64 else .i32;
            const want = ir.signExtend(@as(i64, @bitCast(old)) ^ after, w.bits());
            for (kinds) |conf| {
                // Those of 64 bits are calls there.
                if (conf.la32 and ty == .i64) continue;
                const got = try small(conf, &.{ if (conf.la32) .i32 else .i64, ty, ty }, &.{ @bitCast(t.base), new, expected }, w, F.all(op, ty, ordered));
                try std.testing.expectEqual(@as(u64, @bitCast(want)), got);
            }
        }
    };
}
