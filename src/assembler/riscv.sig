//! Instructions of RISC-V: RV32 and RV64 with M, A, F, D, Zicsr and Zifencei, and the usual
//! pseudo instructions; riscv_more.sig has all others. Nothing is compressed that is
//! not written so and nothing is left for the linker to relax, so distances inside of a section are final.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const beyond = @import("riscv_more.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Mod = core.Mod;
const none = types.none;
const eql = std.mem.eql;

const names = [32][]const u8{
    "zero", "ra", "sp", "gp", "tp",  "t0",  "t1", "t2", "s0", "s1", "a0", "a1", "a2", "a3", "a4", "a5",
    "a6",   "a7", "s2", "s3", "s4",  "s5",  "s6", "s7", "s8", "s9", "s10", "s11", "t3", "t4", "t5", "t6",
};
const float_names = [32][]const u8{
    "ft0", "ft1", "ft2", "ft3", "ft4", "ft5", "ft6", "ft7", "fs0", "fs1", "fa0",  "fa1",  "fa2", "fa3", "fa4",  "fa5",
    "fa6", "fa7", "fs2", "fs3", "fs4", "fs5", "fs6", "fs7", "fs8", "fs9", "fs10", "fs11", "ft8", "ft9", "ft10", "ft11",
};
pub fn small(w: []const u8) ?u32 {
    if (w.len == 0 or w.len > 2 or (w.len == 2 and w[0] == '0')) return null;
    for (w) |c| if (c < '0' or c > '9') return null;
    const n = std.fmt.parseInt(u32, w, 10) catch return null;
    return if (n < 32) n else null;
}
pub fn general(w: []const u8) ?u32 {
    if (w.len < 2) return null;
    if (w[0] == 'x') return small(w[1..]);
    if (eql(u8, w, "fp")) return 8;
    for (names, 0..) |n, i| if (eql(u8, n, w)) return @intCast(i);
    return null;
}
pub fn float(w: []const u8) ?u32 {
    if (w.len < 2 or w[0] != 'f') return null;
    if (small(w[1..])) |n| return n;
    for (float_names, 0..) |n, i| if (eql(u8, n, w)) return @intCast(i);
    return null;
}

pub fn dwarf(w: []const u8) ?u32 {
    if (general(w)) |n| return n;
    if (float(w)) |n| return n + 32;
    if (beyond.vector(w)) |n| return n + 96;
    return null;
}

const mods = std.StaticStringMap(Mod).initComptime(.{
    .{ "hi", .hi },
    .{ "lo", .lo },
    .{ "pcrel_hi", .pcrel_hi },
    .{ "pcrel_lo", .pcrel_lo },
    .{ "got_pcrel_hi", .got_pcrel_hi },
    .{ "tprel_hi", .tprel_hi },
    .{ "tprel_lo", .tprel_lo },
    .{ "tprel_add", .tprel_add },
    .{ "tls_ie_pcrel_hi", .tls_ie_pcrel_hi },
    .{ "tls_gd_pcrel_hi", .tls_gd_pcrel_hi },
});

const F = enum { r, i, shift, shiftw, load, store, fload, fstore, branch, branch_swap, branch_zero, branch_zero_swap, lui, jal, jalr, csr, csri, fixed, fence, sfence, fr, frm, fr1, fcmp, fma, to_int, to_float, move_to_int, move_to_float, amo, lr, one, fone, csr_read, csr_write, csr_write_i, fcsr_read, fcsr_write, fcsr_write_i, li, la, lla, call, tail, j, jr, jump, ret, nop, la_tls };
const Row = struct { []const u8, F, u32, u32 };

fn op(f3: u32, f7: u32) u32 {
    return 0x33 | (f3 << 12) | (f7 << 25);
}
fn opw(f3: u32, f7: u32) u32 {
    return 0x3b | (f3 << 12) | (f7 << 25);
}
fn imm(f3: u32) u32 {
    return 0x13 | (f3 << 12);
}
fn fp(f7: u32, f3: u32, rs2: u32) u32 {
    return 0x53 | (f7 << 25) | (f3 << 12) | (rs2 << 20);
}

/// The last number is 1 for what only RV64 has.
const rows = [_]Row{
    .{ "add", .r, op(0, 0), 0 },          .{ "sub", .r, op(0, 32), 0 },          .{ "sll", .r, op(1, 0), 0 },
    .{ "slt", .r, op(2, 0), 0 },          .{ "sltu", .r, op(3, 0), 0 },          .{ "xor", .r, op(4, 0), 0 },
    .{ "srl", .r, op(5, 0), 0 },          .{ "sra", .r, op(5, 32), 0 },          .{ "or", .r, op(6, 0), 0 },
    .{ "and", .r, op(7, 0), 0 },          .{ "mul", .r, op(0, 1), 0 },           .{ "mulh", .r, op(1, 1), 0 },
    .{ "mulhsu", .r, op(2, 1), 0 },       .{ "mulhu", .r, op(3, 1), 0 },         .{ "div", .r, op(4, 1), 0 },
    .{ "divu", .r, op(5, 1), 0 },         .{ "rem", .r, op(6, 1), 0 },           .{ "remu", .r, op(7, 1), 0 },
    .{ "addw", .r, opw(0, 0), 1 },        .{ "subw", .r, opw(0, 32), 1 },        .{ "sllw", .r, opw(1, 0), 1 },
    .{ "srlw", .r, opw(5, 0), 1 },        .{ "sraw", .r, opw(5, 32), 1 },        .{ "mulw", .r, opw(0, 1), 1 },
    .{ "divw", .r, opw(4, 1), 1 },        .{ "divuw", .r, opw(5, 1), 1 },        .{ "remw", .r, opw(6, 1), 1 },
    .{ "remuw", .r, opw(7, 1), 1 },       .{ "addi", .i, imm(0), 0 },            .{ "slti", .i, imm(2), 0 },
    .{ "sltiu", .i, imm(3), 0 },          .{ "xori", .i, imm(4), 0 },            .{ "ori", .i, imm(6), 0 },
    .{ "andi", .i, imm(7), 0 },           .{ "addiw", .i, 0x1b, 1 },             .{ "slli", .shift, imm(1), 0 },
    .{ "srli", .shift, imm(5), 0 },       .{ "srai", .shift, 0x4000_5013, 0 },   .{ "slliw", .shiftw, 0x101b, 1 },
    .{ "srliw", .shiftw, 0x501b, 1 },     .{ "sraiw", .shiftw, 0x4000_501b, 1 }, .{ "lb", .load, 0x0003, 0 },
    .{ "lh", .load, 0x1003, 0 },          .{ "lw", .load, 0x2003, 0 },           .{ "ld", .load, 0x3003, 1 },
    .{ "lbu", .load, 0x4003, 0 },         .{ "lhu", .load, 0x5003, 0 },          .{ "lwu", .load, 0x6003, 1 },
    .{ "sb", .store, 0x0023, 0 },         .{ "sh", .store, 0x1023, 0 },          .{ "sw", .store, 0x2023, 0 },
    .{ "sd", .store, 0x3023, 1 },         .{ "flw", .fload, 0x2007, 0 },         .{ "fld", .fload, 0x3007, 0 },
    .{ "fsw", .fstore, 0x2027, 0 },       .{ "fsd", .fstore, 0x3027, 0 },        .{ "beq", .branch, 0x0063, 0 },
    .{ "bne", .branch, 0x1063, 0 },       .{ "blt", .branch, 0x4063, 0 },        .{ "bge", .branch, 0x5063, 0 },
    .{ "bltu", .branch, 0x6063, 0 },      .{ "bgeu", .branch, 0x7063, 0 },       .{ "bgt", .branch_swap, 0x4063, 0 },
    .{ "ble", .branch_swap, 0x5063, 0 },  .{ "bgtu", .branch_swap, 0x6063, 0 },  .{ "bleu", .branch_swap, 0x7063, 0 },
    .{ "beqz", .branch_zero, 0x0063, 0 }, .{ "bnez", .branch_zero, 0x1063, 0 },  .{ "bltz", .branch_zero, 0x4063, 0 },
    .{ "bgez", .branch_zero, 0x5063, 0 }, .{ "blez", .branch_zero_swap, 0x5063, 0 }, .{ "bgtz", .branch_zero_swap, 0x4063, 0 },
    .{ "lui", .lui, 0x37, 0 },            .{ "auipc", .lui, 0x17, 0 },           .{ "jal", .jal, 0x6f, 0 },
    .{ "jalr", .jalr, 0x67, 0 },          .{ "csrrw", .csr, 0x1073, 0 },         .{ "csrrs", .csr, 0x2073, 0 },
    .{ "csrrc", .csr, 0x3073, 0 },        .{ "csrrwi", .csri, 0x5073, 0 },       .{ "csrrsi", .csri, 0x6073, 0 },
    .{ "csrrci", .csri, 0x7073, 0 },      .{ "ecall", .fixed, 0x73, 0 },         .{ "scall", .fixed, 0x73, 0 },
    .{ "ebreak", .fixed, 0x10_0073, 0 },  .{ "sbreak", .fixed, 0x10_0073, 0 },   .{ "sret", .fixed, 0x1020_0073, 0 },
    .{ "mret", .fixed, 0x3020_0073, 0 },  .{ "wfi", .fixed, 0x1050_0073, 0 },    .{ "fence.i", .fixed, 0x100f, 0 },
    .{ "fence.tso", .fixed, 0x8330_000f, 0 }, .{ "pause", .fixed, 0x0100_000f, 0 }, .{ "unimp", .fixed, 0xc000_1073, 0 },
    .{ "fence", .fence, 0x0f, 0 },        .{ "sfence.vma", .sfence, 0x1200_0073, 0 },
    // floating point
    .{ "fadd.s", .frm, fp(0, 0, 0), 0 },  .{ "fsub.s", .frm, fp(4, 0, 0), 0 },   .{ "fmul.s", .frm, fp(8, 0, 0), 0 },
    .{ "fdiv.s", .frm, fp(12, 0, 0), 0 }, .{ "fsqrt.s", .fr1, fp(0x2c, 0, 0), 0 }, .{ "fsgnj.s", .fr, fp(0x10, 0, 0), 0 },
    .{ "fsgnjn.s", .fr, fp(0x10, 1, 0), 0 }, .{ "fsgnjx.s", .fr, fp(0x10, 2, 0), 0 }, .{ "fmin.s", .fr, fp(0x14, 0, 0), 0 },
    .{ "fmax.s", .fr, fp(0x14, 1, 0), 0 }, .{ "feq.s", .fcmp, fp(0x50, 2, 0), 0 }, .{ "flt.s", .fcmp, fp(0x50, 1, 0), 0 },
    .{ "fle.s", .fcmp, fp(0x50, 0, 0), 0 }, .{ "fclass.s", .move_to_int, fp(0x70, 1, 0), 0 },
    .{ "fadd.d", .frm, fp(1, 0, 0), 0 },  .{ "fsub.d", .frm, fp(5, 0, 0), 0 },   .{ "fmul.d", .frm, fp(9, 0, 0), 0 },
    .{ "fdiv.d", .frm, fp(13, 0, 0), 0 }, .{ "fsqrt.d", .fr1, fp(0x2d, 0, 0), 0 }, .{ "fsgnj.d", .fr, fp(0x11, 0, 0), 0 },
    .{ "fsgnjn.d", .fr, fp(0x11, 1, 0), 0 }, .{ "fsgnjx.d", .fr, fp(0x11, 2, 0), 0 }, .{ "fmin.d", .fr, fp(0x15, 0, 0), 0 },
    .{ "fmax.d", .fr, fp(0x15, 1, 0), 0 }, .{ "feq.d", .fcmp, fp(0x51, 2, 0), 0 }, .{ "flt.d", .fcmp, fp(0x51, 1, 0), 0 },
    .{ "fle.d", .fcmp, fp(0x51, 0, 0), 0 }, .{ "fclass.d", .move_to_int, fp(0x71, 1, 0), 0 },
    .{ "fmadd.s", .fma, 0x43, 0 },        .{ "fmsub.s", .fma, 0x47, 0 },         .{ "fnmsub.s", .fma, 0x4b, 0 },
    .{ "fnmadd.s", .fma, 0x4f, 0 },       .{ "fmadd.d", .fma, 0x0200_0043, 0 },  .{ "fmsub.d", .fma, 0x0200_0047, 0 },
    .{ "fnmsub.d", .fma, 0x0200_004b, 0 }, .{ "fnmadd.d", .fma, 0x0200_004f, 0 },
    .{ "fcvt.w.s", .to_int, fp(0x60, 0, 0), 0 }, .{ "fcvt.wu.s", .to_int, fp(0x60, 0, 1), 0 },
    .{ "fcvt.l.s", .to_int, fp(0x60, 0, 2), 1 }, .{ "fcvt.lu.s", .to_int, fp(0x60, 0, 3), 1 },
    .{ "fcvt.w.d", .to_int, fp(0x61, 0, 0), 0 }, .{ "fcvt.wu.d", .to_int, fp(0x61, 0, 1), 0 },
    .{ "fcvt.l.d", .to_int, fp(0x61, 0, 2), 1 }, .{ "fcvt.lu.d", .to_int, fp(0x61, 0, 3), 1 },
    .{ "fcvt.s.w", .to_float, fp(0x68, 7, 0), 0 }, .{ "fcvt.s.wu", .to_float, fp(0x68, 7, 1), 0 },
    .{ "fcvt.s.l", .to_float, fp(0x68, 7, 2), 1 }, .{ "fcvt.s.lu", .to_float, fp(0x68, 7, 3), 1 },
    // Exact, so without rounding.
    .{ "fcvt.d.w", .to_float, fp(0x69, 0, 0), 0 }, .{ "fcvt.d.wu", .to_float, fp(0x69, 0, 1), 0 },
    .{ "fcvt.d.l", .to_float, fp(0x69, 7, 2), 1 }, .{ "fcvt.d.lu", .to_float, fp(0x69, 7, 3), 1 },
    .{ "fcvt.s.d", .fr1, fp(0x20, 0, 1), 0 }, .{ "fcvt.d.s", .fone, fp(0x21, 0, 0), 2 },
    .{ "fmv.x.w", .move_to_int, fp(0x70, 0, 0), 0 }, .{ "fmv.x.s", .move_to_int, fp(0x70, 0, 0), 0 },
    .{ "fmv.x.d", .move_to_int, fp(0x71, 0, 0), 1 }, .{ "fmv.w.x", .move_to_float, fp(0x78, 0, 0), 0 },
    .{ "fmv.s.x", .move_to_float, fp(0x78, 0, 0), 0 }, .{ "fmv.d.x", .move_to_float, fp(0x79, 0, 0), 1 },
    .{ "fmv.s", .fone, fp(0x10, 0, 0), 0 }, .{ "fneg.s", .fone, fp(0x10, 1, 0), 0 }, .{ "fabs.s", .fone, fp(0x10, 2, 0), 0 },
    .{ "fmv.d", .fone, fp(0x11, 0, 0), 0 }, .{ "fneg.d", .fone, fp(0x11, 1, 0), 0 }, .{ "fabs.d", .fone, fp(0x11, 2, 0), 0 },
    // The number of the operation, and the width.
    .{ "lr", .lr, 2, 0 },                 .{ "sc", .amo, 3, 0 },                 .{ "amoswap", .amo, 1, 0 },
    .{ "amoadd", .amo, 0, 0 },            .{ "amoxor", .amo, 4, 0 },             .{ "amoand", .amo, 12, 0 },
    .{ "amoor", .amo, 8, 0 },             .{ "amomin", .amo, 16, 0 },            .{ "amomax", .amo, 20, 0 },
    .{ "amominu", .amo, 24, 0 },          .{ "amomaxu", .amo, 28, 0 },         .{ "amocas", .amo, 5, 0 },
    .{ "ssamoswap", .amo, 9, 0 },
    // One operand is given, the other is fixed: 0, -1 or x0 before or after it.
    .{ "mv", .one, 0x13, 0 },             .{ "not", .one, 0xfff0_4013, 0 },      .{ "seqz", .one, 0x0010_3013, 0 },
    .{ "sext.w", .one, 0x1b, 1 },         .{ "neg", .one, 0x4000_0033, 2 },      .{ "negw", .one, 0x4000_003b, 3 },
    .{ "snez", .one, 0x3033, 2 },         .{ "sgtz", .one, 0x2033, 2 },          .{ "sltz", .one, 0x2033, 0 },
    .{ "zext.b", .one, 0x0ff0_7013, 0 },
    .{ "csrr", .csr_read, 0x2073, 0 },    .{ "csrw", .csr_write, 0x1073, 0 },    .{ "csrs", .csr_write, 0x2073, 0 },
    .{ "csrc", .csr_write, 0x3073, 0 },   .{ "csrwi", .csr_write_i, 0x5073, 0 }, .{ "csrsi", .csr_write_i, 0x6073, 0 },
    .{ "csrci", .csr_write_i, 0x7073, 0 }, .{ "frcsr", .fcsr_read, 0x0030_2073, 0 }, .{ "frrm", .fcsr_read, 0x0020_2073, 0 },
    .{ "frflags", .fcsr_read, 0x0010_2073, 0 }, .{ "rdcycle", .fcsr_read, 0xc000_2073, 0 }, .{ "rdtime", .fcsr_read, 0xc010_2073, 0 },
    .{ "rdinstret", .fcsr_read, 0xc020_2073, 0 }, .{ "fscsr", .fcsr_write, 0x0030_1073, 0 }, .{ "fsrm", .fcsr_write, 0x0020_1073, 0 },
    .{ "fsflags", .fcsr_write, 0x0010_1073, 0 }, .{ "fsrmi", .fcsr_write_i, 0x0020_5073, 0 }, .{ "fsflagsi", .fcsr_write_i, 0x0010_5073, 0 },
    .{ "li", .li, 0, 0 },                 .{ "la", .la, 0, 0 },                  .{ "lla", .lla, 0, 0 },
    .{ "la.tls.ie", .la_tls, 0, 0 },      .{ "la.tls.gd", .la_tls, 1, 0 },       .{ "call", .call, 0, 0 },
    .{ "tail", .tail, 0, 0 },             .{ "j", .j, 0x6f, 0 },                 .{ "jr", .jr, 0x67, 0 },
    .{ "jump", .jump, 0, 0 },             .{ "ret", .ret, 0x8067, 0 },          .{ "nop", .nop, 0x13, 0 },
};

pub const Inst = struct {
    a: *Asm,
    l: *Lex,
    first: bool = true,

    pub fn comma(i: *Inst) Error!void {
        if (i.first) {
            i.first = false;
            return;
        }
        if (!i.l.eat(',')) return i.a.fail("an operand is missing", .{});
    }
    pub fn more(i: *Inst) bool {
        return if (i.first) !i.l.done() else i.l.peek() == ',';
    }
    pub fn reg(i: *Inst) Error!u32 {
        try i.comma();
        const w = i.l.word();
        return general(w) orelse return i.a.fail("not a register: '{s}'", .{w});
    }
    pub fn freg(i: *Inst) Error!u32 {
        try i.comma();
        const w = i.l.word();
        return float(w) orelse return i.a.fail("not a floating-point register: '{s}'", .{w});
    }
    pub fn expr(i: *Inst) Error!u32 {
        try i.comma();
        return i.bare();
    }
    /// `%lo(symbol)` or an expression.
    fn bare(i: *Inst) Error!u32 {
        const a = i.a;
        const l = i.l;
        if (!l.eat('%')) return a.expr(l);
        const w = l.word();
        const m = mods.get(w) orelse return a.unsupported("unknown operator '%{s}'", .{w});
        if (!l.eat('(')) return a.fail("missing '(' after %{s}", .{w});
        const e = try a.expr(l);
        if (!l.eat(')')) return a.fail("missing ')' after %{s}", .{w});
        if (m == .pcrel_lo) {
            // The relocation must name the label itself, so it needs a name.
            const v = try a.eval(e);
            if (v.plus != none) {
                const s = a.symbols.at(v.plus);
                if (s.name.len == 0) {
                    var buf: [32]u8 = undefined;
                    s.name = try a.arena.dupe(std.fmt.bufPrint(&buf, ".Lpcrel{d}", .{v.plus}) catch unreachable);
                    s.temporary = true;
                }
            }
        }
        return a.node(.{ .op = .wrap, .a = e, .mod = m });
    }
    pub fn number(i: *Inst, min: i64, max: i64) Error!u32 {
        try i.comma();
        const v = try i.a.absolute(i.l);
        if (v < min or v > max) return i.a.fail("{d} is not between {d} and {d}", .{ v, min, max });
        return @truncate(@as(u64, @bitCast(v)));
    }
    fn csr(i: *Inst) Error!u32 {
        try i.comma();
        const save = i.l.i;
        const w = i.l.word();
        if (beyond.csr(w, i.is64())) |n| return n << 20;
        i.l.i = save;
        const v = try i.a.absolute(i.l);
        if (v < 0 or v > 0xfff) return i.a.fail("there is no register {d}", .{v});
        return @as(u32, @intCast(v)) << 20;
    }
    pub fn rounding(i: *Inst) Error!u32 {
        if (!i.more()) return 7 << 12;
        try i.comma();
        const w = i.l.word();
        const all = [_][]const u8{ "rne", "rtz", "rdn", "rup", "rmm", "", "", "dyn" };
        for (all, 0..) |x, k| if (x.len > 0 and eql(u8, x, w)) return @as(u32, @intCast(k)) << 12;
        return i.a.fail("unknown rounding '{s}'", .{w});
    }
    fn emit(i: *Inst, w: u32) Error!void {
        try i.a.word32(w);
    }
    /// Twelve bits, as an I or S instruction has them.
    pub fn low(i: *Inst, w: u32, e: u32, store: bool) Error!void {
        const v = try i.a.eval(e);
        if (v.isConst()) {
            if (v.off < -2048 or v.off > 2047) return i.a.fail("{d} does not fit in 12 bits", .{v.off});
            return i.emit(w | twelve(@truncate(@as(u64, @bitCast(v.off))), store));
        }
        try i.emit(w);
        try i.a.fixup(if (store) .r_lo12s else .r_lo12i, 4, e, 0, 0);
    }
    const Address = struct { e: u32, base: u32 };
    /// 8(sp), (a0), %lo(x)(a0)
    pub fn address(i: *Inst) Error!Address {
        try i.comma();
        if (i.l.peek() == '(') {
            // (a0), or an expression in parentheses
            const save = i.l.i;
            i.l.i += 1;
            const n = general(i.l.word());
            if (n != null and i.l.eat(')')) return .{ .e = try i.a.constant(0), .base = n.? };
            i.l.i = save;
        }
        const e = try i.bare();
        if (!i.l.eat('(')) return i.a.fail("a register in parentheses is missing", .{});
        const w = i.l.word();
        const n = general(w) orelse return i.a.fail("not a register: '{s}'", .{w});
        if (!i.l.eat(')')) return i.a.fail("missing ')'", .{});
        return .{ .e = e, .base = n };
    }
    /// auipc and what follows it, for the address of a symbol.
    fn pair(i: *Inst, d: u32, e: u32, high: Mod, second: u32) Error!void {
        const a = i.a;
        const v = try a.eval(e);
        if (v.mod != .none or v.minus != none) return a.fail("the address of a symbol is needed", .{});
        var buf: [32]u8 = undefined;
        const nm = try a.arena.dupe(std.fmt.bufPrint(&buf, ".Lpcrel_hi{d}", .{a.symbols.len}) catch unreachable);
        try a.defineLabel(nm);
        const label = try a.refer(try a.symbol(nm));
        try i.emit(0x17 | (d << 7));
        try a.fixup(.r_pcrel_hi20, 4, try a.node(.{ .op = .wrap, .a = e, .mod = high }), 0, 0);
        try i.emit(second | (d << 7) | (d << 15));
        try a.fixup(.r_lo12i, 4, try a.node(.{ .op = .wrap, .a = label, .mod = .pcrel_lo }), 0, 0);
    }
    pub fn target(i: *Inst, w: u32, kind: Fix) Error!void {
        const e = try i.expr();
        if ((try i.a.eval(e)).isConst()) return i.a.fail("a jump needs a label", .{});
        try i.emit(w);
        return i.a.fixup(kind, 4, e, 0, 0);
    }
    pub fn is64(i: *const Inst) bool {
        return i.a.arch() == .riscv64;
    }
};
pub fn twelve(v: u32, store: bool) u32 {
    const x = v & 0xfff;
    return if (store) ((x >> 5) << 25) | ((x & 31) << 7) else x << 20;
}

pub fn instruction(a: *Asm, w: []const u8, l: *Lex) Error!void {
    var i: Inst = .{ .a = a, .l = l };
    // amoadd.w.aqrl
    var name = w;
    var order: u32 = 0;
    var width: ?u32 = null;
    if (std.mem.startsWith(u8, w, "amo") or std.mem.startsWith(u8, w, "ssamoswap") or std.mem.startsWith(u8, w, "lr.") or std.mem.startsWith(u8, w, "sc.")) {
        var it = std.mem.splitScalar(u8, w, '.');
        name = it.next().?;
        const size = it.next() orelse "";
        const amo = w[0] == 'a';
        // Bytes and halves are Zabha. amocas compares two registers at once, too.
        width = if (eql(u8, size, "w")) 2 else if (eql(u8, size, "d") and (i.is64() or eql(u8, name, "amocas"))) 3 else if (amo and eql(u8, size, "b")) 0 else if (amo and eql(u8, size, "h")) 1 else if (i.is64() and eql(u8, name, "amocas") and eql(u8, size, "q")) 4 else return a.unsupported("unknown instruction '{s}'", .{w});
        if (it.next()) |o| order = if (eql(u8, o, "aq")) 2 else if (eql(u8, o, "rl")) 1 else if (eql(u8, o, "aqrl")) 3 else return a.unsupported("unknown instruction '{s}'", .{w});
        if (it.next() != null) return a.unsupported("unknown instruction '{s}'", .{w});
    }
    const r = for (&rows) |*r| {
        if (eql(u8, r[0], name)) break r;
    } else {
        if (try beyond.instruction(a, w, l)) return;
        return a.unsupported("unknown instruction '{s}'", .{w});
    };
    if ((r[1] == .amo or r[1] == .lr) and width == null) return a.unsupported("unknown instruction '{s}'", .{w});
    if (r[3] & 1 != 0 and !i.is64()) return a.fail("'{s}' needs a 64-bit processor", .{w});
    try one(&i, r, order, width orelse 0);
    if (!l.done()) return a.fail("unexpected '{s}' after the operands", .{l.rest()});
}

fn one(i: *Inst, r: *const Row, order: u32, width: u32) Error!void {
    const a = i.a;
    const b = r[2];
    switch (r[1]) {
        .r => {
            const d = try i.reg();
            const s = try i.reg();
            // add a0, a0, 1
            const save = i.l.i;
            _ = i.l.eat(',');
            if (general(i.l.word())) |t| {
                const w = b | (d << 7) | (s << 15) | (t << 20);
                if (i.more()) {
                    // add a0, a0, tp, %tprel_add(x)
                    const e = try i.expr();
                    if (b != 0x33 or (try a.eval(e)).mod != .tprel_add) return a.fail("too many operands", .{});
                    try i.emit(w);
                    return a.fixup(.r_tprel_add, 4, e, 0, 0);
                }
                return i.emit(w);
            }
            i.l.i = save;
            const opcode = b & 0x7f;
            const f3 = (b >> 12) & 7;
            const top = b >> 25;
            if (top == 1 or (top == 32 and f3 == 0)) return a.fail("the third operand must be a register", .{});
            const e = try i.expr();
            const w = (if (opcode == 0x33) @as(u32, 0x13) else 0x1b) | (f3 << 12) | (d << 7) | (s << 15);
            if (f3 == 1 or f3 == 5) {
                const v = try a.eval(e);
                const max: i64 = if (opcode == 0x33 and i.is64()) 63 else 31;
                if (!v.isConst() or v.off < 0 or v.off > max) return a.fail("this shift is not possible", .{});
                return i.emit(w | (top << 25) | (@as(u32, @intCast(v.off)) << 20));
            }
            return i.low(w, e, false);
        },
        .i => {
            const w = b | (try i.reg() << 7) | (try i.reg() << 15);
            return i.low(w, try i.expr(), false);
        },
        .shift, .shiftw => {
            const w = b | (try i.reg() << 7) | (try i.reg() << 15);
            return i.emit(w | (try i.number(0, if (r[1] == .shift and i.is64()) 63 else 31) << 20));
        },
        .load, .fload => {
            const d = if (r[1] == .load) try i.reg() else try i.freg();
            const save = i.l.i;
            const m = i.address() catch |err| {
                // ld a0, symbol
                if (err != error.Invalid or r[1] != .load) return err;
                i.l.i = save;
                return i.pair(d, try i.expr(), .pcrel_hi, b);
            };
            return i.low(b | (d << 7) | (m.base << 15), m.e, false);
        },
        .store, .fstore => {
            const s = if (r[1] == .store) try i.reg() else try i.freg();
            const m = try i.address();
            return i.low(b | (s << 20) | (m.base << 15), m.e, true);
        },
        .branch, .branch_swap, .branch_zero, .branch_zero_swap => {
            const s = try i.reg();
            const t = if (r[1] == .branch or r[1] == .branch_swap) try i.reg() else 0;
            const swap = r[1] == .branch_swap or r[1] == .branch_zero_swap;
            return i.target(b | ((if (swap) t else s) << 15) | ((if (swap) s else t) << 20), .r_branch);
        },
        .lui => {
            const w = b | (try i.reg() << 7);
            const e = try i.expr();
            const v = try a.eval(e);
            if (v.isConst()) {
                if (v.off < -0x8_0000 or v.off > 0xf_ffff) return a.fail("{d} does not fit in 20 bits", .{v.off});
                return i.emit(w | (@as(u32, @truncate(@as(u64, @bitCast(v.off)))) << 12));
            }
            try i.emit(w);
            return a.fixup(if (b == 0x37) .r_hi20 else .r_pcrel_hi20, 4, e, 0, 0);
        },
        .jal => {
            // jal label, or jal ra, label
            const save = i.l.i;
            const n = general(i.l.word());
            if (n != null and i.l.peek() == ',') {
                i.first = false;
                return i.target(b | (n.? << 7), .r_jal);
            }
            i.l.i = save;
            return i.target(b | (1 << 7), .r_jal);
        },
        .j => return i.target(b, .r_jal),
        .jr => {
            const s = try i.reg();
            const e = if (i.more()) try i.expr() else try a.constant(0);
            return i.low(b | (s << 15), e, false);
        },
        .jump => {
            // jump label, t0: a far jump through a register
            const e = try i.expr();
            const t = try i.reg();
            var x: [8]u8 = undefined;
            std.mem.writeInt(u32, x[0..4], 0x17 | (t << 7), .little);
            std.mem.writeInt(u32, x[4..8], 0x67 | (t << 15), .little);
            try a.bytes(&x);
            return a.fixup(.r_call, 8, e, 0, 0);
        },
        .jalr => {
            // jalr rs; jalr rd, rs; jalr rd, off(rs); jalr rd, rs, off
            const x = try i.reg();
            if (!i.more()) return i.emit(b | (1 << 7) | (x << 15));
            const save = i.l.i;
            try i.comma();
            if (general(i.l.word())) |s| {
                const e = if (i.more()) try i.expr() else try a.constant(0);
                return i.low(b | (x << 7) | (s << 15), e, false);
            }
            i.l.i = save;
            const m = try i.address();
            return i.low(b | (x << 7) | (m.base << 15), m.e, false);
        },
        .csr => {
            const d = try i.reg();
            const c = try i.csr();
            return i.emit(b | (d << 7) | c | (try i.reg() << 15));
        },
        .csri => {
            const d = try i.reg();
            const c = try i.csr();
            return i.emit(b | (d << 7) | c | (try i.number(0, 31) << 15));
        },
        .csr_read => {
            const d = try i.reg();
            return i.emit(b | (d << 7) | try i.csr());
        },
        .csr_write => {
            const c = try i.csr();
            // csrw frm, 3
            i.l.skip();
            const save = i.l.i;
            _ = i.l.eat(',');
            if (general(i.l.word())) |s| return i.emit(b | c | (s << 15));
            i.l.i = save;
            return i.emit(b | 0x4000 | c | (try i.number(0, 31) << 15));
        },
        .csr_write_i => {
            const c = try i.csr();
            return i.emit(b | c | (try i.number(0, 31) << 15));
        },
        .fcsr_read => return i.emit(b | (try i.reg() << 7)),
        .fcsr_write => {
            const x = try i.reg();
            if (!i.more()) return i.emit(b | (x << 15));
            return i.emit(b | (x << 7) | (try i.reg() << 15));
        },
        .fcsr_write_i => {
            // fsrmi 1; fsrmi a0, 1
            i.l.skip();
            const save = i.l.i;
            if (general(i.l.word())) |d| {
                i.first = false;
                return i.emit(b | (d << 7) | (try i.number(0, 31) << 15));
            }
            i.l.i = save;
            return i.emit(b | (try i.number(0, 31) << 15));
        },
        .fixed, .ret, .nop => return i.emit(b),
        .fence => {
            if (!i.more()) return i.emit(b | 0x0ff0_0000);
            const p = try fenceSet(i);
            return i.emit(b | (p << 24) | (try fenceSet(i) << 20));
        },
        .sfence => {
            const s = if (i.more()) try i.reg() else 0;
            const t = if (i.more()) try i.reg() else 0;
            return i.emit(b | (s << 15) | (t << 20));
        },
        .fr, .frm => {
            var w = b | (try i.freg() << 7) | (try i.freg() << 15) | (try i.freg() << 20);
            if (r[1] == .frm) w |= try i.rounding();
            return i.emit(w);
        },
        .fr1 => {
            const w = b | (try i.freg() << 7) | (try i.freg() << 15);
            return i.emit(w | try i.rounding());
        },
        .fone => {
            const d = try i.freg();
            const s = try i.freg();
            // fmv and its like have the register twice.
            return i.emit(b | (d << 7) | (s << 15) | (if (r[3] == 2) 0 else s << 20));
        },
        .fcmp => return i.emit(b | (try i.reg() << 7) | (try i.freg() << 15) | (try i.freg() << 20)),
        .fma => {
            const w = b | (try i.freg() << 7) | (try i.freg() << 15) | (try i.freg() << 20) | (try i.freg() << 27);
            return i.emit(w | try i.rounding());
        },
        .to_int => {
            const w = b | (try i.reg() << 7) | (try i.freg() << 15);
            return i.emit(w | try i.rounding());
        },
        .to_float => {
            const w = b | (try i.freg() << 7) | (try i.reg() << 15);
            if (!i.more()) return i.emit(w);
            return i.emit((w & ~@as(u32, 7 << 12)) | try i.rounding());
        },
        .move_to_int => return i.emit(b | (try i.reg() << 7) | (try i.freg() << 15)),
        .move_to_float => return i.emit(b | (try i.freg() << 7) | (try i.reg() << 15)),
        .amo, .lr => {
            const d = try i.reg();
            const t = if (r[1] == .amo) try i.reg() else 0;
            // Pairs of registers begin with an even one.
            if (b == 5 and (width == 4 or (width == 3 and !i.is64())) and (d | t) & 1 != 0) return a.fail("a pair of registers begins with an even one", .{});
            const m = try i.address();
            const v = try a.eval(m.e);
            if (!v.isConst() or v.off != 0) return a.fail("an atomic address has no offset", .{});
            return i.emit(0x2f | (width << 12) | (b << 27) | (order << 25) | (d << 7) | (m.base << 15) | (t << 20));
        },
        .one => {
            const d = try i.reg();
            const s = try i.reg();
            return i.emit(b | (d << 7) | (s << @as(u5, if (r[3] & 2 != 0) 20 else 15)));
        },
        .li => {
            const d = try i.reg();
            const e = try i.expr();
            const v = try a.eval(e);
            if (!v.isConst()) return a.fail("li needs a number that is known here", .{});
            if (i.is64()) return load(i, d, v.off);
            if (v.off < -0x8000_0000 or v.off > 0xffff_ffff) return a.fail("{d} does not fit in 32 bits", .{v.off});
            return load(i, d, @as(i32, @truncate(v.off)));
        },
        .la, .lla => {
            const d = try i.reg();
            const e = try i.expr();
            if (r[1] == .la and a.rv_pic) return i.pair(d, e, .got_pcrel_hi, if (i.is64()) 0x3003 else 0x2003);
            return i.pair(d, e, .pcrel_hi, 0x13);
        },
        .la_tls => {
            const d = try i.reg();
            const e = try i.expr();
            if (b == 0) return i.pair(d, e, .tls_ie_pcrel_hi, if (i.is64()) 0x3003 else 0x2003);
            return i.pair(d, e, .tls_gd_pcrel_hi, 0x13);
        },
        .call, .tail => {
            const link: u32 = if (r[1] == .call) 1 else 0;
            var over: u32 = if (r[1] == .call) 1 else 6;
            if (r[1] == .call) {
                // call t0, f
                const save = i.l.i;
                const n = general(i.l.word());
                if (n != null and i.l.peek() == ',') {
                    i.first = false;
                    over = n.?;
                } else i.l.i = save;
            }
            const e = try i.expr();
            if (i.l.peek() == '@') return a.fail("unexpected '@'", .{});
            const back = if (link != 0) over else 0;
            var x: [8]u8 = undefined;
            std.mem.writeInt(u32, x[0..4], 0x17 | (over << 7), .little);
            std.mem.writeInt(u32, x[4..8], 0x67 | (back << 7) | (over << 15), .little);
            try a.bytes(&x);
            return a.fixup(.r_call, 8, e, 0, 0);
        },
    }
}

fn fenceSet(i: *Inst) Error!u32 {
    try i.comma();
    const w = i.l.word();
    if (eql(u8, w, "0")) return 0;
    var v: u32 = 0;
    for (w) |c| v |= switch (c) {
        'i' => 8,
        'o' => 4,
        'r' => 2,
        'w' => 1,
        else => return i.a.fail("unknown kinds of access '{s}'", .{w}),
    };
    if (v == 0) return i.a.fail("the kinds of access are missing", .{});
    return v;
}

/// The shortest sequence of lui, addi and slli in the usual way.
fn load(i: *Inst, d: u32, v: i64) Error!void {
    const low: i64 = @as(i12, @truncate(v));
    const bits = twelve(@truncate(@as(u64, @bitCast(low))), false);
    if (v >= -0x8000_0000 and v <= 0x7fff_ffff) {
        const high: u32 = @truncate(@as(u64, @bitCast((v +% 0x800) >> 12)));
        const h = high & 0xf_ffff;
        if (h != 0) try i.emit(0x37 | (d << 7) | (h << 12));
        if (low != 0 or h == 0) {
            // addiw keeps what lui made in 32 bits.
            const o: u32 = if (h != 0 and i.is64()) 0x1b else 0x13;
            try i.emit(o | (d << 7) | ((if (h != 0) d else 0) << 15) | bits);
        }
        return;
    }
    var rest = (v -% low) >> 12;
    var by: u32 = 12;
    while (rest & 1 == 0) {
        rest >>= 1;
        by += 1;
    }
    // Above bit 63 there is nothing: the upper part needs only a sign that is right.
    const used: u6 = @intCast(by);
    rest = (rest << used) >> used;
    try load(i, d, rest);
    try i.emit(0x1013 | (d << 7) | (d << 15) | (by << 20));
    if (low != 0) try i.emit(0x13 | (d << 7) | (d << 15) | bits);
}

pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    if (eql(u8, w, ".option")) {
        const o = l.word();
        if (eql(u8, o, "pic")) a.rv_pic = true else if (eql(u8, o, "nopic")) a.rv_pic = false else {
            // norelax, norvc: always so here. relax, rvc: allowed, never needed.
            const known = [_][]const u8{ "relax", "norelax", "rvc", "norvc", "push", "pop", "arch" };
            for (known) |k| {
                if (eql(u8, k, o)) break;
            } else return a.unsupported("unknown option '{s}'", .{o});
            _ = l.rest();
        }
    } else if (eql(u8, w, ".attribute")) {
        _ = l.rest();
    } else if (eql(u8, w, ".insn")) {
        try beyond.insn(a, l);
    } else return false;
    if (!l.done()) return a.fail("unexpected '{s}' after {s}", .{ l.rest(), w });
    return true;
}

pub fn nops(b: []u8, compressed: bool) void {
    const step: usize = if (compressed) 2 else 4;
    const lead = b.len % step;
    @memset(b[0..lead], 0);
    var k = lead;
    while (b.len - k >= 4) : (k += 4) @memcpy(b[k..][0..4], &[4]u8{ 0x13, 0, 0, 0 });
    if (b.len - k == 2) @memcpy(b[k..][0..2], &[2]u8{ 1, 0 });
}

pub fn relocation(a: *Asm, kind: Fix, mod: Mod) Error!Asm.Relocation {
    const k: ?u32 = switch (kind) {
        .r_branch => if (mod == .none) 16 else null,
        .r_jal => if (mod == .none) 17 else null,
        .r_short_branch => if (mod == .none) 44 else null,
        .r_short_jump => if (mod == .none) 45 else null,
        .r_call => if (mod == .none or mod == .plt) 19 else null,
        .r_hi20 => switch (mod) {
            .hi => 26,
            .tprel_hi => 29,
            else => null,
        },
        .r_pcrel_hi20 => switch (mod) {
            .got_pcrel_hi => 20,
            .tls_ie_pcrel_hi => 21,
            .tls_gd_pcrel_hi => 22,
            .pcrel_hi => 23,
            else => null,
        },
        .r_lo12i => switch (mod) {
            .pcrel_lo => 24,
            .lo => 27,
            .tprel_lo => 30,
            else => null,
        },
        .r_lo12s => switch (mod) {
            .pcrel_lo => 25,
            .lo => 28,
            .tprel_lo => 31,
            else => null,
        },
        .r_tprel_add => 32,
        else => null,
    };
    const by_symbol = switch (mod) {
        .none, .hi, .lo, .pcrel_hi => false,
        else => true,
    };
    return .{ .kind = k orelse return a.fail("this instruction cannot hold such an address", .{}), .by_symbol = by_symbol };
}

pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    if (mod == .none) switch (kind) {
        .d32 => return 1,
        .d64 => return 2,
        .p32 => return 57,
        else => {},
    };
    if (mod == .plt and kind == .p32) return 59;
    return a.unsupported("there is no relocation for this value", .{});
}

pub fn patch(a: *Asm, f: *const Fixup, b: []u8, x: i64, mod: Mod) Error!void {
    const v: u32 = @truncate(@as(u64, @bitCast(x)));
    if (f.kind == .r_short_branch or f.kind == .r_short_jump) {
        const jump = f.kind == .r_short_jump;
        const far: i64 = if (jump) 2048 else 256;
        if (x < -far or x >= far or x & 1 != 0) return a.fail("the target of this jump is too far away", .{});
        // Where the bits of the distance go, from bit 1.
        const bits: []const u8 = if (jump) &.{ 3, 4, 5, 11, 2, 7, 6, 9, 10, 8, 12 } else &.{ 3, 4, 10, 11, 2, 5, 6, 12 };
        var h = std.mem.readInt(u16, b[0..2], .little);
        for (bits, 1..) |to, k| if ((v >> @as(u5, @intCast(k))) & 1 != 0) {
            h |= @as(u16, 1) << @as(u4, @intCast(to));
        };
        std.mem.writeInt(u16, b[0..2], h, .little);
        return;
    }
    const p = b[0..4];
    var w = std.mem.readInt(u32, p, .little);
    switch (f.kind) {
        .r_branch => {
            if (x < -4096 or x > 4095 or x & 1 != 0) return a.fail("the target of this branch is too far away", .{});
            w |= (((v >> 12) & 1) << 31) | (((v >> 5) & 0x3f) << 25) | (((v >> 1) & 15) << 8) | (((v >> 11) & 1) << 7);
        },
        .r_jal => {
            if (x < -(1 << 20) or x >= (1 << 20) or x & 1 != 0) return a.fail("the target of this jump is too far away", .{});
            w |= (((v >> 20) & 1) << 31) | (((v >> 1) & 0x3ff) << 21) | (((v >> 11) & 1) << 20) | (((v >> 12) & 0xff) << 12);
        },
        .r_call => {
            if (x < -0x8000_0000 or x > 0x7fff_f7ff) return a.fail("the target of this call is too far away", .{});
            w |= (v +% 0x800) & 0xffff_f000;
            const q = b[4..8];
            std.mem.writeInt(u32, q, std.mem.readInt(u32, q, .little) | twelve(v, false), .little);
        },
        .r_hi20 => {
            if (mod != .hi) return a.fail("this instruction cannot hold such a number", .{});
            w |= (v +% 0x800) & 0xffff_f000;
        },
        .r_lo12i, .r_lo12s => {
            if (mod != .lo and (mod != .none or x < -2048 or x > 2047)) return a.fail("{d} does not fit in 12 bits", .{x});
            w |= twelve(v, f.kind == .r_lo12s);
        },
        else => return a.fail("the value cannot be put here", .{}),
    }
    std.mem.writeInt(u32, p, w, .little);
}
