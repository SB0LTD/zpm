//! Instructions of LoongArch, 64 and 32 bits: the base integer and floating-point sets with the usual
//! short names (`la.global`, `li.d`, `move`, `jr`, ...); the vectors are in loongarch_more.sig.
//! Nothing is left for the linker to relax, so distances inside of a section are final.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const beyond = @import("loongarch_more.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Mod = core.Mod;
const eql = std.mem.eql;
const starts = std.mem.startsWith;

/// 0-31 general, 32-63 floating, 64-71 the flags fcc0 to fcc7; the `$` may be missing.
pub fn register(name0: []const u8) ?u32 {
    const name = if (name0.len != 0 and name0[0] == '$') name0[1..] else name0;
    const Alone = struct { []const u8, u32 };
    for ([_]Alone{ .{ "zero", 0 }, .{ "ra", 1 }, .{ "tp", 2 }, .{ "sp", 3 }, .{ "fp", 22 }, .{ "s9", 22 } }) |x| if (eql(u8, name, x[0])) return x[1];
    const Group = struct { []const u8, u32, u32 };
    // The longer names first.
    for ([_]Group{
        .{ "fcc", 8, 64 }, .{ "fa", 8, 32 }, .{ "ft", 16, 40 }, .{ "fs", 8, 56 }, .{ "f", 32, 32 },
        .{ "r", 32, 0 },   .{ "a", 8, 4 },   .{ "t", 9, 12 },   .{ "s", 9, 23 },
    }) |x| {
        if (!starts(u8, name, x[0])) continue;
        const digits = name[x[0].len..];
        if (digits.len == 0 or digits.len > 2 or (digits.len == 2 and digits[0] == '0')) continue;
        for (digits) |c| {
            if (c < '0' or c > '9') break;
        } else {
            const n = std.fmt.parseInt(u32, digits, 10) catch return null;
            return if (n < x[1]) x[2] + n else null;
        }
    }
    return null;
}
/// Only with its `$`, so that a symbol may have the same name.
fn named(w: []const u8) ?u32 {
    return if (w.len > 1 and w[0] == '$') register(w) else null;
}
pub fn dwarf(w: []const u8) ?u32 {
    // The registers for floats are the lower parts of those for vectors.
    const plain = if (w.len != 0 and w[0] == '$') w[1..] else w;
    if (beyond.number(plain, false) orelse beyond.number(plain, true)) |n| return 32 + n;
    const n = register(w) orelse return null;
    return if (n < 64) n else null;
}

const mods = std.StaticStringMap(Mod).initComptime(.{
    .{ "pc_hi20", .la_pc_hi },
    .{ "pc_lo12", .la_pc_lo },
    .{ "got_pc_hi20", .la_got_hi },
    .{ "got_pc_lo12", .la_got_lo },
    .{ "pc64_lo20", .la_pc64_lo },
    .{ "pc64_hi12", .la_pc64_hi },
    .{ "got64_pc_lo20", .la_got64_lo },
    .{ "got64_pc_hi12", .la_got64_hi },
    .{ "ie_pc_hi20", .la_ie_hi },
    .{ "ie_pc_lo12", .la_ie_lo },
    .{ "le_hi20", .la_le_hi },
    .{ "le_lo12", .la_le_lo },
    .{ "gd_pc_hi20", .la_gd_hi },
    .{ "ld_pc_hi20", .la_ld_hi },
    .{ "abs_hi20", .la_abs_hi },
    .{ "abs_lo12", .la_abs_lo },
    .{ "plt", .none },
    .{ "b16", .none },
    .{ "b21", .none },
    .{ "b26", .none },
});

/// g: general, f: floating, c: flag; d, j, k, a: where it goes. Then what else there is.
const F = enum {
    /// gd, gj, gk
    ggg,
    fff,
    /// d, j, k, a
    ffff,
    /// d, j
    gg,
    ff,
    fg,
    gf,
    /// a flag and a general or floating register
    cg,
    gc,
    cf,
    fc,
    /// gd, gk, gj: the address comes last, and may have a 0 behind it
    atomic,
    /// fd, fj, fk, flag
    choose,
    /// gd, gj, 12 bits with or without a sign, 14 bits and two zeros, 16 bits
    i12,
    u12,
    i14,
    i16,
    /// fd, gj, 12 bits
    f12,
    /// gd, gj, gk / fd, gj, gk
    fgg,
    u5,
    u6,
    /// gd, gj, gk, a number: `.x` bits, its start is the row's last number
    shift_add,
    pick2,
    pick3,
    /// gd, gj, msb, lsb
    bits5,
    bits6,
    /// gd, 20 bits
    u20,
    /// 15 bits
    code,
    /// jumps
    j16,
    j16_swap,
    j16_zero,
    j16_zero_swap,
    j21,
    j21_flag,
    j26,
    jirl,
    jr,
    fixed,
    csr,
    csr_from,
    to_fcsr,
    from_fcsr,
    /// a number, gj, 12 bits
    hint,
    li_w,
    li_d,
    la_pc,
    la_got,
    la_le,
    la_ie,
    la_gd,
    la_ld,
    la_abs,
    call36,
    tail36,
    call30,
    tail30,
};
const Row = struct { []const u8, F, u32 };

const rows = [_]Row{
    .{ "add.w", .ggg, 0x00100000 },        .{ "add.d", .ggg, 0x00108000 },        .{ "sub.w", .ggg, 0x00110000 },
    .{ "sub.d", .ggg, 0x00118000 },        .{ "slt", .ggg, 0x00120000 },          .{ "sltu", .ggg, 0x00128000 },
    .{ "maskeqz", .ggg, 0x00130000 },      .{ "masknez", .ggg, 0x00138000 },      .{ "nor", .ggg, 0x00140000 },
    .{ "and", .ggg, 0x00148000 },          .{ "or", .ggg, 0x00150000 },           .{ "xor", .ggg, 0x00158000 },
    .{ "orn", .ggg, 0x00160000 },          .{ "andn", .ggg, 0x00168000 },         .{ "sll.w", .ggg, 0x00170000 },
    .{ "srl.w", .ggg, 0x00178000 },        .{ "sra.w", .ggg, 0x00180000 },        .{ "sll.d", .ggg, 0x00188000 },
    .{ "srl.d", .ggg, 0x00190000 },        .{ "sra.d", .ggg, 0x00198000 },        .{ "rotr.w", .ggg, 0x001b0000 },
    .{ "rotr.d", .ggg, 0x001b8000 },       .{ "mul.w", .ggg, 0x001c0000 },        .{ "mulh.w", .ggg, 0x001c8000 },
    .{ "mulh.wu", .ggg, 0x001d0000 },      .{ "mul.d", .ggg, 0x001d8000 },        .{ "mulh.d", .ggg, 0x001e0000 },
    .{ "mulh.du", .ggg, 0x001e8000 },      .{ "mulw.d.w", .ggg, 0x001f0000 },     .{ "mulw.d.wu", .ggg, 0x001f8000 },
    .{ "div.w", .ggg, 0x00200000 },        .{ "mod.w", .ggg, 0x00208000 },        .{ "div.wu", .ggg, 0x00210000 },
    .{ "mod.wu", .ggg, 0x00218000 },       .{ "div.d", .ggg, 0x00220000 },        .{ "mod.d", .ggg, 0x00228000 },
    .{ "div.du", .ggg, 0x00230000 },       .{ "mod.du", .ggg, 0x00238000 },       .{ "alsl.w", .shift_add, 0x00040000 },
    .{ "alsl.wu", .shift_add, 0x00060000 }, .{ "alsl.d", .shift_add, 0x002c0000 }, .{ "bytepick.w", .pick2, 0x00080000 },
    .{ "bytepick.d", .pick3, 0x000c0000 }, .{ "clo.w", .gg, 0x00001000 },         .{ "clz.w", .gg, 0x00001400 },
    .{ "cto.w", .gg, 0x00001800 },         .{ "ctz.w", .gg, 0x00001c00 },         .{ "clo.d", .gg, 0x00002000 },
    .{ "clz.d", .gg, 0x00002400 },         .{ "cto.d", .gg, 0x00002800 },         .{ "ctz.d", .gg, 0x00002c00 },
    .{ "revb.2h", .gg, 0x00003000 },       .{ "revb.4h", .gg, 0x00003400 },       .{ "revb.2w", .gg, 0x00003800 },
    .{ "revb.d", .gg, 0x00003c00 },        .{ "revh.2w", .gg, 0x00004000 },       .{ "revh.d", .gg, 0x00004400 },
    .{ "bitrev.4b", .gg, 0x00004800 },     .{ "bitrev.8b", .gg, 0x00004c00 },     .{ "bitrev.w", .gg, 0x00005000 },
    .{ "bitrev.d", .gg, 0x00005400 },      .{ "ext.w.h", .gg, 0x00005800 },       .{ "ext.w.b", .gg, 0x00005c00 },
    .{ "rdtimel.w", .gg, 0x00006000 },     .{ "rdtimeh.w", .gg, 0x00006400 },     .{ "rdtime.d", .gg, 0x00006800 },
    .{ "cpucfg", .gg, 0x00006c00 },        .{ "move", .gg, 0x00150000 },          .{ "addi.w", .i12, 0x02800000 },
    .{ "addi.d", .i12, 0x02c00000 },       .{ "slti", .i12, 0x02000000 },         .{ "sltui", .i12, 0x02400000 },
    .{ "lu52i.d", .i12, 0x03000000 },      .{ "andi", .u12, 0x03400000 },         .{ "ori", .u12, 0x03800000 },
    .{ "xori", .u12, 0x03c00000 },         .{ "slli.w", .u5, 0x00408000 },        .{ "srli.w", .u5, 0x00448000 },
    .{ "srai.w", .u5, 0x00488000 },        .{ "rotri.w", .u5, 0x004c8000 },       .{ "slli.d", .u6, 0x00410000 },
    .{ "srli.d", .u6, 0x00450000 },        .{ "srai.d", .u6, 0x00490000 },        .{ "rotri.d", .u6, 0x004d0000 },
    .{ "bstrins.w", .bits5, 0x00600000 },  .{ "bstrpick.w", .bits5, 0x00608000 }, .{ "bstrins.d", .bits6, 0x00800000 },
    .{ "bstrpick.d", .bits6, 0x00c00000 }, .{ "addu16i.d", .i16, 0x10000000 },    .{ "lu12i.w", .u20, 0x14000000 },
    .{ "lu32i.d", .u20, 0x16000000 },      .{ "pcaddi", .u20, 0x18000000 },       .{ "pcalau12i", .u20, 0x1a000000 },
    .{ "pcaddu12i", .u20, 0x1c000000 },    .{ "pcaddu18i", .u20, 0x1e000000 },    .{ "ld.b", .i12, 0x28000000 },
    .{ "ld.h", .i12, 0x28400000 },         .{ "ld.w", .i12, 0x28800000 },         .{ "ld.d", .i12, 0x28c00000 },
    .{ "st.b", .i12, 0x29000000 },         .{ "st.h", .i12, 0x29400000 },         .{ "st.w", .i12, 0x29800000 },
    .{ "st.d", .i12, 0x29c00000 },         .{ "ld.bu", .i12, 0x2a000000 },        .{ "ld.hu", .i12, 0x2a400000 },
    .{ "ld.wu", .i12, 0x2a800000 },        .{ "ldx.b", .ggg, 0x38000000 },        .{ "ldx.h", .ggg, 0x38040000 },
    .{ "ldx.w", .ggg, 0x38080000 },        .{ "ldx.d", .ggg, 0x380c0000 },        .{ "stx.b", .ggg, 0x38100000 },
    .{ "stx.h", .ggg, 0x38140000 },        .{ "stx.w", .ggg, 0x38180000 },        .{ "stx.d", .ggg, 0x381c0000 },
    .{ "ldx.bu", .ggg, 0x38200000 },       .{ "ldx.hu", .ggg, 0x38240000 },       .{ "ldx.wu", .ggg, 0x38280000 },
    .{ "ll.w", .i14, 0x20000000 },         .{ "sc.w", .i14, 0x21000000 },         .{ "ll.d", .i14, 0x22000000 },
    .{ "sc.d", .i14, 0x23000000 },         .{ "ldptr.w", .i14, 0x24000000 },      .{ "stptr.w", .i14, 0x25000000 },
    .{ "ldptr.d", .i14, 0x26000000 },      .{ "stptr.d", .i14, 0x27000000 },      .{ "preld", .hint, 0x2ac00000 },
    .{ "amcas.w", .atomic, 0x38590000 },   .{ "amcas.d", .atomic, 0x38598000 },   .{ "amcas_db.w", .atomic, 0x385b0000 },
    .{ "amcas_db.d", .atomic, 0x385b8000 }, .{ "amswap.w", .atomic, 0x38600000 }, .{ "amswap.d", .atomic, 0x38608000 },
    .{ "amadd.w", .atomic, 0x38610000 },   .{ "amadd.d", .atomic, 0x38618000 },   .{ "amand.w", .atomic, 0x38620000 },
    .{ "amand.d", .atomic, 0x38628000 },   .{ "amor.w", .atomic, 0x38630000 },    .{ "amor.d", .atomic, 0x38638000 },
    .{ "amxor.w", .atomic, 0x38640000 },   .{ "amxor.d", .atomic, 0x38648000 },   .{ "ammax.w", .atomic, 0x38650000 },
    .{ "ammax.d", .atomic, 0x38658000 },   .{ "ammin.w", .atomic, 0x38660000 },   .{ "ammin.d", .atomic, 0x38668000 },
    .{ "ammax.wu", .atomic, 0x38670000 },  .{ "ammax.du", .atomic, 0x38678000 },  .{ "ammin.wu", .atomic, 0x38680000 },
    .{ "ammin.du", .atomic, 0x38688000 },  .{ "amswap_db.w", .atomic, 0x38690000 }, .{ "amswap_db.d", .atomic, 0x38698000 },
    .{ "amadd_db.w", .atomic, 0x386a0000 }, .{ "amadd_db.d", .atomic, 0x386a8000 }, .{ "amand_db.w", .atomic, 0x386b0000 },
    .{ "amand_db.d", .atomic, 0x386b8000 }, .{ "amor_db.w", .atomic, 0x386c0000 }, .{ "amor_db.d", .atomic, 0x386c8000 },
    .{ "amxor_db.w", .atomic, 0x386d0000 }, .{ "amxor_db.d", .atomic, 0x386d8000 }, .{ "ammax_db.w", .atomic, 0x386e0000 },
    .{ "ammax_db.d", .atomic, 0x386e8000 }, .{ "ammin_db.w", .atomic, 0x386f0000 }, .{ "ammin_db.d", .atomic, 0x386f8000 },
    .{ "ammax_db.wu", .atomic, 0x38700000 }, .{ "ammax_db.du", .atomic, 0x38708000 }, .{ "ammin_db.wu", .atomic, 0x38710000 },
    .{ "ammin_db.du", .atomic, 0x38718000 }, .{ "dbar", .code, 0x38720000 },      .{ "ibar", .code, 0x38728000 },
    .{ "break", .code, 0x002a0000 },       .{ "syscall", .code, 0x002b0000 },     .{ "idle", .code, 0x06488000 },
    .{ "ertn", .fixed, 0x06483800 },       .{ "nop", .fixed, 0x03400000 },        .{ "ret", .fixed, 0x4c000020 },
    .{ "csrrd", .csr, 0x04000000 },        .{ "csrwr", .csr, 0x04000020 },        .{ "csrxchg", .csr_from, 0x04000000 },
    .{ "beq", .j16, 0x58000000 },          .{ "bne", .j16, 0x5c000000 },          .{ "blt", .j16, 0x60000000 },
    .{ "bge", .j16, 0x64000000 },          .{ "bltu", .j16, 0x68000000 },         .{ "bgeu", .j16, 0x6c000000 },
    .{ "bgt", .j16_swap, 0x60000000 },     .{ "ble", .j16_swap, 0x64000000 },     .{ "bgtu", .j16_swap, 0x68000000 },
    .{ "bleu", .j16_swap, 0x6c000000 },    .{ "bltz", .j16_zero, 0x60000000 },    .{ "bgez", .j16_zero, 0x64000000 },
    .{ "bgtz", .j16_zero_swap, 0x60000000 }, .{ "blez", .j16_zero_swap, 0x64000000 }, .{ "beqz", .j21, 0x40000000 },
    .{ "bnez", .j21, 0x44000000 },         .{ "bceqz", .j21_flag, 0x48000000 },   .{ "bcnez", .j21_flag, 0x48000100 },
    .{ "b", .j26, 0x50000000 },            .{ "bl", .j26, 0x54000000 },           .{ "jirl", .jirl, 0x4c000000 },
    .{ "jr", .jr, 0x4c000000 },            .{ "fmadd.s", .ffff, 0x08100000 },     .{ "fmadd.d", .ffff, 0x08200000 },
    .{ "fmsub.s", .ffff, 0x08500000 },     .{ "fmsub.d", .ffff, 0x08600000 },     .{ "fnmadd.s", .ffff, 0x08900000 },
    .{ "fnmadd.d", .ffff, 0x08a00000 },    .{ "fnmsub.s", .ffff, 0x08d00000 },    .{ "fnmsub.d", .ffff, 0x08e00000 },
    .{ "fadd.s", .fff, 0x01008000 },       .{ "fadd.d", .fff, 0x01010000 },       .{ "fsub.s", .fff, 0x01028000 },
    .{ "fsub.d", .fff, 0x01030000 },       .{ "fmul.s", .fff, 0x01048000 },       .{ "fmul.d", .fff, 0x01050000 },
    .{ "fdiv.s", .fff, 0x01068000 },       .{ "fdiv.d", .fff, 0x01070000 },       .{ "fmax.s", .fff, 0x01088000 },
    .{ "fmax.d", .fff, 0x01090000 },       .{ "fmin.s", .fff, 0x010a8000 },       .{ "fmin.d", .fff, 0x010b0000 },
    .{ "fscaleb.s", .fff, 0x01108000 },    .{ "fscaleb.d", .fff, 0x01110000 },    .{ "fcopysign.s", .fff, 0x01128000 },
    .{ "fcopysign.d", .fff, 0x01130000 },  .{ "fabs.s", .ff, 0x01140400 },        .{ "fabs.d", .ff, 0x01140800 },
    .{ "fneg.s", .ff, 0x01141400 },        .{ "fneg.d", .ff, 0x01141800 },        .{ "flogb.s", .ff, 0x01142400 },
    .{ "flogb.d", .ff, 0x01142800 },       .{ "fclass.s", .ff, 0x01143400 },      .{ "fclass.d", .ff, 0x01143800 },
    .{ "fsqrt.s", .ff, 0x01144400 },       .{ "fsqrt.d", .ff, 0x01144800 },       .{ "frecip.s", .ff, 0x01145400 },
    .{ "frecip.d", .ff, 0x01145800 },      .{ "frsqrt.s", .ff, 0x01146400 },      .{ "frsqrt.d", .ff, 0x01146800 },
    .{ "fmov.s", .ff, 0x01149400 },        .{ "fmov.d", .ff, 0x01149800 },        .{ "movgr2fr.w", .fg, 0x0114a400 },
    .{ "movgr2fr.d", .fg, 0x0114a800 },    .{ "movgr2frh.w", .fg, 0x0114ac00 },   .{ "movfr2gr.s", .gf, 0x0114b400 },
    .{ "movfr2gr.d", .gf, 0x0114b800 },    .{ "movfrh2gr.s", .gf, 0x0114bc00 },   .{ "movgr2fcsr", .to_fcsr, 0x0114c000 },
    .{ "movfcsr2gr", .from_fcsr, 0x0114c800 }, .{ "movfr2cf", .cf, 0x0114d000 },  .{ "movcf2fr", .fc, 0x0114d400 },
    .{ "movgr2cf", .cg, 0x0114d800 },      .{ "movcf2gr", .gc, 0x0114dc00 },      .{ "fcvt.s.d", .ff, 0x01191800 },
    .{ "fcvt.d.s", .ff, 0x01192400 },      .{ "ftintrm.w.s", .ff, 0x011a0400 },   .{ "ftintrm.w.d", .ff, 0x011a0800 },
    .{ "ftintrm.l.s", .ff, 0x011a2400 },   .{ "ftintrm.l.d", .ff, 0x011a2800 },   .{ "ftintrp.w.s", .ff, 0x011a4400 },
    .{ "ftintrp.w.d", .ff, 0x011a4800 },   .{ "ftintrp.l.s", .ff, 0x011a6400 },   .{ "ftintrp.l.d", .ff, 0x011a6800 },
    .{ "ftintrz.w.s", .ff, 0x011a8400 },   .{ "ftintrz.w.d", .ff, 0x011a8800 },   .{ "ftintrz.l.s", .ff, 0x011aa400 },
    .{ "ftintrz.l.d", .ff, 0x011aa800 },   .{ "ftintrne.w.s", .ff, 0x011ac400 },  .{ "ftintrne.w.d", .ff, 0x011ac800 },
    .{ "ftintrne.l.s", .ff, 0x011ae400 },  .{ "ftintrne.l.d", .ff, 0x011ae800 },  .{ "ftint.w.s", .ff, 0x011b0400 },
    .{ "ftint.w.d", .ff, 0x011b0800 },     .{ "ftint.l.s", .ff, 0x011b2400 },     .{ "ftint.l.d", .ff, 0x011b2800 },
    .{ "ffint.s.w", .ff, 0x011d1000 },     .{ "ffint.s.l", .ff, 0x011d1800 },     .{ "ffint.d.w", .ff, 0x011d2000 },
    .{ "ffint.d.l", .ff, 0x011d2800 },     .{ "frint.s", .ff, 0x011e4400 },       .{ "frint.d", .ff, 0x011e4800 },
    .{ "fsel", .choose, 0x0d000000 },      .{ "fld.s", .f12, 0x2b000000 },        .{ "fst.s", .f12, 0x2b400000 },
    .{ "fld.d", .f12, 0x2b800000 },        .{ "fst.d", .f12, 0x2bc00000 },        .{ "fldx.s", .fgg, 0x38300000 },
    .{ "fldx.d", .fgg, 0x38340000 },       .{ "fstx.s", .fgg, 0x38380000 },       .{ "fstx.d", .fgg, 0x383c0000 },
    .{ "li.w", .li_w, 0 },                 .{ "li.d", .li_d, 0 },                 .{ "la", .la_got, 0 },
    .{ "la.global", .la_got, 0 },          .{ "la.got", .la_got, 0 },             .{ "la.local", .la_pc, 0 },
    .{ "la.pcrel", .la_pc, 0 },            .{ "la.abs", .la_abs, 0 },             .{ "la.tls.le", .la_le, 0 },
    .{ "la.tls.ie", .la_ie, 0 },           .{ "la.tls.gd", .la_gd, 0 },           .{ "la.tls.ld", .la_ld, 0 },
    .{ "call36", .call36, 0 },             .{ "tail36", .tail36, 0 },             .{ "call30", .call30, 0 },
    .{ "tail30", .tail30, 0 },
};
const conditions = [_]struct { []const u8, u32 }{
    .{ "caf", 0 },  .{ "saf", 1 },  .{ "clt", 2 },  .{ "slt", 3 },   .{ "ceq", 4 },   .{ "seq", 5 },   .{ "cle", 6 },   .{ "sle", 7 },
    .{ "cun", 8 },  .{ "sun", 9 },  .{ "cult", 10 }, .{ "sult", 11 }, .{ "cueq", 12 }, .{ "sueq", 13 }, .{ "cule", 14 }, .{ "sule", 15 },
    .{ "cne", 16 }, .{ "sne", 17 }, .{ "cor", 20 }, .{ "sor", 21 },  .{ "cune", 24 }, .{ "sune", 25 },
};

const Bank = enum { general, float, flag };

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
    pub fn reg(i: *Inst, bank: Bank) Error!u32 {
        try i.comma();
        const w = i.l.word();
        const n = named(w) orelse return i.a.fail("not a register: '{s}'", .{w});
        const is: Bank = if (n < 32) .general else if (n < 64) .float else .flag;
        if (is != bank) return i.a.fail("a register of the wrong kind: '{s}'", .{w});
        return n & 31;
    }
    pub fn g(i: *Inst) Error!u32 {
        return i.reg(.general);
    }
    pub fn f(i: *Inst) Error!u32 {
        return i.reg(.float);
    }
    fn fcsr(i: *Inst) Error!u32 {
        try i.comma();
        const w = i.l.word();
        for ([_][]const u8{ "$fcsr0", "$fcsr1", "$fcsr2", "$fcsr3" }, 0..) |x, n| if (eql(u8, w, x)) return @intCast(n);
        const n = named(w) orelse 99;
        return if (n < 4) n else i.a.fail("not a control register: '{s}'", .{w});
    }
    pub fn number(i: *Inst, min: i64, max: i64) Error!u32 {
        try i.comma();
        const v = try i.a.absolute(i.l);
        if (v < min or v > max) return i.a.fail("{d} is not between {d} and {d}", .{ v, min, max });
        return @truncate(@as(u64, @bitCast(v)));
    }
    /// `%pc_lo12(symbol)` or an expression.
    pub fn expr(i: *Inst) Error!u32 {
        try i.comma();
        const a = i.a;
        const l = i.l;
        if (!l.eat('%')) return a.expr(l);
        const w = l.word();
        const m = mods.get(w) orelse return a.unsupported("unknown operator '%{s}'", .{w});
        if (!l.eat('(')) return a.fail("missing '(' after %{s}", .{w});
        const e = try a.expr(l);
        if (!l.eat(')')) return a.fail("missing ')' after %{s}", .{w});
        return if (m == .none) e else a.node(.{ .op = .wrap, .a = e, .mod = m });
    }
    pub fn put(i: *Inst, w: u32) Error!void {
        try i.a.word32(w);
    }
    /// Twelve bits from bit 10 on.
    pub fn low(i: *Inst, w: u32, e: u32, signed: bool) Error!void {
        const v = try i.a.eval(e);
        if (v.isConst()) {
            const min: i64 = if (signed) -2048 else 0;
            const max: i64 = if (signed) 2047 else 4095;
            if (v.off < min or v.off > max) return i.a.fail("{d} is not between {d} and {d}", .{ v.off, min, max });
            return i.put(w | field(v.off, 12, 10));
        }
        try i.put(w);
        try i.a.fixup(.l_lo12, 4, e, 0, 0);
    }
    /// An address by two instructions. LA32R has none that gives a page: it takes the lowest bits
    /// of the sum away itself.
    fn pair(i: *Inst, d: u32, e: u32, high: u32, hi: Mod, second: u32, lo: Mod) Error!void {
        const a = i.a;
        const v = try a.eval(e);
        if (v.mod != .none or v.minus != types.none or v.plus == types.none) return a.fail("the address of a symbol is needed", .{});
        const steps = high == page and a.target.la32r;
        try i.put((if (steps) @as(u32, 0x1c00_0000) else high) | d);
        try a.fixup(.l_hi20, 4, try a.node(.{ .op = .wrap, .a = e, .mod = hi }), 0, 0);
        // srli.w and slli.w by 12
        if (steps) for ([_]u32{ 0x0044_8000, 0x0040_8000 }) |w| try i.put(w | d | (d << 5) | (12 << 10));
        try i.put(second | d | (d << 5));
        try a.fixup(.l_lo12, 4, try a.node(.{ .op = .wrap, .a = e, .mod = lo }), 0, 0);
    }
    /// An address or its place in the GOT, however far away: the upper half is made in `t`.
    fn wideAddress(i: *Inst, d: u32, t: u32, got: bool) Error!void {
        const a = i.a;
        const e = try i.expr();
        const v = try a.eval(e);
        if (v.mod != .none or v.minus != types.none or v.plus == types.none) return a.fail("the address of a symbol is needed", .{});
        const Step = struct { u32, Fix, Mod };
        const steps = [4]Step{
            // pcalau12i d; addi.d t, $zero; lu32i.d t; lu52i.d t, t
            .{ 0x1a00_0000 | d, .l_hi20, if (got) .la_got_hi else .la_pc_hi },
            .{ 0x02c0_0000 | t, .l_lo12, if (got) .la_got_lo else .la_pc_lo },
            .{ 0x1600_0000 | t, .l_hi20, if (got) .la_got64_lo else .la_pc64_lo },
            .{ 0x0300_0000 | t | (t << 5), .l_lo12, if (got) .la_got64_hi else .la_pc64_hi },
        };
        for (steps) |s| {
            try i.put(s[0]);
            try a.fixup(s[1], 4, try a.node(.{ .op = .wrap, .a = e, .mod = s[2] }), 0, 0);
        }
        // ldx.d or add.d d, d, t
        return i.put((if (got) @as(u32, 0x380c_0000) else 0x0010_8000) | d | (d << 5) | (t << 10));
    }
    fn jump(i: *Inst, w: u32, kind: Fix) Error!void {
        const e = try i.expr();
        const v = try i.a.eval(e);
        if (v.isConst()) {
            // A plain number is a distance.
            return i.put(try distance(i.a, w, kind, v.off));
        }
        try i.put(w);
        return i.a.fixup(kind, 4, e, 0, 0);
    }
    fn far(i: *Inst, link: u32, by: u32) Error!void {
        const e = try i.expr();
        var x: [8]u8 = undefined;
        std.mem.writeInt(u32, x[0..4], 0x1e00_0000 | by, .little);
        std.mem.writeInt(u32, x[4..8], 0x4c00_0000 | link | (by << 5), .little);
        try i.a.bytes(&x);
        return i.a.fixup(.l_call36, 8, e, 0, 0);
    }
    fn load(i: *Inst, d: u32, v: i64, wide: bool) Error!void {
        const low12: u32 = @as(u12, @truncate(@as(u64, @bitCast(v))));
        const mid: i20 = @truncate(v >> 12);
        if (v >= -2048 and v <= 2047) {
            // addi.w
            return i.put(0x0280_0000 | d | (low12 << 10));
        }
        if (v >= 0 and v <= 4095) return i.put(0x0380_0000 | d | (low12 << 10));
        const small = v == @as(i32, @truncate(v));
        var from: u32 = 0;
        if (mid != 0 or small) {
            try i.put(0x1400_0000 | d | (@as(u32, @as(u20, @bitCast(mid))) << 5));
            from = d;
        }
        if (low12 != 0 or from == 0) try i.put(0x0380_0000 | d | (from << 5) | (low12 << 10));
        if (small or !wide) return;
        const third: i20 = @truncate(v >> 32);
        // The sign of the lower half fills the rest until then.
        if (third != @as(i20, @truncate(@as(i64, @as(i32, @truncate(v))) >> 32))) try i.put(0x1600_0000 | d | (@as(u32, @as(u20, @bitCast(third))) << 5));
        const top: i12 = @truncate(v >> 52);
        if (top != @as(i12, @truncate(@as(i64, third) >> 20))) try i.put(0x0300_0000 | d | (d << 5) | (@as(u32, @as(u12, @bitCast(top))) << 10));
    }
};
/// The lowest `n` bits of `v`, from bit `at` on.
fn field(v: i64, n: u5, at: u5) u32 {
    const x: u32 = @truncate(@as(u64, @bitCast(v)));
    return (x & ((@as(u32, 1) << n) - 1)) << at;
}

pub fn instruction(a: *Asm, w: []const u8, l: *Lex) Error!void {
    var i: Inst = .{ .a = a, .l = l };
    if (a.arch() == .loongarch32) {
        if (w.len != 0 and onlyWide(w)) return a.fail("'{s}' needs a 64-bit processor", .{w});
        if (a.target.la32r and notReduced(w)) return a.fail("'{s}' needs the feature 32s", .{w});
    } else if (eql(u8, w, "call30") or eql(u8, w, "tail30")) return a.fail("'{s}' is for processors of 32 bits", .{w});
    if (starts(u8, w, "fcmp.")) {
        const end = std.mem.lastIndexOfScalar(u8, w, '.').?;
        const double = eql(u8, w[end..], ".d");
        if (end > 5 and (double or eql(u8, w[end..], ".s"))) for (conditions) |c| if (eql(u8, c[0], w[5..end])) {
            const d = try i.reg(.flag);
            const j = try i.f();
            return i.put(@as(u32, if (double) 0x0c20_0000 else 0x0c10_0000) | (c[1] << 15) | d | (j << 5) | (try i.f() << 10));
        };
        return a.unsupported("unknown instruction '{s}'", .{w});
    }
    const r = for (&rows) |*r| {
        if (eql(u8, r[0], w)) break r;
    } else null;
    if (r) |known| {
        try one(&i, known);
    } else if (beyond.find(w)) |more| {
        try beyond.instruction(&i, more);
    } else return a.unsupported("unknown instruction '{s}'", .{w});
    if (!l.done()) return a.fail("unexpected '{s}' after the operands", .{l.rest()});
}

/// pcalau12i
const page = 0x1a00_0000;

/// What a processor of 32 bits has not.
fn onlyWide(w: []const u8) bool {
    for ([_][]const u8{ "div.wu", "mod.wu", "mulh.wu" }) |x| if (eql(u8, w, x)) return false;
    for ([_][]const u8{ "am", "ldx.", "stx.", "ldptr.", "stptr.", "bytepick.", "mulw.", "alsl.wu", "revb.4h", "revb.2w", "revh.", "bitrev.8b", "rdtime.", "pcaddu18i", "call36", "tail36", "addu16i.", "crc" }) |x| if (starts(u8, w, x)) return true;
    // Registers for floats have 64 bits all the same.
    if (w[0] == 'f') return false;
    return std.mem.endsWith(u8, w, ".d") or std.mem.endsWith(u8, w, ".du") or std.mem.endsWith(u8, w, ".wu");
}
/// What needs the feature 32s.
fn notReduced(w: []const u8) bool {
    for ([_][]const u8{ "pcalau12i", "rotr", "bstr", "maskeqz", "masknez", "orn", "andn", "alsl.", "cl", "ct", "rev", "bitrev", "ext.", "beqz", "bnez", "movgr2cf", "movcf2gr", "cpucfg" }) |x| if (starts(u8, w, x)) return true;
    return false;
}

fn one(i: *Inst, r: *const Row) Error!void {
    const a = i.a;
    const b = r[2];
    switch (r[1]) {
        .ggg => {
            const d = try i.g();
            const j = try i.g();
            return i.put(b | d | (j << 5) | (try i.g() << 10));
        },
        .fff => {
            const d = try i.f();
            const j = try i.f();
            return i.put(b | d | (j << 5) | (try i.f() << 10));
        },
        .fgg => {
            const d = try i.f();
            const j = try i.g();
            return i.put(b | d | (j << 5) | (try i.g() << 10));
        },
        .ffff => {
            const d = try i.f();
            const j = try i.f();
            const k = try i.f();
            return i.put(b | d | (j << 5) | (k << 10) | (try i.f() << 15));
        },
        .gg, .ff, .fg, .gf, .cg, .gc, .cf, .fc => {
            const d = try i.reg(switch (r[1]) {
                .gg, .gf, .gc => .general,
                .ff, .fg, .fc => .float,
                else => .flag,
            });
            const j = try i.reg(switch (r[1]) {
                .gg, .fg, .cg => .general,
                .ff, .gf, .cf => .float,
                else => .flag,
            });
            return i.put(b | d | (j << 5));
        },
        .atomic => {
            const d = try i.g();
            const k = try i.g();
            const j = try i.g();
            // The address of a memory operand has a 0 behind it.
            if (i.l.peek() == ',') _ = try i.number(0, 0);
            return i.put(b | d | (j << 5) | (k << 10));
        },
        .choose => {
            const d = try i.f();
            const j = try i.f();
            const k = try i.f();
            return i.put(b | d | (j << 5) | (k << 10) | (try i.reg(.flag) << 15));
        },
        .i12, .u12, .f12 => {
            const d = try i.reg(if (r[1] == .f12) .float else .general);
            const j = try i.g();
            return i.low(b | d | (j << 5), try i.expr(), r[1] != .u12);
        },
        .i14 => {
            const d = try i.g();
            const j = try i.g();
            const n = try i.number(-32768, 32764);
            if (n & 3 != 0) return a.fail("the offset must be a multiple of 4", .{});
            return i.put(b | d | (j << 5) | (((n >> 2) & 0x3fff) << 10));
        },
        .i16 => {
            const d = try i.g();
            const j = try i.g();
            return i.put(b | d | (j << 5) | ((try i.number(-32768, 32767) & 0xffff) << 10));
        },
        .u5, .u6 => {
            const d = try i.g();
            const j = try i.g();
            return i.put(b | d | (j << 5) | (try i.number(0, if (r[1] == .u5) 31 else 63) << 10));
        },
        .shift_add, .pick2, .pick3 => {
            const d = try i.g();
            const j = try i.g();
            const k = try i.g();
            const n = switch (r[1]) {
                .shift_add => try i.number(1, 4) - 1,
                .pick2 => try i.number(0, 3),
                else => try i.number(0, 7),
            };
            return i.put(b | d | (j << 5) | (k << 10) | (n << 15));
        },
        .bits5, .bits6 => {
            const d = try i.g();
            const j = try i.g();
            const max: i64 = if (r[1] == .bits5) 31 else 63;
            const msb = try i.number(0, max);
            const lsb = try i.number(0, max);
            if (msb < lsb) return a.fail("the last bit is below the first", .{});
            return i.put(b | d | (j << 5) | (lsb << 10) | (msb << 16));
        },
        .u20 => {
            const d = try i.g();
            const e = try i.expr();
            const v = try a.eval(e);
            if (v.isConst()) {
                if (v.off < -0x8_0000 or v.off > 0xf_ffff) return a.fail("{d} does not fit in 20 bits", .{v.off});
                return i.put(b | d | field(v.off, 20, 5));
            }
            try i.put(b | d);
            return a.fixup(.l_hi20, 4, e, 0, 0);
        },
        .code => return i.put(b | try i.number(0, 32767)),
        .fixed => return i.put(b),
        .j16, .j16_swap => {
            const x = try i.g();
            const y = try i.g();
            const swap = r[1] == .j16_swap;
            const j = if (swap) y else x;
            const d = if (swap) x else y;
            return i.jump(b | d | (j << 5), .l_b16);
        },
        .j16_zero => return i.jump(b | (try i.g() << 5), .l_b16),
        .j16_zero_swap => return i.jump(b | try i.g(), .l_b16),
        .j21 => return i.jump(b | (try i.g() << 5), .l_b21),
        .j21_flag => return i.jump(b | (try i.reg(.flag) << 5), .l_b21),
        .j26 => return i.jump(b, .l_b26),
        .jirl => {
            const d = try i.g();
            const j = try i.g();
            const n = try i.number(-131072, 131068);
            if (n & 3 != 0) return a.fail("the offset must be a multiple of 4", .{});
            return i.put(b | d | (j << 5) | (((n >> 2) & 0xffff) << 10));
        },
        .jr => return i.put(b | (try i.g() << 5)),
        .csr => {
            const d = try i.g();
            return i.put(b | d | (try i.number(0, 16383) << 10));
        },
        .csr_from => {
            const d = try i.g();
            const j = try i.g();
            return i.put(b | d | (j << 5) | (try i.number(0, 16383) << 10));
        },
        .to_fcsr => {
            const d = try i.fcsr();
            return i.put(b | d | (try i.g() << 5));
        },
        .from_fcsr => {
            const d = try i.g();
            return i.put(b | d | (try i.fcsr() << 5));
        },
        .hint => {
            const d = try i.number(0, 31);
            const j = try i.g();
            return i.low(b | d | (j << 5), try i.expr(), true);
        },
        .li_w, .li_d => {
            const d = try i.g();
            const e = try i.expr();
            const v = try a.eval(e);
            if (!v.isConst()) return a.fail("li needs a number that is known here", .{});
            const wide = r[1] == .li_d;
            if (!wide and (v.off < -0x8000_0000 or v.off > 0xffff_ffff)) return a.fail("{d} does not fit in 32 bits", .{v.off});
            return i.load(d, if (wide) v.off else @as(i32, @truncate(v.off)), wide);
        },
        .la_pc, .la_got, .la_le, .la_ie, .la_gd, .la_ld, .la_abs => {
            const d = try i.g();
            const small = a.arch() == .loongarch32;
            const add: u32 = if (small) 0x0280_0000 else 0x02c0_0000;
            const ld: u32 = if (small) 0x2880_0000 else 0x28c0_0000;
            // `la.got rd, rj, symbol`: any distance, with a second register.
            const save = i.l.i;
            if (i.l.eat(',')) {
                if (named(i.l.word())) |t| if (t < 32 and i.l.peek() == ',') {
                    if (r[1] != .la_pc and r[1] != .la_got) return a.unsupported("'{s}' with two registers is not supported", .{r[0]});
                    if (small) return a.fail("'{s}' with two registers is for 64 bits", .{r[0]});
                    if (d == t or d == 0 or t == 0) return a.fail("two registers are needed", .{});
                    return i.wideAddress(d, t, r[1] == .la_got);
                };
                i.l.i = save;
            }
            const e = try i.expr();
            switch (r[1]) {
                .la_pc => return i.pair(d, e, page, .la_pc_hi, add, .la_pc_lo),
                .la_got => return i.pair(d, e, page, .la_got_hi, ld, .la_got_lo),
                .la_ie => return i.pair(d, e, page, .la_ie_hi, ld, .la_ie_lo),
                .la_gd => return i.pair(d, e, page, .la_gd_hi, add, .la_got_lo),
                .la_ld => return i.pair(d, e, page, .la_ld_hi, add, .la_got_lo),
                .la_le => return i.pair(d, e, 0x1400_0000, .la_le_hi, 0x0380_0000, .la_le_lo),
                else => return i.a.unsupported("la.abs is not supported", .{}),
            }
        },
        .call36 => return i.far(1, 1),
        .tail36 => return i.far(0, try i.g()),
        // One instruction reaches 128 MB, as far as a program of such a processor goes.
        .call30 => return i.jump(0x5400_0000, .l_b26),
        .tail30 => {
            _ = try i.g();
            return i.jump(0x5000_0000, .l_b26);
        },
    }
}

pub fn nops(b: []u8) void {
    const lead = b.len % 4;
    @memset(b[0..lead], 0);
    var k = lead;
    while (k < b.len) : (k += 4) @memcpy(b[k..][0..4], &[4]u8{ 0, 0, 0x40, 3 });
}

pub fn relocation(a: *Asm, kind: Fix, mod: Mod) Error!Asm.Relocation {
    const k: ?u32 = switch (kind) {
        .l_b16 => if (mod == .none) 64 else null,
        .l_b21 => if (mod == .none) 65 else null,
        .l_b26 => if (mod == .none) 66 else null,
        .l_call36 => if (mod == .none) 110 else null,
        .l_hi20 => switch (mod) {
            .la_abs_hi => 67,
            .la_pc_hi => 71,
            .la_got_hi => 75,
            .la_pc64_lo => 73,
            .la_got64_lo => 77,
            .la_le_hi => 83,
            .la_ie_hi => 87,
            .la_ld_hi => 95,
            .la_gd_hi => 97,
            else => null,
        },
        .l_lo12 => switch (mod) {
            .la_abs_lo => 68,
            .la_pc_lo => 72,
            .la_got_lo => 76,
            .la_pc64_hi => 74,
            .la_got64_hi => 78,
            .la_le_lo => 84,
            .la_ie_lo => 88,
            else => null,
        },
        else => null,
    };
    const by_symbol = switch (mod) {
        .none, .la_pc_hi, .la_pc_lo, .la_pc64_lo, .la_pc64_hi, .la_abs_hi, .la_abs_lo => false,
        else => true,
    };
    return .{ .kind = k orelse return a.fail("this instruction cannot hold such an address", .{}), .by_symbol = by_symbol };
}

pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    if (mod == .none) switch (kind) {
        .d32 => return 1,
        .d64 => return 2,
        .p32 => return 99,
        .p64 => return 109,
        else => {},
    };
    return a.unsupported("there is no relocation for this value", .{});
}

/// The word of a jump over `x` bytes.
fn distance(a: *Asm, w: u32, kind: Fix, x: i64) Error!u32 {
    const limit: i64 = switch (kind) {
        .l_b16 => 1 << 17,
        .l_b21 => 1 << 22,
        else => 1 << 27,
    };
    if (x < -limit or x >= limit or x & 3 != 0) return a.fail("the target of this jump is too far away", .{});
    return switch (kind) {
        .l_b16 => w | field(x >> 2, 16, 10),
        .l_b21 => w | field(x >> 2, 16, 10) | field(x >> 18, 5, 0),
        else => w | field(x >> 2, 16, 10) | field(x >> 18, 10, 0),
    };
}

pub fn patch(a: *Asm, f: *const Fixup, b: []u8, x: i64, mod: Mod) Error!void {
    const p = b[0..4];
    const w = std.mem.readInt(u32, p, .little);
    switch (f.kind) {
        .l_b16, .l_b21, .l_b26 => std.mem.writeInt(u32, p, try distance(a, w, f.kind, x), .little),
        .l_call36 => {
            if (x < -(1 << 37) or x >= (1 << 37) - (1 << 17) or x & 3 != 0) return a.fail("the target of this call is too far away", .{});
            std.mem.writeInt(u32, p, w | field((x + (1 << 17)) >> 18, 20, 5), .little);
            const q = b[4..8];
            std.mem.writeInt(u32, q, std.mem.readInt(u32, q, .little) | field(x >> 2, 16, 10), .little);
        },
        .l_lo12 => {
            if (mod != .none or x < -2048 or x > 2047) return a.fail("{d} does not fit in 12 bits", .{x});
            std.mem.writeInt(u32, p, w | field(x, 12, 10), .little);
        },
        else => return a.fail("the value cannot be put here", .{}),
    }
}

const testing = std.testing;
const root = @import("assembler.sig");
fn expectWords(text: []const u8, want: []const u32) !void {
    const mem = try testing.allocator.alignedAlloc(u8, .@"16", 1 << 20);
    defer testing.allocator.free(mem);
    var diag: types.Diag = .{};
    const out = root.assemble(text, .{ .target = .{ .arch = .loongarch64, .format = .elf } }, mem, &diag) catch |e| {
        std.debug.print("{d}: {s}\n", .{ diag.line, diag.message() });
        return e;
    };
    for (out.sections) |*s| if (eql(u8, s.name, ".text")) {
        try testing.expectEqual(want.len * 4, s.bytes.len);
        for (want, 0..) |w, k| try testing.expectEqual(w, std.mem.readInt(u32, s.bytes[4 * k ..][0..4], .little));
        return;
    };
    return error.TestUnexpectedResult;
}

test "LoongArch: registers" {
    try testing.expectEqual(@as(?u32, 4), register("$a0"));
    try testing.expectEqual(@as(?u32, 22), register("$s9"));
    try testing.expectEqual(@as(?u32, 55), register("$ft15"));
    try testing.expectEqual(@as(?u32, 71), register("$fcc7"));
    try testing.expectEqual(@as(?u32, null), register("$a8"));
    try testing.expectEqual(@as(?u32, null), named("sp"));
}
test "LoongArch: instructions" {
    // The words are those of src/codegen/loongarch/asm.sig in the compiler, put together by hand
    // from the reference manual.
    try expectWords(
        \\ move $fp, $zero # comment
        \\ move $a0, $sp
        \\ bstrins.d $sp, $zero, 3, 0
        \\ beqz $a0, 1f
        \\ st.d $a1, $sp, 8; ld.d $a1, $sp, 8
        \\1:
        \\ bne $a0, $a1, 1b
        \\ jirl $ra, $t8, 0
        \\ syscall 0
        \\ ibar 0
        \\ cpucfg $t0, $t1
        \\ amadd_db.d $a0, $a1, $a2
        \\ amadd_db.d $a0, $a1, $a2, 0
        \\ li.w $a0, 0x1f0000
        \\ li.d $a7, 215
    , &.{
        0x00150016, 0x00150064, 0x00830003, 0x40000c80, 0x29c02065, 0x28c02065, 0x5c000085, 0x4c000281,
        0x002b0000, 0x38728000, 0x00006dac, 0x386a94c4, 0x386a94c4, 0x14003e04, 0x02835c0b,
    });
}
test "LoongArch: 32 bits" {
    const mem = try testing.allocator.alignedAlloc(u8, .@"16", 1 << 20);
    defer testing.allocator.free(mem);
    var diag: types.Diag = .{};
    const text =
        \\ la.pcrel $a0, there
        \\ la.got $a0, there
        \\ la.tls.ie $a0, own
        \\ call30 there
        \\ tail30 $t0, there
        \\ div.wu $a0, $a0, $a1
        \\ .long there
    ;
    for ([_]bool{ false, true }) |reduced| {
        const out = try root.assemble(text, .{ .target = .{ .arch = .loongarch32, .format = .elf, .la32r = reduced } }, mem, &diag);
        const want = [_]u32{ 71, 72, 75, 76, 87, 88, 66, 66, 1 };
        try testing.expectEqual(want.len, out.relocs.len);
        for (want, out.relocs) |w, r| try testing.expectEqual(w, r.kind);
        for (out.sections) |*s| if (eql(u8, s.name, ".text")) {
            try testing.expectEqual(@as(usize, if (reduced) 64 else 40), s.bytes.len);
            const first = [_]u32{ if (reduced) 0x1c000004 else 0x1a000004, if (reduced) 0x0044b084 else 0x02800084 };
            for (first, 0..) |w, k| try testing.expectEqual(w, std.mem.readInt(u32, s.bytes[4 * k ..][0..4], .little));
        };
    }
    const Bad = struct { []const u8, bool };
    for ([_]Bad{ .{ " add.d $a0, $a0, $a1", false }, .{ " ld.wu $a0, $a0, 0", false }, .{ " call36 f", false }, .{ " ldx.w $a0, $a0, $a1", false }, .{ " bstrins.w $a0, $a1, 3, 0", true }, .{ " beqz $a0, f", true } }) |x|
        try testing.expectError(error.Invalid, root.assemble(x[0], .{ .target = .{ .arch = .loongarch32, .format = .elf, .la32r = x[1] } }, mem, &diag));
}
test "LoongArch: addresses" {
    const mem = try testing.allocator.alignedAlloc(u8, .@"16", 1 << 20);
    defer testing.allocator.free(mem);
    var diag: types.Diag = .{};
    const out = try root.assemble(
        \\ la.global $a0, there
        \\ la.local $a0, there
        \\ la.tls.le $a0, own
        \\ call36 there
        \\ bl there
        \\ la.got $a0, $t0, there
        \\ la.pcrel $a0, $t0, there
    , .{ .target = .{ .arch = .loongarch64, .format = .elf } }, mem, &diag);
    const want = [_]u32{ 75, 76, 71, 72, 83, 84, 110, 66, 75, 76, 77, 78, 71, 72, 73, 74 };
    try testing.expectEqual(want.len, out.relocs.len);
    for (want, out.relocs) |w, r| try testing.expectEqual(w, r.kind);
}
