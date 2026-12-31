//! Instructions of PowerPC, of 32 and of 64 bits and with either order of bytes: the user's part
//! of the architecture and the usual simplified names; the vectors, decimal numbers and what is
//! rare are in powerpc_more.sig. Registers are r3 or %r3, or only a number.
//!
//! An operator belongs to the whole expression in front of it: `.TOC.-1b@ha`.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const beyond = @import("powerpc_more.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Mod = core.Mod;
const none = types.none;
const eql = std.mem.eql;

/// `w` is `prefix` and a number below `n`.
pub fn numbered(w: []const u8, prefix: []const u8, n: u32) ?u32 {
    if (!std.mem.startsWith(u8, w, prefix)) return null;
    const d = w[prefix.len..];
    if (d.len == 0 or d.len > 2 or (d.len == 2 and d[0] == '0')) return null;
    for (d) |c| if (c < '0' or c > '9') return null;
    const x = std.fmt.parseInt(u32, d, 10) catch return null;
    return if (x < n) x else null;
}
pub fn general(w: []const u8) ?u32 {
    if (eql(u8, w, "sp")) return 1;
    if (eql(u8, w, "toc") or eql(u8, w, "rtoc")) return 2;
    return numbered(w, "r", 32);
}
pub fn float(w: []const u8) ?u32 {
    return numbered(w, "f", 32) orelse numbered(w, "fr", 32);
}

/// As the unwind tables number them.
pub fn dwarf(w: []const u8) ?u32 {
    if (general(w)) |n| return n;
    if (float(w)) |n| return 32 + n;
    if (numbered(w, "cr", 8)) |n| return 68 + n;
    if (numbered(w, "v", 32)) |n| return 77 + n;
    if (eql(u8, w, "lr")) return 65;
    if (eql(u8, w, "ctr")) return 66;
    if (eql(u8, w, "xer")) return 76;
    return null;
}
/// 0 to 31 general, 32 to 63 floating-point registers; null: none that holds an operand.
pub fn register(w: []const u8) ?u32 {
    return general(w) orelse if (float(w)) |n| 32 + n else null;
}

const operators = std.StaticStringMap(Mod).initComptime(.{
    .{ "l", .p_l },                       .{ "h", .p_h },                       .{ "ha", .p_ha },
    .{ "high", .p_high },                 .{ "higha", .p_higha },               .{ "higher", .p_higher },
    .{ "highera", .p_highera },           .{ "highest", .p_highest },           .{ "highesta", .p_highesta },
    .{ "toc", .p_toc },                   .{ "toc@l", .p_toc_l },               .{ "toc@h", .p_toc_h },
    .{ "toc@ha", .p_toc_ha },             .{ "got", .p_got },                   .{ "got@l", .p_got_l },
    .{ "got@h", .p_got_h },               .{ "got@ha", .p_got_ha },             .{ "tprel", .p_tprel },
    .{ "tprel@l", .p_tprel_l },           .{ "tprel@h", .p_tprel_h },           .{ "tprel@ha", .p_tprel_ha },
    .{ "tprel@higher", .p_tprel_higher }, .{ "tprel@highera", .p_tprel_highera }, .{ "tprel@highest", .p_tprel_highest },
    .{ "tprel@highesta", .p_tprel_highesta }, .{ "dtprel", .p_dtprel },         .{ "dtprel@l", .p_dtprel_l },
    .{ "dtprel@h", .p_dtprel_h },         .{ "dtprel@ha", .p_dtprel_ha },       .{ "got@tprel", .p_got_tprel },
    .{ "got@tprel@l", .p_got_tprel_l },   .{ "got@tprel@h", .p_got_tprel_h },   .{ "got@tprel@ha", .p_got_tprel_ha },
    .{ "got@tlsgd", .p_got_tlsgd },       .{ "got@tlsgd@l", .p_got_tlsgd_l },   .{ "got@tlsgd@h", .p_got_tlsgd_h },
    .{ "got@tlsgd@ha", .p_got_tlsgd_ha }, .{ "got@tlsld", .p_got_tlsld },       .{ "got@tlsld@l", .p_got_tlsld_l },
    .{ "got@tlsld@h", .p_got_tlsld_h },   .{ "got@tlsld@ha", .p_got_tlsld_ha }, .{ "tls", .p_tls },
    .{ "tlsgd", .p_tlsgd },               .{ "tlsld", .p_tlsld },               .{ "plt", .plt },
    .{ "local", .p_local },               .{ "notoc", .p_notoc },               .{ "dtpmod", .p_dtpmod },
    .{ "pcrel", .p_pcrel },               .{ "got@pcrel", .p_got_pcrel },
    .{ "tocbase", .p_tocbase },
});

/// The operators behind an expression.
pub fn suffix(a: *Asm, l: *Lex, e: u32) Error!u32 {
    if (l.at(0) != '@') return e;
    const start = l.i + 1;
    while (l.at(0) == '@') {
        l.i += 1;
        if (l.word().len == 0) return a.fail("an operator is missing after '@'", .{});
    }
    var buf: [32]u8 = undefined;
    const t = l.s[start..l.i];
    if (t.len > buf.len) return a.unsupported("unknown operator '@{s}'", .{t});
    for (buf[0..t.len], t) |*o, c| o.* = std.ascii.toLower(c);
    const m = operators.get(buf[0..t.len]) orelse return a.unsupported("unknown operator '@{s}'", .{t});
    return a.node(.{ .op = .wrap, .a = e, .mod = m });
}

/// What an operator makes of a number; null: it needs a symbol.
fn part(x: i64, m: Mod) ?i64 {
    const u: u64 = @bitCast(x);
    const how: struct { u6, bool } = switch (m) {
        .p_l => .{ 0, false },
        .p_h, .p_high => .{ 16, false },
        .p_ha, .p_higha => .{ 16, true },
        .p_higher => .{ 32, false },
        .p_highera => .{ 32, true },
        .p_highest => .{ 48, false },
        .p_highesta => .{ 48, true },
        else => return null,
    };
    return @as(i16, @bitCast(@as(u16, @truncate((if (how[1]) u +% 0x8000 else u) >> how[0]))));
}

const Row = struct {
    []const u8,
    u32,
    /// How the operands are written, a letter for each; `operand` has them.
    []const u8,
    /// 1: also with a dot, which sets the lowest bit; 2: only on 64 bits.
    u8,
};
fn p(first: u32, more: u32) u32 {
    return (first << 26) | (more << 1);
}
/// Vectors: the number is at the end.
fn vx(more: u32) u32 {
    return (4 << 26) | more;
}
fn xx(more: u32) u32 {
    return (60 << 26) | (more << 3);
}

const rows = [_]Row{
    // With a constant
    .{ "addi", p(14, 0), "DAi", 0 },          .{ "addis", p(15, 0), "DAI", 0 },         .{ "addic", p(12, 0), "DAi", 0 },
    .{ "addic.", p(13, 0), "DAi", 0 },        .{ "mulli", p(7, 0), "DAi", 0 },          .{ "subfic", p(8, 0), "DAi", 0 },
    .{ "subi", p(14, 0), "DAg", 0 },          .{ "subis", p(15, 0), "DAg", 0 },         .{ "subic", p(12, 0), "DAg", 0 },
    .{ "subic.", p(13, 0), "DAg", 0 },        .{ "li", p(14, 0), "Di", 0 },             .{ "lis", p(15, 0), "DI", 0 },
    .{ "la", p(14, 0), "Dm", 0 },             .{ "ori", p(24, 0), "ADu", 0 },           .{ "oris", p(25, 0), "ADu", 0 },
    .{ "xori", p(26, 0), "ADu", 0 },          .{ "xoris", p(27, 0), "ADu", 0 },         .{ "andi.", p(28, 0), "ADu", 0 },
    .{ "andis.", p(29, 0), "ADu", 0 },
    // Registers
    .{ "add", p(31, 266), "DAB", 1 },      .{ "addo", p(31, 778), "DAB", 1 },     .{ "subf", p(31, 40), "DAB", 1 },
    .{ "sub", p(31, 40), "DBA", 1 },       .{ "subfo", p(31, 552), "DAB", 1 },    .{ "neg", p(31, 104), "DA", 1 },
    .{ "mullw", p(31, 235), "DAB", 1 },    .{ "mulhw", p(31, 75), "DAB", 1 },     .{ "mulhwu", p(31, 11), "DAB", 1 },
    .{ "mulld", p(31, 233), "DAB", 3 },    .{ "mulhd", p(31, 73), "DAB", 3 },     .{ "mulhdu", p(31, 9), "DAB", 3 },
    .{ "divw", p(31, 491), "DAB", 1 },     .{ "divwu", p(31, 459), "DAB", 1 },    .{ "divd", p(31, 489), "DAB", 3 },
    .{ "divdu", p(31, 457), "DAB", 3 },    .{ "divwe", p(31, 427), "DAB", 1 },    .{ "divweu", p(31, 395), "DAB", 1 },
    .{ "divde", p(31, 425), "DAB", 3 },    .{ "divdeu", p(31, 393), "DAB", 3 },   .{ "addc", p(31, 10), "DAB", 1 },
    .{ "adde", p(31, 138), "DAB", 1 },     .{ "subfc", p(31, 8), "DAB", 1 },      .{ "subc", p(31, 8), "DBA", 1 },
    .{ "subfe", p(31, 136), "DAB", 1 },    .{ "addze", p(31, 202), "DA", 1 },     .{ "subfze", p(31, 200), "DA", 1 },
    .{ "addme", p(31, 234), "DA", 1 },     .{ "subfme", p(31, 232), "DA", 1 },    .{ "and", p(31, 28), "ADB", 1 },
    .{ "or", p(31, 444), "ADB", 1 },       .{ "xor", p(31, 316), "ADB", 1 },      .{ "nand", p(31, 476), "ADB", 1 },
    .{ "nor", p(31, 124), "ADB", 1 },      .{ "eqv", p(31, 284), "ADB", 1 },      .{ "andc", p(31, 60), "ADB", 1 },
    .{ "orc", p(31, 412), "ADB", 1 },      .{ "mr", p(31, 444), "Aj", 1 },        .{ "not", p(31, 124), "Aj", 1 },
    .{ "extsb", p(31, 954), "AD", 1 },     .{ "extsh", p(31, 922), "AD", 1 },     .{ "extsw", p(31, 986), "AD", 3 },
    .{ "cntlzw", p(31, 26), "AD", 1 },     .{ "cntlzd", p(31, 58), "AD", 3 },     .{ "cnttzw", p(31, 538), "AD", 1 },
    .{ "cnttzd", p(31, 570), "AD", 3 },    .{ "popcntb", p(31, 122), "AD", 0 },      .{ "popcntw", p(31, 378), "AD", 0 },
    .{ "popcntd", p(31, 506), "AD", 2 },   .{ "prtyw", p(31, 154), "AD", 0 },        .{ "prtyd", p(31, 186), "AD", 2 },
    .{ "cmpb", p(31, 508), "ADB", 0 },        .{ "bpermd", p(31, 252), "ADB", 2 },   .{ "modsw", p(31, 779), "DAB", 0 },
    .{ "moduw", p(31, 267), "DAB", 0 },       .{ "modsd", p(31, 777), "DAB", 2 },    .{ "modud", p(31, 265), "DAB", 2 },
    .{ "isel", p(31, 15), "DABz", 0 },        .{ "isellt", p(31, 15), "DAB", 0 },       .{ "iselgt", p(31, 15) | (1 << 6), "DAB", 0 },
    .{ "iseleq", p(31, 15) | (2 << 6), "DAB", 0 },
    // Shifts
    .{ "slw", p(31, 24), "ADB", 1 },       .{ "srw", p(31, 536), "ADB", 1 },      .{ "sraw", p(31, 792), "ADB", 1 },
    .{ "srawi", p(31, 824), "ADs", 1 },    .{ "sld", p(31, 27), "ADB", 3 },       .{ "srd", p(31, 539), "ADB", 3 },
    .{ "srad", p(31, 794), "ADB", 3 },     .{ "sradi", p(31, 826), "ADS", 3 },    .{ "rlwinm", p(21, 0), "ADshe", 1 },
    .{ "rlwimi", p(20, 0), "ADshe", 1 },   .{ "rlwnm", p(23, 0), "ADBhe", 1 },    .{ "rotlw", p(23, 31), "ADB", 1 },
    .{ "rldicl", p(30, 0), "ADSH", 3 },    .{ "rldicr", p(30, 2), "ADSH", 3 },    .{ "rldic", p(30, 4), "ADSH", 3 },
    .{ "rldimi", p(30, 6), "ADSH", 3 },    .{ "rldcl", p(30, 8), "ADBH", 3 },     .{ "rldcr", p(30, 9), "ADBH", 3 },
    .{ "rotld", p(30, 8), "ADB", 3 },
    // Comparisons
    .{ "cmpw", p(31, 0), "oAB", 0 },          .{ "cmplw", p(31, 32), "oAB", 0 },        .{ "cmpd", p(31, 0) | (1 << 21), "oAB", 2 },
    .{ "cmpld", p(31, 32) | (1 << 21), "oAB", 2 }, .{ "cmpwi", p(11, 0), "oAi", 0 }, .{ "cmplwi", p(10, 0), "oAu", 0 },
    .{ "cmpdi", p(11, 0) | (1 << 21), "oAi", 2 }, .{ "cmpldi", p(10, 0) | (1 << 21), "oAu", 2 }, .{ "cmp", p(31, 0), "RKAB", 0 },
    .{ "cmpl", p(31, 32), "RKAB", 0 },        .{ "cmpi", p(11, 0), "RKAi", 0 },         .{ "cmpli", p(10, 0), "RKAu", 0 },
    .{ "setb", p(31, 128), "Dr", 0 },
    // Conditions
    .{ "crand", p(19, 257), "pqt", 0 },       .{ "cror", p(19, 449), "pqt", 0 },        .{ "crxor", p(19, 193), "pqt", 0 },
    .{ "crnand", p(19, 225), "pqt", 0 },      .{ "crnor", p(19, 33), "pqt", 0 },        .{ "creqv", p(19, 289), "pqt", 0 },
    .{ "crandc", p(19, 129), "pqt", 0 },      .{ "crorc", p(19, 417), "pqt", 0 },       .{ "crclr", p(19, 193), "O", 0 },
    .{ "crset", p(19, 289), "O", 0 },         .{ "crmove", p(19, 449), "pU", 0 },       .{ "crnot", p(19, 33), "pU", 0 },
    .{ "mcrf", p(19, 0), "Rr", 0 },           .{ "mfcr", p(31, 19), "D", 0 },           .{ "mtcr", p(31, 144) | (0xff << 12), "D", 0 },
    .{ "mtcrf", p(31, 144), "fD", 0 },        .{ "mfocrf", p(31, 19) | (1 << 20), "Df", 0 }, .{ "mtocrf", p(31, 144) | (1 << 20), "fD", 0 },
    // Special registers
    .{ "mfspr", p(31, 339), "DP", 0 },        .{ "mtspr", p(31, 467), "PD", 0 },        .{ "mftb", p(31, 371) | (12 << 16) | (8 << 11), "D", 0 },
    .{ "mftbl", p(31, 371) | (12 << 16) | (8 << 11), "D", 0 }, .{ "mftbu", p(31, 371) | (13 << 16) | (8 << 11), "D", 0 },
    .{ "mfmsr", p(31, 83), "D", 0 },          .{ "mtmsr", p(31, 146), "D", 0 },         .{ "mtmsrd", p(31, 178), "D", 2 },
    // Memory
    .{ "lbz", p(34, 0), "Dm", 0 },            .{ "lbzu", p(35, 0), "Dm", 0 },           .{ "lhz", p(40, 0), "Dm", 0 },
    .{ "lhzu", p(41, 0), "Dm", 0 },           .{ "lha", p(42, 0), "Dm", 0 },            .{ "lhau", p(43, 0), "Dm", 0 },
    .{ "lwz", p(32, 0), "Dm", 0 },            .{ "lwzu", p(33, 0), "Dm", 0 },           .{ "lwa", p(58, 1), "DM", 2 },
    .{ "ld", p(58, 0), "DM", 2 },          .{ "ldu", p(58, 0) | 1, "DM", 2 },     .{ "stb", p(38, 0), "Dm", 0 },
    .{ "stbu", p(39, 0), "Dm", 0 },           .{ "sth", p(44, 0), "Dm", 0 },            .{ "sthu", p(45, 0), "Dm", 0 },
    .{ "stw", p(36, 0), "Dm", 0 },            .{ "stwu", p(37, 0), "Dm", 0 },           .{ "std", p(62, 0), "DM", 2 },
    .{ "stdu", p(62, 0) | 1, "DM", 2 },    .{ "lmw", p(46, 0), "Dm", 0 },            .{ "stmw", p(47, 0), "Dm", 0 },
    .{ "stq", p(62, 1), "DM", 2 },         .{ "lbzx", p(31, 87), "DAB", 0 },         .{ "lbzux", p(31, 119), "DAB", 0 },
    .{ "lhzx", p(31, 279), "DAB", 0 },        .{ "lhzux", p(31, 311), "DAB", 0 },       .{ "lhax", p(31, 343), "DAB", 0 },
    .{ "lhaux", p(31, 375), "DAB", 0 },       .{ "lwzx", p(31, 23), "DAB", 0 },         .{ "lwzux", p(31, 55), "DAB", 0 },
    .{ "lwax", p(31, 341), "DAB", 2 },     .{ "lwaux", p(31, 373), "DAB", 2 },    .{ "ldx", p(31, 21), "DAB", 2 },
    .{ "ldux", p(31, 53), "DAB", 2 },      .{ "stbx", p(31, 215), "DAB", 0 },        .{ "stbux", p(31, 247), "DAB", 0 },
    .{ "sthx", p(31, 407), "DAB", 0 },        .{ "sthux", p(31, 439), "DAB", 0 },       .{ "stwx", p(31, 151), "DAB", 0 },
    .{ "stwux", p(31, 183), "DAB", 0 },       .{ "stdx", p(31, 149), "DAB", 2 },     .{ "stdux", p(31, 181), "DAB", 2 },
    .{ "lhbrx", p(31, 790), "DAB", 0 },       .{ "lwbrx", p(31, 534), "DAB", 0 },       .{ "ldbrx", p(31, 532), "DAB", 2 },
    .{ "sthbrx", p(31, 918), "DAB", 0 },      .{ "stwbrx", p(31, 662), "DAB", 0 },      .{ "stdbrx", p(31, 660), "DAB", 2 },
    .{ "lswi", p(31, 597), "DAk", 0 },        .{ "stswi", p(31, 725), "DAk", 0 },       .{ "lswx", p(31, 533), "DAB", 0 },
    .{ "stswx", p(31, 661), "DAB", 0 },
    // In one step
    .{ "lbarx", p(31, 52), "DAB!", 0 },       .{ "lharx", p(31, 116), "DAB!", 0 },      .{ "lwarx", p(31, 20), "DAB!", 0 },
    .{ "ldarx", p(31, 84), "DAB!", 2 },    .{ "lqarx", p(31, 276), "DAB!", 2 },   .{ "stbcx.", p(31, 694) | 1, "DAB", 0 },
    .{ "sthcx.", p(31, 726) | 1, "DAB", 0 },  .{ "stwcx.", p(31, 150) | 1, "DAB", 0 },  .{ "stdcx.", p(31, 214) | 1, "DAB", 2 },
    .{ "stqcx.", p(31, 182) | 1, "DAB", 2 }, .{ "hwsync", p(31, 598), "", 0 },
    .{ "msync", p(31, 598), "", 0 },          .{ "lwsync", p(31, 598) | (1 << 21), "", 0 }, .{ "ptesync", p(31, 598) | (2 << 21), "", 0 },
    .{ "eieio", p(31, 854), "", 0 },          .{ "isync", p(19, 150), "", 0 },
    .{ "dcbst", p(31, 54), "AB", 0 },
    .{ "dcbi", p(31, 470), "AB", 0 },         .{ "dcbz", p(31, 1014), "AB", 0 },        .{ "icbi", p(31, 982), "AB", 0 },
    // The rest
    .{ "sc", 0x4400_0002, "", 0 },            .{ "nop", p(24, 0), "", 0 },              .{ "trap", p(31, 4) | (31 << 21), "", 0 },
    .{ "tw", p(31, 4), "nAB", 0 },            .{ "td", p(31, 68), "nAB", 2 },        .{ "twi", p(3, 0), "nAi", 0 },
    .{ "tdi", p(2, 0), "nAi", 2 },         .{ "rfi", p(19, 50), "", 0 },             .{ "rfid", p(19, 18), "", 2 },
    .{ "bc", p(16, 0), "nqL", 0 },            .{ "bcl", p(16, 0) | 1, "nqL", 0 },       .{ "bclr", p(19, 16), "nq", 0 },
    .{ "bclrl", p(19, 16) | 1, "nq", 0 },     .{ "bcctr", p(19, 528), "nq", 0 },        .{ "bcctrl", p(19, 528) | 1, "nq", 0 },
    // Floats
    .{ "lfs", p(48, 0), "dm", 0 },            .{ "lfsu", p(49, 0), "dm", 0 },           .{ "lfd", p(50, 0), "dm", 0 },
    .{ "lfdu", p(51, 0), "dm", 0 },           .{ "stfs", p(52, 0), "dm", 0 },           .{ "stfsu", p(53, 0), "dm", 0 },
    .{ "stfd", p(54, 0), "dm", 0 },           .{ "stfdu", p(55, 0), "dm", 0 },          .{ "lfsx", p(31, 535), "dAB", 0 },
    .{ "lfsux", p(31, 567), "dAB", 0 },       .{ "lfdx", p(31, 599), "dAB", 0 },        .{ "lfdux", p(31, 631), "dAB", 0 },
    .{ "stfsx", p(31, 663), "dAB", 0 },       .{ "stfsux", p(31, 695), "dAB", 0 },      .{ "stfdx", p(31, 727), "dAB", 0 },
    .{ "stfdux", p(31, 759), "dAB", 0 },      .{ "stfiwx", p(31, 983), "dAB", 0 },      .{ "lfiwax", p(31, 855), "dAB", 0 },
    .{ "lfiwzx", p(31, 887), "dAB", 0 },      .{ "fadd", p(63, 21), "dab", 1 },      .{ "fadds", p(59, 21), "dab", 1 },
    .{ "fsub", p(63, 20), "dab", 1 },      .{ "fsubs", p(59, 20), "dab", 1 },     .{ "fmul", p(63, 25), "dac", 1 },
    .{ "fmuls", p(59, 25), "dac", 1 },     .{ "fdiv", p(63, 18), "dab", 1 },      .{ "fdivs", p(59, 18), "dab", 1 },
    .{ "fmadd", p(63, 29), "dacb", 1 },    .{ "fmadds", p(59, 29), "dacb", 1 },   .{ "fmsub", p(63, 28), "dacb", 1 },
    .{ "fmsubs", p(59, 28), "dacb", 1 },   .{ "fnmadd", p(63, 31), "dacb", 1 },   .{ "fnmadds", p(59, 31), "dacb", 1 },
    .{ "fnmsub", p(63, 30), "dacb", 1 },   .{ "fnmsubs", p(59, 30), "dacb", 1 },  .{ "fsel", p(63, 23), "dacb", 1 },
    .{ "fsqrt", p(63, 22), "db", 1 },      .{ "fsqrts", p(59, 22), "db", 1 },     .{ "fre", p(63, 24), "db", 1 },
    .{ "fres", p(59, 24), "db", 1 },       .{ "frsqrte", p(63, 26), "db", 1 },    .{ "frsqrtes", p(59, 26), "db", 1 },
    .{ "fmr", p(63, 72), "db", 1 },        .{ "fneg", p(63, 40), "db", 1 },       .{ "fabs", p(63, 264), "db", 1 },
    .{ "fnabs", p(63, 136), "db", 1 },     .{ "fcpsgn", p(63, 8), "dab", 1 },     .{ "frsp", p(63, 12), "db", 1 },
    .{ "frin", p(63, 392), "db", 1 },      .{ "friz", p(63, 424), "db", 1 },      .{ "frip", p(63, 456), "db", 1 },
    .{ "frim", p(63, 488), "db", 1 },      .{ "fctid", p(63, 814), "db", 1 },     .{ "fctidz", p(63, 815), "db", 1 },
    .{ "fctidu", p(63, 942), "db", 1 },    .{ "fctiduz", p(63, 943), "db", 1 },   .{ "fctiw", p(63, 14), "db", 1 },
    .{ "fctiwz", p(63, 15), "db", 1 },     .{ "fctiwu", p(63, 142), "db", 1 },    .{ "fctiwuz", p(63, 143), "db", 1 },
    .{ "fcfid", p(63, 846), "db", 1 },     .{ "fcfidu", p(63, 974), "db", 1 },    .{ "fcfids", p(59, 846), "db", 1 },
    .{ "fcfidus", p(59, 974), "db", 1 },   .{ "fcmpu", p(63, 0), "Rab", 0 },         .{ "fcmpo", p(63, 32), "Rab", 0 },
    .{ "mffs", p(63, 583), "d", 1 },       .{ "mtfsf", p(63, 711), "Fb", 1 },     .{ "mtfsb0", p(63, 70), "n", 1 },
    .{ "mtfsb1", p(63, 38), "n", 1 },      .{ "mcrfs", p(63, 64), "Rr", 0 },         .{ "mtfsfi", p(63, 134), "RE", 1 },
    // Between the two kinds
    .{ "mtvsrd", p(31, 179), "XA", 2 },    .{ "mfvsrd", p(31, 51), "AX", 2 },     .{ "mtvsrwa", p(31, 211), "XA", 0 },
    .{ "mtvsrwz", p(31, 243), "XA", 0 },      .{ "mfvsrwz", p(31, 115), "AX", 0 },      .{ "mtfprd", p(31, 179), "dA", 2 },
    .{ "mffprd", p(31, 51), "Ad", 2 },     .{ "mtfprwa", p(31, 211), "dA", 0 },      .{ "mtfprwz", p(31, 243), "dA", 0 },
    .{ "mffprwz", p(31, 115), "Ad", 0 },
    // Vectors
    .{ "lvx", p(31, 103), "vAB", 0 },         .{ "lvxl", p(31, 359), "vAB", 0 },        .{ "lvebx", p(31, 7), "vAB", 0 },
    .{ "lvehx", p(31, 39), "vAB", 0 },        .{ "lvewx", p(31, 71), "vAB", 0 },        .{ "lvsl", p(31, 6), "vAB", 0 },
    .{ "lvsr", p(31, 38), "vAB", 0 },         .{ "stvx", p(31, 231), "vAB", 0 },        .{ "stvxl", p(31, 487), "vAB", 0 },
    .{ "stvebx", p(31, 135), "vAB", 0 },      .{ "stvehx", p(31, 167), "vAB", 0 },      .{ "stvewx", p(31, 199), "vAB", 0 },
    .{ "vaddubm", vx(0), "vwx", 0 },          .{ "vadduhm", vx(64), "vwx", 0 },         .{ "vadduwm", vx(128), "vwx", 0 },
    .{ "vaddudm", vx(192), "vwx", 0 },        .{ "vsububm", vx(1024), "vwx", 0 },       .{ "vsubuhm", vx(1088), "vwx", 0 },
    .{ "vsubuwm", vx(1152), "vwx", 0 },       .{ "vsubudm", vx(1216), "vwx", 0 },       .{ "vand", vx(1028), "vwx", 0 },
    .{ "vandc", vx(1092), "vwx", 0 },         .{ "vor", vx(1156), "vwx", 0 },           .{ "vxor", vx(1220), "vwx", 0 },
    .{ "vnor", vx(1284), "vwx", 0 },          .{ "vorc", vx(1348), "vwx", 0 },          .{ "vmr", vx(1156), "vJ", 0 },
    .{ "vslb", vx(260), "vwx", 0 },           .{ "vslh", vx(324), "vwx", 0 },           .{ "vslw", vx(388), "vwx", 0 },
    .{ "vsld", vx(1476), "vwx", 0 },          .{ "vsrb", vx(516), "vwx", 0 },           .{ "vsrh", vx(580), "vwx", 0 },
    .{ "vsrw", vx(644), "vwx", 0 },           .{ "vsrd", vx(1732), "vwx", 0 },          .{ "vsraw", vx(900), "vwx", 0 },
    .{ "vrlw", vx(132), "vwx", 0 },           .{ "vrld", vx(196), "vwx", 0 },           .{ "vmrghw", vx(140), "vwx", 0 },
    .{ "vmrglw", vx(396), "vwx", 0 },         .{ "vspltisb", vx(780), "vT", 0 },        .{ "vspltish", vx(844), "vT", 0 },
    .{ "vspltisw", vx(908), "vT", 0 },        .{ "vspltw", vx(652), "vxN", 0 },         .{ "vperm", vx(43), "vwxy", 0 },
    .{ "vsel", vx(42), "vwxy", 0 },           .{ "vsldoi", vx(44), "vwxG", 0 },         .{ "mfvscr", vx(1540), "v", 0 },
    .{ "mtvscr", vx(1604), "x", 0 },          .{ "vcipher", vx(1288), "vwx", 0 },       .{ "vcipherlast", vx(1289), "vwx", 0 },
    .{ "vncipher", vx(1352), "vwx", 0 },      .{ "vncipherlast", vx(1353), "vwx", 0 },  .{ "vsbox", vx(1480), "vw", 0 },
    .{ "vpmsumd", vx(1224), "vwx", 0 },       .{ "vpmsumw", vx(1160), "vwx", 0 },       .{ "lxvd2x", p(31, 844), "XAB", 0 },
    .{ "lxvw4x", p(31, 780), "XAB", 0 },      .{ "lxsdx", p(31, 588), "XAB", 0 },       .{ "lxvx", p(31, 268), "XAB", 0 },
    .{ "stxvd2x", p(31, 972), "XAB", 0 },     .{ "stxvw4x", p(31, 908), "XAB", 0 },     .{ "stxsdx", p(31, 716), "XAB", 0 },
    .{ "stxvx", p(31, 396), "XAB", 0 },       .{ "xxland", xx(130), "XYW", 0 },         .{ "xxlandc", xx(138), "XYW", 0 },
    .{ "xxlor", xx(146), "XYW", 0 },          .{ "xxlxor", xx(154), "XYW", 0 },         .{ "xxlnor", xx(162), "XYW", 0 },
    .{ "xxpermdi", xx(10), "XYWQ", 0 },       .{ "xxswapd", xx(10) | (2 << 8), "XV", 0 },
};

const special = [_]struct { []const u8, u32 }{
    .{ "xer", 1 },      .{ "dscr", 17 },    .{ "lr", 8 },       .{ "ctr", 9 },      .{ "dsisr", 18 },   .{ "dar", 19 },
    .{ "dec", 22 },     .{ "srr0", 26 },    .{ "srr1", 27 },    .{ "vrsave", 256 }, .{ "tb", 268 },     .{ "tbl", 268 },
    .{ "tbu", 269 },    .{ "sprg0", 272 },  .{ "sprg1", 273 },  .{ "sprg2", 274 },  .{ "sprg3", 275 },  .{ "pvr", 287 },
    .{ "ppr", 896 },    .{ "tar", 815 },    .{ "udscr", 3 },    .{ "uamr", 13 },    .{ "amr", 29 },     .{ "sdr1", 25 },
    .{ "cfar", 28 },    .{ "pid", 48 },     .{ "pidr", 48 },    .{ "asr", 280 },    .{ "sprg4", 276 },  .{ "sprg5", 277 },
    .{ "sprg6", 278 },  .{ "sprg7", 279 },  .{ "spefscr", 512 }, .{ "rtcu", 4 },    .{ "rtcl", 5 },     .{ "hsrr0", 314 },
    .{ "hsrr1", 315 },  .{ "lpcr", 318 },   .{ "csrr0", 58 },   .{ "csrr1", 59 },   .{ "esr", 980 },    .{ "dear", 981 },
    .{ "tcr", 986 },    .{ "tbhi", 988 },   .{ "tblo", 989 },   .{ "srr2", 990 },   .{ "srr3", 991 },   .{ "dccr", 1018 },
    .{ "iccr", 1019 },
};
fn specialRegister(w: []const u8) ?u32 {
    for (special) |s| if (eql(u8, s[0], w)) return ((s[1] & 31) << 16) | ((s[1] >> 5) << 11);
    return null;
}

pub const Inst = struct {
    a: *Asm,
    l: *Lex,
    first: bool = true,
    word: u32,
    /// The word in front of it, of instructions that have one.
    prefix: u32 = 0,
    /// What the linker or the layout puts in: into the lower half, or as a jump.
    fix: ?struct { kind: Fix, e: u32 } = null,
    /// A second one that only says what the instruction is for.
    hint: u32 = none,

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
    /// A register by its name or number, without a comma.
    pub fn named(i: *Inst, comptime find: fn ([]const u8) ?u32, max: i64, what: []const u8) Error!u32 {
        const l = i.l;
        const c = l.peek();
        if ((c >= '0' and c <= '9') or c == '(') {
            const n = try i.a.absolute(l);
            if (n < 0 or n > max) return i.a.fail("{d} is no {s}", .{ n, what });
            return @intCast(n);
        }
        if (c == '%') l.i += 1;
        const w = l.word();
        return find(w) orelse return i.a.fail("not a {s}: '{s}'", .{ what, w });
    }
    pub fn number(i: *Inst, min: i64, max: i64) Error!u32 {
        const v = try i.a.absolute(i.l);
        if (v < min or v > max) return i.a.fail("{d} is not between {d} and {d}", .{ v, min, max });
        return @truncate(@as(u64, @bitCast(v)));
    }
    /// A bit of the conditions: 2, eq, 4*cr1+eq
    pub fn condition(i: *Inst) Error!u32 {
        const l = i.l;
        var n: u32 = 0;
        while (true) {
            const c = l.peek();
            if (c == '%') l.i += 1;
            const w = l.word();
            const bits = [_][]const u8{ "lt", "gt", "eq", "so", "un" };
            if (numbered(w, "cr", 8)) |x| {
                // cr1*4, or 4*cr1 below
                n += 4 * x;
                if (l.eat('*') and !l.eatWord("4")) return i.a.fail("not a condition", .{});
            } else if (for (bits, 0..) |b, k| {
                if (eql(u8, b, w)) break @as(u32, @intCast(@min(k, 3)));
            } else null) |x| {
                n += x;
            } else {
                const x = Asm.parseNumber(w) orelse return i.a.fail("not a condition: '{s}'", .{w});
                if (x > 31) return i.a.fail("there is no condition {d}", .{x});
                if (l.eat('*')) {
                    if (l.peek() == '%') l.i += 1;
                    const y = numbered(l.word(), "cr", 8) orelse return i.a.fail("not a condition", .{});
                    if (x != 4) return i.a.fail("not a condition", .{});
                    n += 4 * y;
                } else n += @intCast(x);
            }
            if (!l.eat('+')) break;
        }
        if (n > 31) return i.a.fail("there is no condition {d}", .{n});
        return n;
    }
    pub fn lower(i: *Inst, e: u32, kind: Fix, min: i64, max: i64) Error!void {
        const v = try i.a.eval(e);
        if (v.plus == none and v.minus == none) {
            const x = if (v.mod == .none) v.off else part(v.off, v.mod) orelse return i.a.fail("the operator needs a symbol", .{});
            if (v.mod == .none and (x < min or x > max)) return i.a.fail("{d} is not between {d} and {d}", .{ x, min, max });
            if (kind == .p_ds16 and x & 3 != 0) return i.a.fail("{d} is no multiple of 4", .{x});
            i.word |= @as(u16, @truncate(@as(u64, @bitCast(x))));
            return;
        }
        i.fix = .{ .kind = kind, .e = e };
    }
    /// 8(r1), x@l(r3), (r3)
    pub fn address(i: *Inst, kind: Fix) Error!void {
        const l = i.l;
        if (l.peek() == '(') {
            const save = l.i;
            const saved = i.a.diag.*;
            l.i += 1;
            const n: ?u32 = i.named(general, 31, "register") catch |err| switch (err) {
                error.NoSpace => return err,
                else => null,
            };
            if (n != null and l.eat(')') and l.peek() != '(') {
                i.word |= n.? << 16;
                return;
            }
            i.a.diag.* = saved;
            l.i = save;
        }
        const e = try suffix(i.a, l, try i.a.expr(l));
        if (!l.eat('(')) return i.a.fail("a register in parentheses is missing", .{});
        const n = try i.named(general, 31, "register");
        if (!l.eat(')')) return i.a.fail("missing ')'", .{});
        i.word |= n << 16;
        return i.lower(e, kind, -0x8000, 0x7fff);
    }
    fn target(i: *Inst, kind: Fix) Error!void {
        const a = i.a;
        const e = try suffix(a, i.l, try a.expr(i.l));
        if ((try a.eval(e)).isConst()) return a.fail("a jump needs a label", .{});
        i.fix = .{ .kind = kind, .e = e };
        // bl __tls_get_addr(x@tlsgd)
        if (kind == .p_b24 and i.l.eat('(')) {
            i.hint = try suffix(a, i.l, try a.expr(i.l));
            if (!i.l.eat(')')) return a.fail("missing ')'", .{});
        }
    }

    fn operand(i: *Inst, c: u8) Error!void {
        const l = i.l;
        // Those that may be missing.
        if (c == 'o') {
            l.skip();
            const save = l.i;
            if (l.peek() == '%') l.i += 1;
            const n = numbered(l.word(), "cr", 8);
            if (n != null and l.peek() == ',') {
                i.word |= n.? << 23;
                i.first = false;
                return;
            }
            l.i = save;
            // cmpw 7, 3, 4
            if (std.mem.count(u8, l.s[l.i..], ",") >= 2) return i.operand('R');
            return;
        }
        if (c == '!') {
            if (!i.more()) return;
            try i.comma();
            i.word |= try i.number(0, 1);
            return;
        }
        try i.comma();
        // First the operand: it sets bits of the word too.
        const bits: u32 = switch (c) {
            'D' => try i.named(general, 31, "register") << 21,
            'A' => try i.named(general, 31, "register") << 16,
            'B' => blk: {
                // add 3, 3, x@tls
                const save = l.i;
                const d = l.peek();
                if ((d >= 'a' and d <= 'z') or (d >= 'A' and d <= 'Z') or d == '_' or d == '.') {
                    _ = l.word();
                    if (l.at(0) == '@' or l.at(0) == '+') {
                        l.i = save;
                        const e = try suffix(i.a, l, try i.a.expr(l));
                        if ((try i.a.eval(e)).mod != .p_tls) return i.a.fail("a register is needed", .{});
                        i.hint = e;
                        break :blk @as(u32, if (i.a.arch().is64()) 13 else 2) << 11;
                    }
                }
                l.i = save;
                break :blk try i.named(general, 31, "register") << 11;
            },
            'j' => (try i.named(general, 31, "register")) * ((1 << 21) | (1 << 11)),
            'd' => try i.named(float, 31, "floating-point register") << 21,
            'a' => try i.named(float, 31, "floating-point register") << 16,
            'b' => try i.named(float, 31, "floating-point register") << 11,
            'c' => try i.named(float, 31, "floating-point register") << 6,
            'v' => try i.named(vector, 31, "vector register") << 21,
            'w' => try i.named(vector, 31, "vector register") << 16,
            'x' => try i.named(vector, 31, "vector register") << 11,
            'y' => try i.named(vector, 31, "vector register") << 6,
            'J' => (try i.named(vector, 31, "vector register")) * ((1 << 16) | (1 << 11)),
            'X' => blk: {
                const n = try i.named(scalar, 63, "vector register");
                break :blk ((n & 31) << 21) | (n >> 5);
            },
            'Y' => blk: {
                const n = try i.named(scalar, 63, "vector register");
                break :blk ((n & 31) << 16) | ((n >> 5) << 2);
            },
            'W' => blk: {
                const n = try i.named(scalar, 63, "vector register");
                break :blk ((n & 31) << 11) | ((n >> 5) << 1);
            },
            'V' => blk: {
                const n = try i.named(scalar, 63, "vector register");
                break :blk ((n & 31) * ((1 << 16) | (1 << 11))) | ((n >> 5) * 6);
            },
            'i', 'I', 'u', 'g' => blk: {
                const e = try suffix(i.a, l, try i.a.expr(l));
                if (c == 'g') {
                    const v = try i.a.eval(e);
                    if (!v.isConst() or v.off < -0x7fff or v.off > 0x8000) return i.a.fail("a number of 16 bits is needed", .{});
                    break :blk @as(u16, @truncate(@as(u64, @bitCast(0 -% v.off))));
                }
                try i.lower(e, .p_d16, if (c == 'u') 0 else -0x8000, if (c == 'i') 0x7fff else 0xffff);
                break :blk 0;
            },
            'm', 'M' => blk: {
                try i.address(if (c == 'm') .p_d16 else .p_ds16);
                break :blk 0;
            },
            's', 'k' => blk: {
                // lswi: 32 bytes are written as 0.
                break :blk ((try i.number(0, if (c == 'k') 32 else 31)) & 31) << 11;
            },
            'h' => try i.number(0, 31) << 6,
            'e' => try i.number(0, 31) << 1,
            'S' => sh6(try i.number(0, 63)),
            'H' => mb6(try i.number(0, 63)),
            'R' => try i.named(conditions, 7, "field of conditions") << 23,
            'r' => try i.named(conditions, 7, "field of conditions") << 18,
            'K' => try i.number(0, 1) << 21,
            'p' => try i.condition() << 21,
            'q' => try i.condition() << 16,
            't' => try i.condition() << 11,
            'z' => try i.condition() << 6,
            'O' => (try i.condition()) * ((1 << 21) | (1 << 16) | (1 << 11)),
            'U' => (try i.condition()) * ((1 << 16) | (1 << 11)),
            'n' => try i.number(0, 31) << 21,
            'N' => try i.number(0, 31) << 16,
            'T' => ((try i.number(-16, 15)) & 31) << 16,
            'G' => try i.number(0, 15) << 6,
            'Q' => try i.number(0, 3) << 8,
            'E' => try i.number(0, 15) << 12,
            'F' => try i.number(0, 255) << 17,
            'f' => try i.number(0, 255) << 12,
            'P' => blk: {
                const d = l.peek();
                if (d >= '0' and d <= '9') {
                    const n = try i.number(0, 1023);
                    break :blk ((n & 31) << 16) | ((n >> 5) << 11);
                }
                const w = l.word();
                break :blk specialRegister(w) orelse return i.a.fail("not a special register: '{s}'", .{w});
            },
            'L' => blk: {
                try i.target(.p_b14);
                break :blk 0;
            },
            'l' => blk: {
                try i.target(.p_b24);
                break :blk 0;
            },
            else => return i.a.fail("the operand is not supported", .{}),
        };
        i.word |= bits;
    }

    fn emit(i: *Inst) Error!void {
        const a = i.a;
        if (i.prefix != 0) {
            // The two may not be on different sides of a boundary of 64 bytes.
            try a.alignTo(64, null, 1, 4);
            try a.word32(i.prefix);
        }
        try a.word32(i.word);
        // A half counts from where it is itself.
        const half: u32 = if (a.arch().isBig()) 2 else 4;
        if (i.fix) |x| try a.fixup(x.kind, if (x.kind == .p_r34) 8 else if (x.kind == .p_b24 or x.kind == .p_b14) 4 else half, x.e, 0, 0);
        if (i.hint != none) try a.fixup(.p_mark, 4, i.hint, 0, 0);
    }
};
pub fn vector(w: []const u8) ?u32 {
    return numbered(w, "v", 32);
}
/// One of the 64 registers of VSX. The other assemblers take only the number of a name: %v4 is %vs4
/// here, not the register %vs36 that it is to AltiVec, and `%x0` in inline assembly writes 36.
pub fn scalar(w: []const u8) ?u32 {
    if (numbered(w, "v", 32)) |n| return n;
    return numbered(w, "vs", 64) orelse float(w);
}
pub fn conditions(w: []const u8) ?u32 {
    return numbered(w, "cr", 8);
}
fn sh6(n: u32) u32 {
    return ((n & 31) << 11) | ((n >> 5) << 1);
}
fn mb6(n: u32) u32 {
    return ((n & 31) << 6) | ((n >> 5) << 5);
}

const Shift = enum { slwi, srwi, clrlwi, clrrwi, rotlwi, rotrwi, extlwi, extrwi, inslwi, insrwi, clrlslwi, sldi, srdi, clrldi, clrrdi, rotldi, rotrdi, extldi, extrdi, insrdi, clrlsldi };

/// The shifts that are turns with a mask.
fn shift(i: *Inst, what: Shift) Error!void {
    const long = switch (what) {
        .sldi, .srdi, .clrldi, .clrrdi, .rotldi, .rotrdi, .extldi, .extrdi, .insrdi, .clrlsldi => true,
        else => false,
    };
    if (long and !i.a.arch().is64()) return i.a.fail("'{t}' needs a 64-bit processor", .{what});
    try i.operand('A');
    try i.operand('D');
    const max: i64 = if (long) 64 else 32;
    try i.comma();
    const n = try i.number(0, max);
    const two = switch (what) {
        .extlwi, .extrwi, .inslwi, .insrwi, .clrlslwi, .extldi, .extrdi, .insrdi, .clrlsldi => true,
        else => false,
    };
    var b: u32 = 0;
    if (two) {
        try i.comma();
        b = try i.number(0, max);
        const bad = switch (what) {
            // How many to clear, how far to move.
            .clrlslwi, .clrlsldi => b > n or n == max,
            else => n == 0 or n + b > max or b == max,
        };
        if (bad) return i.a.fail("these bits are not in the register", .{});
    } else if (n == max) return i.a.fail("{d} is too large", .{n});
    const w = struct {
        fn of(sh: u32, mb: u32, me: u32) u32 {
            return ((sh & 31) << 11) | (mb << 6) | (me << 1);
        }
    }.of;
    const turn = p(21, 0);
    const insert = p(20, 0);
    const left = p(30, 0);
    const right = p(30, 2);
    // First the operand: it sets bits of the word too.
    const bits: u32 = switch (what) {
        .slwi => turn | w(n, 0, 31 - n),
        .srwi => turn | w(32 - n, n, 31),
        .clrlwi => turn | w(0, n, 31),
        .clrrwi => turn | w(0, 0, 31 - n),
        .rotlwi => turn | w(n, 0, 31),
        .rotrwi => turn | w(32 - n, 0, 31),
        .extlwi => turn | w(b, 0, n - 1),
        .extrwi => turn | w(b + n, 32 - n, 31),
        .inslwi => insert | w(32 - b, b, b + n - 1),
        .insrwi => insert | w(32 - (b + n), b, b + n - 1),
        .clrlslwi => turn | w(b, n - b, 31 - b),
        .sldi => right | sh6(n) | mb6(63 - n),
        .srdi => left | sh6((64 - n) & 63) | mb6(n),
        .clrldi => left | mb6(n),
        .clrrdi => right | mb6(63 - n),
        .rotldi => left | sh6(n),
        .rotrdi => left | sh6((64 - n) & 63),
        .extldi => right | sh6(b) | mb6(n - 1),
        .extrdi => left | sh6((b + n) & 63) | mb6(64 - n),
        .insrdi => p(30, 6) | sh6(64 - (b + n)) | mb6(b),
        .clrlsldi => p(30, 4) | sh6(b) | mb6(n - b),
    };
    i.word |= bits;
}

const Condition = struct { []const u8, u32, u32 };
/// What a branch looks at: BO, and the bit of its field.
const branches = [_]Condition{
    .{ "lt", 12, 0 },   .{ "le", 4, 1 },    .{ "eq", 12, 2 },   .{ "ge", 4, 0 },    .{ "gt", 12, 1 },   .{ "nl", 4, 0 },
    .{ "ne", 4, 2 },    .{ "ng", 4, 1 },    .{ "so", 12, 3 },   .{ "ns", 4, 3 },    .{ "un", 12, 3 },   .{ "nu", 4, 3 },
    // The bit is an operand.
    .{ "t", 12, 4 },    .{ "f", 4, 4 },     .{ "dnzt", 8, 4 },  .{ "dnzf", 0, 4 },  .{ "dzt", 10, 4 },  .{ "dzf", 2, 4 },
    // There is none.
    .{ "dnz", 16, 5 },  .{ "dz", 18, 5 },
};
const traps = [_]struct { []const u8, u32 }{
    .{ "lt", 16 }, .{ "le", 20 },  .{ "eq", 4 },  .{ "ge", 12 },  .{ "gt", 8 },   .{ "nl", 12 },  .{ "ne", 24 },
    .{ "ng", 20 }, .{ "llt", 2 },  .{ "lle", 6 }, .{ "lge", 5 },  .{ "lgt", 1 },  .{ "lnl", 5 },  .{ "lng", 6 },
    .{ "u", 31 },
};

fn branch(i: *Inst, w: []const u8) Error!bool {
    const plain = [_]struct { []const u8, u32, []const u8 }{
        .{ "b", p(18, 0), "l" },
        .{ "bl", p(18, 0) | 1, "l" },
        .{ "blr", p(19, 16) | (20 << 21), "" },
        .{ "blrl", p(19, 16) | (20 << 21) | 1, "" },
        .{ "bctr", p(19, 528) | (20 << 21), "" },
        .{ "bctrl", p(19, 528) | (20 << 21) | 1, "" },
    };
    for (plain) |x| if (eql(u8, x[0], w)) {
        i.word = x[1];
        for (x[2]) |c| try i.operand(c);
        return true;
    };
    const ends = [_]struct { []const u8, u32, bool }{
        .{ "", p(16, 0), true },
        .{ "l", p(16, 0) | 1, true },
        .{ "lr", p(19, 16), false },
        .{ "lrl", p(19, 16) | 1, false },
        .{ "ctr", p(19, 528), false },
        .{ "ctrl", p(19, 528) | 1, false },
    };
    for (branches) |c| {
        if (!std.mem.startsWith(u8, w[1..], c[0])) continue;
        const e = for (ends) |e| {
            if (eql(u8, e[0], w[1 + c[0].len ..])) break e;
        } else continue;
        var bo = c[1];
        // Whether it is likely: right behind the name.
        const s = i.l.at(0);
        if ((s == '+' or s == '-') and i.l.i > 0 and core.isIdent(i.l.s[i.l.i - 1])) {
            i.l.i += 1;
            bo |= switch (bo) {
                4, 12 => @as(u32, if (s == '+') 3 else 2),
                16, 18 => @as(u32, if (s == '+') 9 else 8),
                else => return i.a.fail("'{s}' has no '{c}'", .{ w, s }),
            };
        }
        i.word = e[1] | (bo << 21);
        if (c[2] == 4) {
            try i.operand('q');
        } else if (c[2] < 4) {
            i.word |= c[2] << 16;
            // The field, if it is not the first.
            const l = i.l;
            l.skip();
            const save = l.i;
            if (l.peek() == '%') l.i += 1;
            const name = l.word();
            var n = numbered(name, "cr", 8);
            // A bare number is the field only when the label follows.
            if (n == null and l.peek() == ',') n = numbered(name, "", 8);
            if (n != null and (l.done() or l.peek() == ',')) {
                i.word |= n.? << 18;
                i.first = false;
            } else l.i = save;
        }
        if (e[2]) try i.operand('L');
        return true;
    }
    return false;
}

pub fn instruction(a: *Asm, w0: []const u8, l: *Lex) Error!void {
    var buf: [16]u8 = undefined;
    if (w0.len == 0 or w0.len > buf.len) return a.unsupported("unknown instruction '{s}'", .{w0});
    for (buf[0..w0.len], w0) |*o, c| o.* = std.ascii.toLower(c);
    const w: []const u8 = buf[0..w0.len];
    var i: Inst = .{ .a = a, .l = l, .word = 0 };
    if (!try one(&i, w)) return a.unsupported("unknown instruction '{s}'", .{w0});
    if (!l.done()) return a.fail("unexpected '{s}' after the operands", .{l.rest()});
    return i.emit();
}
fn one(i: *Inst, w: []const u8) Error!bool {
    const a = i.a;
    const dot = w[w.len - 1] == '.';
    const short = w[0 .. w.len - @intFromBool(dot)];
    for (&rows) |*r| {
        const whole = eql(u8, r[0], w);
        if (!whole and !(dot and r[3] & 1 != 0 and eql(u8, r[0], short))) continue;
        if (r[3] & 2 != 0 and !a.arch().is64()) return a.fail("'{s}' needs a 64-bit processor", .{w});
        i.word = r[1] | @intFromBool(!whole);
        for (r[2]) |c| try i.operand(c);
        return true;
    }
    if (std.meta.stringToEnum(Shift, short)) |x| {
        i.word = @intFromBool(dot);
        try shift(i, x);
        return true;
    }
    if (beyond.find(w)) |r| {
        try beyond.instruction(i, r);
        return true;
    }
    if (w[0] == 'b' and w.len > 0) return branch(i, w);
    // mflr, mtctr
    if (w.len > 2 and w[0] == 'm' and (w[1] == 'f' or w[1] == 't')) if (specialRegister(w[2..])) |s| {
        i.word = p(31, if (w[1] == 'f') 339 else 467) | s;
        // These four are read by other numbers than they are written: 260 for 276.
        if (w[1] == 'f' and w.len == 7 and std.mem.startsWith(u8, w[2..], "sprg") and w[6] >= '4') i.word ^= 16 << 16;
        try i.operand('D');
        return true;
    };
    // tweq, tdlgti
    if (w.len > 2 and w[0] == 't' and (w[1] == 'w' or w[1] == 'd')) for (traps) |t| {
        const number_ = w.len == t[0].len + 3 and w[w.len - 1] == 'i';
        if (!eql(u8, w[2 .. w.len - @intFromBool(number_)], t[0])) continue;
        const long = w[1] == 'd';
        if (long and !a.arch().is64()) return a.fail("'{s}' needs a 64-bit processor", .{w});
        i.word = (t[1] << 21) | if (number_) p(if (long) 2 else 3, 0) else p(31, if (long) 68 else 4);
        try i.operand('A');
        try i.operand(if (number_) 'i' else 'B');
        return true;
    };
    return false;
}

pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    if (eql(u8, w, ".machine")) {
        // Whatever is known here is allowed.
        _ = l.rest();
    } else if (eql(u8, w, ".abiversion")) {
        const n = try a.absolute(l);
        if (n != 2 or !a.arch().is64()) return a.unsupported("only version 2 of the convention for 64 bits is supported", .{});
        a.flags = 2;
    } else if (eql(u8, w, ".tc")) {
        // `.tc name[TC],value`: an address in the TOC; the name says nothing to a linker of ELF.
        while (!l.done() and l.peek() != ',') l.i += 1;
        const size: u8 = if (a.arch().is64()) 8 else 4;
        try a.alignTo(size, null, 1, 0);
        while (l.eat(',')) try a.data(try a.expr(l), size);
    } else if (eql(u8, w, ".localentry")) {
        if (!a.arch().is64()) return a.fail(".localentry is for 64 bits", .{});
        const s = try a.symbol(try a.name(l));
        if (!l.eat(',')) return a.fail("the distance is missing", .{});
        const n = try a.absolute(l);
        const bits: u8 = switch (n) {
            0 => 0,
            1 => 1,
            4 => 2,
            8 => 3,
            16 => 4,
            32 => 5,
            64 => 6,
            else => return a.fail("{d} is no distance between two entries", .{n}),
        };
        const y = a.symbols.at(s);
        y.other = (y.other & 0x1f) | (bits << 5);
        y.known = true;
    } else return false;
    if (!l.done()) return a.fail("unexpected '{s}' after {s}", .{ l.rest(), w });
    return true;
}

/// Another name for a function has the function's second entry, too: a call through it that kept
/// only r2 right would come to the first one.
pub fn settle(a: *Asm) Error!void {
    for (0..a.symbols.len) |k| {
        const s = a.symbols.at(@intCast(k));
        if (s.state != .value or s.other & 0xe0 != 0) continue;
        var to = s;
        for (0..16) |_| {
            if (to.state != .value) break;
            const v = try a.eval(to.expr);
            if (v.plus == none or v.minus != none or v.off != 0) break;
            to = a.symbols.at(v.plus);
        }
        if (to.state == .label) s.other |= to.other & 0xe0;
    }
}

pub fn nops(b: []u8, big: bool) void {
    const lead = b.len % 4;
    @memset(b[0..lead], 0);
    var k = lead;
    while (k < b.len) : (k += 4) std.mem.writeInt(u32, b[k..][0..4], 0x6000_0000, if (big) .big else .little);
}

/// The numbers of 64 bits: for the lower half of any instruction, and for one whose last two bits
/// are its own. 0: there is none.
const halves = [_]struct { Mod, u32, u32 }{
    .{ .none, 3, 56 },            .{ .p_l, 4, 57 },             .{ .p_h, 5, 0 },              .{ .p_ha, 6, 0 },
    .{ .p_high, 110, 0 },         .{ .p_higha, 111, 0 },        .{ .p_higher, 39, 0 },        .{ .p_highera, 40, 0 },
    .{ .p_highest, 41, 0 },       .{ .p_highesta, 42, 0 },      .{ .p_toc, 47, 63 },          .{ .p_toc_l, 48, 64 },
    .{ .p_toc_h, 49, 0 },         .{ .p_toc_ha, 50, 0 },        .{ .p_got, 14, 58 },          .{ .p_got_l, 15, 59 },
    .{ .p_got_h, 16, 0 },         .{ .p_got_ha, 17, 0 },        .{ .p_tprel, 69, 95 },        .{ .p_tprel_l, 70, 96 },
    .{ .p_tprel_h, 71, 0 },       .{ .p_tprel_ha, 72, 0 },      .{ .p_tprel_higher, 97, 0 },  .{ .p_tprel_highera, 98, 0 },
    .{ .p_tprel_highest, 99, 0 }, .{ .p_tprel_highesta, 100, 0 }, .{ .p_dtprel, 74, 101 },    .{ .p_dtprel_l, 75, 102 },
    .{ .p_dtprel_h, 76, 0 },      .{ .p_dtprel_ha, 77, 0 },     .{ .p_got_tlsgd, 79, 0 },     .{ .p_got_tlsgd_l, 80, 0 },
    .{ .p_got_tlsgd_h, 81, 0 },   .{ .p_got_tlsgd_ha, 82, 0 },  .{ .p_got_tlsld, 83, 0 },     .{ .p_got_tlsld_l, 84, 0 },
    .{ .p_got_tlsld_h, 85, 0 },   .{ .p_got_tlsld_ha, 86, 0 },  .{ .p_got_tprel, 0, 87 },     .{ .p_got_tprel_l, 0, 88 },
    .{ .p_got_tprel_h, 89, 0 },   .{ .p_got_tprel_ha, 90, 0 },
};

pub fn relocation(a: *Asm, kind: Fix, mod: Mod) Error!Asm.Relocation {
    const long = a.arch().is64();
    const k: u32 = switch (kind) {
        .p_b24 => switch (mod) {
            .none => 10,
            .p_notoc => if (long) 116 else 0,
            .plt => if (long) 10 else 18,
            .p_local => if (long) 0 else 23,
            else => 0,
        },
        .p_b14 => if (mod == .none) 11 else 0,
        .p_r34 => switch (mod) {
            .p_pcrel => 132,
            .p_got_pcrel => 133,
            else => 0,
        },
        .p_r16 => switch (mod) {
            .none => 249,
            .p_l => 250,
            .p_h => 251,
            .p_ha => 252,
            else => 0,
        },
        .p_mark => switch (mod) {
            .p_tls => 67,
            .p_tlsgd => if (long) 107 else 95,
            .p_tlsld => if (long) 108 else 96,
            else => 0,
        },
        .p_d16, .p_ds16 => for (halves) |h| {
            if (h[0] != mod) continue;
            if (long) break if (kind == .p_d16) h[1] else h[2];
            // 32 bits have the simple ones, with the same numbers.
            break switch (mod) {
                .none, .p_l, .p_h, .p_ha, .p_got, .p_got_l, .p_got_h, .p_got_ha => h[1],
                .p_tprel, .p_tprel_l, .p_tprel_h, .p_tprel_ha, .p_dtprel, .p_dtprel_l, .p_dtprel_h, .p_dtprel_ha => h[1],
                .p_got_tlsgd, .p_got_tlsgd_l, .p_got_tlsgd_h, .p_got_tlsgd_ha => h[1],
                .p_got_tlsld, .p_got_tlsld_l, .p_got_tlsld_h, .p_got_tlsld_ha => h[1],
                .p_got_tprel => 87,
                .p_got_tprel_l => 88,
                .p_got_tprel_h => 89,
                .p_got_tprel_ha => 90,
                else => 0,
            };
        } else 0,
        else => 0,
    };
    if (k == 0) return a.fail("this instruction cannot hold such an address", .{});
    return .{ .kind = k, .by_symbol = switch (mod) {
        .none, .p_l, .p_h, .p_ha, .p_high, .p_higha, .p_higher, .p_highera, .p_highest, .p_highesta => kind == .p_b24,
        .p_toc, .p_toc_l, .p_toc_h, .p_toc_ha => false,
        else => true,
    } };
}

pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    const long = a.arch().is64();
    const word: Fix = if (long) .d64 else .d32;
    switch (mod) {
        .none => switch (kind) {
            .d16 => return 3,
            .d32 => return 1,
            .p32 => return 26,
            .d64 => if (long) return 38,
            .p64 => if (long) return 44,
            else => {},
        },
        .p_dtpmod => if (kind == word) return 68,
        .p_tprel => if (kind == word) return 73,
        .p_dtprel => if (kind == word) return 78,
        .p_tocbase => if (kind == .d64) return 51,
        else => {},
    }
    return a.unsupported("there is no relocation for this value", .{});
}

pub fn patch(a: *Asm, f: *const Fixup, b: []u8, x: i64, mod: Mod) Error!void {
    const order: std.lang.Endian = if (a.arch().isBig()) .big else .little;
    switch (f.kind) {
        .p_b24, .p_b14 => {
            const far = f.kind == .p_b24;
            const limit: i64 = if (far) 1 << 25 else 1 << 15;
            if (x < -limit or x >= limit or x & 3 != 0) return a.fail("the target of this branch is too far away", .{});
            const v: u32 = @truncate(@as(u64, @bitCast(x)));
            const w = std.mem.readInt(u32, b[0..4], order);
            std.mem.writeInt(u32, b[0..4], w | (v & (if (far) @as(u32, 0x03ff_fffc) else 0xfffc)), order);
        },
        .p_d16, .p_ds16, .p_r16 => {
            const y = if (mod == .none) x else part(x, mod) orelse return a.fail("the operator needs a symbol", .{});
            if (y < -0x8000 or y > 0xffff) return a.fail("{d} does not fit in 16 bits", .{y});
            if (f.kind == .p_ds16 and y & 3 != 0) return a.fail("{d} is no multiple of 4", .{y});
            const w = std.mem.readInt(u16, b[0..2], order);
            std.mem.writeInt(u16, b[0..2], w | @as(u16, @truncate(@as(u64, @bitCast(y)))), order);
        },
        .p_r34 => {
            if (mod != .p_pcrel or x < -(1 << 33) or x >= (1 << 33)) return a.fail("the value cannot be put here", .{});
            const u: u64 = @bitCast(x);
            const w = std.mem.readInt(u32, b[0..4], order);
            std.mem.writeInt(u32, b[0..4], w | @as(u32, @truncate((u >> 16) & 0x3ffff)), order);
            const y = std.mem.readInt(u32, b[4..8], order);
            std.mem.writeInt(u32, b[4..8], y | @as(u32, @truncate(u & 0xffff)), order);
        },
        else => return a.fail("the value cannot be put here", .{}),
    }
}
