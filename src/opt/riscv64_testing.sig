//! The random functions of testing.sig on a simulated RISC-V processor.

const std = @import("std");
const opt = @import("opt.sig");
const t = @import("testing.sig");
const t32 = @import("testing32.sig");
const ir = opt.ir;
const riscv = opt.riscv64;
const as = riscv.as;
const Ty = ir.Ty;
const B = ir.B;
const none = ir.none;
const Failure = t.Failure;

/// Where testing.sig puts parameters and arguments, as registers of this machine.
fn argument(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return switch (l.kind) {
        .stack => loc,
        .sse => ir.Loc.sse(10 + @as(u32, l.n)),
        .gp => ir.Loc.gp(switch (l.n) {
            7 => 10,
            6 => 11,
            2 => 12,
            1 => 13,
            8 => 14,
            else => 15,
        }),
    };
}
/// The two results.
fn result(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return if (loc == none) none else ir.Loc.gp(if (l.n == 0) 10 else 11);
}
const gp_clobber: u32 = 0xf003_fce2;
const sse_clobber: u32 = 0xf003_fcff;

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
    return switch (l.kind) {
        .stack => loc,
        .sse => ir.Loc.sse(10 + @as(u32, l.n)),
        .gp => ir.Loc.gp(10 + @as(u32, l.n)),
    };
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
    for (r[0..n], 0..) |*x, k| x.* = ir.Loc.gp(@intCast(10 + k));
    return r;
}
fn helper(s: t32.Sym, args: [6]u32) ir.Halves.Helper {
    return .{ .sym = @backingInt(s), .args = args, .ret = .{ ir.Loc.gp(10), ir.Loc.gp(11) } };
}
const halves32: ir.Halves = .{
    .gp_clobber = gp_clobber,
    .sse_clobber = sse_clobber,
    .udiv = helper(.udiv, inRow(4)),
    .sdiv = helper(.sdiv, inRow(4)),
    .urem = helper(.urem, inRow(4)),
    .srem = helper(.srem, inRow(4)),
    .from_f32 = helper(.from_f32, .{ ir.Loc.sse(10), none, none, none, none, none }),
    .from_f64 = helper(.from_f64, .{ ir.Loc.sse(10), none, none, none, none, none }),
    .load = helper(.load, inRow(2)),
    .store = helper(.store, inRow(4)),
    .swap = helper(.swap, inRow(4)),
    .fetchadd = helper(.fetchadd, inRow(4)),
    .cas = helper(.cas, inRow(6)),
};

/// What a processor without M calls.
const lib: riscv.Lib = .{
    .mul = .{ 180, 181 },
    .udiv = .{ 182, 183 },
    .sdiv = .{ 184, 185 },
    .urem = .{ 186, 187 },
    .srem = .{ 188, 189 },
    .twice = 190,
    .sse_clobber = sse_clobber,
};
/// The result of a function of the run-time library, all its bits; null: it is none.
fn library(c: *Cpu, sym: u32) (Failure || ir.Error)!?[2]u64 {
    const r = c.r[10..16];
    if (sym >= 180 and sym <= 189) {
        const ty: Ty = if (sym % 2 == 0) .i32 else .i64;
        const op: ir.Op = switch (sym / 2) {
            90 => .mul,
            91 => .udiv,
            92 => .sdiv,
            93 => .urem,
            else => .srem,
        };
        // They too count on the extension.
        if (ty == .i32) for (r[0..2]) |x| if (@as(u64, @bitCast(ir.signExtend(@bitCast(x), 32))) != x) return error.BadRegister;
        const bits: u64 = if (ty == .i32) 0xffff_ffff else ~@as(u64, 0);
        const x = try t.laneOp(op, ty, r[0] & bits, r[1] & bits, 0);
        return .{ @bitCast(ir.signExtend(@bitCast(x), ty.bits())), 0xbad };
    }
    if (sym == 190) {
        if (c.rv32) {
            const x = two(r[0], r[1]) *% two(r[2], r[3]);
            return .{ x, x >> 32 };
        }
        const x = ((@as(u128, r[1]) << 64) | r[0]) *% ((@as(u128, r[3]) << 64) | r[2]);
        return .{ @truncate(x), @truncate(x >> 64) };
    }
    if (sym < 100) return null;
    var args: [6]u32 = undefined;
    for (&args, r) |*o, x| o.* = @truncate(x);
    if (sym == halves32.from_f32.sym) args[0] = @truncate(try c.float(42, .f32));
    if (sym == halves32.from_f64.sym) {
        const x = try c.float(42, .f64);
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
    rv32: bool = false,
    e: bool = false,
    stack_align: u64 = 16,
    /// Registers of 32 bits hold their values sign-extended: comparisons come out the same.
    /// 0-31 general, 32-63 floating; an f32 has ones above it.
    r: [64]u64 = undefined,
    m: t.Mem = .{},

    const box: u64 = 0xffff_ffff_0000_0000;

    fn set(c: *Cpu, d: u8, v: u64) Failure!void {
        if (d == 3 or d == 4 or d > 31) return error.BadRegister;
        if (d == 2 and v % c.stack_align != 0) return error.BadStack;
        if (d != 0) c.r[d] = c.fit(v);
    }
    fn fit(c: *const Cpu, v: u64) u64 {
        return if (c.rv32) @bitCast(ir.signExtend(@bitCast(v), 32)) else v;
    }
    fn set32(c: *Cpu, d: u8, v: u64) Failure!void {
        try c.set(d, @bitCast(ir.signExtend(@bitCast(v), 32)));
    }
    /// The bits of the float in `g`.
    fn float(c: *const Cpu, g: u8, ty: Ty) Failure!u64 {
        if (g < 32) return error.BadRegister;
        if (ty == .f64) return c.r[g];
        if (c.r[g] & box != box) return error.BadRegister;
        return c.r[g] & ~box;
    }
    fn setFloat(c: *Cpu, g: u8, ty: Ty, v: u64) Failure!void {
        if (g < 32) return error.BadRegister;
        c.r[g] = if (ty == .f64) v else v | box;
    }
    /// Every NaN as the same one, as the interpreter computes.
    fn plain(c: *Cpu, g: u8, ty: Ty) Failure!void {
        if (ty == .void) return;
        try c.setFloat(g, ty, t.fromF(ty, t.toF(ty, try c.float(g, ty))));
    }
    fn calc(c: *Cpu, op: ir.Op, i: *const as.M, y: u64) Failure!void {
        if (c.rv32) return c.calc32(op, i, y);
        try c.set(i.d, try t.laneOp(op, .i64, c.r[i.a], y, 0));
    }
    fn calc32(c: *Cpu, op: ir.Op, i: *const as.M, y: u64) Failure!void {
        try c.set32(i.d, try t.laneOp(op, .i32, c.r[i.a] & 0xffff_ffff, y & 0xffff_ffff, 0));
    }
};

/// Runs the instructions of `p`, whose `finish` has not failed.
pub fn simulate(p: *const riscv.Code, s: *ir.Scratch, conf: riscv.Config, locs: []const u32, tys: []const Ty, in: []const u64, budget: u32) (Failure || ir.Error)!t.Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    c.* = .{ .rv32 = conf.rv32, .e = conf.e, .stack_align = conf.stack_align };
    for (&c.r, 0..) |*x, i| x.* = 0xdead_0000_beef_0001 *% (i + 3);
    for (c.r[0..32]) |*x| x.* = c.fit(x.*);
    c.r[0] = 0;
    for (c.m.b[0..t.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[t.globals..], 0x55);
    const entry_sp: i64 = t.base + t.mem_size - 1024;
    c.r[2] = @bitCast(entry_sp);
    for (locs, tys, in) |loc, ty, x| {
        const l: ir.Loc = @bitCast(loc);
        const y: u64 = switch (ty) {
            .i32 => @bitCast(ir.signExtend(@bitCast(x), 32)),
            .i8 => x | 0x5500,
            .f32 => x | Cpu.box,
            else => x,
        };
        switch (l.kind) {
            .gp => {
                c.r[l.n] = c.fit(y);
                if (conf.rv32 and ty == .i64) c.r[l.n + 1] = c.fit(y >> 32);
            },
            .sse => c.r[32 + l.n] = y,
            .stack => try c.m.store(entry_sp + l.n, if (conf.rv32 and ty.size() < 8) .i32 else .i64, .{ y, 0, 0, 0 }),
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
        if (conf.rv32 and as.only64(i.op)) return error.Unsupported;
        if (conf.e) for ([_]u8{ i.d, i.a, i.b }) |g| if (g > 15 and g < 32) return error.BadRegister;
        const to: usize = if (i.aux != none) (if (i.aux < p.labels.len) p.labels[i.aux] else 0) else @intCast(@max(0, @as(i64, @intCast(pc)) +% i.imm));
        pc += 1;
        const a = c.r[i.a];
        const b = c.r[i.b];
        const sa: i64 = @bitCast(a);
        const sb: i64 = @bitCast(b);
        const imm: u64 = @bitCast(i.imm);
        switch (i.op) {
            .lui => try c.set32(i.d, imm << 12),
            .addi => try c.calc(.add, i, imm),
            .addiw => try c.calc32(.add, i, imm),
            .slti => try c.set(i.d, @intFromBool(sa < i.imm)),
            .sltiu => try c.set(i.d, @intFromBool(a < imm)),
            .slt => try c.set(i.d, @intFromBool(sa < sb)),
            .sltu => try c.set(i.d, @intFromBool(a < b)),
            .xori => try c.calc(.xor, i, imm),
            .ori => try c.calc(.@"or", i, imm),
            .andi => try c.calc(.@"and", i, imm),
            .slli => try c.calc(.shl, i, imm),
            .srli => try c.calc(.shr, i, imm),
            .srai => try c.calc(.sar, i, imm),
            .slliw => try c.calc32(.shl, i, imm),
            .srliw => try c.calc32(.shr, i, imm),
            .sraiw => try c.calc32(.sar, i, imm),
            .add => try c.calc(.add, i, b),
            .sub => try c.calc(.sub, i, b),
            .xor => try c.calc(.xor, i, b),
            .@"or" => try c.calc(.@"or", i, b),
            .@"and" => try c.calc(.@"and", i, b),
            .sll => try c.calc(.shl, i, b),
            .srl => try c.calc(.shr, i, b),
            .sra => try c.calc(.sar, i, b),
            .addw => try c.calc32(.add, i, b),
            .subw => try c.calc32(.sub, i, b),
            .sllw => try c.calc32(.shl, i, b),
            .srlw => try c.calc32(.shr, i, b),
            .sraw => try c.calc32(.sar, i, b),
            .mul => try c.calc(.mul, i, b),
            .mulh => try c.calc(.mulhs, i, b),
            .mulhu => try c.calc(.mulhu, i, b),
            .div => try c.calc(.sdiv, i, b),
            .divu => try c.calc(.udiv, i, b),
            .rem => try c.calc(.srem, i, b),
            .remu => try c.calc(.urem, i, b),
            .mulw => try c.calc32(.mul, i, b),
            .divw => try c.calc32(.sdiv, i, b),
            .divuw => try c.calc32(.udiv, i, b),
            .remw => try c.calc32(.srem, i, b),
            .remuw => try c.calc32(.urem, i, b),
            .lb, .lh, .lw, .ld, .lbu, .lhu, .lwu => {
                const ty: Ty = switch (i.op) {
                    .lb, .lbu => .i8,
                    .lh, .lhu => .i16,
                    .lw, .lwu => .i32,
                    else => .i64,
                };
                const x = (try c.m.load(sa +% i.imm, ty))[0];
                try c.set(i.d, switch (i.op) {
                    .lb, .lh, .lw => @bitCast(ir.signExtend(@bitCast(x), ty.bits())),
                    else => x,
                });
            },
            .sb, .sh, .sw, .sd => try c.m.store(sa +% i.imm, switch (i.op) {
                .sb => .i8,
                .sh => .i16,
                .sw => .i32,
                else => .i64,
            }, .{ b, 0, 0, 0 }),
            .flw => try c.setFloat(i.d, .f32, (try c.m.load(sa +% i.imm, .i32))[0]),
            .fld => try c.setFloat(i.d, .f64, (try c.m.load(sa +% i.imm, .i64))[0]),
            .fsw => try c.m.store(sa +% i.imm, .i32, .{ try c.float(i.b, .f32), 0, 0, 0 }),
            .fsd => try c.m.store(sa +% i.imm, .i64, .{ try c.float(i.b, .f64), 0, 0, 0 }),
            .beq, .bne, .blt, .bge, .bltu, .bgeu => {
                const yes = switch (i.op) {
                    .beq => a == b,
                    .bne => a != b,
                    .blt => sa < sb,
                    .bge => sa >= sb,
                    .bltu => a < b,
                    else => a >= b,
                };
                if (yes) {
                    pc = to;
                }
            },
            .jal => pc = to,
            .fence => {},
            .lr_w, .lr_d => {
                const x = (try c.m.load(sa, if (i.op == .lr_w) .i32 else .i64))[0];
                if (i.op == .lr_w) try c.set32(i.d, x) else try c.set(i.d, x);
                if (@mod(sa, @as(i64, if (i.op == .lr_w) 4 else 8)) != 0) return error.BadAddress;
                mine = sa;
            },
            .sc_w, .sc_d => {
                // Now and then somebody was in between.
                tries +%= 1;
                const ok = mine != null and mine.? == sa and tries % 7 != 0;
                if (ok) try c.m.store(sa, if (i.op == .sc_w) .i32 else .i64, .{ b, 0, 0, 0 });
                try c.set(i.d, @intFromBool(!ok));
                mine = null;
            },
            .amoswap_w, .amoadd_w => {
                const x = (try c.m.load(sa, .i32))[0];
                try c.m.store(sa, .i32, .{ if (i.op == .amoswap_w) b else x +% b, 0, 0, 0 });
                try c.set32(i.d, x);
            },
            .amoswap_d, .amoadd_d => {
                const x = (try c.m.load(sa, .i64))[0];
                try c.m.store(sa, .i64, .{ if (i.op == .amoswap_d) b else x +% b, 0, 0, 0 });
                try c.set(i.d, x);
            },
            .add_uw => try c.set(i.d, (a & 0xffff_ffff) +% b),
            .sh1add => try c.set(i.d, (a << 1) +% b),
            .sh2add => try c.set(i.d, (a << 2) +% b),
            .sh3add => try c.set(i.d, (a << 3) +% b),
            .sh1add_uw => try c.set(i.d, ((a & 0xffff_ffff) << 1) +% b),
            .sh2add_uw => try c.set(i.d, ((a & 0xffff_ffff) << 2) +% b),
            .sh3add_uw => try c.set(i.d, ((a & 0xffff_ffff) << 3) +% b),
            .andn => try c.set(i.d, a & ~b),
            .orn => try c.set(i.d, a | ~b),
            .xnor => try c.set(i.d, ~(a ^ b)),
            .clz => try c.calc(.clz, i, 0),
            .ctz => try c.calc(.ctz, i, 0),
            .cpop => try c.calc(.popcnt, i, 0),
            .clzw => try c.calc32(.clz, i, 0),
            .ctzw => try c.calc32(.ctz, i, 0),
            .cpopw => try c.calc32(.popcnt, i, 0),
            .rev8 => if (conf.rv32) return error.Unsupported else try c.calc(.bswap, i, 0),
            .rev8_32 => try c.calc32(.bswap, i, 0),
            .min => try c.set(i.d, @bitCast(@min(sa, sb))),
            .max => try c.set(i.d, @bitCast(@max(sa, sb))),
            .minu => try c.set(i.d, @min(a, b)),
            .maxu => try c.set(i.d, @max(a, b)),
            .sext_b => try c.set(i.d, @bitCast(ir.signExtend(sa, 8))),
            .sext_h => try c.set(i.d, @bitCast(ir.signExtend(sa, 16))),
            .zext_h => if (conf.rv32) return error.Unsupported else try c.set(i.d, a & 0xffff),
            .zext_h32 => try c.set(i.d, a & 0xffff),
            .rori => if (conf.rv32) try c.set32(i.d, std.math.rotr(u32, @as(u32, @truncate(a)), @as(u5, @intCast(i.imm)))) else try c.set(i.d, std.math.rotr(u64, a, @as(u6, @intCast(i.imm)))),
            .roriw => try c.set32(i.d, std.math.rotr(u32, @as(u32, @truncate(a)), @as(u5, @intCast(i.imm)))),
            .bclri => try c.set(i.d, a & ~(@as(u64, 1) << @intCast(i.imm))),
            .bseti => try c.set(i.d, a | (@as(u64, 1) << @intCast(i.imm))),
            .binvi => try c.set(i.d, a ^ (@as(u64, 1) << @intCast(i.imm))),
            .fadd_s, .fsub_s, .fmul_s, .fdiv_s, .fsqrt_s, .fmadd_s, .fadd_d, .fsub_d, .fmul_d, .fdiv_d, .fsqrt_d, .fmadd_d => {
                const ty: Ty = switch (i.op) {
                    .fadd_s, .fsub_s, .fmul_s, .fdiv_s, .fsqrt_s, .fmadd_s => .f32,
                    else => .f64,
                };
                const op: ir.Op = switch (i.op) {
                    .fadd_s, .fadd_d => .fadd,
                    .fsub_s, .fsub_d => .fsub,
                    .fmul_s, .fmul_d => .fmul,
                    .fdiv_s, .fdiv_d => .fdiv,
                    .fsqrt_s, .fsqrt_d => .fsqrt,
                    else => .fma,
                };
                if (i.op == .fadd_d and i.rm != .dyn) {
                    // Rounded another way: only next to 2^52 with the same sign, where the sum is an integer.
                    const x = t.toF(ty, try c.float(i.a, ty));
                    const big = t.toF(ty, try c.float(i.b, ty));
                    if (@abs(big) != 0x1p52 or @abs(x) >= 0x1p52 or std.math.signbit(big) != std.math.signbit(x)) return error.Unsupported;
                    const n = switch (i.rm) {
                        .rtz => @trunc(x),
                        .rdn => @floor(x),
                        .rup => @ceil(x),
                        else => return error.Unsupported,
                    };
                    try c.setFloat(i.d, ty, @bitCast(big + n));
                    continue;
                }
                const y = if (op == .fsqrt) 0 else try c.float(i.b, ty);
                const z = if (op == .fma) try c.float(i.c, ty) else 0;
                try c.setFloat(i.d, ty, try t.laneOp(op, ty, try c.float(i.a, ty), y, z));
            },
            .fsgnj_s, .fsgnjn_s, .fsgnjx_s, .fsgnj_d, .fsgnjn_d, .fsgnjx_d => {
                const ty: Ty = switch (i.op) {
                    .fsgnj_s, .fsgnjn_s, .fsgnjx_s => .f32,
                    else => .f64,
                };
                const top = @as(u64, 1) << @intCast(ty.bits() - 1);
                const x = try c.float(i.a, ty);
                const y = try c.float(i.b, ty);
                const sign = switch (i.op) {
                    .fsgnj_s, .fsgnj_d => y & top,
                    .fsgnjn_s, .fsgnjn_d => ~y & top,
                    else => (x ^ y) & top,
                };
                try c.setFloat(i.d, ty, (x & ~top) | sign);
                // A copy is one bit for bit.
                if (i.op != .fsgnj_s and i.op != .fsgnj_d) try c.plain(i.d, ty);
            },
            .feq_s, .flt_s, .fle_s, .feq_d, .flt_d, .fle_d => {
                const ty: Ty = switch (i.op) {
                    .feq_s, .flt_s, .fle_s => .f32,
                    else => .f64,
                };
                const x = t.toF(ty, try c.float(i.a, ty));
                const y = t.toF(ty, try c.float(i.b, ty));
                try c.set(i.d, @intFromBool(switch (i.op) {
                    .feq_s, .feq_d => x == y,
                    .flt_s, .flt_d => x < y,
                    else => x <= y,
                }));
            },
            .fmv_x_w => try c.set32(i.d, c.r[i.a]),
            .fmv_x_d => try c.set(i.d, c.r[i.a]),
            .fmv_w_x => try c.setFloat(i.d, .f32, a & 0xffff_ffff),
            .fmv_d_x => try c.setFloat(i.d, .f64, a),
            .fcvt_d_s => try c.setFloat(i.d, .f64, t.fromF(.f64, t.toF(.f32, try c.float(i.a, .f32)))),
            .fcvt_s_d => try c.setFloat(i.d, .f32, t.fromF(.f32, t.toF(.f64, try c.float(i.a, .f64)))),
            .fcvt_w_s, .fcvt_w_d, .fcvt_l_s, .fcvt_l_d => {
                const from: Ty = if (i.op == .fcvt_w_s or i.op == .fcvt_l_s) .f32 else .f64;
                const wide = i.op == .fcvt_l_s or i.op == .fcvt_l_d;
                var x = t.toF(from, try c.float(i.a, from));
                switch (i.rm) {
                    .rtz => {},
                    .rdn => x = @floor(x),
                    .rup => x = @ceil(x),
                    else => return error.Unsupported,
                }
                // Not a number gives the largest integer here; the interpreter says 0, and the
                // IR leaves it open.
                const y = t.toInt(if (wide) .i64 else .i32, x, true);
                if (wide) try c.set(i.d, y) else try c.set32(i.d, y);
            },
            .fcvt_s_w, .fcvt_s_l, .fcvt_d_w, .fcvt_d_l => {
                const x = if (i.op == .fcvt_s_w or i.op == .fcvt_d_w) ir.signExtend(sa, 32) else sa;
                if (i.op == .fcvt_s_w or i.op == .fcvt_s_l) {
                    try c.setFloat(i.d, .f32, @as(u32, @bitCast(@as(f32, @floatFromInt(x)))));
                } else try c.setFloat(i.d, .f64, @bitCast(@as(f64, @floatFromInt(x))));
            },
            .sym => try c.set(i.d, @bitCast(t.base + i.imm)),
            .call => {
                const known = try library(c, i.aux);
                var sum: u64 = i.aux;
                if (known == null) for (0..t.callee_args) |k| {
                    if (!conf.rv32) {
                        const q = t.argument(k);
                        const l: ir.Loc = @bitCast(argument(q.loc));
                        const x = switch (l.kind) {
                            .gp => c.r[l.n],
                            .sse => try c.float(@intCast(32 + l.n), q.ty),
                            .stack => (try c.m.load(@as(i64, @bitCast(c.r[2])) + l.n, .i64))[0],
                        };
                        // The callee may count on the extension.
                        if (q.ty == .i32 and @as(u64, @bitCast(ir.signExtend(@bitCast(x), 32))) != x) return error.BadRegister;
                        sum = t.mix(sum, t.mask(.{ x, 0, 0, 0 }, q.ty)[0], false);
                        continue;
                    }
                    const q = t.argument32(k);
                    const l: ir.Loc = @bitCast(argument32(q.loc));
                    const x = switch (l.kind) {
                        .gp => if (q.ty == .i64) two(c.r[l.n], c.r[l.n + 1]) else c.r[l.n],
                        .sse => try c.float(@intCast(32 + l.n), q.ty),
                        .stack => (try c.m.load(@as(i64, @bitCast(c.r[2])) + l.n, if (q.ty.size() == 8) .i64 else .i32))[0],
                    };
                    sum = t.mix(sum, t.mask(.{ x, 0, 0, 0 }, q.ty)[0], q.ty.size() == 8);
                };
                const r = if (known) |x| x[0] else t.callee(&c.m, &trace, sum);
                for (1..32) |g| if (g != 1 and (gp_clobber >> @intCast(g)) & 1 != 0) {
                    c.r[g] = 0xbad0_bad0_bad0_bad0 +% g;
                };
                for (c.r[5..32]) |*x| x.* = c.fit(x.*);
                c.r[1] = 0xbad1;
                for (0..32) |g| if ((sse_clobber >> @intCast(g)) & 1 != 0) {
                    c.r[32 + g] = 0xbad0_bad0_bad0_bad0 +% g;
                };
                c.r[10] = c.fit(r);
                c.r[11] = if (known) |x| c.fit(x[1]) else if (conf.rv32) c.fit(r >> 32) else ~r;
            },
            .jalr => {
                if (i.d != 0 or i.a != 1 or i.imm != 0) return error.Unsupported;
                if (c.r[1] != entry[1] or c.r[2] != entry[2] or c.r[8] != entry[8]) return error.BadReturn;
                for (0..32) |g| {
                    if ((conf.saved_gp >> @intCast(g)) & 1 != 0 and c.r[g] != entry[g]) return error.BadReturn;
                    if ((conf.saved_sse >> @intCast(g)) & 1 != 0 and c.r[32 + g] != entry[32 + g]) return error.BadReturn;
                }
                return .{ .ret = if (conf.rv32) two(c.r[10], c.r[11]) else c.r[10], .trace = trace, .mem = c.m.b[0..t.globals].* };
            },
            .unimp => return error.Trap,
            else => return error.Unsupported,
        }
    }
}

fn code(s: *ir.Scratch, short: bool) ir.Error!riscv.Code {
    return .{
        .m = try s.take(as.M, 100000),
        .at = try s.take(u32, 100001),
        .size = try s.take(u16, 100000),
        .labels = try s.fill(u32, 4000, none),
        .bytes = try s.take(u8, 400000),
        .refs = try s.take(riscv.Code.Ref, 8000),
        .short = short,
    };
}

fn show(f: *ir.Func, p: *const riscv.Code, w: *std.Io.Writer) !void {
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
    stats.pass = "riscv32";
    const new = r.boolean();
    const conf: riscv.Config = .{ .rv32 = true, .zba = new and r.boolean(), .zbb = new and r.boolean(), .zbs = new and r.boolean(), .c = r.boolean(), .m = r.uintLessThan(u32, 4) != 0, .lib = &lib };
    try opt.split64.run(&f, &s);
    try opt.split64.simple(&f, &s);
    var p = try code(&s, conf.c);
    riscv.generate(&f, &s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    try p.finish();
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
    const new = r.boolean();
    const conf: riscv.Config = .{ .zba = new and r.boolean(), .zbb = new and r.boolean(), .zbs = new and r.boolean(), .c = r.boolean(), .m = r.uintLessThan(u32, 4) != 0, .lib = &lib };
    var p = try code(&s, conf.c);
    riscv.generate(&f, &s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    try p.finish();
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

test "random functions do the same on RISC-V" {
    var st: t.Stats = .{};
    for (0..300) |seed| check(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    };
    try std.testing.expect(st.ran > 200);
}

test "random functions do the same on 32-bit RISC-V" {
    var st: t.Stats = .{};
    for (0..400) |seed| check32(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 250);
    try std.testing.expect(st.unsupported < 40);
}

/// One block of `body` between parameters and a result, run on `in`.
fn small(conf: riscv.Config, tys: []const Ty, in: []const u64, out: Ty, body: *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V) !u64 {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 4000, .blocks = 40, .extra = 2000, .slots = 400 });
    if (conf.rv32) {
        f.ptr = .i32;
        f.halves = &halves32;
    }
    const b = try f.newBlock();
    var x: [8]ir.V = undefined;
    var locs: [8]u32 = undefined;
    for (tys, x[0..tys.len], locs[0..tys.len], 0..) |ty, *v, *l, k| {
        l.* = if (ty.isSse()) ir.Loc.sse(@intCast(10 + k)) else ir.Loc.gp(@intCast(10 + k));
        v.* = try f.append(b, .{ .op = .param, .ty = ty, .aux = l.* });
    }
    var r = try body(&f, b, x[0..tys.len]);
    if (out.isSse()) r = try f.append(b, .{ .op = .bitcast, .ty = Ty.int(out.size()), .from = out, .a = r });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, r, ir.Loc.gp(10) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    if (conf.rv32) {
        try opt.split64.run(&f, &s);
        try opt.split64.simple(&f, &s);
    }
    var p = try code(&s, conf.c);
    try riscv.generate(&f, &s, conf, &p);
    try p.finish();
    const o = try simulate(&p, &s, conf, locs[0..tys.len], tys, in, 100_000);
    // Of a small result the second register means nothing.
    return if (conf.rv32 and out.size() < 8) @bitCast(ir.signExtend(@bitCast(o.ret), 32)) else o.ret;
}

test "rounding" {
    const F = struct {
        fn floor(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .fround, .ty = .f64, .a = x[0], .imm = 1 });
        }
        fn ceil(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .fround, .ty = .f32, .a = x[0], .imm = 2 });
        }
    };
    for ([_]riscv.Config{ .{}, .{ .rv32 = true } }) |conf| for ([_]f64{ 1.5, -1.5, 0.25, -0.25, 0, -0.0, 1e300, -4503599627370497, 4503599627370495.5, std.math.inf(f64) }) |x| {
        try std.testing.expectEqual(@as(u64, @bitCast(@floor(x))), try small(conf, &.{.f64}, &.{@bitCast(x)}, .f64, F.floor));
        const y: f32 = @floatCast(x);
        const got = try small(conf, &.{.f32}, &.{@as(u32, @bitCast(y))}, .f32, F.ceil);
        try std.testing.expectEqual(@as(u32, @bitCast(@ceil(y))), @as(u32, @truncate(got)));
    };
}
test "constants of 64 bits without a register to move them from" {
    const xs = [_]f64{ 0, 1, -0.5, 1.1, 1e300, 0x1p-1040 };
    const F = struct {
        fn sums(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            var r = x[0];
            for (xs) |y| r = try f.append(b, .{ .op = .fadd, .ty = .f64, .a = r, .b = try f.append(b, .{ .op = .iconst, .ty = .f64, .imm = @bitCast(y) }) });
            return r;
        }
    };
    for ([_]riscv.Config{ .{}, .{ .rv32 = true } }) |conf| {
        var want: f64 = 3;
        for (xs) |y| want += y;
        try std.testing.expectEqual(@as(u64, @bitCast(want)), try small(conf, &.{.f64}, &.{@bitCast(@as(f64, 3))}, .f64, F.sums));
    }
}
/// The convention ilp32e.
const embedded: riscv.Config = .{ .rv32 = true, .e = true, .stack_align = 4, .saved_gp = 0x200, .saved_sse = 0, .m = false, .a = false, .f = false, .d = false, .lib = &.{
    .mul = lib.mul,
    .udiv = lib.udiv,
    .sdiv = lib.sdiv,
    .urem = lib.urem,
    .srem = lib.srem,
    .twice = lib.twice,
    .gp_clobber = 0xfce2,
} };
test "sixteen registers, and nothing that multiplies" {
    const F = struct {
        /// More values at a time than there are registers.
        fn many(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            var v: [16]ir.V = undefined;
            for (&v, 0..) |*o, k| {
                const m = try f.append(b, .{ .op = .mul, .ty = .i32, .a = x[k % 2], .b = x[1 - (k % 2)] });
                const s = try f.append(b, .{ .op = .shr, .ty = .i32, .a = m, .imm = @intCast(k) });
                o.* = try f.append(b, .{ .op = .udiv, .ty = .i32, .a = s, .b = x[1] });
            }
            var r = v[0];
            for (v[1..]) |y| r = try f.append(b, .{ .op = .sub, .ty = .i32, .a = y, .b = try f.append(b, .{ .op = .xor, .ty = .i32, .a = r, .b = x[0] }) });
            return r;
        }
    };
    const a: u32 = 0x89ab_cdef;
    const c: u32 = 77;
    var want: u32 = undefined;
    for (0..16) |k| {
        const q = ((a *% c) >> @intCast(k)) / c;
        want = if (k == 0) q else q -% (want ^ a);
    }
    const big: riscv.Config = .{ .rv32 = true };
    for ([_]riscv.Config{ embedded, big }) |conf| {
        try std.testing.expectEqual(want, @as(u32, @truncate(try small(conf, &.{ .i32, .i32 }, &.{ a, c }, .i32, F.many))));
    }
}
test "upper halves, bits and choices, with and without the B extension" {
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
    for (0..8) |kind| for (ab) |x| {
        const new = kind & 1 != 0;
        const conf: riscv.Config = .{ .rv32 = kind & 2 != 0, .m = kind & 4 == 0, .lib = &lib, .zba = new, .zbb = new, .zbs = new };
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
    for ([_]riscv.Config{ embedded, .{ .rv32 = true } }) |c| {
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
                    const a = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(size, 3) });
                    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = a, .c = x[0], .flags = .{ .@"volatile" = true } });
                    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = a, .c = x[1], .imm = size - 8, .flags = .{ .@"volatile" = true } });
                    return f.append(b, .{ .op = .load, .ty = .i64, .a = a, .flags = .{ .@"volatile" = true } });
                }
            }.body;
        }
    };
    inline for (.{ 2000, 4096, 5000, 9000, 12288, 14000 }) |size| {
        try std.testing.expectEqual(77, try small(.{ .probe = true }, &.{ .i64, .i64 }, &.{ 77, 5 }, .i64, F.far(size)));
    }
}
test "a tail call gives its frame back and jumps" {
    for ([_]bool{ false, true }) |indirect| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(10) });
        const y = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(11) });
        const z = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.stack(0) });
        // The two registers and the place on the stack change places in a circle.
        const pairs: []const u32 = if (indirect)
            &.{ 4, x, ir.Loc.gp(11), y, ir.Loc.stack(0), z, ir.Loc.gp(10), z, ir.Loc.gp(1) }
        else
            &.{ 3, x, ir.Loc.gp(11), y, ir.Loc.stack(0), z, ir.Loc.gp(10) };
        const n = try f.newExtra(@intCast(pairs.len));
        @memcpy(f.extra[n..][0..pairs.len], pairs);
        _ = try f.append(b, .{ .op = .ret, .aux = n, .imm = if (indirect) 2 else 1, .info = if (indirect) none else 5 });
        try opt.optimize(&f, &s, .{});
        var p = try code(&s, false);
        try riscv.generate(&f, &s, .{ .c = false }, &p);
        try p.finish();
        const last = p.m[p.n - 1];
        try std.testing.expectEqual(if (indirect) as.Op.jalr else as.Op.tail, last.op);
        if (indirect) try std.testing.expectEqual(7, last.a) else try std.testing.expectEqual(5, p.refs[0].m.aux);
        // Before it the stack pointer goes back.
        const back = p.m[p.n - 2];
        try std.testing.expect(back.op == .addi and back.d == as.sp and back.a == as.sp and back.imm > 0);
        var stores: u32 = 0;
        for (p.m[0..p.n]) |m| stores += @intFromBool(m.op == .sd and m.a == 8 and m.imm == 0);
        try std.testing.expectEqual(1, stores);
    }
}
test "how to undo the frame" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(10) });
    // Nobody reads it, but it stays.
    const slot = try f.newSlot(8, 3);
    f.slots[slot].keep = true;
    const p = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = slot });
    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = p, .c = x });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, x, ir.Loc.gp(10) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    var c = try code(&s, false);
    c.unwind = try s.take(riscv.Unwind, 100);
    try riscv.generate(&f, &s, .{ .c = false, .frame = true }, &c);
    try c.finish();
    const Op = riscv.Unwind.Op;
    try std.testing.expect(f.slots[slot].used);
    const want = [_]Op{
        .{ .cfa = .{ .reg = 2, .off = 32 } },
        .{ .saved = .{ .reg = 1, .off = -8 } },
        .{ .saved = .{ .reg = 8, .off = -16 } },
        .{ .cfa = .{ .reg = 8, .off = 0 } },
        .remember,
        .{ .cfa = .{ .reg = 2, .off = 32 } },
        .{ .restored = 1 },
        .{ .restored = 8 },
        .{ .cfa = .{ .reg = 2, .off = 0 } },
        .recall,
    };
    try std.testing.expectEqual(want.len, c.nu);
    for (want, c.unwind[0..c.nu]) |w, u| try std.testing.expectEqualDeep(w, u.op);
    // addi sp; sd ra; sd s0; addi s0; sd; ld ra; ld s0; addi sp; ret
    try std.testing.expectEqual(1, c.unwind[0].at);
    try std.testing.expectEqual(4, c.unwind[3].at);
    try std.testing.expectEqual(c.n, c.unwind[9].at);
}
test "with the highest byte first" {
    for ([_]bool{ false, true }) |high| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        f.big = high;
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(10) });
        const y = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(11) });
        const m = try f.append(b, .{ .op = .mulhu, .ty = .i64, .a = x, .b = y });
        // One byte of a word: the first one is on top.
        const o = try f.append(b, .{ .op = .swap, .ty = .i8, .a = x, .c = try f.append(b, .{ .op = .trunc, .ty = .i8, .from = .i64, .a = y }) });
        const z = try f.append(b, .{ .op = .zext, .ty = .i64, .from = .i8, .a = o });
        const n = try f.newExtra(5);
        f.extra[n..][0..5].* = .{ 2, m, ir.Loc.gp(10), z, ir.Loc.gp(11) };
        _ = try f.append(b, .{ .op = .ret, .aux = n });
        try opt.optimize(&f, &s, .{});
        try riscv.calls(&f, &lib);
        var v = f.blocks[f.rpo[0]].first;
        while (f.insts[v].op != .call) v = f.insts[v].next;
        const args = f.args(v);
        // The numbers stand in the pairs a0, a1 and a2, a3; the upper halves are zero.
        for (0..4) |k| {
            const zero = f.insts[args[2 * k]].op == .iconst;
            try std.testing.expectEqual(high == (k % 2 == 0), zero);
        }
        try std.testing.expectEqual(!high, f.insts[f.insts[v].next].op == .callres);
        var p = try code(&s, false);
        try riscv.generate(&f, &s, .{ .c = false }, &p);
        try p.finish();
        var turned: u32 = 0;
        for (p.m[0..p.n]) |i| turned += @intFromBool(i.op == .xori and i.imm == 24);
        try std.testing.expectEqual(@as(u32, @intFromBool(high)), turned);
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
            // It writes to s1, and still nothing is saved.
            f.call(v).* = .{ .gp_clobber = 1 << 9, .sse_clobber = 0, .ret = .{ none, none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
            f.has_call = true;
        } else {
            const v = try f.append(b, .{ .op = .frame, .ty = .i64, .imm = 1 });
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = v, .c = v });
        }
        _ = try f.append(b, .{ .op = .unreach });
        try opt.optimize(&f, &s, .{});
        var p = try code(&s, true);
        const r = riscv.generate(&f, &s, .{ .naked = true }, &p);
        if (!good) {
            try std.testing.expectError(error.Unsupported, r);
            continue;
        }
        try r;
        try std.testing.expectEqual(1, p.n);
        try std.testing.expectEqual(as.Op.call, p.m[0].op);
    }
}
