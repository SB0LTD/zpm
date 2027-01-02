//! Instructions of MIPS, 32 and 64 bits, both byte orders: releases 1, 2 and 6 with floats, the
//! usual pseudo instructions, and the directives of its assemblers.
//!
//! After `.set reorder`, as it is at first, every jump gets a `nop` behind it: that is where the
//! instruction stands that runs before the jump is taken. After `.set noreorder` the text has it.
//! Pseudo instructions use $at and refuse to after `.set noat`.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const beyond = @import("mips_more.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Mod = core.Mod;
const none = types.none;
const eql = std.mem.eql;

/// What `.set` and its like changed.
pub const State = struct {
    now: Mode = .{},
    stack: [16]Mode = undefined,
    depth: u8 = 0,
    /// `.cprestore`: where the function keeps $gp.
    restore: ?i64 = null,
    /// `.cpsetup`: the register or place that has the caller's $gp.
    saved: union(enum) { no, reg: u32, at: i64 } = .no,

    pub const Mode = struct {
        reorder: bool = true,
        at: bool = true,
        /// Release 6 has other words for some instructions.
        six: bool = false,
        /// Addresses come from the table that $gp points into.
        pic: bool = false,
    };
};

const at_reg = 1;
const t9 = 25;
const gp = 28;
const sp = 29;

/// The e_flags of an object as it is before any directive: abicalls, release 2 or 6.
pub fn flags(arch: types.Arch, six: bool) u32 {
    const wide = arch.is64();
    const release: u32 = if (six) (if (wide) 0xa else 9) else if (wide) 8 else 7;
    return (release << 28) | 5 | (if (wide) 0 else @as(u32, 0x1000)) | (if (six) @as(u32, 0x400) else 0);
}

pub fn small(w: []const u8) ?u32 {
    if (w.len == 0 or w.len > 2 or (w.len == 2 and w[0] == '0')) return null;
    for (w) |c| if (c < '0' or c > '9') return null;
    const n = std.fmt.parseInt(u32, w, 10) catch return null;
    return if (n < 32) n else null;
}
const names = [32][]const u8{
    "zero", "at", "v0", "v1", "a0", "a1", "a2", "a3", "t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7",
    "s0",   "s1", "s2", "s3", "s4", "s5", "s6", "s7", "t8", "t9", "k0", "k1", "gp", "sp", "fp", "ra",
};
/// `$4`, `$a0`. With registers of 64 bits there are a4 to a7, and t0 to t3 behind them.
fn general(w: []const u8, wide: bool) ?u32 {
    if (w.len < 2 or w[0] != '$') return null;
    const s = w[1..];
    if (small(s)) |n| return n;
    if (eql(u8, s, "s8")) return 30;
    if (wide and s.len == 2 and s[0] == 'a' and s[1] >= '4' and s[1] <= '7') return s[1] - '0' + 4;
    for (names, 0..) |n, i| if (eql(u8, n, s)) {
        if (wide and i >= 8 and i < 16) return if (i < 12) @intCast(i + 4) else null;
        return @intCast(i);
    };
    return null;
}
fn float(w: []const u8) ?u32 {
    if (w.len < 3 or w[0] != '$' or w[1] != 'f') return null;
    return small(w[2..]);
}
/// 0 to 31; 32 to 63 for floats.
pub fn register(w: []const u8, wide: bool) ?u32 {
    if (general(w, wide)) |n| return n;
    if (float(w)) |n| return n + 32;
    return null;
}
pub fn dwarf(w: []const u8, wide: bool) ?u32 {
    if (register(w, wide)) |n| return n;
    if (eql(u8, w, "$hi")) return 64;
    if (eql(u8, w, "$lo")) return 65;
    return small(w);
}

const mods = std.StaticStringMap(Mod).initComptime(.{
    .{ "hi", .hi },
    .{ "lo", .lo },
    .{ "higher", .higher },
    .{ "highest", .highest },
    .{ "got", .got },
    .{ "call16", .call16 },
    .{ "got_disp", .got_disp },
    .{ "got_page", .got_page16 },
    .{ "got_ofst", .got_ofst },
    .{ "got_hi", .got_hi },
    .{ "got_lo", .got_lo },
    .{ "call_hi", .call_hi },
    .{ "call_lo", .call_lo },
    .{ "gp_rel", .gp_rel },
    .{ "tlsgd", .tlsgd },
    .{ "tlsldm", .tlsldm },
    .{ "dtprel_hi", .dtprel_hi },
    .{ "dtprel_lo", .dtprel_lo },
    .{ "gottprel", .gottprel },
    .{ "tprel_hi", .tprel_hi },
    .{ "tprel_lo", .tprel_lo },
    .{ "pcrel_hi", .pcrel_hi },
    .{ "pcrel_lo", .pcrel_lo },
});

const Kind = enum {
    /// rd, rs, rt; the third may be a number: then `alt` is the instruction for that
    r,
    /// rd, rs, rt and nothing else
    r3,
    /// rt, rs, a signed number
    i,
    /// rt, rs, 16 bits as they are
    u,
    lui,
    /// rd, rt, 0-31 or a register: `alt` is that instruction
    shift,
    shift32,
    /// rd, rt, rs
    shiftv,
    /// rd, rt, 0-63: two instructions
    dshift,
    load,
    store,
    fload,
    fstore,
    /// `ll` and `sc` of either release
    ll,
    sc,
    /// rs, rt
    md,
    /// rd = rs / rt, which goes through HI and LO
    div,
    mulo,
    mf,
    mt,
    count,
    swab,
    ext,
    ins,
    lsa,
    f3,
    f2,
    fr,
    movcf,
    movc,
    f4,
    from,
    to,
    beq,
    /// rs, target
    b1,
    /// rs, rt or a number, target: slt and a branch
    bcmp,
    b0,
    bfp,
    bf6,
    compact,
    jr,
    jalr,
    j,
    jal,
    code,
    trap,
    rdhwr,
    cop0,
    fixed,
    sync,
    cache,
    one,
    neg,
    not,
    abs,
    set,
    rot,
    rem,
    li,
    la,
    ulw,
    usw,
};

const wide_only = 1;
const six_only = 2;
const old_only = 4;
/// The name, the kind, the word, what else the kind wants, and where it exists.
const Row = struct { []const u8, Kind, u32, u32, u8 };

const special2: u32 = 0x1c << 26;
const special3: u32 = 0x1f << 26;
const cop1: u32 = 0x11 << 26;
const cop1x: u32 = 0x13 << 26;
const S: u32 = cop1 | (0x10 << 21);
const D: u32 = cop1 | (0x11 << 21);
const W: u32 = cop1 | (0x14 << 21);
const L: u32 = cop1 | (0x15 << 21);
fn op(n: u32) u32 {
    return n << 26;
}
fn regimm(n: u32) u32 {
    return (1 << 26) | (n << 16);
}

const rows = [_]Row{
    .{ "addu", .r, 0x21, op(9), 0 },
    .{ "add", .r, 0x20, op(8), 0 },
    .{ "subu", .r, 0x23, op(9), 0 },
    .{ "sub", .r, 0x22, op(8), 0 },
    .{ "daddu", .r, 0x2d, op(0x19), wide_only },
    .{ "dadd", .r, 0x2c, op(0x18), wide_only },
    .{ "dsubu", .r, 0x2f, op(0x19), wide_only },
    .{ "dsub", .r, 0x2e, op(0x18), wide_only },
    .{ "and", .r, 0x24, op(12), 0 },
    .{ "or", .r, 0x25, op(13), 0 },
    .{ "xor", .r, 0x26, op(14), 0 },
    .{ "nor", .r, 0x27, 0, 0 },
    .{ "slt", .r, 0x2a, op(10), 0 },
    .{ "sltu", .r, 0x2b, op(11), 0 },
    .{ "addiu", .i, op(9), 0, 0 },
    .{ "addi", .i, op(8), 0, 0 },
    .{ "daddiu", .i, op(0x19), 0, wide_only },
    .{ "daddi", .i, op(0x18), 0, wide_only },
    .{ "slti", .i, op(10), 0, 0 },
    .{ "sltiu", .i, op(11), 0, 0 },
    .{ "andi", .u, op(12), 0, 0 },
    .{ "ori", .u, op(13), 0, 0 },
    .{ "xori", .u, op(14), 0, 0 },
    .{ "lui", .lui, op(15), 0, 0 },
    .{ "aui", .i, op(15), 0, six_only },
    .{ "sll", .shift, 0, 4, 0 },
    .{ "srl", .shift, 2, 6, 0 },
    .{ "sra", .shift, 3, 7, 0 },
    .{ "rotr", .shift, 2 | (1 << 21), 6 | (1 << 6), 0 },
    .{ "sllv", .shiftv, 4, 0, 0 },
    .{ "srlv", .shiftv, 6, 0, 0 },
    .{ "srav", .shiftv, 7, 0, 0 },
    .{ "rotrv", .shiftv, 6 | (1 << 6), 0, 0 },
    .{ "dsll", .dshift, 0x38, 0x14, wide_only },
    .{ "dsrl", .dshift, 0x3a, 0x16, wide_only },
    .{ "dsra", .dshift, 0x3b, 0x17, wide_only },
    .{ "drotr", .dshift, 0x3a | (1 << 21), 0x16 | (1 << 6), wide_only },
    .{ "dsll32", .shift32, 0x3c, 0, wide_only },
    .{ "dsrl32", .shift32, 0x3e, 0, wide_only },
    .{ "dsra32", .shift32, 0x3f, 0, wide_only },
    .{ "drotr32", .shift32, 0x3e | (1 << 21), 0, wide_only },
    .{ "dsllv", .shiftv, 0x14, 0, wide_only },
    .{ "dsrlv", .shiftv, 0x16, 0, wide_only },
    .{ "dsrav", .shiftv, 0x17, 0, wide_only },
    .{ "drotrv", .shiftv, 0x16 | (1 << 6), 0, wide_only },

    .{ "lb", .load, op(0x20), 0, 0 },
    .{ "lbu", .load, op(0x24), 0, 0 },
    .{ "lh", .load, op(0x21), 0, 0 },
    .{ "lhu", .load, op(0x25), 0, 0 },
    .{ "lw", .load, op(0x23), 0, 0 },
    .{ "lwu", .load, op(0x27), 0, wide_only },
    .{ "ld", .load, op(0x37), 0, wide_only },
    .{ "lwl", .load, op(0x22), 0, old_only },
    .{ "lwr", .load, op(0x26), 0, old_only },
    .{ "ldl", .load, op(0x1a), 0, old_only | wide_only },
    .{ "ldr", .load, op(0x1b), 0, old_only | wide_only },
    .{ "sb", .store, op(0x28), 0, 0 },
    .{ "sh", .store, op(0x29), 0, 0 },
    .{ "sw", .store, op(0x2b), 0, 0 },
    .{ "sd", .store, op(0x3f), 0, wide_only },
    .{ "swl", .store, op(0x2a), 0, old_only },
    .{ "swr", .store, op(0x2e), 0, old_only },
    .{ "sdl", .store, op(0x2c), 0, old_only | wide_only },
    .{ "sdr", .store, op(0x2d), 0, old_only | wide_only },
    .{ "ll", .ll, op(0x30), special3 | 0x36, 0 },
    .{ "sc", .sc, op(0x38), special3 | 0x26, 0 },
    .{ "lld", .ll, op(0x34), special3 | 0x37, wide_only },
    .{ "scd", .sc, op(0x3c), special3 | 0x27, wide_only },
    .{ "lwc1", .fload, op(0x31), 0, 0 },
    .{ "l.s", .fload, op(0x31), 0, 0 },
    .{ "ldc1", .fload, op(0x35), 0, 0 },
    .{ "l.d", .fload, op(0x35), 0, 0 },
    .{ "swc1", .fstore, op(0x39), 0, 0 },
    .{ "s.s", .fstore, op(0x39), 0, 0 },
    .{ "sdc1", .fstore, op(0x3d), 0, 0 },
    .{ "s.d", .fstore, op(0x3d), 0, 0 },
    .{ "ulw", .ulw, 0, 0, 0 },
    .{ "usw", .usw, 0, 0, 0 },
    .{ "pref", .cache, op(0x33), special3 | 0x35, 0 },
    .{ "cache", .cache, op(0x2f), special3 | 0x25, 0 },
    .{ "synci", .cache, regimm(0x1f), regimm(0x1f), 0 },

    .{ "mult", .md, 0x18, 0, old_only },
    .{ "multu", .md, 0x19, 0, old_only },
    .{ "dmult", .md, 0x1c, 0, old_only | wide_only },
    .{ "dmultu", .md, 0x1d, 0, old_only | wide_only },
    .{ "madd", .md, special2 | 0, 0, old_only },
    .{ "maddu", .md, special2 | 1, 0, old_only },
    .{ "msub", .md, special2 | 4, 0, old_only },
    .{ "msubu", .md, special2 | 5, 0, old_only },
    .{ "div", .div, 0x1a, 0x9a, 0 },
    .{ "divu", .div, 0x1b, 0x9b, 0 },
    .{ "ddiv", .div, 0x1e, 0x9e, wide_only },
    .{ "ddivu", .div, 0x1f, 0x9f, wide_only },
    .{ "mod", .r3, 0xda, 0, six_only },
    .{ "modu", .r3, 0xdb, 0, six_only },
    .{ "dmod", .r3, 0xde, 0, six_only | wide_only },
    .{ "dmodu", .r3, 0xdf, 0, six_only | wide_only },
    .{ "rem", .rem, 0x1a, 0xda, 0 },
    .{ "remu", .rem, 0x1b, 0xdb, 0 },
    .{ "drem", .rem, 0x1e, 0xde, wide_only },
    .{ "dremu", .rem, 0x1f, 0xdf, wide_only },
    .{ "mul", .r3, special2 | 2, 0, old_only },
    .{ "mul", .r3, 0x98, 0, six_only },
    .{ "muh", .r3, 0xd8, 0, six_only },
    .{ "mulu", .r3, 0x99, 0, six_only },
    .{ "muhu", .r3, 0xd9, 0, six_only },
    .{ "dmul", .mulo, 0x1d, 0x9c, wide_only },
    .{ "dmuh", .r3, 0xdc, 0, six_only | wide_only },
    .{ "dmulu", .r3, 0x9d, 0, six_only | wide_only },
    .{ "dmuhu", .r3, 0xdd, 0, six_only | wide_only },
    .{ "mfhi", .mf, 0x10, 0, old_only },
    .{ "mflo", .mf, 0x12, 0, old_only },
    .{ "mthi", .mt, 0x11, 0, old_only },
    .{ "mtlo", .mt, 0x13, 0, old_only },

    .{ "clz", .count, special2 | 0x20, 0x50, 0 },
    .{ "clo", .count, special2 | 0x21, 0x51, 0 },
    .{ "dclz", .count, special2 | 0x24, 0x52, wide_only },
    .{ "dclo", .count, special2 | 0x25, 0x53, wide_only },
    .{ "seb", .swab, special3 | (0x10 << 6) | 0x20, 0, 0 },
    .{ "seh", .swab, special3 | (0x18 << 6) | 0x20, 0, 0 },
    .{ "wsbh", .swab, special3 | (0x02 << 6) | 0x20, 0, 0 },
    .{ "dsbh", .swab, special3 | (0x02 << 6) | 0x24, 0, wide_only },
    .{ "dshd", .swab, special3 | (0x05 << 6) | 0x24, 0, wide_only },
    .{ "bitswap", .swab, special3 | 0x20, 0, six_only },
    .{ "dbitswap", .swab, special3 | 0x24, 0, six_only | wide_only },
    .{ "ext", .ext, special3, 0, 0 },
    .{ "ins", .ins, special3 | 4, 0, 0 },
    .{ "dext", .ext, special3 | 3, 0, wide_only },
    .{ "dins", .ins, special3 | 7, 0, wide_only },
    .{ "movn", .r3, 0x0b, 0, old_only },
    .{ "movz", .r3, 0x0a, 0, old_only },
    .{ "movf", .movc, 0x01, 0, old_only },
    .{ "movt", .movc, 0x01 | (1 << 16), 0, old_only },
    .{ "seleqz", .r3, 0x35, 0, six_only },
    .{ "selnez", .r3, 0x37, 0, six_only },
    .{ "lsa", .lsa, 5, 0, six_only },
    .{ "dlsa", .lsa, 0x15, 0, six_only | wide_only },

    .{ "add.s", .f3, S | 0, 0, 0 },
    .{ "add.d", .f3, D | 0, 0, 0 },
    .{ "sub.s", .f3, S | 1, 0, 0 },
    .{ "sub.d", .f3, D | 1, 0, 0 },
    .{ "mul.s", .f3, S | 2, 0, 0 },
    .{ "mul.d", .f3, D | 2, 0, 0 },
    .{ "div.s", .f3, S | 3, 0, 0 },
    .{ "div.d", .f3, D | 3, 0, 0 },
    .{ "sqrt.s", .f2, S | 4, 0, 0 },
    .{ "sqrt.d", .f2, D | 4, 0, 0 },
    .{ "abs.s", .f2, S | 5, 0, 0 },
    .{ "abs.d", .f2, D | 5, 0, 0 },
    .{ "mov.s", .f2, S | 6, 0, 0 },
    .{ "mov.d", .f2, D | 6, 0, 0 },
    .{ "neg.s", .f2, S | 7, 0, 0 },
    .{ "neg.d", .f2, D | 7, 0, 0 },
    .{ "round.l.s", .f2, S | 8, 0, 0 },
    .{ "round.l.d", .f2, D | 8, 0, 0 },
    .{ "trunc.l.s", .f2, S | 9, 0, 0 },
    .{ "trunc.l.d", .f2, D | 9, 0, 0 },
    .{ "ceil.l.s", .f2, S | 10, 0, 0 },
    .{ "ceil.l.d", .f2, D | 10, 0, 0 },
    .{ "floor.l.s", .f2, S | 11, 0, 0 },
    .{ "floor.l.d", .f2, D | 11, 0, 0 },
    .{ "round.w.s", .f2, S | 12, 0, 0 },
    .{ "round.w.d", .f2, D | 12, 0, 0 },
    .{ "trunc.w.s", .f2, S | 13, 0, 0 },
    .{ "trunc.w.d", .f2, D | 13, 0, 0 },
    .{ "ceil.w.s", .f2, S | 14, 0, 0 },
    .{ "ceil.w.d", .f2, D | 14, 0, 0 },
    .{ "floor.w.s", .f2, S | 15, 0, 0 },
    .{ "floor.w.d", .f2, D | 15, 0, 0 },
    .{ "rint.s", .f2, S | 26, 0, six_only },
    .{ "rint.d", .f2, D | 26, 0, six_only },
    .{ "cvt.s.d", .f2, D | 0x20, 0, 0 },
    .{ "cvt.s.w", .f2, W | 0x20, 0, 0 },
    .{ "cvt.s.l", .f2, L | 0x20, 0, 0 },
    .{ "cvt.d.s", .f2, S | 0x21, 0, 0 },
    .{ "cvt.d.w", .f2, W | 0x21, 0, 0 },
    .{ "cvt.d.l", .f2, L | 0x21, 0, 0 },
    .{ "cvt.w.s", .f2, S | 0x24, 0, 0 },
    .{ "cvt.w.d", .f2, D | 0x24, 0, 0 },
    .{ "cvt.l.s", .f2, S | 0x25, 0, 0 },
    .{ "cvt.l.d", .f2, D | 0x25, 0, 0 },
    .{ "movz.s", .fr, S | 0x12, 0, old_only },
    .{ "movz.d", .fr, D | 0x12, 0, old_only },
    .{ "movn.s", .fr, S | 0x13, 0, old_only },
    .{ "movn.d", .fr, D | 0x13, 0, old_only },
    .{ "movf.s", .movcf, S | 0x11, 0, old_only },
    .{ "movf.d", .movcf, D | 0x11, 0, old_only },
    .{ "movt.s", .movcf, S | 0x11 | (1 << 16), 0, old_only },
    .{ "movt.d", .movcf, D | 0x11 | (1 << 16), 0, old_only },
    .{ "madd.s", .f4, cop1x | 0x20, 0, old_only },
    .{ "madd.d", .f4, cop1x | 0x21, 0, old_only },
    .{ "msub.s", .f4, cop1x | 0x28, 0, old_only },
    .{ "msub.d", .f4, cop1x | 0x29, 0, old_only },
    .{ "nmadd.s", .f4, cop1x | 0x30, 0, old_only },
    .{ "nmadd.d", .f4, cop1x | 0x31, 0, old_only },
    .{ "nmsub.s", .f4, cop1x | 0x38, 0, old_only },
    .{ "nmsub.d", .f4, cop1x | 0x39, 0, old_only },
    .{ "maddf.s", .f3, S | 0x18, 0, six_only },
    .{ "maddf.d", .f3, D | 0x18, 0, six_only },
    .{ "msubf.s", .f3, S | 0x19, 0, six_only },
    .{ "msubf.d", .f3, D | 0x19, 0, six_only },
    .{ "min.s", .f3, S | 0x1c, 0, six_only },
    .{ "min.d", .f3, D | 0x1c, 0, six_only },
    .{ "max.s", .f3, S | 0x1e, 0, six_only },
    .{ "max.d", .f3, D | 0x1e, 0, six_only },
    .{ "sel.s", .f3, S | 0x10, 0, six_only },
    .{ "sel.d", .f3, D | 0x10, 0, six_only },
    .{ "mfc1", .from, cop1, 0, 0 },
    .{ "dmfc1", .from, cop1 | (1 << 21), 0, wide_only },
    .{ "mfhc1", .from, cop1 | (3 << 21), 0, 0 },
    .{ "mtc1", .from, cop1 | (4 << 21), 0, 0 },
    .{ "dmtc1", .from, cop1 | (5 << 21), 0, wide_only },
    .{ "mthc1", .from, cop1 | (7 << 21), 0, 0 },
    .{ "cfc1", .to, cop1 | (2 << 21), 0, 0 },
    .{ "ctc1", .to, cop1 | (6 << 21), 0, 0 },

    .{ "beq", .beq, op(4), 0, 0 },
    .{ "bne", .beq, op(5), 0, 0 },
    .{ "beql", .beq, op(0x14), 0, old_only },
    .{ "bnel", .beq, op(0x15), 0, old_only },
    .{ "beqz", .b1, op(4), 0, 0 },
    .{ "bnez", .b1, op(5), 0, 0 },
    .{ "beqzl", .b1, op(0x14), 0, old_only },
    .{ "bnezl", .b1, op(0x15), 0, old_only },
    .{ "blez", .b1, op(6), 0, 0 },
    .{ "bgtz", .b1, op(7), 0, 0 },
    .{ "bltz", .b1, regimm(0), 0, 0 },
    .{ "bgez", .b1, regimm(1), 0, 0 },
    .{ "bltzal", .b1, regimm(0x10), 0, old_only },
    .{ "bgezal", .b1, regimm(0x11), 0, old_only },
    // which branch, and whether the operands change places (1) and how they are compared (2)
    .{ "blt", .bcmp, op(5), 0, 0 },
    .{ "bge", .bcmp, op(4), 0, 0 },
    .{ "bgt", .bcmp, op(5), 1, 0 },
    .{ "ble", .bcmp, op(4), 1, 0 },
    .{ "bltu", .bcmp, op(5), 2, 0 },
    .{ "bgeu", .bcmp, op(4), 2, 0 },
    .{ "bgtu", .bcmp, op(5), 3, 0 },
    .{ "bleu", .bcmp, op(4), 3, 0 },
    .{ "b", .b0, op(4), 0, 0 },
    .{ "bal", .b0, regimm(0x11), 0, 0 },
    .{ "bc1f", .bfp, cop1 | (8 << 21), 0, old_only },
    .{ "bc1t", .bfp, cop1 | (8 << 21) | (1 << 16), 0, old_only },
    .{ "bc1fl", .bfp, cop1 | (8 << 21) | (2 << 16), 0, old_only },
    .{ "bc1tl", .bfp, cop1 | (8 << 21) | (3 << 16), 0, old_only },
    .{ "bc1eqz", .bf6, cop1 | (9 << 21), 0, six_only },
    .{ "bc1nez", .bf6, cop1 | (13 << 21), 0, six_only },
    .{ "bc", .compact, op(0x32), 0, six_only },
    .{ "balc", .compact, op(0x3a), 0, six_only },
    .{ "jr", .jr, 8, 9, 0 },
    .{ "jr.hb", .jr, 8 | (1 << 10), 9 | (1 << 10), 0 },
    .{ "jalr", .jalr, 9, 9, 0 },
    .{ "jalr.hb", .jalr, 9 | (1 << 10), 9 | (1 << 10), 0 },
    .{ "j", .j, op(2), 0, 0 },
    .{ "jal", .jal, op(3), 0, 0 },

    .{ "nop", .fixed, 0, 0, 0 },
    .{ "ssnop", .fixed, 0x40, 0, 0 },
    .{ "ehb", .fixed, 0xc0, 0, 0 },
    .{ "pause", .fixed, 0x140, 0, 0 },
    .{ "eret", .fixed, 0x4200_0018, 0, 0 },
    .{ "deret", .fixed, 0x4200_001f, 0, 0 },
    .{ "wait", .fixed, 0x4200_0020, 0, 0 },
    .{ "tlbr", .fixed, 0x4200_0001, 0, 0 },
    .{ "tlbwi", .fixed, 0x4200_0002, 0, 0 },
    .{ "tlbwr", .fixed, 0x4200_0006, 0, 0 },
    .{ "tlbp", .fixed, 0x4200_0008, 0, 0 },
    .{ "sync", .sync, 0x0f, 0, 0 },
    .{ "syscall", .code, 0x0c, 6, 0 },
    .{ "break", .code, 0x0d, 16, 0 },
    .{ "sdbbp", .code, special2 | 0x3f, 6, old_only },
    .{ "sdbbp", .code, 0x0e, 6, six_only },
    .{ "teq", .trap, 0x34, 0, 0 },
    .{ "tne", .trap, 0x36, 0, 0 },
    .{ "tge", .trap, 0x30, 0, 0 },
    .{ "tgeu", .trap, 0x31, 0, 0 },
    .{ "tlt", .trap, 0x32, 0, 0 },
    .{ "tltu", .trap, 0x33, 0, 0 },
    .{ "rdhwr", .rdhwr, special3 | 0x3b, 0, 0 },
    .{ "mfc0", .cop0, op(0x10), 0, 0 },
    .{ "mtc0", .cop0, op(0x10) | (4 << 21), 0, 0 },
    .{ "dmfc0", .cop0, op(0x10) | (1 << 21), 0, wide_only },
    .{ "dmtc0", .cop0, op(0x10) | (5 << 21), 0, wide_only },
    .{ "di", .one, 0x4160_6000, 0, 0 },
    .{ "ei", .one, 0x4160_6020, 0, 0 },

    .{ "move", .not, 0x25, 0, 0 },
    .{ "not", .not, 0x27, 0, 0 },
    .{ "neg", .neg, 0x22, 0, 0 },
    .{ "negu", .neg, 0x23, 0, 0 },
    .{ "dneg", .neg, 0x2e, 0, wide_only },
    .{ "dnegu", .neg, 0x2f, 0, wide_only },
    .{ "abs", .abs, 0x23, 0, 0 },
    .{ "dabs", .abs, 0x2f, 0, wide_only },
    // how rd becomes 0 or 1: see `set`
    .{ "seq", .set, 0, 0, 0 },
    .{ "sne", .set, 1, 0, 0 },
    .{ "sge", .set, 2, 0x2a, 0 },
    .{ "sgeu", .set, 2, 0x2b, 0 },
    .{ "sgt", .set, 3, 0x2a, 0 },
    .{ "sgtu", .set, 3, 0x2b, 0 },
    .{ "sle", .set, 4, 0x2a, 0 },
    .{ "sleu", .set, 4, 0x2b, 0 },
    .{ "ror", .rot, 0, 0, 0 },
    .{ "rol", .rot, 1, 0, 0 },
    .{ "li", .li, 0, 0, 0 },
    .{ "dli", .li, 1, 0, wide_only },
    .{ "la", .la, 0, 0, 0 },
    .{ "dla", .la, 0, 0, wide_only },
};

/// c.cond.fmt and, for release 6, cmp.cond.fmt.
const conditions = [16][]const u8{ "f", "un", "eq", "ueq", "olt", "ult", "ole", "ule", "sf", "ngle", "seq", "ngl", "lt", "nge", "le", "ngt" };
const conditions6 = [_]struct { []const u8, u32 }{
    .{ "af", 0 },  .{ "un", 1 },  .{ "eq", 2 },   .{ "ueq", 3 },  .{ "lt", 4 },   .{ "ult", 5 },   .{ "le", 6 },   .{ "ule", 7 },
    .{ "saf", 8 }, .{ "sun", 9 }, .{ "seq", 10 }, .{ "sueq", 11 }, .{ "slt", 12 }, .{ "sult", 13 }, .{ "sle", 14 }, .{ "sule", 15 },
    .{ "or", 17 }, .{ "une", 18 }, .{ "ne", 19 },
};

pub const Inst = struct {
    a: *Asm,
    l: *Lex,
    first: bool = true,
    /// For mips_more.sig.
    word: u32 = 0,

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
    pub fn wide(i: *const Inst) bool {
        return i.a.arch().is64();
    }
    pub fn mode(i: *const Inst) *State.Mode {
        return &i.a.mips.now;
    }
    /// The next word if it is a register, else nothing is read.
    pub fn tryReg(i: *Inst) Error!?u32 {
        const save = i.l.i;
        const first = i.first;
        try i.comma();
        const w = i.l.word();
        if (general(w, i.wide())) |n| return n;
        if (w.len > 1 and w[0] == '$' and w[1] >= '0' and w[1] <= '9') return i.a.fail("not a register: '{s}'", .{w});
        i.l.i = save;
        i.first = first;
        return null;
    }
    pub fn reg(i: *Inst) Error!u32 {
        try i.comma();
        const w = i.l.word();
        return general(w, i.wide()) orelse return i.a.fail("not a register: '{s}'", .{w});
    }
    pub fn freg(i: *Inst) Error!u32 {
        try i.comma();
        const w = i.l.word();
        // A number alone will do.
        return float(w) orelse (if (w.len > 1 and w[0] == '$') small(w[1..]) else null) orelse return i.a.fail("not a floating-point register: '{s}'", .{w});
    }
    pub fn expr(i: *Inst) Error!u32 {
        try i.comma();
        return i.bare();
    }
    /// `%lo(symbol)`, `%hi(%neg(%gp_rel(f)))` or an expression.
    fn bare(i: *Inst) Error!u32 {
        const a = i.a;
        const l = i.l;
        if (!l.eat('%')) return a.expr(l);
        const w = l.word();
        const m = mods.get(w) orelse return a.unsupported("unknown operator '%{s}'", .{w});
        if (!l.eat('(')) return a.fail("missing '(' after %{s}", .{w});
        if (l.eat('%')) {
            if ((m != .hi and m != .lo) or !l.eatWord("neg") or !l.eat('(') or !l.eat('%') or !l.eatWord("gp_rel") or !l.eat('('))
                return a.unsupported("these operators have no relocation together", .{});
            const e = try a.expr(l);
            if (!l.eat(')') or !l.eat(')') or !l.eat(')')) return a.fail("missing ')' after %{s}", .{w});
            return a.node(.{ .op = .wrap, .a = e, .mod = if (m == .hi) .gp_neg_hi else .gp_neg_lo });
        }
        const e = try a.expr(l);
        if (!l.eat(')')) return a.fail("missing ')' after %{s}", .{w});
        // %lo(x)+4
        const c = l.peek();
        const x = try a.node(.{ .op = .wrap, .a = e, .mod = m });
        return if (c == '+' or c == '-') a.continued(l, x, 0) else x;
    }
    pub fn number(i: *Inst, min: i64, max: i64) Error!u32 {
        try i.comma();
        const v = try i.a.absolute(i.l);
        if (v < min or v > max) return i.a.fail("{d} is not between {d} and {d}", .{ v, min, max });
        return @truncate(@as(u64, @bitCast(v)));
    }
    pub fn emit(i: *Inst, w: u32) Error!void {
        try i.a.word32(w);
    }
    fn rrr(i: *Inst, w: u32, d: u32, s: u32, t: u32) Error!void {
        return i.emit(w | (s << 21) | (t << 16) | (d << 11));
    }
    /// For the instruction behind a jump that has just been written.
    pub fn slot(i: *Inst) Error!void {
        if (i.mode().reorder) try i.emit(0);
    }
    fn scratch(i: *Inst) Error!u32 {
        if (!i.mode().at) return i.a.fail("this needs $at, which '.set noat' forbids", .{});
        return at_reg;
    }
    /// `w` has room for 16 bits; the expression is a number or has a relocation.
    pub fn low(i: *Inst, w: u32, e: u32, unsigned: bool) Error!void {
        const v = try i.a.eval(e);
        if (v.isConst()) {
            if (v.off < (if (unsigned) @as(i64, 0) else -0x8000) or v.off > (if (unsigned) @as(i64, 0xffff) else 0x7fff))
                return i.a.fail("{d} does not fit in 16 bits", .{v.off});
            return i.emit(w | (@as(u32, @truncate(@as(u64, @bitCast(v.off)))) & 0xffff));
        }
        try i.emit(w);
        try i.a.fixup(.m_16, 4, e, 0, @intFromBool(unsigned));
    }
    fn half(e: i64) u32 {
        return @as(u32, @truncate(@as(u64, @bitCast(e)))) & 0xffff;
    }
    /// d <- v
    fn load(i: *Inst, d: u32, v: i64) Error!void {
        if (v >= -0x8000 and v < 0x8000) return i.emit(op(9) | (d << 16) | half(v));
        if (v >= 0 and v < 0x10000) return i.emit(op(13) | (d << 16) | half(v));
        if (v >= -0x8000_0000 and v < 0x8000_0000) {
            try i.emit(op(15) | (d << 16) | half(v >> 16));
            if (v & 0xffff != 0) try i.emit(op(13) | (d << 21) | (d << 16) | half(v));
            return;
        }
        // The upper part, and the rest behind it.
        const k: u32 = @min(@ctz(v), 63);
        if (k >= 16) {
            try i.load(d, v >> @as(u6, @intCast(k)));
            return i.dsll(d, k);
        }
        try i.load(d, v >> 16);
        try i.dsll(d, 16);
        if (v & 0xffff != 0) try i.emit(op(13) | (d << 21) | (d << 16) | half(v));
    }
    fn dsll(i: *Inst, d: u32, k: u32) Error!void {
        return i.emit((if (k > 31) @as(u32, 0x3c) else 0x38) | (d << 16) | (d << 11) | ((k & 31) << 6));
    }
    /// A number as `li` takes it.
    fn value(i: *Inst, v: i64, whole: bool) Error!i64 {
        if (whole and i.wide()) return v;
        if (v < -0x8000_0000 or v > 0xffff_ffff) return i.a.fail("{d} does not fit in 32 bits", .{v});
        return @as(i32, @truncate(v));
    }
    pub const Address = struct { e: u32, base: ?u32 };
    /// 8($sp), ($4), %lo(x)($4), x
    pub fn address(i: *Inst) Error!Address {
        try i.comma();
        var e: ?u32 = null;
        const save = i.l.i;
        if (i.l.eat('(')) {
            if (general(i.l.word(), i.wide()) == null) e = none;
            i.l.i = save;
        }
        if (e != null or i.l.peek() != '(') e = try i.bare();
        if (!i.l.eat('(')) return .{ .e = e orelse return i.a.fail("an address is missing", .{}), .base = null };
        const w = i.l.word();
        const n = general(w, i.wide()) orelse return i.a.fail("not a register: '{s}'", .{w});
        if (!i.l.eat(')')) return i.a.fail("missing ')'", .{});
        return .{ .e = e orelse try i.a.constant(0), .base = n };
    }
    /// A load or store: by way of `by` where 16 bits do not hold the distance.
    fn access(i: *Inst, w: u32, m: Address, by: ?u32) Error!void {
        const a = i.a;
        const v = try a.eval(m.e);
        const base = m.base orelse 0;
        if (v.isConst() and v.off >= -0x8000 and v.off < 0x8000) return i.emit(w | (base << 21) | half(v.off));
        if (v.mod != .none) return i.low(w | (base << 21), m.e, false);
        const t = by orelse try i.scratch();
        if (t == base and base != 0) return a.fail("this address needs one more register", .{});
        if (v.isConst()) {
            if (v.off < -0x8000_0000 or v.off > 0x7fff_7fff) return a.fail("the distance {d} is too large", .{v.off});
            try i.emit(op(15) | (t << 16) | half((v.off +% 0x8000) >> 16));
            if (base != 0) try i.add(t, t, base);
            return i.emit(w | (t << 21) | half(v.off));
        }
        if (i.mode().pic) {
            try i.symbol(t, m.e);
            if (base != 0) try i.add(t, t, base);
            return i.emit(w | (t << 21));
        }
        try i.emit(op(15) | (t << 16));
        try a.fixup(.m_16, 4, try a.node(.{ .op = .wrap, .a = m.e, .mod = .hi }), 0, 0);
        if (base != 0) try i.add(t, t, base);
        try i.emit(w | (t << 21));
        try a.fixup(.m_16, 4, try a.node(.{ .op = .wrap, .a = m.e, .mod = .lo }), 0, 0);
    }
    fn add(i: *Inst, d: u32, s: u32, t: u32) Error!void {
        return i.rrr(if (i.wide()) 0x2d else 0x21, d, s, t);
    }
    /// d <- the address of a symbol.
    fn symbol(i: *Inst, d: u32, e: u32) Error!void {
        const a = i.a;
        const v = try a.eval(e);
        if (v.mod != .none or v.minus != none) return a.fail("the address of a symbol is needed", .{});
        const addi: u32 = if (i.wide()) op(0x19) else op(9);
        if (i.mode().pic) {
            // The table holds the address itself, whether others can see the symbol or not. What
            // is added comes behind that.
            const word: u32 = if (i.wide()) op(0x37) else op(0x23);
            try i.emit(word | (gp << 21) | (d << 16));
            const plain = try a.combine(.sub, e, try a.constant(v.off));
            try a.fixup(.m_16, 4, try a.node(.{ .op = .wrap, .a = plain, .mod = .got_disp }), 0, 0);
            if (v.off == 0) return;
            if (v.off < -0x8000 or v.off > 0x7fff) return a.fail("the distance {d} is too large", .{v.off});
            return i.emit(addi | (d << 21) | (d << 16) | half(v.off));
        }
        try i.emit(op(15) | (d << 16));
        try a.fixup(.m_16, 4, try a.node(.{ .op = .wrap, .a = e, .mod = .hi }), 0, 0);
        try i.emit(addi | (d << 21) | (d << 16));
        try a.fixup(.m_16, 4, try a.node(.{ .op = .wrap, .a = e, .mod = .lo }), 0, 0);
    }
    /// The branch `w` to what follows.
    pub fn target(i: *Inst, w: u32) Error!void {
        const e = try i.expr();
        const v = try i.a.eval(e);
        if (v.isConst()) {
            // From the instruction behind the branch, in bytes.
            if (v.off & 3 != 0 or v.off < -0x20000 or v.off > 0x1ffff) return i.a.fail("a branch cannot go {d} bytes", .{v.off});
            try i.emit(w | half(v.off >> 2));
        } else {
            try i.emit(w);
            try i.a.fixup(.m_pc16, 4, e, -4, 0);
        }
        return i.slot();
    }
    /// Behind a call: the register that calls may change.
    fn restore(i: *Inst) Error!void {
        const at = i.a.mips.restore orelse return;
        if (i.wide() or !i.mode().pic) return;
        try i.emit(op(0x23) | (sp << 21) | (gp << 16) | half(at));
    }
};

pub fn instruction(a: *Asm, w: []const u8, l: *Lex) Error!void {
    var i: Inst = .{ .a = a, .l = l };
    const now = &a.mips.now;
    const start = l.i;
    const operands = l.rest();
    l.i = start;
    if (beyond.withAccumulator(w, operands) orelse beyond.find(w)) |r| {
        try beyond.instruction(&i, r);
        if (!l.done()) return a.fail("unexpected '{s}' after the operands", .{l.rest()});
        return;
    }
    if (std.mem.startsWith(u8, w, "c.") or std.mem.startsWith(u8, w, "cmp.")) {
        var it = std.mem.splitScalar(u8, w, '.');
        const six = eql(u8, it.next().?, "cmp");
        const cond = it.next() orelse "";
        const how = it.next() orelse "";
        const dbl = eql(u8, how, "d");
        if ((!dbl and !eql(u8, how, "s")) or it.next() != null or six != now.six) return a.unsupported("unknown instruction '{s}'", .{w});
        if (six) {
            for (conditions6) |c| if (eql(u8, c[0], cond)) {
                const d = try i.freg();
                const s = try i.freg();
                return i.emit((if (dbl) L else W) | c[1] | (try i.freg() << 16) | (s << 11) | (d << 6));
            };
            return a.unsupported("unknown instruction '{s}'", .{w});
        }
        for (conditions, 0..) |c, k| if (eql(u8, c, cond)) {
            const cc = try flagOf(&i);
            const s = try i.freg();
            return i.emit((if (dbl) D else S) | 0x30 | @as(u32, @intCast(k)) | (try i.freg() << 16) | (s << 11) | (cc << 8));
        };
        return a.unsupported("unknown instruction '{s}'", .{w});
    }
    var known = false;
    const r = for (&rows) |*r| {
        if (!eql(u8, r[0], w)) continue;
        known = true;
        if (r[4] & six_only != 0 and !now.six) continue;
        if (r[4] & old_only != 0 and now.six) continue;
        break r;
    } else return a.unsupported("{s} '{s}'", .{ if (known) "this release of the processor has no" else "unknown instruction", w });
    if (r[4] & wide_only != 0 and !i.wide()) return a.fail("'{s}' needs a 64-bit processor", .{w});
    try one(&i, r);
    if (!l.done()) return a.fail("unexpected '{s}' after the operands", .{l.rest()});
}
/// `$fcc1,` in front of the other operands; 0 when it is not there.
fn flagOf(i: *Inst) Error!u32 {
    const save = i.l.i;
    const w = i.l.word();
    if (w.len == 5 and std.mem.startsWith(u8, w, "$fcc") and w[4] >= '0' and w[4] < '8') {
        i.first = false;
        return w[4] - '0';
    }
    i.l.i = save;
    return 0;
}

fn one(i: *Inst, r: *const Row) Error!void {
    const a = i.a;
    const b = r[2];
    const alt = r[3];
    const six = i.mode().six;
    switch (r[1]) {
        .r => {
            const d = try i.reg();
            // Two operands: the first is the source too.
            var s = d;
            if (try i.tryReg()) |x| {
                s = x;
                if (!i.more()) return i.rrr(b, d, d, s);
            }
            if (try i.tryReg()) |t| return i.rrr(b, d, s, t);
            const e = try i.expr();
            const v = try a.eval(e);
            const minus = b & 0x3d == 0x21 or b & 0x3f == 0x22 or b & 0x3f == 0x23 or b & 0x3f == 0x2e or b & 0x3f == 0x2f;
            const down = minus and b & 2 != 0;
            const unsigned = b & 0x3f >= 0x24 and b & 0x3f <= 0x27;
            if (!v.isConst()) {
                if (down or alt == 0) return a.fail("the third operand must be a number or a register", .{});
                return i.low(alt | (s << 21) | (d << 16), e, unsigned);
            }
            const x = if (down) 0 -% v.off else v.off;
            if (alt != 0 and (if (unsigned) x >= 0 and x < 0x10000 else x >= -0x8000 and x < 0x8000))
                return i.emit(alt | (s << 21) | (d << 16) | Inst.half(x));
            const t = if (d != s and d != 0) d else try i.scratch();
            try i.load(t, try i.value(v.off, b & 0x3f >= 0x2c or unsigned));
            return i.rrr(b, d, s, t);
        },
        .r3 => {
            const d = try i.reg();
            const s = try i.reg();
            const t = (try i.tryReg()) orelse blk: {
                if (i.more()) return a.fail("the third operand must be a register", .{});
                break :blk null;
            };
            return if (t) |x| i.rrr(b, d, s, x) else i.rrr(b, d, d, s);
        },
        .i, .u => {
            const t = try i.reg();
            const s = (try i.tryReg()) orelse t;
            return i.low(b | (s << 21) | (t << 16), try i.expr(), r[1] == .u);
        },
        .lui => {
            const t = try i.reg();
            return i.low(b | (t << 16), try i.expr(), true);
        },
        .shift, .shift32, .dshift => {
            const d = try i.reg();
            const t = (try i.tryReg()) orelse d;
            if (alt != 0) if (i.more()) if (try i.tryReg()) |s| return i.emit(alt | (s << 21) | (t << 16) | (d << 11));
            const n = try i.number(0, if (r[1] == .dshift) 63 else 31);
            return i.emit(b | (t << 16) | (d << 11) | ((n & 31) << 6) | (if (n > 31) @as(u32, 4) else 0));
        },
        .shiftv => {
            const d = try i.reg();
            const t = try i.reg();
            const s = (try i.tryReg()) orelse return i.emit(b | (t << 21) | (d << 16) | (d << 11));
            return i.emit(b | (s << 21) | (t << 16) | (d << 11));
        },
        .load => {
            const t = try i.reg();
            const m = try i.address();
            // The register that is loaded can hold the address on the way.
            const own = t != 0 and t != (m.base orelse 0) and b != op(0x22) and b != op(0x26) and b != op(0x1a) and b != op(0x1b);
            return i.access(b | (t << 16), m, if (own) t else null);
        },
        .store => {
            const t = try i.reg();
            return i.access(b | (t << 16), try i.address(), null);
        },
        .fload, .fstore => {
            const t = try i.freg();
            return i.access(b | (t << 16), try i.address(), null);
        },
        .ll, .sc, .cache => {
            const synci = r[1] == .cache and b == alt;
            const t = if (synci) 0 else if (r[1] == .cache) try i.number(0, 31) else try i.reg();
            const m = try i.address();
            if (!six or synci) return i.access(b | (t << 16), m, null);
            const v = try a.eval(m.e);
            if (!v.isConst() or v.off < -256 or v.off > 255) return a.fail("the distance must be between -256 and 255", .{});
            return i.emit(alt | ((m.base orelse 0) << 21) | (t << 16) | ((Inst.half(v.off) & 0x1ff) << 7));
        },
        .ulw, .usw => {
            const t = try i.reg();
            const m = try i.address();
            const v = try a.eval(m.e);
            const base = m.base orelse 0;
            if (!v.isConst() or v.off < -0x8000 or v.off > 0x7ffc) return a.fail("this address is not supported", .{});
            const store = r[1] == .usw;
            if (six) return i.emit((if (store) op(0x2b) else op(0x23)) | (base << 21) | (t << 16) | Inst.half(v.off));
            if (!store and t == base) return a.fail("the register cannot be loaded over its own address", .{});
            const big = a.arch().isBig();
            const left: u32 = if (store) op(0x2a) else op(0x22);
            const right: u32 = if (store) op(0x2e) else op(0x26);
            try i.emit(left | (base << 21) | (t << 16) | Inst.half(if (big) v.off else v.off + 3));
            return i.emit(right | (base << 21) | (t << 16) | Inst.half(if (big) v.off + 3 else v.off));
        },
        .md => {
            const s = try i.reg();
            return i.emit(b | (s << 21) | (try i.reg() << 16));
        },
        .div, .rem, .mulo => {
            const d = try i.reg();
            const s = (try i.tryReg()) orelse d;
            const third = if (i.more()) try i.reg() else null;
            if (six) return if (third) |t| i.rrr(alt, d, s, t) else i.rrr(alt, d, d, s);
            // `div $0, a, b` and `div a, b` are the instruction itself.
            if (r[1] == .div) {
                if (third == null) return i.emit(b | (d << 21) | (s << 16));
                if (d == 0) return i.emit(b | (s << 21) | (third.? << 16));
            }
            const x = if (third == null) d else s;
            const y = third orelse s;
            if (r[1] != .mulo) try i.emit(0x34 | (y << 16) | (7 << 6)); // teq y, $0, 7
            try i.emit(b | (x << 21) | (y << 16));
            return i.emit((if (r[1] == .rem) @as(u32, 0x10) else 0x12) | (d << 11));
        },
        .mf => return i.emit(b | (try i.reg() << 11)),
        .mt => return i.emit(b | (try i.reg() << 21)),
        .count => {
            const d = try i.reg();
            const s = try i.reg();
            return i.emit((if (six) alt else b | (d << 16)) | (s << 21) | (d << 11));
        },
        .swab => {
            const d = try i.reg();
            return i.emit(b | (((try i.tryReg()) orelse d) << 16) | (d << 11));
        },
        .ext, .ins => {
            const t = try i.reg();
            const s = try i.reg();
            const dbl = b & 3 == 3;
            const pos = try i.number(0, if (dbl) 63 else 31);
            const n = try i.number(1, if (dbl) 64 else 32);
            if (pos + n > (if (dbl) @as(u32, 64) else 32)) return a.fail("the bits are not all in the register", .{});
            const w = b | (s << 21) | (t << 16);
            if (r[1] == .ext) {
                // dextu: from the upper half; dextm: more than 32 bits
                if (pos > 31) return i.emit((w - 1) | ((n - 1) << 11) | ((pos - 32) << 6));
                if (n > 32) return i.emit((w - 2) | ((n - 33) << 11) | (pos << 6));
                return i.emit(w | ((n - 1) << 11) | (pos << 6));
            }
            const last = pos + n - 1;
            if (pos > 31) return i.emit((w - 1) | ((last - 32) << 11) | ((pos - 32) << 6));
            if (last > 31) return i.emit((w - 2) | ((last - 32) << 11) | (pos << 6));
            return i.emit(w | (last << 11) | (pos << 6));
        },
        .lsa => {
            const d = try i.reg();
            const s = try i.reg();
            const t = try i.reg();
            return i.rrr(b | ((try i.number(1, 4) - 1) << 6), d, s, t);
        },
        .f3 => {
            const d = try i.freg();
            const s = try i.freg();
            if (!i.more()) return i.emit(b | (s << 16) | (d << 11) | (d << 6));
            return i.emit(b | (try i.freg() << 16) | (s << 11) | (d << 6));
        },
        .f2 => {
            const d = try i.freg();
            const s = if (i.more()) try i.freg() else d;
            return i.emit(b | (s << 11) | (d << 6));
        },
        .fr => {
            const d = try i.freg();
            const s = try i.freg();
            return i.emit(b | (try i.reg() << 16) | (s << 11) | (d << 6));
        },
        .movcf => {
            const d = try i.freg();
            const s = try i.freg();
            return i.emit(b | (s << 11) | (d << 6) | (try flagLast(i) << 18));
        },
        .movc => {
            const d = try i.reg();
            const s = try i.reg();
            return i.emit(b | (s << 21) | (d << 11) | (try flagLast(i) << 18));
        },
        .f4 => {
            const d = try i.freg();
            const x = try i.freg();
            const s = try i.freg();
            return i.emit(b | (x << 21) | (try i.freg() << 16) | (s << 11) | (d << 6));
        },
        .from => {
            const t = try i.reg();
            return i.emit(b | (t << 16) | (try i.freg() << 11));
        },
        .to => {
            const t = try i.reg();
            try i.comma();
            const w = i.l.word();
            const n = if (w.len > 1 and w[0] == '$') small(w[1..]) else null;
            return i.emit(b | (t << 16) | ((n orelse return a.fail("not a control register: '{s}'", .{w})) << 11));
        },
        .beq => {
            const s = try i.reg();
            const t = (try i.tryReg()) orelse blk: {
                const e = try i.expr();
                const v = try a.eval(e);
                if (!v.isConst()) return a.fail("the second operand must be a number or a register", .{});
                if (v.off == 0) break :blk 0;
                const t = try i.scratch();
                if (s == t) return a.fail("$at is needed for the number", .{});
                try i.load(t, try i.value(v.off, true));
                break :blk t;
            };
            return i.target(b | (s << 21) | (t << 16));
        },
        .b1 => return i.target(b | (try i.reg() << 21)),
        .bcmp => {
            const s = try i.reg();
            const t = (try i.tryReg()) orelse blk: {
                const e = try i.expr();
                const v = try a.eval(e);
                if (!v.isConst()) return a.fail("the second operand must be a number or a register", .{});
                if (v.off == 0) break :blk 0;
                const t = try i.scratch();
                if (alt == 0 and v.off >= -0x8000 and v.off < 0x8000) {
                    try i.emit(op(10) | (s << 21) | (t << 16) | Inst.half(v.off));
                    return i.target(b | (t << 21));
                }
                if (s == t) return a.fail("$at is needed for the number", .{});
                try i.load(t, try i.value(v.off, true));
                break :blk t;
            };
            const d = try i.scratch();
            const swap = alt & 1 != 0;
            try i.rrr(if (alt & 2 != 0) 0x2b else 0x2a, d, if (swap) t else s, if (swap) s else t);
            return i.target(b | (d << 21));
        },
        .b0 => return i.target(b),
        .bfp => {
            const cc = try flagOf(i);
            return i.target(b | (cc << 18));
        },
        .bf6 => return i.target(b | (try i.freg() << 16)),
        .compact => {
            const e = try i.expr();
            if ((try a.eval(e)).isConst()) return a.fail("a jump needs a label", .{});
            try i.emit(b);
            return a.fixup(.m_pc26, 4, e, -4, 0);
        },
        .jr => {
            const s = try i.reg();
            try i.emit((if (six) alt else b) | (s << 21));
            return i.slot();
        },
        .jalr => {
            const x = try i.reg();
            const s = if (i.more()) try i.reg() else null;
            try i.emit(b | ((s orelse x) << 21) | ((if (s != null) x else 31) << 11));
            try i.slot();
            return if (s == null and x == t9) i.restore() else {};
        },
        .j, .jal => {
            if (try i.tryReg()) |x| {
                if (r[1] == .j) {
                    try i.emit((if (six) @as(u32, 9) else 8) | (x << 21));
                    return i.slot();
                }
                const s = if (i.more()) try i.reg() else null;
                try i.emit(9 | ((s orelse x) << 21) | ((if (s != null) x else 31) << 11));
                try i.slot();
                return if (s == null and x == t9) i.restore() else {};
            }
            const e = try i.expr();
            if (r[1] == .jal and i.mode().pic) {
                try i.symbol(t9, e);
                try i.emit(9 | (t9 << 21) | (31 << 11));
                try i.slot();
                return i.restore();
            }
            if (r[1] == .j and i.mode().pic) {
                // Not further than a branch goes.
                try i.emit(op(4));
                try a.fixup(.m_pc16, 4, e, -4, 0);
                return i.slot();
            }
            const v = try a.eval(e);
            if (v.isConst()) {
                if (v.off & 3 != 0) return a.fail("{d} is no address of an instruction", .{v.off});
                try i.emit(b | (@as(u32, @truncate(@as(u64, @bitCast(v.off >> 2)))) & 0x3ff_ffff));
            } else {
                try i.emit(b);
                try a.fixup(.m_26, 4, e, 0, 0);
            }
            return i.slot();
        },
        .code => {
            const n = if (i.more()) try i.number(0, if (alt == 16) 0x3ff else 0xf_ffff) else 0;
            const m = if (alt == 16 and i.more()) try i.number(0, 0x3ff) else 0;
            return i.emit(b | (n << @as(u5, @intCast(alt))) | (m << 6));
        },
        .trap => {
            const s = try i.reg();
            const t = try i.reg();
            const n = if (i.more()) try i.number(0, 0x3ff) else 0;
            return i.emit(b | (s << 21) | (t << 16) | (n << 6));
        },
        .rdhwr => {
            const t = try i.reg();
            const d = try i.reg();
            const n = if (i.more()) try i.number(0, 7) else 0;
            return i.emit(b | (t << 16) | (d << 11) | (n << 6));
        },
        .cop0 => {
            const t = try i.reg();
            try i.comma();
            const w = i.l.word();
            const n = (if (w.len > 1 and w[0] == '$') small(w[1..]) else null) orelse return a.fail("not a control register: '{s}'", .{w});
            const sel = if (i.more()) try i.number(0, 7) else 0;
            return i.emit(b | (t << 16) | (n << 11) | sel);
        },
        .fixed => return i.emit(b),
        .sync => return i.emit(b | ((if (i.more()) try i.number(0, 31) else 0) << 6)),
        .one => return i.emit(b | ((if (i.more()) try i.reg() else 0) << 16)),
        .not => {
            const d = try i.reg();
            const s = (try i.tryReg()) orelse d;
            return i.rrr(b, d, s, 0);
        },
        .neg => {
            const d = try i.reg();
            const s = (try i.tryReg()) orelse d;
            return i.rrr(b, d, 0, s);
        },
        .abs => {
            const d = try i.reg();
            const s = (try i.tryReg()) orelse d;
            // bgez s, over it; move d, s; subu d, $0, s
            const big = b == 0x2f;
            if (d == s) {
                const t = try i.scratch();
                try i.emit((if (big) @as(u32, 0x3f) else 3) | (s << 16) | (t << 11) | (31 << 6)); // the sign, everywhere
                try i.rrr(0x26, d, s, t);
                return i.rrr(b, d, d, t);
            }
            try i.emit((if (big) @as(u32, 0x3f) else 3) | (s << 16) | (d << 11) | (31 << 6));
            const t = try i.scratch();
            try i.rrr(0x26, t, s, d);
            return i.rrr(b, d, t, d);
        },
        .set => {
            const d = try i.reg();
            const s = try i.reg();
            const t = (try i.tryReg()) orelse blk: {
                const e = try i.expr();
                const v = try a.eval(e);
                if (!v.isConst()) return a.fail("the third operand must be a number or a register", .{});
                if (v.off == 0) break :blk 0;
                const t = try i.scratch();
                try i.load(t, try i.value(v.off, true));
                break :blk t;
            };
            switch (b) {
                0 => {
                    try i.rrr(0x26, d, s, t);
                    return i.emit(op(11) | (d << 21) | (d << 16) | 1);
                },
                1 => {
                    try i.rrr(0x26, d, s, t);
                    return i.rrr(0x2b, d, 0, d);
                },
                3 => return i.rrr(alt, d, t, s),
                else => {
                    try i.rrr(alt, d, if (b == 4) t else s, if (b == 4) s else t);
                    return i.emit(op(14) | (d << 21) | (d << 16) | 1);
                },
            }
        },
        .rot => {
            const d = try i.reg();
            const s = (try i.tryReg()) orelse d;
            if (try i.tryReg()) |t| {
                if (b == 0) return i.emit(6 | (1 << 6) | (t << 21) | (s << 16) | (d << 11));
                const x = try i.scratch();
                try i.rrr(0x23, x, 0, t);
                return i.emit(6 | (1 << 6) | (x << 21) | (s << 16) | (d << 11));
            }
            const n = try i.number(0, 31);
            return i.emit(2 | (1 << 21) | (s << 16) | (d << 11) | ((if (b == 0) n else (32 - n) & 31) << 6));
        },
        .li => {
            const d = try i.reg();
            const e = try i.expr();
            const v = try a.eval(e);
            if (!v.isConst()) return a.fail("li needs a number that is known here", .{});
            return i.load(d, try i.value(v.off, i.wide()));
        },
        .la => {
            const d = try i.reg();
            const m = try i.address();
            const v = try a.eval(m.e);
            const base = m.base orelse 0;
            if (v.isConst()) {
                if (v.off >= -0x8000 and v.off < 0x8000)
                    return i.emit((if (i.wide()) op(0x19) else op(9)) | (base << 21) | (d << 16) | Inst.half(v.off));
                const t = if (d == base) try i.scratch() else d;
                try i.load(t, try i.value(v.off, true));
                return if (base != 0) i.add(d, t, base) else {};
            }
            const t = if (d == base) try i.scratch() else d;
            try i.symbol(t, m.e);
            if (base != 0) return i.add(d, t, base);
        },
    }
}
fn flagLast(i: *Inst) Error!u32 {
    if (!i.more()) return 0;
    try i.comma();
    const w = i.l.word();
    if (w.len == 5 and std.mem.startsWith(u8, w, "$fcc") and w[4] >= '0' and w[4] < '8') return w[4] - '0';
    return i.a.fail("not a flag: '{s}'", .{w});
}

fn setRelease(a: *Asm, o: []const u8, module: bool) Error!bool {
    const all = [_]struct { []const u8, u32 }{
        .{ "mips0", 0 },       .{ "mips1", 0 },      .{ "mips2", 1 },    .{ "mips3", 2 },    .{ "mips4", 3 },     .{ "mips5", 4 },
        .{ "mips32", 5 },      .{ "mips64", 6 },     .{ "mips32r2", 7 }, .{ "mips32r3", 7 }, .{ "mips32r5", 7 },  .{ "mips64r2", 8 },
        .{ "mips64r3", 8 },    .{ "mips64r5", 8 },   .{ "mips32r6", 9 }, .{ "mips64r6", 10 },
        .{ "arch=mips32", 5 }, .{ "arch=mips64", 6 }, .{ "arch=mips32r2", 7 }, .{ "arch=mips64r2", 8 }, .{ "arch=mips32r6", 9 }, .{ "arch=mips64r6", 10 },
    };
    for (all) |x| if (eql(u8, x[0], o)) {
        if (!eql(u8, o, "mips0")) a.mips.now.six = x[1] >= 9;
        if (module) a.flags = (a.flags & 0x0fff_ffff) | (x[1] << 28);
        return true;
    };
    return false;
}

pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    const m = &a.mips;
    var i: Inst = .{ .a = a, .l = l };
    const D_ = enum { set, module, option, abicalls, cpload, cprestore, cpsetup, cpreturn, cpadd, ent, aent, end, frame, mask, fmask, gpword, gpdword, dtprelword, dtpreldword, tprelword, tpreldword, dword, nan, insn, gnu_attribute };
    const d = std.meta.stringToEnum(D_, w[1..]) orelse return false;
    switch (d) {
        .set => {
            const start = l.i;
            const o = l.rest();
            if (eql(u8, o, "reorder")) m.now.reorder = true else if (eql(u8, o, "noreorder")) m.now.reorder = false else if (eql(u8, o, "at")) m.now.at = true else if (eql(u8, o, "noat") or std.mem.startsWith(u8, o, "at=")) m.now.at = false else if (eql(u8, o, "push")) {
                if (m.depth == m.stack.len) return a.fail("too many '.set push'", .{});
                m.stack[m.depth] = m.now;
                m.depth += 1;
            } else if (eql(u8, o, "pop")) {
                if (m.depth == 0) return a.fail("'.set pop' without '.set push'", .{});
                m.depth -= 1;
                m.now = m.stack[m.depth];
            } else if (try setRelease(a, o, false)) {} else {
                const plain = [_][]const u8{ "macro", "nomacro", "nomips16", "nomicromips", "hardfloat", "softfloat", "fp=32", "fp=xx", "fp=64", "oddspreg", "nooddspreg", "sym32", "nosym32", "volatile", "novolatile", "move", "nomove", "bopt", "nobopt", "mt", "msa", "dsp", "dspr2", "virt", "crc", "ginv" };
                for (plain) |p| {
                    if (eql(u8, p, o)) break;
                } else {
                    // `.set name, value`
                    l.i = start;
                    return false;
                }
            }
            return true;
        },
        .module, .option, .nan => {
            const o = l.rest();
            if (d == .nan) {
                if (eql(u8, o, "2008")) a.flags |= 0x400 else if (eql(u8, o, "legacy")) a.flags &= ~@as(u32, 0x400) else return a.fail("unknown kind of NaN '{s}'", .{o});
            } else if (d == .module) {
                if (try setRelease(a, o, true)) return true;
                if (eql(u8, o, "fp=64")) a.flags |= 0x200;
            } else if (eql(u8, o, "pic0")) {
                m.now.pic = false;
                a.flags &= ~@as(u32, 2);
            } else if (eql(u8, o, "pic2") or eql(u8, o, "pic1")) {
                m.now.pic = true;
                a.flags |= 6;
            }
            return true;
        },
        .abicalls => {
            m.now.pic = true;
            a.flags |= 6;
        },
        .cpload => {
            const s = try i.reg();
            if (!i.wide() and m.now.pic) {
                const e = try a.refer(try a.symbol("_gp_disp"));
                try i.emit(op(15) | (gp << 16));
                try a.fixup(.m_16, 4, try a.node(.{ .op = .wrap, .a = e, .mod = .hi }), 0, 0);
                try i.emit(op(9) | (gp << 21) | (gp << 16));
                try a.fixup(.m_16, 4, try a.node(.{ .op = .wrap, .a = e, .mod = .lo }), 0, 0);
                try i.rrr(0x21, gp, gp, s);
            }
        },
        .cprestore => {
            const v = try a.absolute(l);
            if (v < 0 or v > 0x7fff) return a.fail("{d} is no place for $gp", .{v});
            m.restore = v;
            if (!i.wide() and m.now.pic) try i.emit(op(0x2b) | (sp << 21) | (gp << 16) | Inst.half(v));
        },
        .cpsetup => {
            const s = try i.reg();
            const save = try i.tryReg();
            const at = if (save == null) try i.number(-0x8000, 0x7fff) else 0;
            const e = try i.expr();
            m.saved = .no;
            if (i.wide() and m.now.pic) {
                if (save) |x| {
                    try i.rrr(0x25, x, gp, 0);
                    m.saved = .{ .reg = x };
                } else {
                    try i.emit(op(0x3f) | (sp << 21) | (gp << 16) | (at & 0xffff));
                    m.saved = .{ .at = @as(i32, @bitCast(at)) };
                }
                try i.emit(op(15) | (gp << 16));
                try a.fixup(.m_16, 4, try a.node(.{ .op = .wrap, .a = e, .mod = .gp_neg_hi }), 0, 0);
                try i.emit(op(0x19) | (gp << 21) | (gp << 16));
                try a.fixup(.m_16, 4, try a.node(.{ .op = .wrap, .a = e, .mod = .gp_neg_lo }), 0, 0);
                try i.rrr(0x2d, gp, gp, s);
            }
        },
        .cpreturn => switch (m.saved) {
            .no => {},
            .reg => |x| try i.rrr(0x25, gp, x, 0),
            .at => |x| try i.emit(op(0x37) | (sp << 21) | (gp << 16) | Inst.half(x)),
        },
        .cpadd => {
            const s = try i.reg();
            if (m.now.pic) try i.add(s, s, gp);
        },
        .ent => {
            m.restore = null;
            // The name is a function.
            const s = a.symbols.at(try a.symbol(try a.name(l)));
            if (s.kind == .none) s.kind = .func;
            _ = l.rest();
        },
        .end, .aent, .frame, .mask, .fmask, .gnu_attribute, .insn => _ = l.rest(),
        .gpword, .gpdword, .dtprelword, .dtpreldword, .tprelword, .tpreldword => while (true) {
            const e = try a.expr(l);
            const size: u8 = switch (d) {
                .gpword, .dtprelword, .tprelword => 4,
                else => 8,
            };
            const mod: Mod = switch (d) {
                .gpword, .gpdword => .gp_rel,
                .dtprelword, .dtpreldword => .dtprel_lo,
                else => .tprel_lo,
            };
            try a.data(try a.node(.{ .op = .wrap, .a = e, .mod = mod }), size);
            if (!l.eat(',')) break;
        },
        .dword => while (true) {
            try a.data(try a.expr(l), 8);
            if (!l.eat(',')) break;
        },
    }
    if (!l.done()) return a.fail("unexpected '{s}' after {s}", .{ l.rest(), w });
    return true;
}

pub fn relocation(a: *Asm, kind: Fix, mod: Mod) Error!Asm.Relocation {
    const no: u32 = 0xffff_ffff;
    const k: u32 = switch (kind) {
        .m_pc16 => if (mod == .none) 10 else no,
        .m_pc19 => if (mod == .none) 63 else no,
        .m_pc21 => if (mod == .none) 60 else no,
        .m_pc26 => if (mod == .none) 61 else no,
        .m_26 => if (mod == .none) 4 else no,
        .m_16 => switch (mod) {
            .hi => 5,
            .lo => 6,
            .gp_rel => 7,
            .got => 9,
            .call16 => 11,
            .got_disp => 19,
            .got_page16 => 20,
            .got_ofst => 21,
            .got_hi => 22,
            .got_lo => 23,
            .higher => 28,
            .highest => 29,
            .call_hi => 30,
            .call_lo => 31,
            .tlsgd => 42,
            .tlsldm => 43,
            .dtprel_hi => 44,
            .dtprel_lo => 45,
            .gottprel => 46,
            .tprel_hi => 49,
            .tprel_lo => 50,
            .pcrel_hi => 64,
            .pcrel_lo => 65,
            // R_MIPS_GPREL16, R_MIPS_SUB, and one half: three in one, as only 64 bits have them.
            .gp_neg_hi => if (a.arch().is64()) 7 | (24 << 8) | (5 << 16) else no,
            .gp_neg_lo => if (a.arch().is64()) 7 | (24 << 8) | (6 << 16) else no,
            .none => 1,
            else => no,
        },
        else => no,
    };
    if (k == no) return a.fail("this instruction cannot hold such an address", .{});
    const by_symbol = switch (mod) {
        .call16, .got_disp, .got_hi, .got_lo, .call_hi, .call_lo, .tlsgd, .tlsldm, .dtprel_hi, .dtprel_lo, .gottprel, .tprel_hi, .tprel_lo => true,
        else => false,
    };
    return .{ .kind = k, .by_symbol = by_symbol };
}

pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    switch (mod) {
        .none => switch (kind) {
            .d32 => return 2,
            .d64 => return 18,
            .p32 => return 248,
            else => {},
        },
        .gp_rel => switch (kind) {
            .d32 => return 12,
            // GPREL32 and then R_MIPS_64: all 64 bits of it.
            .d64 => return 12 | (18 << 8),
            else => {},
        },
        .dtprel_lo => if (kind == .d32) return 39 else if (kind == .d64) return 41,
        .tprel_lo => if (kind == .d32) return 47 else if (kind == .d64) return 48,
        else => {},
    }
    return a.unsupported("there is no relocation for this value", .{});
}

pub fn patch(a: *Asm, f: *const Fixup, b: []u8, x: i64, mod: Mod) Error!void {
    const order: std.lang.Endian = if (a.arch().isBig()) .big else .little;
    const p = b[0..4];
    var w = std.mem.readInt(u32, p, order);
    const v: u32 = @truncate(@as(u64, @bitCast(x)));
    switch (f.kind) {
        .m_pc16 => {
            if (x < -0x20000 or x > 0x1ffff or x & 3 != 0) return a.fail("the target of this branch is too far away", .{});
            w |= (v >> 2) & 0xffff;
        },
        .m_pc19 => {
            if (x < -0x10_0000 or x > 0xf_ffff or x & 3 != 0) return a.fail("this address is too far away", .{});
            w |= (v >> 2) & 0x7_ffff;
        },
        .m_pc21 => {
            if (x < -0x40_0000 or x > 0x3f_ffff or x & 3 != 0) return a.fail("the target of this branch is too far away", .{});
            w |= (v >> 2) & 0x1f_ffff;
        },
        .m_pc26 => {
            if (x < -0x800_0000 or x > 0x7ff_ffff or x & 3 != 0) return a.fail("the target of this jump is too far away", .{});
            w |= (v >> 2) & 0x3ff_ffff;
        },
        .m_16 => switch (mod) {
            .hi => w |= Inst.half((x +% 0x8000) >> 16),
            .lo => w |= Inst.half(x),
            .higher => w |= Inst.half((x +% 0x8000_8000) >> 32),
            .highest => w |= Inst.half((x +% 0x8000_8000_8000) >> 48),
            .none => {
                if (x < (if (f.aux != 0) @as(i64, 0) else -0x8000) or x > (if (f.aux != 0) @as(i64, 0xffff) else 0x7fff)) return a.fail("{d} does not fit in 16 bits", .{x});
                w |= Inst.half(x);
            },
            else => return a.fail("this instruction cannot hold such a number", .{}),
        },
        else => return a.fail("the value cannot be put here", .{}),
    }
    std.mem.writeInt(u32, p, w, order);
}
