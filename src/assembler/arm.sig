//! Instructions of 32-bit ARM, in unified syntax: A32 and Thumb (T32, and what ARMv6-M has of
//! it) for v4T to v8, with VFP; NEON is in arm_simd.sig. The numbers are those of the Arm Architecture Reference
//! Manual (ARMv7-A/R, ARMv8-A), the relocations those of AAELF32, the unwind tables of EHABI32.
//!
//! Thumb instructions take the short form where there is one that does the same; `.w` and `.n`
//! ask for one form. Jumps, `adr` and `ldr r0, label` choose once the addresses are known.
//! An instruction with a condition outside of an `it` block gets an `it` of its own.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const directives = @import("directives.sig");
const simd = @import("arm_simd.sig");
const more_ = @import("arm_more.sig");
pub const attributes = @import("arm_attributes.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Frag = core.Frag;
const Mod = core.Mod;
const none = types.none;
const eql = std.mem.eql;

pub const State = struct {
    thumb: bool = false,
    /// A processor whose Thumb has only the short instructions.
    thumb1: bool = false,
    /// With `thumb1`: ARMv8-M baseline, which has some long ones too.
    base8: bool = false,
    /// After `.thumb_func`: the next label is a function.
    func: bool = false,
    /// An instruction is being written, no data.
    code: bool = false,
    /// What is left of an `it` block, and its conditions.
    it_left: u32 = 0,
    it_at: u32 = 0,
    it: [4]u32 = @splat(14),
    /// The same for a block of `vpt` (MVE), and whether each has the opposite, the last at bit 0.
    vpt_left: u32 = 0,
    vpt: u32 = 0,
    // The function between .fnstart and .fnend.
    start: u32 = none,
    cantunwind: bool = false,
    /// Of `.personality`: the function that reads what follows `.handlerdata`. `extab`: the entry
    /// that `.handlerdata` has begun; `back`: the sections to return to behind it.
    personality: u32 = none,
    extab: u32 = none,
    back: [2]u32 = .{ none, none },
    /// What undoes each of the directives, in their order.
    ops: [128]u8 = @splat(0),
    ops_len: u32 = 0,
    groups: [32]u32 = @splat(0),
    groups_len: u32 = 0,
    /// For `.ARM.attributes`.
    attributes: attributes.Values = .{},
};

// -------------------------------------------------------------------- registers

pub const RegKind = enum { r, s, d, q, c, p };
pub const Reg = struct { kind: RegKind, n: u32 };

fn lower(w: []const u8, buf: *[32]u8) []const u8 {
    if (w.len > buf.len) return "";
    for (buf[0..w.len], w) |*to, c| to.* = std.ascii.toLower(c);
    return buf[0..w.len];
}
fn small(w: []const u8, max: u32) ?u32 {
    if (w.len == 0 or w.len > 2 or (w.len == 2 and w[0] == '0')) return null;
    for (w) |c| if (c < '0' or c > '9') return null;
    const n = std.fmt.parseInt(u32, w, 10) catch return null;
    return if (n <= max) n else null;
}
fn byName(w: []const u8) ?Reg {
    if (w.len < 2) return null;
    const names = [_]struct { []const u8, u32 }{
        .{ "sp", 13 }, .{ "lr", 14 }, .{ "pc", 15 }, .{ "ip", 12 }, .{ "fp", 11 }, .{ "sl", 10 }, .{ "sb", 9 },
    };
    for (names) |x| if (eql(u8, x[0], w)) return .{ .kind = .r, .n = x[1] };
    const t = w[1..];
    switch (w[0]) {
        'r' => return .{ .kind = .r, .n = small(t, 15) orelse return null },
        'a' => {
            const n = small(t, 4) orelse return null;
            return if (n == 0) null else .{ .kind = .r, .n = n - 1 };
        },
        'v' => {
            const n = small(t, 8) orelse return null;
            return if (n == 0) null else .{ .kind = .r, .n = n + 3 };
        },
        's' => return .{ .kind = .s, .n = small(t, 31) orelse return null },
        'd' => return .{ .kind = .d, .n = small(t, 31) orelse return null },
        'q' => return .{ .kind = .q, .n = small(t, 15) orelse return null },
        'p' => return .{ .kind = .p, .n = small(t, 15) orelse return null },
        'c' => return .{ .kind = .c, .n = small(if (t[0] == 'r') t[1..] else t, 15) orelse return null },
        else => return null,
    }
}
pub fn register(a: *Asm, word: []const u8) ?Reg {
    if (word.len == 0) return null;
    var buf: [32]u8 = undefined;
    if (byName(lower(word, &buf))) |r| return r;
    // The names of .req, each of which may be for another one that is older.
    var w = word;
    var i = a.aliases.len;
    while (i > 0) {
        i -= 1;
        const x = a.aliases.at(i);
        if (x.gone or !std.ascii.eqlIgnoreCase(x.name, w)) continue;
        if (byName(lower(x.text, &buf))) |r| return r;
        w = x.text;
    }
    return null;
}

/// For the constraints of inline assembly: general registers are 0 to 15, doubles from 256.
pub fn plain(w: []const u8) ?u32 {
    var buf: [32]u8 = undefined;
    const r = byName(lower(w, &buf)) orelse return null;
    return switch (r.kind) {
        .r => r.n,
        .s => 256 + (r.n / 2),
        .d => 256 + r.n,
        else => null,
    };
}
pub fn dwarf(a: *Asm, w: []const u8) ?u32 {
    const r = register(a, w) orelse return null;
    return switch (r.kind) {
        .r => r.n,
        .s => 64 + r.n,
        .d => 256 + r.n,
        else => null,
    };
}

// -------------------------------------------------------------------- constants

/// A32: eight bits, turned right by an even number. The twelve bits of the instruction.
pub fn turned(v: u32) ?u32 {
    for (0..16) |k| {
        const x = std.math.rotl(u32, v, 2 * k);
        if (x <= 0xff) return (@as(u32, @intCast(k)) << 8) | x;
    }
    return null;
}
/// T32: eight bits anywhere, or a pattern of two or four equal parts.
pub fn pattern(v: u32) ?u32 {
    const x = v & 0xff;
    if (v == x) return x;
    if (v == x * 0x0001_0001) return 0x100 | x;
    if (v == x * 0x0101_0101) return 0x300 | x;
    const y = (v >> 8) & 0xff;
    if (v == y * 0x0100_0100) return 0x200 | y;
    for (8..32) |k| {
        const z = std.math.rotl(u32, v, k);
        if (z >= 0x80 and z <= 0xff) return (@as(u32, @intCast(k)) << 7) | (z & 0x7f);
    }
    return null;
}
fn bits(v: i64) u32 {
    return @truncate(@as(u64, @bitCast(v)));
}
/// i:imm3:imm8 in a T32 instruction.
fn spread(v: u32) u32 {
    return (((v >> 11) & 1) << 26) | (((v >> 8) & 7) << 12) | (v & 0xff);
}
/// imm4:imm12 of A32, imm4:i:imm3:imm8 of T32.
fn sixteen(v: u32, thumb: bool) u32 {
    const top = ((v >> 12) & 15) << 16;
    return if (thumb) top | spread(v & 0xfff) else top | (v & 0xfff);
}
/// The eight bits of a floating-point constant.
pub fn floatBits(v: f64) ?u32 {
    for (0..256) |k| {
        const x: u32 = @intCast(k);
        const e: i32 = @as(i32, @intCast((x >> 4) & 3)) + (if (x & 0x40 != 0) @as(i32, -3) else 1);
        const m = @as(f64, @floatFromInt(16 + (x & 15))) / 16;
        const y = std.math.ldexp(m, e);
        if (v == (if (x & 0x80 != 0) -y else y)) return x;
    }
    return null;
}

// -------------------------------------------------------------------- the instructions

const K = enum {
    dp,
    compare,
    mov,
    movw,
    shift,
    rrx,
    neg,
    mul,
    three,
    four,
    long,
    parallel,
    saturating,
    extend,
    extend_add,
    reverse,
    field,
    insert,
    clear,
    sat,
    pack,
    memory,
    pair,
    multiple,
    push,
    pop,
    preload,
    adr,
    b,
    bl,
    blx,
    bx,
    bxj,
    cbz,
    table,
    exclusive,
    exclusive_store,
    exclusive_pair,
    exclusive_store_pair,
    release,
    clrex,
    swp,
    barrier,
    hint,
    hint_number,
    bkpt,
    udf,
    svc,
    hvc,
    smc,
    mrs,
    msr,
    cps,
    setend,
    mcr,
    mcrr,
    cdp,
    ldc,
    v_three,
    v_two,
    v_compare,
    v_convert,
    v_mov,
    v_memory,
    v_multiple,
    v_push,
    v_status,
    v_set,
    v_flags,
};
/// Name; kind; the bits of A32 without a condition; those of T32; something else.
const Row = struct { []const u8, K, u32, u32, u32 };

const Dp = enum(u32) { @"and", eor, sub, rsb, add, adc, sbc, rsc, orr, bic, orn };
const no_op: u32 = 99;
const dp_a32 = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 12, 14, no_op };
const dp_t32 = [_]u32{ 0, 4, 13, 14, 8, 10, 11, no_op, 2, 1, 3 };
const dp_t16 = [_]u32{ 0, 1, no_op, no_op, no_op, 5, 6, no_op, 12, 14, no_op };

// The last number of `memory`: log2 of the size, and
const load: u32 = 4;
const signed: u32 = 8;
const user: u32 = 16;
// The first number of `multiple`:
const before: u32 = 1;
const up: u32 = 2;

const rows = [_]Row{
    .{ "and", .dp, 0, 0, 0 },
    .{ "eor", .dp, 1, 0, 0 },
    .{ "sub", .dp, 2, 0, 0 },
    .{ "rsb", .dp, 3, 0, 0 },
    .{ "add", .dp, 4, 0, 0 },
    .{ "adc", .dp, 5, 0, 0 },
    .{ "sbc", .dp, 6, 0, 0 },
    .{ "rsc", .dp, 7, 0, 0 },
    .{ "orr", .dp, 8, 0, 0 },
    .{ "bic", .dp, 9, 0, 0 },
    .{ "orn", .dp, 10, 0, 0 },
    // With twelve bits and without flags.
    .{ "addw", .dp, 4, 0, 1 },
    .{ "subw", .dp, 2, 0, 1 },
    .{ "tst", .compare, 8, 0, 0x4200 },
    .{ "teq", .compare, 9, 4, 0 },
    .{ "cmp", .compare, 10, 13, 0x4280 },
    .{ "cmn", .compare, 11, 8, 0x42c0 },
    .{ "mov", .mov, 0, 0, 0 },
    .{ "cpy", .mov, 0, 0, 0 },
    .{ "mvn", .mov, 0, 0, 1 },
    .{ "movw", .movw, 0x0300_0000, 0xf240_0000, 0 },
    .{ "movt", .movw, 0x0340_0000, 0xf2c0_0000, 1 },
    .{ "lsl", .shift, 0, 0, 0 },
    .{ "asl", .shift, 0, 0, 0 },
    .{ "lsr", .shift, 1, 0, 0 },
    .{ "asr", .shift, 2, 0, 0 },
    .{ "ror", .shift, 3, 0, 0 },
    .{ "rrx", .rrx, 0, 0, 0 },
    .{ "neg", .neg, 0, 0, 0 },
    // multiplications
    .{ "mul", .mul, 0, 0, 0 },
    .{ "mla", .four, 0x0020_0090, 0xfb00_0000, 1 },
    .{ "mls", .four, 0x0060_0090, 0xfb00_0010, 0 },
    .{ "umull", .long, 0x0080_0090, 0xfba0_0000, 1 },
    .{ "umlal", .long, 0x00a0_0090, 0xfbe0_0000, 1 },
    .{ "smull", .long, 0x00c0_0090, 0xfb80_0000, 1 },
    .{ "smlal", .long, 0x00e0_0090, 0xfbc0_0000, 1 },
    .{ "umaal", .long, 0x0040_0090, 0xfbe0_0060, 0 },
    .{ "smulbb", .three, 0x0160_0080, 0xfb10_f000, 0 },
    .{ "smultb", .three, 0x0160_00a0, 0xfb10_f020, 0 },
    .{ "smulbt", .three, 0x0160_00c0, 0xfb10_f010, 0 },
    .{ "smultt", .three, 0x0160_00e0, 0xfb10_f030, 0 },
    .{ "smulwb", .three, 0x0120_00a0, 0xfb30_f000, 0 },
    .{ "smulwt", .three, 0x0120_00e0, 0xfb30_f010, 0 },
    .{ "smlabb", .four, 0x0100_0080, 0xfb10_0000, 0 },
    .{ "smlatb", .four, 0x0100_00a0, 0xfb10_0020, 0 },
    .{ "smlabt", .four, 0x0100_00c0, 0xfb10_0010, 0 },
    .{ "smlatt", .four, 0x0100_00e0, 0xfb10_0030, 0 },
    .{ "smlawb", .four, 0x0120_0080, 0xfb30_0000, 0 },
    .{ "smlawt", .four, 0x0120_00c0, 0xfb30_0010, 0 },
    .{ "smlalbb", .long, 0x0140_0080, 0xfbc0_0080, 0 },
    .{ "smlaltb", .long, 0x0140_00a0, 0xfbc0_00a0, 0 },
    .{ "smlalbt", .long, 0x0140_00c0, 0xfbc0_0090, 0 },
    .{ "smlaltt", .long, 0x0140_00e0, 0xfbc0_00b0, 0 },
    .{ "smmul", .three, 0x0750_f010, 0xfb50_f000, 0 },
    .{ "smmulr", .three, 0x0750_f030, 0xfb50_f010, 0 },
    .{ "smmla", .four, 0x0750_0010, 0xfb50_0000, 0 },
    .{ "smmlar", .four, 0x0750_0030, 0xfb50_0010, 0 },
    .{ "smmls", .four, 0x0750_00d0, 0xfb60_0000, 0 },
    .{ "smmlsr", .four, 0x0750_00f0, 0xfb60_0010, 0 },
    .{ "smuad", .three, 0x0700_f010, 0xfb20_f000, 0 },
    .{ "smuadx", .three, 0x0700_f030, 0xfb20_f010, 0 },
    .{ "smusd", .three, 0x0700_f050, 0xfb40_f000, 0 },
    .{ "smusdx", .three, 0x0700_f070, 0xfb40_f010, 0 },
    .{ "smlad", .four, 0x0700_0010, 0xfb20_0000, 0 },
    .{ "smladx", .four, 0x0700_0030, 0xfb20_0010, 0 },
    .{ "smlsd", .four, 0x0700_0050, 0xfb40_0000, 0 },
    .{ "smlsdx", .four, 0x0700_0070, 0xfb40_0010, 0 },
    .{ "smlald", .long, 0x0740_0010, 0xfbc0_00c0, 0 },
    .{ "smlaldx", .long, 0x0740_0030, 0xfbc0_00d0, 0 },
    .{ "smlsld", .long, 0x0740_0050, 0xfbd0_00c0, 0 },
    .{ "smlsldx", .long, 0x0740_0070, 0xfbd0_00d0, 0 },
    .{ "sdiv", .three, 0x0710_f010, 0xfb90_f0f0, 0 },
    .{ "udiv", .three, 0x0730_f010, 0xfbb0_f0f0, 0 },
    .{ "usad8", .three, 0x0780_f010, 0xfb70_f000, 0 },
    .{ "usada8", .four, 0x0780_0010, 0xfb70_0000, 0 },
    // bits and bytes
    .{ "sel", .parallel, 0x0680_0fb0, 0xfaa0_f080, 0 },
    .{ "qadd", .saturating, 0x0100_0050, 0xfa80_f080, 0 },
    .{ "qsub", .saturating, 0x0120_0050, 0xfa80_f0a0, 0 },
    .{ "qdadd", .saturating, 0x0140_0050, 0xfa80_f090, 0 },
    .{ "qdsub", .saturating, 0x0160_0050, 0xfa80_f0b0, 0 },
    .{ "sxtb16", .extend, 0x0680_0070, 0xfa20_f080, 0 },
    .{ "sxtb", .extend, 0x06a0_0070, 0xfa40_f080, 0xb240 },
    .{ "sxth", .extend, 0x06b0_0070, 0xfa00_f080, 0xb200 },
    .{ "uxtb16", .extend, 0x06c0_0070, 0xfa30_f080, 0 },
    .{ "uxtb", .extend, 0x06e0_0070, 0xfa50_f080, 0xb2c0 },
    .{ "uxth", .extend, 0x06f0_0070, 0xfa10_f080, 0xb280 },
    .{ "sxtab16", .extend_add, 0x0680_0070, 0xfa20_f080, 0 },
    .{ "sxtab", .extend_add, 0x06a0_0070, 0xfa40_f080, 0 },
    .{ "sxtah", .extend_add, 0x06b0_0070, 0xfa00_f080, 0 },
    .{ "uxtab16", .extend_add, 0x06c0_0070, 0xfa30_f080, 0 },
    .{ "uxtab", .extend_add, 0x06e0_0070, 0xfa50_f080, 0 },
    .{ "uxtah", .extend_add, 0x06f0_0070, 0xfa10_f080, 0 },
    .{ "rev", .reverse, 0x06bf_0f30, 0xfa90_f080, 0xba00 },
    .{ "rev16", .reverse, 0x06bf_0fb0, 0xfa90_f090, 0xba40 },
    .{ "revsh", .reverse, 0x06ff_0fb0, 0xfa90_f0b0, 0xbac0 },
    .{ "rbit", .reverse, 0x06ff_0f30, 0xfa90_f0a0, 0 },
    .{ "clz", .reverse, 0x016f_0f10, 0xfab0_f080, 0 },
    .{ "sbfx", .field, 0x07a0_0050, 0xf340_0000, 0 },
    .{ "ubfx", .field, 0x07e0_0050, 0xf3c0_0000, 0 },
    .{ "bfi", .insert, 0x07c0_0010, 0xf360_0000, 0 },
    .{ "bfc", .clear, 0x07c0_001f, 0xf36f_0000, 0 },
    .{ "ssat", .sat, 0x06a0_0010, 0xf300_0000, 1 },
    .{ "usat", .sat, 0x06e0_0010, 0xf380_0000, 0 },
    .{ "pkhbt", .pack, 0x0680_0010, 0xeac0_0000, 0 },
    .{ "pkhtb", .pack, 0x0680_0050, 0xeac0_0020, 2 },
    // memory
    .{ "ldr", .memory, 0, 0, load | 2 },
    .{ "ldrb", .memory, 0, 0, load },
    .{ "ldrh", .memory, 0, 0, load | 1 },
    .{ "ldrsb", .memory, 0, 0, load | signed },
    .{ "ldrsh", .memory, 0, 0, load | signed | 1 },
    .{ "str", .memory, 0, 0, 2 },
    .{ "strb", .memory, 0, 0, 0 },
    .{ "strh", .memory, 0, 0, 1 },
    .{ "ldrt", .memory, 0, 0, load | user | 2 },
    .{ "ldrbt", .memory, 0, 0, load | user },
    .{ "ldrht", .memory, 0, 0, load | user | 1 },
    .{ "ldrsbt", .memory, 0, 0, load | signed | user },
    .{ "ldrsht", .memory, 0, 0, load | signed | user | 1 },
    .{ "strt", .memory, 0, 0, user | 2 },
    .{ "strbt", .memory, 0, 0, user },
    .{ "strht", .memory, 0, 0, user | 1 },
    .{ "ldrd", .pair, 0x0000_00d0, 0xe850_0000, load },
    .{ "strd", .pair, 0x0000_00f0, 0xe840_0000, 0 },
    .{ "ldm", .multiple, up, 0, load },
    .{ "ldmia", .multiple, up, 0, load },
    .{ "ldmfd", .multiple, up, 0, load },
    .{ "ldmib", .multiple, before | up, 0, load },
    .{ "ldmed", .multiple, before | up, 0, load },
    .{ "ldmda", .multiple, 0, 0, load },
    .{ "ldmfa", .multiple, 0, 0, load },
    .{ "ldmdb", .multiple, before, 0, load },
    .{ "ldmea", .multiple, before, 0, load },
    .{ "stm", .multiple, up, 0, 0 },
    .{ "stmia", .multiple, up, 0, 0 },
    .{ "stmea", .multiple, up, 0, 0 },
    .{ "stmib", .multiple, before | up, 0, 0 },
    .{ "stmfa", .multiple, before | up, 0, 0 },
    .{ "stmda", .multiple, 0, 0, 0 },
    .{ "stmed", .multiple, 0, 0, 0 },
    .{ "stmdb", .multiple, before, 0, 0 },
    .{ "stmfd", .multiple, before, 0, 0 },
    .{ "push", .push, 0, 0, 0 },
    .{ "pop", .pop, 0, 0, 0 },
    .{ "pld", .preload, 0xf550_f000, 0xf890_f000, 0 },
    .{ "pldw", .preload, 0xf510_f000, 0xf8b0_f000, 0 },
    .{ "pli", .preload, 0xf450_f000, 0xf990_f000, 0 },
    .{ "adr", .adr, 0, 0, 0 },
    // jumps
    .{ "b", .b, 0, 0, 0 },
    .{ "bl", .bl, 0, 0, 0 },
    .{ "blx", .blx, 0, 0, 0 },
    .{ "bx", .bx, 0, 0, 0 },
    .{ "bxj", .bxj, 0, 0, 0 },
    .{ "cbz", .cbz, 0, 0xb100, 0 },
    .{ "cbnz", .cbz, 0, 0xb900, 0 },
    .{ "tbb", .table, 0, 0xe8d0_f000, 0 },
    .{ "tbh", .table, 0, 0xe8d0_f010, 1 },
    // atomics
    .{ "ldrex", .exclusive, 0x0190_0f9f, 0xe850_0f00, 1 },
    .{ "ldrexb", .exclusive, 0x01d0_0f9f, 0xe8d0_0f4f, 0 },
    .{ "ldrexh", .exclusive, 0x01f0_0f9f, 0xe8d0_0f5f, 0 },
    .{ "lda", .exclusive, 0x0190_0c9f, 0xe8d0_0faf, 0 },
    .{ "ldab", .exclusive, 0x01d0_0c9f, 0xe8d0_0f8f, 0 },
    .{ "ldah", .exclusive, 0x01f0_0c9f, 0xe8d0_0f9f, 0 },
    .{ "ldaex", .exclusive, 0x0190_0e9f, 0xe8d0_0fef, 0 },
    .{ "ldaexb", .exclusive, 0x01d0_0e9f, 0xe8d0_0fcf, 0 },
    .{ "ldaexh", .exclusive, 0x01f0_0e9f, 0xe8d0_0fdf, 0 },
    .{ "strex", .exclusive_store, 0x0180_0f90, 0xe840_0000, 1 },
    .{ "strexb", .exclusive_store, 0x01c0_0f90, 0xe8c0_0f40, 0 },
    .{ "strexh", .exclusive_store, 0x01e0_0f90, 0xe8c0_0f50, 0 },
    .{ "stlex", .exclusive_store, 0x0180_0e90, 0xe8c0_0fe0, 0 },
    .{ "stlexb", .exclusive_store, 0x01c0_0e90, 0xe8c0_0fc0, 0 },
    .{ "stlexh", .exclusive_store, 0x01e0_0e90, 0xe8c0_0fd0, 0 },
    .{ "ldrexd", .exclusive_pair, 0x01b0_0f9f, 0xe8d0_007f, 0 },
    .{ "ldaexd", .exclusive_pair, 0x01b0_0e9f, 0xe8d0_00ff, 0 },
    .{ "strexd", .exclusive_store_pair, 0x01a0_0f90, 0xe8c0_0070, 0 },
    .{ "stlexd", .exclusive_store_pair, 0x01a0_0e90, 0xe8c0_00f0, 0 },
    .{ "stl", .release, 0x0180_fc90, 0xe8c0_0faf, 0 },
    .{ "stlb", .release, 0x01c0_fc90, 0xe8c0_0f8f, 0 },
    .{ "stlh", .release, 0x01e0_fc90, 0xe8c0_0f9f, 0 },
    .{ "clrex", .clrex, 0xf57f_f01f, 0xf3bf_8f2f, 0 },
    .{ "swp", .swp, 0x0100_0090, 0, 0 },
    .{ "swpb", .swp, 0x0140_0090, 0, 0 },
    .{ "dsb", .barrier, 0xf57f_f040, 0xf3bf_8f40, 0 },
    .{ "dmb", .barrier, 0xf57f_f050, 0xf3bf_8f50, 0 },
    .{ "isb", .barrier, 0xf57f_f060, 0xf3bf_8f60, 0 },
    // the system
    .{ "nop", .hint, 0, 0, 0 },
    .{ "yield", .hint, 0, 0, 1 },
    .{ "wfe", .hint, 0, 0, 2 },
    .{ "wfi", .hint, 0, 0, 3 },
    .{ "sev", .hint, 0, 0, 4 },
    .{ "sevl", .hint, 0, 0, 5 },
    .{ "csdb", .hint, 0, 0, 20 },
    .{ "hint", .hint_number, 0, 0, 0 },
    .{ "bkpt", .bkpt, 0, 0, 0 },
    .{ "udf", .udf, 0, 0, 0 },
    .{ "svc", .svc, 0, 0, 0 },
    .{ "swi", .svc, 0, 0, 0 },
    .{ "hvc", .hvc, 0, 0, 0 },
    .{ "smc", .smc, 0, 0, 0 },
    .{ "mrs", .mrs, 0, 0, 0 },
    .{ "msr", .msr, 0, 0, 0 },
    .{ "cpsie", .cps, 2, 0, 0 },
    .{ "cpsid", .cps, 3, 0, 0 },
    .{ "cps", .cps, 0, 0, 0 },
    .{ "setend", .setend, 0, 0, 0 },
    // coprocessors
    .{ "mcr", .mcr, 0x0e00_0010, 0, 0 },
    .{ "mcr2", .mcr, 0x0e00_0010, 0, 1 },
    .{ "mrc", .mcr, 0x0e10_0010, 0, 0 },
    .{ "mrc2", .mcr, 0x0e10_0010, 0, 1 },
    .{ "mcrr", .mcrr, 0x0c40_0000, 0, 0 },
    .{ "mcrr2", .mcrr, 0x0c40_0000, 0, 1 },
    .{ "mrrc", .mcrr, 0x0c50_0000, 0, 0 },
    .{ "mrrc2", .mcrr, 0x0c50_0000, 0, 1 },
    .{ "cdp", .cdp, 0x0e00_0000, 0, 0 },
    .{ "cdp2", .cdp, 0x0e00_0000, 0, 1 },
    .{ "ldc", .ldc, 0x0c10_0000, 0, 0 },
    .{ "ldcl", .ldc, 0x0c50_0000, 0, 0 },
    .{ "ldc2", .ldc, 0x0c10_0000, 0, 1 },
    .{ "ldc2l", .ldc, 0x0c50_0000, 0, 1 },
    .{ "stc", .ldc, 0x0c00_0000, 0, 0 },
    .{ "stcl", .ldc, 0x0c40_0000, 0, 0 },
    .{ "stc2", .ldc, 0x0c00_0000, 0, 1 },
    .{ "stc2l", .ldc, 0x0c40_0000, 0, 1 },
    // floating point: with 0x100 for doubles
    .{ "vmla", .v_three, 0x0e00_0a00, 0, 0 },
    .{ "vmls", .v_three, 0x0e00_0a40, 0, 0 },
    .{ "vnmls", .v_three, 0x0e10_0a00, 0, 0 },
    .{ "vnmla", .v_three, 0x0e10_0a40, 0, 0 },
    .{ "vmul", .v_three, 0x0e20_0a00, 0, 0 },
    .{ "vnmul", .v_three, 0x0e20_0a40, 0, 0 },
    .{ "vadd", .v_three, 0x0e30_0a00, 0, 0 },
    .{ "vsub", .v_three, 0x0e30_0a40, 0, 0 },
    .{ "vdiv", .v_three, 0x0e80_0a00, 0, 0 },
    .{ "vfnms", .v_three, 0x0e90_0a00, 0, 0 },
    .{ "vfnma", .v_three, 0x0e90_0a40, 0, 0 },
    .{ "vfma", .v_three, 0x0ea0_0a00, 0, 0 },
    .{ "vfms", .v_three, 0x0ea0_0a40, 0, 0 },
    .{ "vabs", .v_two, 0x0eb0_0ac0, 0, 0 },
    .{ "vneg", .v_two, 0x0eb1_0a40, 0, 0 },
    .{ "vsqrt", .v_two, 0x0eb1_0ac0, 0, 0 },
    .{ "vcmp", .v_compare, 0x0eb4_0a40, 0, 0 },
    .{ "vcmpe", .v_compare, 0x0eb4_0ac0, 0, 0 },
    .{ "vcvt", .v_convert, 0, 0, 0 },
    .{ "vcvtr", .v_convert, 0, 0, 1 },
    .{ "vmov", .v_mov, 0, 0, 0 },
    .{ "vldr", .v_memory, 0x0d10_0a00, 0, load },
    .{ "vstr", .v_memory, 0x0d00_0a00, 0, 0 },
    .{ "vldm", .v_multiple, 0x0c90_0a00, 0, 0 },
    .{ "vldmia", .v_multiple, 0x0c90_0a00, 0, 0 },
    .{ "vldmdb", .v_multiple, 0x0d10_0a00, 0, 1 },
    .{ "vstm", .v_multiple, 0x0c80_0a00, 0, 0 },
    .{ "vstmia", .v_multiple, 0x0c80_0a00, 0, 0 },
    .{ "vstmdb", .v_multiple, 0x0d00_0a00, 0, 1 },
    .{ "vpush", .v_push, 0x0d2d_0a00, 0, 0 },
    .{ "vpop", .v_push, 0x0cbd_0a00, 0, 0 },
    .{ "vmrs", .v_status, 0, 0, 0 },
    .{ "fmrx", .v_status, 0, 0, 0 },
    .{ "vmsr", .v_set, 0, 0, 0 },
    .{ "fmxr", .v_set, 0, 0, 0 },
    .{ "fmstat", .v_flags, 0, 0, 0 },
};

fn rowOf(name: []const u8) ?Row {
    for (rows) |r| if (eql(u8, r[0], name)) return r;
    // sadd16, uhsub8, qasx, ...: all of the same form.
    const sets = [_]struct { []const u8, u32, u32 }{
        .{ "sh", 0x0630_0000, 0x20 }, .{ "uq", 0x0660_0000, 0x50 }, .{ "uh", 0x0670_0000, 0x60 },
        .{ "s", 0x0610_0000, 0x00 },  .{ "q", 0x0620_0000, 0x10 },  .{ "u", 0x0650_0000, 0x40 },
    };
    const forms_ = [_]struct { []const u8, u32, u32 }{
        .{ "add16", 0xf10, 0xfa90_f000 }, .{ "asx", 0xf30, 0xfaa0_f000 },  .{ "sax", 0xf50, 0xfae0_f000 },
        .{ "sub16", 0xf70, 0xfad0_f000 }, .{ "add8", 0xf90, 0xfa80_f000 }, .{ "sub8", 0xff0, 0xfac0_f000 },
    };
    for (sets) |x| {
        if (!std.mem.startsWith(u8, name, x[0])) continue;
        for (forms_) |y| if (eql(u8, name[x[0].len..], y[0])) return .{ name, .parallel, x[1] | y[1], x[2] | y[2], 0 };
    }
    return null;
}
/// It may have an `s` that sets the flags.
fn takesS(r: Row) bool {
    return switch (r[1]) {
        .dp => r[4] == 0,
        .mov => !eql(u8, r[0], "cpy"),
        .shift, .rrx, .neg, .mul => true,
        .four, .long => r[4] == 1,
        else => false,
    };
}
pub fn condition(w: []const u8) ?u32 {
    const all = [_][]const u8{ "eq", "ne", "cs", "cc", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "al" };
    for (all, 0..) |x, k| if (eql(u8, x, w)) return @intCast(k);
    if (eql(u8, w, "hs")) return 2;
    if (eql(u8, w, "lo")) return 3;
    return null;
}

/// The last operand of most instructions.
const Second = struct {
    imm: ?i64 = null,
    r: u32 = 0,
    sh: u32 = 0,
    /// 0 to 31, as it is encoded.
    n: u32 = 0,
    by: ?u32 = null,

    fn simple(x: *const Second) bool {
        return x.imm == null and x.by == null and x.sh == 0 and x.n == 0;
    }
};
const Address = struct {
    base: u32,
    imm: i64 = 0,
    /// Null: `imm` counts.
    index: ?u32 = null,
    minus: bool = false,
    sh: u32 = 0,
    n: u32 = 0,
    /// The offset counts for this access; else only for the register afterwards.
    pre: bool = true,
    back: bool = false,
};
const Shift = enum(u32) { lsl, lsr, asr, ror, rrx };

pub const Inst = struct {
    a: *Asm,
    l: *Lex,
    thumb: bool,
    name: []const u8,
    types: []const u8 = "",
    cc: u32 = 14,
    s: bool = false,
    size: enum { any, narrow, wide } = .any,
    in_it: bool = false,

    // operands

    pub fn comma(i: *Inst) Error!void {
        if (!i.l.eat(',')) return i.a.fail("an operand is missing", .{});
    }
    pub fn more(i: *Inst) bool {
        return i.l.peek() == ',';
    }
    pub fn tryAny(i: *Inst) ?Reg {
        i.l.skip();
        const save = i.l.i;
        if (register(i.a, i.l.word())) |r| return r;
        i.l.i = save;
        return null;
    }
    fn tryReg(i: *Inst) ?u32 {
        i.l.skip();
        const save = i.l.i;
        if (register(i.a, i.l.word())) |r| if (r.kind == .r) return r.n;
        i.l.i = save;
        return null;
    }
    pub fn kind(i: *Inst, want: RegKind) Error!u32 {
        i.l.skip();
        const save = i.l.i;
        if (register(i.a, i.l.word())) |r| if (r.kind == want) return r.n;
        i.l.i = save;
        const what: []const u8 = switch (want) {
            .r => "a register",
            .s => "a register s0 to s31",
            .d => "a register d0 to d31",
            .q => "a register q0 to q15",
            .c => "a coprocessor register",
            .p => "a coprocessor",
        };
        return i.a.fail("not {s}: '{s}'", .{ what, i.l.rest() });
    }
    pub fn reg(i: *Inst) Error!u32 {
        return i.kind(.r);
    }
    pub fn hash(i: *Inst) void {
        while (i.l.eat('#')) {}
    }
    pub fn number(i: *Inst, min: i64, max: i64) Error!u32 {
        i.hash();
        const v = try i.a.absolute(i.l);
        if (v < min or v > max) return i.a.fail("{d} is not between {d} and {d}", .{ v, min, max });
        return bits(v);
    }
    fn constant(i: *Inst) Error!i64 {
        i.hash();
        const v = try i.a.absolute(i.l);
        if (v < -0x8000_0000 or v > 0xffff_ffff) return i.a.fail("{d} does not fit in 32 bits", .{v});
        return v;
    }
    fn shiftName(i: *Inst) ?Shift {
        i.l.skip();
        const save = i.l.i;
        var buf: [32]u8 = undefined;
        const w = lower(i.l.word(), &buf);
        if (std.meta.stringToEnum(Shift, w)) |x| return x;
        if (eql(u8, w, "asl")) return .lsl;
        i.l.i = save;
        return null;
    }
    fn distance(i: *Inst, sh: Shift, r: u32) Error!Second {
        if (sh == .rrx) return .{ .r = r, .sh = 3 };
        if (i.tryReg()) |by| return .{ .r = r, .sh = @backingInt(sh), .by = by };
        const n = try i.number(0, 32);
        if (n == 0) return .{ .r = r };
        if (n == 32 and (sh == .lsl or sh == .ror)) return i.a.fail("this shift is not possible", .{});
        return .{ .r = r, .sh = @backingInt(sh), .n = n & 31 };
    }
    fn second(i: *Inst) Error!Second {
        const r = i.tryReg() orelse {
            switch (i.l.peek()) {
                '#', '0'...'9', '-', '~', '(' => {},
                else => return i.a.fail("not a register or a number: '{s}'", .{i.l.rest()}),
            }
            return .{ .imm = try i.constant() };
        };
        if (!i.more()) return .{ .r = r };
        const save = i.l.i;
        try i.comma();
        const sh = i.shiftName() orelse {
            i.l.i = save;
            return .{ .r = r };
        };
        return i.distance(sh, r);
    }
    /// [r0], [r0, #4], [r0, #4]!, [r0], #4, [r0, -r1, lsl #2] ...
    fn address(i: *Inst) Error!Address {
        const l = i.l;
        if (!l.eat('[')) return i.a.fail("not an address: '{s}'", .{l.rest()});
        var m: Address = .{ .base = try i.reg() };
        if (l.eat(']')) {
            if (!i.more()) {
                m.back = l.eat('!');
                return m;
            }
            try i.comma();
            m.pre = false;
            m.back = true;
            try i.offset(&m);
            return m;
        }
        try i.comma();
        try i.offset(&m);
        if (!l.eat(']')) return i.a.fail("missing ']'", .{});
        m.back = l.eat('!');
        return m;
    }
    fn offset(i: *Inst, m: *Address) Error!void {
        const l = i.l;
        if (l.peek() == ':') return i.a.unsupported("an alignment in an address is not supported", .{});
        const save = l.i;
        const minus = l.eat('-');
        if (!minus) _ = l.eat('+');
        if (i.tryReg()) |r| {
            m.index = r;
            m.minus = minus;
            if (!i.more()) return;
            const at = l.i;
            try i.comma();
            const sh = i.shiftName() orelse {
                l.i = at;
                return;
            };
            const x = try i.distance(sh, r);
            if (x.by != null) return i.a.fail("the shift in an address needs a number", .{});
            m.sh = x.sh;
            m.n = x.n;
            return;
        }
        l.i = save;
        i.hash();
        // #-0 is another instruction than #0.
        const negative = l.peek() == '-';
        const v = try i.a.absolute(l);
        if (v < -0xffff_ffff or v > 0xffff_ffff) return i.a.fail("the offset {d} is too large", .{v});
        m.minus = v < 0 or (v == 0 and negative);
        m.imm = if (v < 0) -v else v;
    }
    /// An address that is only a register, with an offset where `max` is not 0.
    fn base(i: *Inst, max: u32) Error!struct { r: u32, off: u32 } {
        const m = try i.address();
        if (m.index != null or m.back or m.minus or m.imm > max or m.imm & 3 != 0) return i.a.fail("this address is not possible here", .{});
        return .{ .r = m.base, .off = @intCast(m.imm) };
    }
    /// {r4-r7, lr}
    fn list(i: *Inst) Error!u32 {
        if (!i.l.eat('{')) return i.a.fail("a list of registers is missing", .{});
        var all: u32 = 0;
        while (true) {
            const first = try i.reg();
            const last = if (i.l.eat('-')) try i.reg() else first;
            if (last < first) return i.a.fail("the registers of a list go up", .{});
            for (first..last + 1) |r| all |= @as(u32, 1) << @intCast(r);
            if (!i.l.eat(',')) break;
        }
        if (!i.l.eat('}')) return i.a.fail("missing '}}'", .{});
        return all;
    }
    const Floats = struct { first: u32, count: u32, double: bool };
    fn floats(i: *Inst) Error!Floats {
        if (!i.l.eat('{')) return i.a.fail("a list of registers is missing", .{});
        var x: Floats = .{ .first = 0, .count = 0, .double = false };
        while (true) {
            const r = i.tryAny() orelse return i.a.fail("not a register: '{s}'", .{i.l.rest()});
            if (r.kind != .s and r.kind != .d) return i.a.fail("the list needs registers for floats", .{});
            if (x.count == 0) {
                x.first = r.n;
                x.double = r.kind == .d;
            }
            const last = if (i.l.eat('-')) try i.kind(r.kind) else r.n;
            if ((r.kind == .d) != x.double or r.n != x.first + x.count or last < r.n) return i.a.fail("the registers of this list follow each other", .{});
            x.count = last + 1 - x.first;
            if (!i.l.eat(',')) break;
        }
        if (!i.l.eat('}')) return i.a.fail("missing '}}'", .{});
        if (x.double and x.count > 16) return i.a.fail("the list has more than 16 registers", .{});
        return x;
    }

    // what is written

    fn always(i: *Inst) Error!void {
        if (!i.thumb and i.cc != 14) return i.a.fail("'{s}' cannot have a condition", .{i.name});
    }
    fn armOnly(i: *Inst) Error!void {
        if (i.thumb) return i.a.fail("Thumb has no '{s}'", .{i.name});
    }
    fn thumbOnly(i: *Inst) Error!void {
        if (!i.thumb) return i.a.fail("'{s}' is for Thumb", .{i.name});
    }
    fn a32(i: *Inst, w: u32) Error!void {
        try i.a.word32((i.cc << 28) | w);
    }
    fn half(i: *Inst, w: u32) Error!void {
        if (i.size == .wide) return i.a.fail("'{s}' has no long form", .{i.name});
        try i.a.int(w, 2);
    }
    pub fn t32(i: *Inst, w: u32) Error!void {
        if (i.a.arm.thumb1 and !(i.a.arm.base8 and baseline(w))) return i.a.fail("this processor has no short form of this '{s}'", .{i.name});
        try i.t32Any(w);
    }
    /// The long instructions of ARMv8-M baseline that ARMv6-M does not have.
    fn baseline(w: u32) bool {
        const op3 = (w >> 4) & 15;
        return w & 0xfb70_8000 == 0xf240_0000 or // movw, movt
            w & 0xf800_d000 == 0xf000_9000 or // b
            w & 0xffd0_f0f0 == 0xfb90_f0f0 or // sdiv, udiv
            w & 0xffe0_0000 == 0xe840_0000 or // strex, ldrex, tt
            // stlb, stlh, stl, strexb, strexh, stlex, and the loads
            (w & 0xffe0_0000 == 0xe8c0_0000 and op3 >= 4 and op3 != 6 and op3 != 7 and op3 != 11 and op3 != 15) or
            w == 0xf3bf_8f2f or // clrex
            w == 0xe97f_e97f; // sg
    }
    /// What every Thumb has.
    fn t32Any(i: *Inst, w: u32) Error!void {
        if (i.size == .narrow) return i.a.fail("this '{s}' has no short form", .{i.name});
        // In one piece, for the fixups.
        var b: [4]u8 = undefined;
        putT32(&b, i.a.codeOrder(), w);
        try i.a.bytes(&b);
    }
    fn either(i: *Inst, w: u32, t: u32) Error!void {
        return if (i.thumb) i.t32(t) else i.a32(w);
    }
    fn short(i: *const Inst) bool {
        return i.size != .wide;
    }
    /// The short instructions set the flags outside of an it block, and never inside.
    fn flagged(i: *const Inst) bool {
        return i.s == !i.in_it;
    }
    fn sBit(i: *const Inst) u32 {
        return @as(u32, @intFromBool(i.s)) << 20;
    }
    /// A coprocessor instruction, which both have alike.
    pub fn co(i: *Inst, w: u32, two: bool) Error!void {
        const top: u32 = if (two) 0xf000_0000 else 0xe000_0000;
        if (i.thumb) return i.t32(top | w);
        if (!two) return i.a32(w);
        try i.always();
        return i.a.word32(top | w);
    }
    fn unfit(i: *Inst, v: i64) Error {
        return i.a.fail("'{s}' cannot have the number {d}", .{ i.name, v });
    }
    fn low(r: u32) bool {
        return r < 8;
    }

    /// The same with the other operation and the other number.
    fn opposite(op: Dp, v: i64) ?struct { op: Dp, v: i64 } {
        return switch (op) {
            .add => .{ .op = .sub, .v = -v },
            .sub => .{ .op = .add, .v = -v },
            .adc => .{ .op = .sbc, .v = ~v },
            .sbc => .{ .op = .adc, .v = ~v },
            .@"and" => .{ .op = .bic, .v = ~v },
            .bic => .{ .op = .@"and", .v = ~v },
            .orr => .{ .op = .orn, .v = ~v },
            .orn => .{ .op = .orr, .v = ~v },
            else => null,
        };
    }
    fn data(i: *Inst, op: Dp, d: u32, n: u32, x: *const Second, two: bool) Error!void {
        if (i.thumb) return i.dataThumb(op, d, n, x, two);
        const num = dp_a32[@backingInt(op)];
        if (num == no_op) return i.a.fail("A32 has no '{s}'", .{i.name});
        const rest = i.sBit() | (n << 16) | (d << 12);
        const v = x.imm orelse return i.a32((num << 21) | rest | registerBits(x));
        if (turned(bits(v))) |e| return i.a32(0x0200_0000 | (num << 21) | rest | e);
        const o = opposite(op, v) orelse return i.unfit(v);
        const other = dp_a32[@backingInt(o.op)];
        if (other == no_op) return i.unfit(v);
        const e = turned(bits(o.v)) orelse return i.unfit(v);
        return i.a32(0x0200_0000 | (other << 21) | rest | e);
    }
    fn registerBits(x: *const Second) u32 {
        if (x.by) |by| return (by << 8) | (x.sh << 5) | 0x10 | x.r;
        return (x.n << 7) | (x.sh << 5) | x.r;
    }
    /// The shifted register of T32.
    fn wideBits(i: *Inst, x: *const Second) Error!u32 {
        if (x.by != null) return i.a.fail("Thumb has no shift by a register here", .{});
        return ((x.n >> 2) << 12) | ((x.n & 3) << 6) | (x.sh << 4) | x.r;
    }

    fn dataThumb(i: *Inst, op0: Dp, d: u32, n: u32, x: *const Second, two: bool) Error!void {
        var op = op0;
        const s = i.sBit();
        if (dp_t32[@backingInt(op)] == no_op) return i.a.fail("Thumb has no '{s}'", .{i.name});
        if (x.imm) |v0| {
            var v = v0;
            if ((op == .add or op == .sub) and v < 0) {
                op = if (op == .add) .sub else .add;
                v = -v;
            }
            if (i.short()) {
                if (op == .add or op == .sub) {
                    const less = op == .sub;
                    if (!i.s and v & 3 == 0) {
                        const q: u32 = bits(v >> 2);
                        if (n == 13 and d == 13 and v <= 508) return i.half((if (less) @as(u32, 0xb080) else 0xb000) | q);
                        if (n == 13 and low(d) and v <= 1020 and !less) return i.half(0xa800 | (d << 8) | q);
                        if (n == 15 and low(d) and v <= 1020 and !less) return i.half(0xa000 | (d << 8) | q);
                    }
                    if (low(d) and low(n) and i.flagged()) {
                        const eight = d == n and v <= 255;
                        if (v <= 7 and !(two and eight)) return i.half((if (less) @as(u32, 0x1e00) else 0x1c00) | (bits(v) << 6) | (n << 3) | d);
                        if (eight) return i.half((if (less) @as(u32, 0x3800) else 0x3000) | (d << 8) | bits(v));
                    }
                }
                if (op == .rsb and v == 0 and low(d) and low(n) and i.flagged()) return i.half(0x4240 | (n << 3) | d);
            }
            if (d == 15) {
                // subs pc, lr, #n returns from an exception.
                if (op == .sub and i.s and n == 14 and v <= 255) return i.t32(0xf3de_8f00 | bits(v));
                return i.a.fail("'{s}' cannot write pc in Thumb", .{i.name});
            }
            const where = s | (n << 16) | (d << 8);
            if (pattern(bits(v))) |e| return i.t32(0xf000_0000 | spread(e) | (dp_t32[@backingInt(op)] << 21) | where);
            if ((op == .add or op == .sub) and !i.s and v <= 0xfff)
                return i.t32((if (op == .add) @as(u32, 0xf200_0000) else 0xf2a0_0000) | spread(bits(v)) | where);
            const o = opposite(op, v) orelse return i.unfit(v0);
            const e = pattern(bits(o.v)) orelse return i.unfit(v0);
            return i.t32(0xf000_0000 | spread(e) | (dp_t32[@backingInt(o.op)] << 21) | where);
        }
        const m = x.r;
        if (i.short() and x.simple()) {
            const all = low(d) and low(n) and low(m) and i.flagged();
            if (op == .add) {
                if (all) return i.half(0x1800 | (m << 6) | (n << 3) | d);
                if (!i.s and (d == n or d == m)) {
                    const o = if (d == n) m else n;
                    return i.half(0x4400 | ((d >> 3) << 7) | (o << 3) | (d & 7));
                }
            } else if (op == .sub) {
                if (all) return i.half(0x1a00 | (m << 6) | (n << 3) | d);
            } else if (dp_t16[@backingInt(op)] != no_op and all) {
                const num = dp_t16[@backingInt(op)] << 6;
                if (d == n) return i.half(0x4000 | num | (m << 3) | d);
                if (d == m and op != .sbc and op != .bic) return i.half(0x4000 | num | (n << 3) | d);
            }
        }
        if (d == 15 or n == 15 or m == 15) return i.a.fail("'{s}' cannot have pc here in Thumb", .{i.name});
        return i.t32(0xea00_0000 | (dp_t32[@backingInt(op)] << 21) | s | (n << 16) | (d << 8) | try i.wideBits(x));
    }

    fn compare(i: *Inst, r: Row) Error!void {
        const n = try i.reg();
        try i.comma();
        const x = try i.second();
        if (!i.thumb) {
            const v = x.imm orelse return i.a32((r[2] << 21) | 0x0010_0000 | (n << 16) | registerBits(&x));
            if (turned(bits(v))) |e| return i.a32(0x0210_0000 | (r[2] << 21) | (n << 16) | e);
            if (r[2] < 10) return i.unfit(v);
            const e = turned(bits(-v)) orelse return i.unfit(v);
            return i.a32(0x0210_0000 | ((r[2] ^ 1) << 21) | (n << 16) | e);
        }
        if (x.imm) |v0| {
            var t = r[3];
            var v = v0;
            if (t >= 8 and v < 0) {
                t = if (t == 13) 8 else 13;
                v = -v;
            }
            if (i.short() and t == 13 and low(n) and v >= 0 and v <= 255) return i.half(0x2800 | (n << 8) | bits(v));
            const e = pattern(bits(v)) orelse blk: {
                if (t < 8) return i.unfit(v0);
                t = if (t == 13) 8 else 13;
                break :blk pattern(bits(-v)) orelse return i.unfit(v0);
            };
            return i.t32(0xf010_0f00 | spread(e) | (t << 21) | (n << 16));
        }
        if (i.short() and x.simple()) {
            if (r[4] != 0 and low(n) and low(x.r)) return i.half(r[4] | (x.r << 3) | n);
            if (r[3] == 13) return i.half(0x4500 | ((n >> 3) << 7) | (x.r << 3) | (n & 7));
        }
        return i.t32(0xea10_0f00 | (r[3] << 21) | (n << 16) | try i.wideBits(&x));
    }

    fn move(i: *Inst, not: bool, d: u32, x: *const Second) Error!void {
        const s = i.sBit();
        const v = x.imm orelse {
            if (!i.thumb) return i.a32((if (not) @as(u32, 0x01e0_0000) else 0x01a0_0000) | s | (d << 12) | registerBits(x));
            if (!not) {
                if (!x.simple()) return i.shift(d, x);
                if (d == 15 and i.s) {
                    if (x.r != 14) return i.a.fail("'{s}' cannot write pc in Thumb", .{i.name});
                    return i.t32(0xf3de_8f00);
                }
                if (i.short() and !i.s) return i.half(0x4600 | ((d >> 3) << 7) | (x.r << 3) | (d & 7));
                if (i.short() and !i.in_it and low(d) and low(x.r)) return i.half((x.r << 3) | d);
            } else if (i.short() and x.simple() and low(d) and low(x.r) and i.flagged()) return i.half(0x43c0 | (x.r << 3) | d);
            if (d == 15 or x.r == 15) return i.a.fail("'{s}' cannot have pc here in Thumb", .{i.name});
            return i.t32((if (not) @as(u32, 0xea6f_0000) else 0xea4f_0000) | s | (d << 8) | try i.wideBits(x));
        };
        const w = bits(v);
        if (!i.thumb) {
            const yes: u32 = if (not) 0x03e0_0000 else 0x03a0_0000;
            if (turned(w)) |e| return i.a32(yes | s | (d << 12) | e);
            if (turned(~w)) |e| return i.a32((yes ^ 0x0040_0000) | s | (d << 12) | e);
        } else {
            if (i.short() and !not and low(d) and w <= 255 and i.flagged()) return i.half(0x2000 | (d << 8) | w);
            if (d == 15) return i.a.fail("'{s}' cannot write pc in Thumb", .{i.name});
            const yes: u32 = if (not) 0xf06f_0000 else 0xf04f_0000;
            if (pattern(w)) |e| return i.t32(yes | s | (d << 8) | spread(e));
            if (pattern(~w)) |e| return i.t32((yes ^ 0x0020_0000) | s | (d << 8) | spread(e));
        }
        const rest = if (not) ~w else w;
        if (i.s or rest > 0xffff) return i.unfit(v);
        return i.either(0x0300_0000 | (d << 12) | sixteen(rest, false), 0xf240_0000 | (d << 8) | sixteen(rest, true));
    }

    fn moveHalf(i: *Inst, r: Row) Error!void {
        const a = i.a;
        const l = i.l;
        const top = r[4] == 1;
        const d = try i.reg();
        try i.comma();
        i.hash();
        var mod: Mod = .none;
        if (l.eat(':')) {
            const w = l.word();
            mod = if (std.ascii.eqlIgnoreCase(w, "lower16")) .lower16 else if (std.ascii.eqlIgnoreCase(w, "upper16")) .upper16 else return a.unsupported("unknown operator ':{s}:'", .{w});
            if (!l.eat(':')) return a.fail("missing ':' after :{s}", .{w});
        }
        var e = try a.expr(l);
        if (mod == .none) {
            const v = try a.eval(e);
            if (!v.isConst()) return a.fail("an address needs :lower16: or :upper16:", .{});
            if (v.off < 0 or v.off > 0xffff) return a.fail("{d} is not between 0 and 65535", .{v.off});
        } else e = try a.node(.{ .op = .wrap, .a = e, .mod = mod });
        try i.either(r[2] | (d << 12), r[3] | (d << 8));
        const k: Fix = if (i.thumb) (if (top) .t_movt else .t_movw) else if (top) .m_movt else .m_movw;
        return a.fixup(k, 4, e, 0, 0);
    }

    fn shiftBy(i: *Inst, sh: Shift) Error!void {
        const d = try i.reg();
        try i.comma();
        const n = i.tryReg() orelse return i.shift(d, &(try i.distance(sh, d)));
        if (!i.more()) return i.shift(d, &.{ .r = d, .sh = @backingInt(sh), .by = n });
        try i.comma();
        return i.shift(d, &(try i.distance(sh, n)));
    }
    fn shift(i: *Inst, d: u32, x: *const Second) Error!void {
        const s = i.sBit();
        if (!i.thumb) return i.a32(0x01a0_0000 | s | (d << 12) | registerBits(x));
        const n = x.r;
        const all = i.short() and low(d) and low(n) and i.flagged();
        if (x.by) |by| {
            if (all and d == n and low(by)) return i.half(([4]u32{ 0x4080, 0x40c0, 0x4100, 0x41c0 })[x.sh] | (by << 3) | d);
            if (d == 15 or n == 15 or by == 15) return i.a.fail("'{s}' cannot have pc here in Thumb", .{i.name});
            return i.t32(0xfa00_f000 | (x.sh << 21) | s | (n << 16) | (d << 8) | by);
        }
        // A distance of 0 is movs, which does not exist inside of an it block.
        if (all and x.sh != 3 and !(x.simple() and i.in_it)) return i.half((x.sh << 11) | (x.n << 6) | (n << 3) | d);
        if (d == 15 or n == 15) return i.a.fail("'{s}' cannot have pc here in Thumb", .{i.name});
        return i.t32(0xea4f_0000 | s | (d << 8) | try i.wideBits(x));
    }

    fn mul(i: *Inst) Error!void {
        const d = try i.reg();
        try i.comma();
        const n = try i.reg();
        var m = d;
        if (i.more()) {
            try i.comma();
            m = try i.reg();
        }
        if (!i.thumb) return i.a32(0x90 | i.sBit() | (d << 16) | (m << 8) | n);
        if (i.short() and i.flagged() and low(d) and low(n) and low(m) and (d == n or d == m))
            return i.half(0x4340 | ((if (d == m) n else m) << 3) | d);
        if (i.s) return i.a.fail("Thumb has no such 'muls'", .{});
        return i.t32(0xfb00_f000 | (n << 16) | (d << 8) | m);
    }

    // memory

    /// The offset of a halfword or two words in A32.
    fn splitOffset(v: u32) u32 {
        return 0x0040_0000 | ((v >> 4) << 8) | (v & 15);
    }
    fn upBit(plus: bool) u32 {
        return @as(u32, @intFromBool(plus)) << 23;
    }
    fn way(m: *const Address) u32 {
        return (@as(u32, @intFromBool(m.pre)) << 24) | upBit(!m.minus) | (@as(u32, @intFromBool(m.pre and m.back)) << 21);
    }
    fn tooFar(i: *Inst, m: *const Address) Error {
        return i.a.fail("the offset {s}{d} is not possible for '{s}'", .{ if (m.minus) "-" else "", m.imm, i.name });
    }
    fn wideMemory(x: u32) u32 {
        return 0xf800_0000 | (if (x & signed != 0) @as(u32, 1 << 24) else 0) | ((x & 3) << 21) | (if (x & load != 0) @as(u32, 1 << 20) else 0);
    }

    fn memory(i: *Inst, x: u32) Error!void {
        const a = i.a;
        const l = i.l;
        const t = try i.reg();
        try i.comma();
        const width = x & 3;
        const is_load = x & load != 0;
        const is_signed = x & signed != 0;
        if (t == 15 and width != 2) return a.fail("'{s}' cannot have pc", .{i.name});
        const c = l.peek();
        if (c == '=') {
            if (x != (load | 2)) return a.fail("only ldr can have '='", .{});
            l.i += 1;
            const e = try a.expr(l);
            const v = try a.eval(e);
            if (v.isConst()) {
                if (v.off < -0x8000_0000 or v.off > 0xffff_ffff) return a.fail("{d} does not fit in 32 bits", .{v.off});
                // One instruction that makes the number and leaves the flags alone.
                const w = bits(v.off);
                const fits = if (i.thumb) !a.arm.thumb1 and i.size == .any and (pattern(w) != null or pattern(~w) != null) else turned(w) != null or turned(~w) != null;
                if (fits and t != 15) return i.move(false, t, &.{ .imm = v.off });
            }
            return i.relative(x, t, try a.refer(try a.literal(e, 4)));
        }
        if (c != '[') {
            if (!is_load or x & user != 0) return a.fail("not an address: '{s}'", .{l.rest()});
            i.hash();
            return i.relative(x, t, try a.expr(l));
        }
        const m = try i.address();
        if (i.thumb) return i.memoryThumb(x, t, &m);

        var w = way(&m) | (if (is_load) @as(u32, 1 << 20) else 0) | (m.base << 16) | (t << 12);
        if (x & user != 0) {
            if (m.pre and (m.index != null or m.imm != 0 or m.back)) return a.fail("'{s}' changes its address afterwards: [r0], #4", .{i.name});
            w = (w & ~@as(u32, 1 << 24)) | (1 << 21);
        }
        if (width == 1 or is_signed) {
            w |= 0x90 | (if (is_signed) @as(u32, 0x40) else 0) | (if (width == 1) @as(u32, 0x20) else 0);
            if (m.index) |r| {
                if (m.sh != 0 or m.n != 0) return a.fail("'{s}' cannot shift its index", .{i.name});
                return i.a32(w | r);
            }
            if (m.imm > 255) return i.tooFar(&m);
            return i.a32(w | splitOffset(@intCast(m.imm)));
        }
        w |= 0x0400_0000 | (if (width == 0) @as(u32, 1 << 22) else 0);
        if (m.index) |r| return i.a32(w | 0x0200_0000 | (m.n << 7) | (m.sh << 5) | r);
        if (m.imm > 0xfff) return i.tooFar(&m);
        return i.a32(w | @as(u32, @intCast(m.imm)));
    }
    fn memoryThumb(i: *Inst, x: u32, t: u32, m: *const Address) Error!void {
        const a = i.a;
        const width: u5 = @intCast(x & 3);
        const is_load = x & load != 0;
        const l_bit: u32 = if (is_load) 0x800 else 0;
        const n = m.base;
        const w = wideMemory(x) | (n << 16) | (t << 12);
        if (m.index) |r| {
            if (m.back or m.minus or m.sh != 0 or m.n > 3 or x & user != 0) return a.fail("Thumb has no such address", .{});
            if (i.short() and m.n == 0 and low(t) and low(n) and low(r)) {
                const op: u32 = switch (x & 15) {
                    2 => 0x5000,
                    1 => 0x5200,
                    0 => 0x5400,
                    load | signed => 0x5600,
                    load | 2 => 0x5800,
                    load | 1 => 0x5a00,
                    load => 0x5c00,
                    else => 0x5e00,
                };
                return i.half(op | (r << 6) | (n << 3) | t);
            }
            return i.t32(w | (m.n << 4) | r);
        }
        if (m.imm > 0xfff) return i.tooFar(m);
        const v: u32 = @intCast(m.imm);
        const plus = !m.minus;
        if (x & user != 0) {
            if (m.back or !plus or v > 255) return a.fail("'{s}' has only offsets from 0 to 255", .{i.name});
            return i.t32(w | 0xe00 | v);
        }
        if (m.back) {
            if (v > 255) return i.tooFar(m);
            if (n == 15) return a.fail("this address cannot change pc", .{});
            return i.t32(w | 0x900 | (if (m.pre) @as(u32, 0x400) else 0) | (if (plus) @as(u32, 0x200) else 0) | v);
        }
        if (i.short() and plus and low(t) and x & signed == 0) {
            if (width == 2 and v & 3 == 0 and v <= 1020) {
                if (n == 13) return i.half(0x9000 | l_bit | (t << 8) | (v >> 2));
                if (n == 15 and is_load) return i.half(0x4800 | (t << 8) | (v >> 2));
            }
            const unit = v >> width;
            if (low(n) and unit << width == v and unit <= 31)
                return i.half(([3]u32{ 0x7000, 0x8000, 0x6000 })[width] | l_bit | (unit << 6) | (n << 3) | t);
        }
        if (n == 15) {
            if (!is_load) return a.fail("Thumb cannot store relative to pc", .{});
            return i.t32(w | upBit(plus) | v);
        }
        if (plus) return i.t32(w | upBit(true) | v);
        if (v > 255) return i.tooFar(m);
        return i.t32(w | 0xc00 | v);
    }
    /// A load from a label.
    fn relative(i: *Inst, x: u32, t: u32, e: u32) Error!void {
        const a = i.a;
        const width = x & 3;
        const is_signed = x & signed != 0;
        if (!i.thumb) {
            if (width == 1 or is_signed) {
                try i.a32(0x015f_0090 | (if (is_signed) @as(u32, 0x40) else 0) | (if (width == 1) @as(u32, 0x20) else 0) | (t << 12));
                return a.fixup(.m_ldr8, 4, e, -8, 0);
            }
            try i.a32(0x051f_0000 | (if (width == 0) @as(u32, 1 << 22) else 0) | (t << 12));
            return a.fixup(.m_ldr12, 4, e, -8, 0);
        }
        if (width == 2 and low(t) and i.short()) {
            if (i.size == .any and !a.arm.thumb1) return a.relaxed(14, (@as(u64, 1) << 8) | t, e);
            try i.half(0x4800 | (t << 8));
            return a.fixup(.t_ldr8, 2, e, -4, 0);
        }
        try i.t32(wideMemory(x) | 0x000f_0000 | (t << 12));
        return a.fixup(.t_ldr12, 4, e, -4, 0);
    }
    fn pair(i: *Inst, r: Row) Error!void {
        const a = i.a;
        const is_load = r[4] == load;
        const t = try i.reg();
        try i.comma();
        var u = t + 1;
        if (i.tryReg()) |x| {
            u = x;
            try i.comma();
        }
        if (u > 15 or (is_load and t == u)) return a.fail("these registers are not possible for '{s}'", .{i.name});
        if (!i.thumb and (t & 1 != 0 or u != t + 1 or t == 14)) return a.fail("'{s}' needs an even register and the one after it", .{i.name});
        if (i.l.peek() != '[') {
            if (!is_load) return a.fail("not an address: '{s}'", .{i.l.rest()});
            const e = try a.expr(i.l);
            try i.either(0x014f_00d0 | (t << 12), 0xe95f_0000 | (t << 12) | (u << 8));
            return a.fixup(if (i.thumb) .t_ldrd8 else .m_ldr8, 4, e, if (i.thumb) -4 else -8, 0);
        }
        const m = try i.address();
        const w = way(&m) | (m.base << 16) | (t << 12);
        if (!i.thumb) {
            if (m.index) |x| {
                if (m.sh != 0 or m.n != 0) return a.fail("'{s}' cannot shift its index", .{i.name});
                return i.a32(r[2] | w | x);
            }
            if (m.imm > 255) return i.tooFar(&m);
            return i.a32(r[2] | w | splitOffset(@intCast(m.imm)));
        }
        if (m.index != null) return a.fail("Thumb has no such address", .{});
        if (m.imm > 1020 or m.imm & 3 != 0) return i.tooFar(&m);
        return i.t32(r[3] | w | (if (m.back) @as(u32, 1 << 21) else 0) | (u << 8) | @as(u32, @intCast(m.imm >> 2)));
    }

    fn multiple(i: *Inst, r: Row) Error!void {
        const a = i.a;
        const n = try i.reg();
        const back = i.l.eat('!');
        try i.comma();
        const all = try i.list();
        const others = i.l.eat('^');
        const is_load = r[4] == load;
        const pre = r[2] & before != 0;
        const plus = r[2] & up != 0;
        const w = (if (pre) @as(u32, 1 << 24) else 0) | upBit(plus) | (if (back) @as(u32, 1 << 21) else 0) |
            (if (is_load) @as(u32, 1 << 20) else 0) | (n << 16) | all;
        if (!i.thumb) return i.a32(0x0800_0000 | (if (others) @as(u32, 1 << 22) else 0) | w);
        if (others or pre == plus) return a.fail("Thumb has no such '{s}'", .{i.name});
        if (n == 13 and back and pre != is_load) return i.stack(is_load, all);
        const inside = all & (@as(u32, 1) << @intCast(n)) != 0;
        if (i.short() and low(n) and all <= 0xff and plus) {
            if (is_load and back != inside) return i.half(0xc800 | (n << 8) | all);
            // The address goes to memory only as it was, so it must be the first.
            if (!is_load and back and (!inside or @ctz(all) == n)) return i.half(0xc000 | (n << 8) | all);
        }
        const alone = @popCount(all) == 1;
        if (alone and !inside) {
            const t: u32 = @ctz(all);
            const x = wideMemory((if (is_load) load else 0) | 2) | (n << 16) | (t << 12);
            if (back) return i.t32(x | (if (pre) @as(u32, 0xd04) else 0xb04));
            return i.t32(if (pre) x | 0xc04 else x | upBit(true));
        }
        if (alone or all & (1 << 13) != 0 or (inside and back) or (!is_load and all & (1 << 15) != 0)) return a.fail("these registers are not possible for '{s}' in Thumb", .{i.name});
        return i.t32(0xe800_0000 | w);
    }
    fn stack(i: *Inst, is_load: bool, all: u32) Error!void {
        const alone = @popCount(all) == 1;
        const t: u32 = @ctz(all);
        if (!i.thumb) {
            if (alone) return i.a32((if (is_load) @as(u32, 0x049d_0004) else 0x052d_0004) | (t << 12));
            return i.a32((if (is_load) @as(u32, 0x08bd_0000) else 0x092d_0000) | all);
        }
        const extra: u32 = if (is_load) 1 << 15 else 1 << 14;
        if (i.short() and all & ~(0xff | extra) == 0)
            return i.half((if (is_load) @as(u32, 0xbc00) else 0xb400) | (if (all & extra != 0) @as(u32, 0x100) else 0) | (all & 0xff));
        if (all & (1 << 13) != 0 or (!is_load and all & (1 << 15) != 0)) return i.a.fail("these registers are not possible for '{s}' in Thumb", .{i.name});
        if (alone) return i.t32((if (is_load) @as(u32, 0xf85d_0b04) else 0xf84d_0d04) | (t << 12));
        return i.t32((if (is_load) @as(u32, 0xe8bd_0000) else 0xe92d_0000) | all);
    }
    fn preload(i: *Inst, r: Row) Error!void {
        const m = try i.address();
        if (m.back) return i.a.fail("this address is not possible here", .{});
        try i.always();
        const w = ((if (i.thumb) r[3] else r[2]) & ~@as(u32, 1 << 23)) | (m.base << 16);
        if (!i.thumb) {
            if (m.index) |x| return i.a.word32(w | upBit(!m.minus) | 0x0200_0000 | (m.n << 7) | (m.sh << 5) | x);
            if (m.imm > 0xfff) return i.tooFar(&m);
            return i.a.word32(w | upBit(!m.minus) | @as(u32, @intCast(m.imm)));
        }
        if (m.index) |x| {
            if (m.minus or m.sh != 0 or m.n > 3) return i.a.fail("Thumb has no such address", .{});
            return i.t32(w | (m.n << 4) | x);
        }
        if (m.base == 15) return i.a.unsupported("'{s}' relative to pc is not supported", .{i.name});
        if (m.imm > (if (m.minus) @as(i64, 255) else 0xfff)) return i.tooFar(&m);
        return i.t32(w | (if (m.minus) @as(u32, 0xc00) else upBit(true)) | @as(u32, @intCast(m.imm)));
    }

    fn adr(i: *Inst) Error!void {
        const a = i.a;
        const d = try i.reg();
        try i.comma();
        const e = try a.expr(i.l);
        if ((try a.eval(e)).isConst()) return a.fail("adr needs a label", .{});
        if (!i.thumb) {
            try i.a32(0x020f_0000 | (d << 12));
            return a.fixup(.m_adr, 4, e, -8, 0);
        }
        if (low(d) and i.short()) {
            if (i.size == .any and !a.arm.thumb1) return a.relaxed(14, (@as(u64, 2) << 8) | d, e);
            try i.half(0xa000 | (d << 8));
            return a.fixup(.t_adr8, 2, e, -4, 0);
        }
        try i.t32(0xf20f_0000 | (d << 8));
        return a.fixup(.t_adr12, 4, e, -4, 0);
    }

    // jumps

    fn goal(i: *Inst) Error!u32 {
        i.hash();
        const e = try i.a.expr(i.l);
        if ((try i.a.eval(e)).isConst()) return i.a.fail("a jump needs a label", .{});
        return e;
    }
    fn branch(i: *Inst) Error!void {
        const a = i.a;
        const e = try i.goal();
        if (!i.thumb) {
            try i.a32(0x0a00_0000);
            return a.fixup(.m_b24, 4, e, -8, 0);
        }
        // Inside of an it block the condition is in the block.
        const cc = if (i.in_it) 14 else i.cc;
        if (i.size == .any and !a.arm.thumb1) return a.relaxed(@intCast(cc), 0, e);
        if (i.size != .wide) {
            try i.half(if (cc == 14) 0xe000 else 0xd000 | (cc << 8));
            return a.fixup(if (cc == 14) .t_b11 else .t_b8, 2, e, -4, 0);
        }
        try i.t32(if (cc == 14) 0xf000_b800 else 0xf000_8000 | (cc << 22));
        return a.fixup(if (cc == 14) .t_b24 else .t_b20, 4, e, -4, 0);
    }
    fn call(i: *Inst, change: bool) Error!void {
        const a = i.a;
        if (change) if (i.tryReg()) |m| {
            if (i.thumb) return i.half(0x4780 | (m << 3));
            return i.a32(0x012f_ff30 | m);
        };
        const e = try i.goal();
        if (i.thumb) {
            try i.t32Any(if (change) 0xf000_e800 else 0xf000_f800);
            return a.fixup(.t_b24, 4, e, -4, if (change) 2 else 1);
        }
        if (change) {
            try i.always();
            try a.word32(0xfa00_0000);
            return a.fixup(.m_b24, 4, e, -8, 2);
        }
        try i.a32(0x0b00_0000);
        // With a condition it cannot become blx.
        return a.fixup(.m_b24, 4, e, -8, if (i.cc == 14) 1 else 0);
    }

    // the system

    fn coprocessor(i: *Inst) Error!u32 {
        return (try i.kind(.p)) << 8;
    }
    fn status(i: *Inst) Error!void {
        const d = try i.reg();
        try i.comma();
        var buf: [32]u8 = undefined;
        const w0 = i.l.word();
        const w = lower(w0, &buf);
        if (eql(u8, w, "cpsr") or eql(u8, w, "apsr") or eql(u8, w, "spsr")) {
            const other: u32 = if (w[0] == 's') 1 else 0;
            if (i.thumb) return i.t32Any(0xf3ef_8000 | (other << 20) | (d << 8));
            return i.a32(0x010f_0000 | (other << 22) | (d << 12));
        }
        const n = special(w) orelse return i.a.unsupported("unknown register '{s}'", .{w0});
        try i.thumbOnly();
        return i.t32Any(0xf3ef_8000 | (d << 8) | n);
    }
    fn setStatus(i: *Inst) Error!void {
        var buf: [32]u8 = undefined;
        const w0 = i.l.word();
        const w = lower(w0, &buf);
        try i.comma();
        const at = std.mem.indexOfScalar(u8, w, '_') orelse w.len;
        const nm = w[0..at];
        const rest = if (at < w.len) w[at + 1 ..] else "";
        var mask: u32 = 0;
        var other: u32 = 0;
        if (eql(u8, nm, "apsr")) {
            mask = if (rest.len == 0 or eql(u8, rest, "nzcvq")) 8 else if (eql(u8, rest, "g")) 4 else if (eql(u8, rest, "nzcvqg")) 12 else 0;
        } else if (eql(u8, nm, "cpsr") or eql(u8, nm, "spsr")) {
            other = if (nm[0] == 's') 1 else 0;
            if (rest.len == 0 or eql(u8, rest, "all")) mask = 9 else for (rest) |c| {
                const bit: u32 = switch (c) {
                    'c' => 1,
                    'x' => 2,
                    's' => 4,
                    'f' => 8,
                    else => 0,
                };
                if (bit == 0 or mask & bit != 0) return i.a.fail("unknown register '{s}'", .{w0});
                mask |= bit;
            }
        } else if (i.thumb) {
            const n = special(w) orelse return i.a.unsupported("unknown register '{s}'", .{w0});
            return i.t32Any(0xf380_8800 | ((try i.reg()) << 16) | n);
        }
        if (mask == 0) return i.a.unsupported("unknown register '{s}'", .{w0});
        if (i.tryReg()) |n| {
            if (i.thumb) return i.t32Any(0xf380_8000 | (other << 20) | (n << 16) | (mask << 8));
            return i.a32(0x0120_f000 | (other << 22) | (mask << 16) | n);
        }
        try i.armOnly();
        const v = try i.constant();
        return i.a32(0x0320_f000 | (other << 22) | (mask << 16) | (turned(bits(v)) orelse return i.unfit(v)));
    }
    fn special(w: []const u8) ?u32 {
        const names = [_]struct { []const u8, u32 }{
            .{ "iapsr", 1 },         .{ "eapsr", 2 },         .{ "xpsr", 3 },            .{ "psr", 3 },
            .{ "ipsr", 5 },          .{ "epsr", 6 },          .{ "iepsr", 7 },           .{ "msp", 8 },
            .{ "psp", 9 },           .{ "msplim", 10 },       .{ "psplim", 11 },         .{ "primask", 16 },
            .{ "basepri", 17 },      .{ "basepri_max", 18 },  .{ "faultmask", 19 },      .{ "control", 20 },
            .{ "msp_ns", 0x88 },     .{ "psp_ns", 0x89 },     .{ "msplim_ns", 0x8a },    .{ "psplim_ns", 0x8b },
            .{ "primask_ns", 0x90 }, .{ "basepri_ns", 0x91 }, .{ "faultmask_ns", 0x93 }, .{ "control_ns", 0x94 },
            .{ "sp_ns", 0x98 },
        };
        for (names) |x| if (eql(u8, x[0], w)) return x[1];
        return null;
    }
    fn interrupts(i: *Inst, how: u32) Error!void {
        const a = i.a;
        try i.always();
        var flags: u32 = 0;
        if (how != 0) {
            const w = i.l.word();
            for (w) |c| flags |= switch (c) {
                'a', 'A' => @as(u32, 4),
                'i', 'I' => 2,
                'f', 'F' => 1,
                else => return a.fail("unknown interrupts '{s}'", .{w}),
            };
            if (flags == 0) return a.fail("the interrupts are missing", .{});
        }
        var mode: ?u32 = null;
        if (how == 0) mode = try i.number(0, 31) else if (i.more()) {
            try i.comma();
            mode = try i.number(0, 31);
        }
        if (!i.thumb) return a.word32(0xf100_0000 | (how << 18) | (flags << 6) | (if (mode) |m| (1 << 17) | m else 0));
        if (mode == null and i.short()) return i.half(0xb660 | ((how & 1) << 4) | flags);
        return i.t32(0xf3af_8000 | (how << 9) | (flags << 5) | (if (mode) |m| (1 << 8) | m else 0));
    }

    // floating point

    fn isDouble(i: *Inst) Error!bool {
        if (eql(u8, i.types, "f32")) return false;
        if (eql(u8, i.types, "f64")) return true;
        return i.a.unsupported("'{s}' with the type '{s}' is not supported", .{ i.name, i.types });
    }
    fn freg(i: *Inst, double: bool) Error!u32 {
        return i.kind(if (double) .d else .s);
    }
    pub fn inD(n: u32, double: bool) u32 {
        return if (double) ((n & 15) << 12) | ((n >> 4) << 22) else ((n >> 1) << 12) | ((n & 1) << 22);
    }
    pub fn inN(n: u32, double: bool) u32 {
        return if (double) ((n & 15) << 16) | ((n >> 4) << 7) else ((n >> 1) << 16) | ((n & 1) << 7);
    }
    pub fn inM(n: u32, double: bool) u32 {
        return if (double) (n & 15) | ((n >> 4) << 5) else (n >> 1) | ((n & 1) << 5);
    }
    fn wide(double: bool) u32 {
        return if (double) 0x100 else 0;
    }
    pub fn floatNumber(i: *Inst) Error!f64 {
        i.hash();
        i.l.skip();
        const from = i.l.i;
        while (i.l.i < i.l.s.len) : (i.l.i += 1) switch (i.l.s[i.l.i]) {
            '0'...'9', '.', '-', '+', 'e', 'E' => {},
            else => break,
        };
        const t = i.l.s[from..i.l.i];
        return std.fmt.parseFloat(f64, t) catch return i.a.fail("not a number: '{s}'", .{t});
    }
    fn convert(i: *Inst, by_mode: bool) Error!void {
        const all = [_]struct { []const u8, u32, bool, bool }{
            .{ "f64.f32", 0x0eb7_0ac0, true, false },  .{ "f32.f64", 0x0eb7_0bc0, false, true },
            .{ "s32.f32", 0x0ebd_0ac0, false, false }, .{ "s32.f64", 0x0ebd_0bc0, false, true },
            .{ "u32.f32", 0x0ebc_0ac0, false, false }, .{ "u32.f64", 0x0ebc_0bc0, false, true },
            .{ "f32.s32", 0x0eb8_0ac0, false, false }, .{ "f64.s32", 0x0eb8_0bc0, true, false },
            .{ "f32.u32", 0x0eb8_0a40, false, false }, .{ "f64.u32", 0x0eb8_0b40, true, false },
        };
        for (all) |x| if (eql(u8, x[0], i.types)) {
            if (by_mode and x[0][0] == 'f') break;
            const d = try i.freg(x[2]);
            try i.comma();
            const m = try i.freg(x[3]);
            // vcvtr: with the rounding of FPSCR instead of toward zero.
            const w = if (by_mode) x[1] & ~@as(u32, 0x80) else x[1];
            return i.co(w | inD(d, x[2]) | inM(m, x[3]), false);
        };
        return i.a.unsupported("'{s}' with the types '{s}' is not supported", .{ i.name, i.types });
    }
    /// 0] or 1] after a double.
    fn lane(i: *Inst) Error!u32 {
        const x = try i.number(0, 1);
        if (!i.l.eat(']')) return i.a.fail("missing ']'", .{});
        return x << 21;
    }
    fn vmov(i: *Inst) Error!void {
        const a = i.a;
        const x = i.tryAny() orelse return a.fail("not a register: '{s}'", .{i.l.rest()});
        if (i.types.len == 3 and i.types[0] == 'f') {
            const double = try i.isDouble();
            if (x.kind != (if (double) RegKind.d else RegKind.s)) return a.fail("this register does not fit the type of '{s}'", .{i.name});
            try i.comma();
            const c = i.l.peek();
            if (c == '#' or c == '-' or (c >= '0' and c <= '9')) {
                const e = floatBits(try i.floatNumber()) orelse return a.fail("'{s}' cannot have this number", .{i.name});
                return i.co(0x0eb0_0a00 | wide(double) | inD(x.n, double) | ((e >> 4) << 16) | (e & 15), false);
            }
            return i.co(0x0eb0_0a40 | wide(double) | inD(x.n, double) | inM(try i.freg(double), double), false);
        }
        if (i.types.len != 0 and !eql(u8, i.types, "32")) return a.unsupported("'{s}' with the type '{s}' is not supported", .{ i.name, i.types });
        if (x.kind == .d and i.l.eat('[')) {
            const k = try i.lane();
            try i.comma();
            return i.co(0x0e00_0b10 | k | inN(x.n, true) | ((try i.reg()) << 12), false);
        }
        try i.comma();
        const y = i.tryAny() orelse return a.fail("not a register: '{s}'", .{i.l.rest()});
        if (x.kind == .r) switch (y.kind) {
            .s => return i.co(0x0e10_0a10 | inN(y.n, false) | (x.n << 12), false),
            .d => {
                if (!i.l.eat('[')) return a.fail("one register for a double needs [0] or [1]", .{});
                const k = try i.lane();
                return i.co(0x0e10_0b10 | k | inN(y.n, true) | (x.n << 12), false);
            },
            .r => {
                try i.comma();
                const z = i.tryAny() orelse return a.fail("not a register: '{s}'", .{i.l.rest()});
                const w = (y.n << 16) | (x.n << 12);
                if (z.kind == .d) return i.co(0x0c50_0b10 | w | inM(z.n, true), false);
                if (z.kind == .s) {
                    try i.comma();
                    if (try i.freg(false) != z.n + 1) return a.fail("the two registers for floats follow each other", .{});
                    return i.co(0x0c50_0a10 | w | inM(z.n, false), false);
                }
            },
            else => {},
        };
        if (x.kind == .s and y.kind == .r) return i.co(0x0e00_0a10 | inN(x.n, false) | (y.n << 12), false);
        if (x.kind == .s and y.kind == .s and i.more()) {
            if (y.n != x.n + 1) return a.fail("the two registers for floats follow each other", .{});
            try i.comma();
            const t = try i.reg();
            try i.comma();
            return i.co(0x0c40_0a10 | ((try i.reg()) << 16) | (t << 12) | inM(x.n, false), false);
        }
        if (x.kind == .d and y.kind == .r) {
            try i.comma();
            return i.co(0x0c40_0b10 | ((try i.reg()) << 16) | (y.n << 12) | inM(x.n, true), false);
        }
        return a.unsupported("this 'vmov' is not supported (between floats it is vmov.f32 or vmov.f64)", .{});
    }
    fn floatMemory(i: *Inst, r: Row) Error!void {
        const a = i.a;
        const x = i.tryAny() orelse return a.fail("not a register: '{s}'", .{i.l.rest()});
        if (x.kind != .s and x.kind != .d) return a.fail("'{s}' needs a register for floats", .{i.name});
        const double = x.kind == .d;
        try i.comma();
        const w = r[2] | wide(double) | inD(x.n, double);
        if (i.l.peek() != '[') {
            if (r[4] != load) return a.fail("not an address: '{s}'", .{i.l.rest()});
            if (i.l.peek() == '=') return a.unsupported("'{s}' with '=' is not supported", .{i.name});
            const e = try a.expr(i.l);
            try i.co(w | 0x000f_0000, false);
            return a.fixup(if (i.thumb) .t_ldrd8 else .m_vldr, 4, e, if (i.thumb) -4 else -8, 0);
        }
        const m = try i.address();
        if (m.index != null or m.back) return a.fail("this address is not possible here", .{});
        if (m.imm > 1020 or m.imm & 3 != 0) return i.tooFar(&m);
        return i.co(w | upBit(!m.minus) | (m.base << 16) | @as(u32, @intCast(m.imm >> 2)), false);
    }
    fn floatSystem(i: *Inst) Error!u32 {
        const names = [_]struct { []const u8, u32 }{
            .{ "fpsid", 0 }, .{ "fpscr", 1 }, .{ "mvfr2", 5 }, .{ "mvfr1", 6 }, .{ "mvfr0", 7 }, .{ "fpexc", 8 }, .{ "fpinst", 9 }, .{ "fpinst2", 10 },
        };
        const w = i.l.word();
        for (names) |x| if (std.ascii.eqlIgnoreCase(x[0], w)) return x[1] << 16;
        return i.a.unsupported("unknown register '{s}'", .{w});
    }
    /// A register, or APSR_nzcv, which has the number of pc.
    fn regOrFlags(i: *Inst) Error!u32 {
        if (i.tryReg()) |t| return t;
        if (!i.l.eatWord("APSR_nzcv")) return i.a.fail("not a register: '{s}'", .{i.l.rest()});
        return 15;
    }

    fn one(i: *Inst, r: Row) Error!void {
        const a = i.a;
        const l = i.l;
        switch (r[1]) {
            .dp => {
                const op: Dp = @fromBackingInt(@intCast(r[2]));
                const d = try i.reg();
                try i.comma();
                var n = d;
                var two = true;
                var x: Second = .{};
                if (i.tryReg()) |first| {
                    x.r = first;
                    if (i.more()) {
                        try i.comma();
                        if (i.shiftName()) |sh| x = try i.distance(sh, first) else {
                            n = first;
                            two = false;
                            x = try i.second();
                        }
                    }
                } else x = try i.second();
                if (r[4] == 0) return i.data(op, d, n, &x, two);
                try i.thumbOnly();
                const v = x.imm orelse return a.fail("'{s}' needs a number", .{i.name});
                if (v < 0 or v > 0xfff or d == 15) return i.unfit(v);
                return i.t32((if (op == .add) @as(u32, 0xf200_0000) else 0xf2a0_0000) | spread(bits(v)) | (n << 16) | (d << 8));
            },
            .compare => return i.compare(r),
            .mov => {
                const d = try i.reg();
                try i.comma();
                const x = try i.second();
                return i.move(r[4] == 1, d, &x);
            },
            .movw => return i.moveHalf(r),
            .shift => return i.shiftBy(@fromBackingInt(@intCast(r[2]))),
            .rrx => {
                const d = try i.reg();
                try i.comma();
                return i.shift(d, &.{ .r = try i.reg(), .sh = 3 });
            },
            .neg => {
                const d = try i.reg();
                var n = d;
                if (i.more()) {
                    try i.comma();
                    n = try i.reg();
                }
                return i.data(.rsb, d, n, &.{ .imm = 0 }, false);
            },
            .mul => return i.mul(),
            .three => {
                const d = try i.reg();
                try i.comma();
                var n = try i.reg();
                var m = n;
                if (i.more()) {
                    try i.comma();
                    m = try i.reg();
                } else n = d;
                return i.either(r[2] | (d << 16) | (m << 8) | n, r[3] | (n << 16) | (d << 8) | m);
            },
            .four => {
                const d = try i.reg();
                try i.comma();
                const n = try i.reg();
                try i.comma();
                const m = try i.reg();
                try i.comma();
                const c = try i.reg();
                if (i.thumb and i.s) return a.fail("Thumb has no '{s}s'", .{i.name});
                return i.either(r[2] | i.sBit() | (d << 16) | (c << 12) | (m << 8) | n, r[3] | (n << 16) | (c << 12) | (d << 8) | m);
            },
            .long => {
                const lo = try i.reg();
                try i.comma();
                const hi = try i.reg();
                try i.comma();
                const n = try i.reg();
                try i.comma();
                const m = try i.reg();
                if (i.thumb and i.s) return a.fail("Thumb has no '{s}s'", .{i.name});
                if (lo == hi) return a.fail("'{s}' needs two registers for its result", .{i.name});
                return i.either(r[2] | i.sBit() | (hi << 16) | (lo << 12) | (m << 8) | n, r[3] | (n << 16) | (lo << 12) | (hi << 8) | m);
            },
            .parallel, .saturating => {
                const d = try i.reg();
                try i.comma();
                var x = try i.reg();
                var y = x;
                if (i.more()) {
                    try i.comma();
                    y = try i.reg();
                } else x = d;
                // The saturating ones have their operands the other way round.
                const n = if (r[1] == .parallel) x else y;
                const m = if (r[1] == .parallel) y else x;
                return i.either(r[2] | (n << 16) | (d << 12) | m, r[3] | (n << 16) | (d << 8) | m);
            },
            .extend, .extend_add => {
                const d = try i.reg();
                var n: u32 = 15;
                var m = d;
                if (r[1] == .extend_add) {
                    try i.comma();
                    n = try i.reg();
                }
                if (i.more()) {
                    const save = l.i;
                    try i.comma();
                    if (i.tryReg()) |x| m = x else l.i = save;
                }
                var turn: u32 = 0;
                if (i.more()) {
                    try i.comma();
                    if ((i.shiftName() orelse .lsl) != .ror) return a.fail("'{s}' can only have ror here", .{i.name});
                    turn = try i.number(0, 24);
                    if (turn & 7 != 0) return i.unfit(turn);
                    turn >>= 3;
                }
                if (i.thumb and i.short() and r[4] != 0 and turn == 0 and low(d) and low(m)) return i.half(r[4] | (m << 3) | d);
                return i.either(r[2] | (n << 16) | (d << 12) | (turn << 10) | m, r[3] | (n << 16) | (d << 8) | (turn << 4) | m);
            },
            .reverse => {
                const d = try i.reg();
                try i.comma();
                const m = try i.reg();
                if (i.thumb and i.short() and r[4] != 0 and low(d) and low(m)) return i.half(r[4] | (m << 3) | d);
                return i.either(r[2] | (d << 12) | m, r[3] | (m << 16) | (d << 8) | m);
            },
            .field, .insert, .clear => {
                const d = try i.reg();
                try i.comma();
                var n: u32 = 0;
                if (r[1] != .clear) {
                    n = try i.reg();
                    try i.comma();
                }
                const lsb = try i.number(0, 31);
                try i.comma();
                const width = try i.number(1, 32 - @as(i64, lsb));
                // The width less 1, or the last bit.
                const top = if (r[1] == .field) width - 1 else lsb + width - 1;
                return i.either(r[2] | (top << 16) | (d << 12) | (lsb << 7) | n, r[3] | (n << 16) | ((lsb >> 2) << 12) | (d << 8) | ((lsb & 3) << 6) | top);
            },
            .sat => {
                const d = try i.reg();
                try i.comma();
                const v = if (r[4] == 1) (try i.number(1, 32)) - 1 else try i.number(0, 31);
                try i.comma();
                const x = try i.second();
                if (x.imm != null or x.by != null or x.sh & 1 != 0) return a.fail("'{s}' needs a register, with lsl or asr by a number", .{i.name});
                const right = x.sh >> 1;
                if (i.thumb and right == 1 and x.n == 0) return a.fail("this shift is not possible", .{});
                return i.either(r[2] | (v << 16) | (d << 12) | (x.n << 7) | (right << 6) | x.r, r[3] | (right << 21) | (x.r << 16) | ((x.n >> 2) << 12) | (d << 8) | ((x.n & 3) << 6) | v);
            },
            .pack => {
                const d = try i.reg();
                try i.comma();
                var n = try i.reg();
                var x: Second = .{ .r = n };
                if (i.more()) {
                    try i.comma();
                    x = try i.second();
                } else n = d;
                if (x.imm != null or x.by != null) return a.fail("'{s}' needs three registers", .{i.name});
                if (x.simple()) {
                    // pkhtb without a shift is pkhbt with the registers the other way round.
                    const swap = r[4] == 2;
                    const p = if (swap) x.r else n;
                    const q = if (swap) n else x.r;
                    return i.either(0x0680_0010 | (p << 16) | (d << 12) | q, 0xeac0_0000 | (p << 16) | (d << 8) | q);
                }
                if (x.sh != r[4]) return a.fail("'{s}' cannot have this shift", .{i.name});
                return i.either(r[2] | (n << 16) | (d << 12) | (x.n << 7) | x.r, r[3] | (n << 16) | ((x.n >> 2) << 12) | (d << 8) | ((x.n & 3) << 6) | x.r);
            },
            .memory => return i.memory(r[4]),
            .pair => return i.pair(r),
            .multiple => return i.multiple(r),
            .push, .pop => return i.stack(r[1] == .pop, try i.list()),
            .preload => return i.preload(r),
            .adr => return i.adr(),
            .b => return i.branch(),
            .bl => return i.call(false),
            .blx => return i.call(true),
            .bx => {
                const m = try i.reg();
                return if (i.thumb) i.half(0x4700 | (m << 3)) else i.a32(0x012f_ff10 | m);
            },
            .bxj => {
                const m = try i.reg();
                return i.either(0x012f_ff20 | m, 0xf3c0_8f00 | (m << 16));
            },
            .cbz => {
                try i.thumbOnly();
                const n = try i.reg();
                if (!low(n)) return a.fail("'{s}' needs one of r0 to r7", .{i.name});
                try i.comma();
                const e = try i.goal();
                try i.half(r[3] | n);
                return a.fixup(.t_cbz, 2, e, -4, 0);
            },
            .table => {
                try i.thumbOnly();
                const m = try i.address();
                const x = m.index orelse return a.fail("'{s}' needs two registers in its address", .{i.name});
                if (m.minus or m.back or m.sh != 0 or m.n != r[4]) return a.fail("this address is not possible for '{s}'", .{i.name});
                return i.t32(r[3] | (m.base << 16) | x);
            },
            .exclusive => {
                const t = try i.reg();
                try i.comma();
                const m = try i.base(if (i.thumb and r[4] == 1) 1020 else 0);
                return i.either(r[2] | (m.r << 16) | (t << 12), r[3] | (m.r << 16) | (t << 12) | (m.off >> 2));
            },
            .exclusive_store => {
                const d = try i.reg();
                try i.comma();
                const t = try i.reg();
                try i.comma();
                const m = try i.base(if (i.thumb and r[4] == 1) 1020 else 0);
                if (d == t or d == m.r) return a.fail("the first register of '{s}' must be another one", .{i.name});
                return i.either(r[2] | (m.r << 16) | (d << 12) | t, r[3] | (m.r << 16) | (t << 12) | (if (r[4] == 1) (d << 8) | (m.off >> 2) else d));
            },
            .exclusive_pair, .exclusive_store_pair => {
                const store = r[1] == .exclusive_store_pair;
                var d: u32 = 0;
                if (store) {
                    d = try i.reg();
                    try i.comma();
                }
                const t = try i.reg();
                try i.comma();
                var u = t + 1;
                if (i.tryReg()) |x| {
                    u = x;
                    try i.comma();
                }
                const m = try i.base(0);
                if (u > 15 or (store and (d == t or d == u or d == m.r))) return a.fail("these registers are not possible for '{s}'", .{i.name});
                if (!i.thumb and (t & 1 != 0 or u != t + 1 or t == 14)) return a.fail("'{s}' needs an even register and the one after it", .{i.name});
                return i.either(r[2] | (m.r << 16) | (if (store) (d << 12) | t else t << 12), r[3] | (m.r << 16) | (t << 12) | (u << 8) | d);
            },
            .release => {
                const t = try i.reg();
                try i.comma();
                const m = try i.base(0);
                return i.either(r[2] | (m.r << 16) | t, r[3] | (m.r << 16) | (t << 12));
            },
            .clrex => {
                try i.always();
                return if (i.thumb) i.t32(r[3]) else a.word32(r[2]);
            },
            .swp => {
                try i.armOnly();
                const t = try i.reg();
                try i.comma();
                const u = try i.reg();
                try i.comma();
                const m = try i.base(0);
                return i.a32(r[2] | (m.r << 16) | (t << 12) | u);
            },
            .barrier => {
                try i.always();
                var how: u32 = 15;
                if (l.peek() == '#') how = try i.number(0, 15) else if (!l.done()) {
                    const names = [_]struct { []const u8, u32 }{
                        .{ "sy", 15 }, .{ "st", 14 },   .{ "ld", 13 },   .{ "ish", 11 }, .{ "ishst", 10 }, .{ "ishld", 9 },
                        .{ "nsh", 7 }, .{ "nshst", 6 }, .{ "nshld", 5 }, .{ "osh", 3 },  .{ "oshst", 2 },  .{ "oshld", 1 },
                        .{ "un", 7 },  .{ "unst", 6 },  .{ "sh", 11 },   .{ "shst", 10 },
                    };
                    const w = l.word();
                    how = for (names) |x| {
                        if (std.ascii.eqlIgnoreCase(x[0], w)) break x[1];
                    } else return a.fail("unknown kind of barrier '{s}'", .{w});
                }
                return if (i.thumb) i.t32Any(r[3] | how) else a.word32(r[2] | how);
            },
            .hint, .hint_number => {
                const n = if (r[1] == .hint) r[4] else try i.number(0, 255);
                if (!i.thumb) return i.a32(0x0320_f000 | n);
                if (i.short() and n < 16) return i.half(0xbf00 | (n << 4));
                return i.t32(0xf3af_8000 | n);
            },
            .bkpt => {
                const n = if (l.done()) 0 else try i.number(0, if (i.thumb) 255 else 0xffff);
                if (i.thumb) return i.half(0xbe00 | n);
                try i.always();
                return i.a32(0x0120_0070 | ((n >> 4) << 8) | (n & 15));
            },
            .udf => {
                const n = try i.number(0, 0xffff);
                if (i.thumb) {
                    if (i.short() and n <= 255) return i.half(0xde00 | n);
                    return i.t32(0xf7f0_a000 | ((n >> 12) << 16) | (n & 0xfff));
                }
                try i.always();
                return i.a32(0x07f0_00f0 | ((n >> 4) << 8) | (n & 15));
            },
            .svc => {
                const n = try i.number(0, if (i.thumb) 255 else 0xff_ffff);
                return if (i.thumb) i.half(0xdf00 | n) else i.a32(0x0f00_0000 | n);
            },
            .hvc => {
                const n = try i.number(0, 0xffff);
                if (i.thumb) return i.t32(0xf7e0_8000 | ((n >> 12) << 16) | (n & 0xfff));
                try i.always();
                return i.a32(0x0140_0070 | ((n >> 4) << 8) | (n & 15));
            },
            .smc => {
                const n = try i.number(0, 15);
                return i.either(0x0160_0070 | n, 0xf7f0_8000 | (n << 16));
            },
            .mrs => return i.status(),
            .msr => return i.setStatus(),
            .cps => return i.interrupts(r[2]),
            .setend => {
                try i.always();
                const w = l.word();
                const big: u32 = if (std.ascii.eqlIgnoreCase(w, "be")) 1 else if (std.ascii.eqlIgnoreCase(w, "le")) 0 else return a.fail("setend needs be or le", .{});
                return if (i.thumb) i.half(0xb650 | (big << 3)) else a.word32(0xf101_0000 | (big << 9));
            },
            .mcr => {
                var w = r[2] | try i.coprocessor();
                try i.comma();
                w |= (try i.number(0, 7)) << 21;
                try i.comma();
                w |= (try i.regOrFlags()) << 12;
                try i.comma();
                w |= (try i.kind(.c)) << 16;
                try i.comma();
                w |= try i.kind(.c);
                if (i.more()) {
                    try i.comma();
                    w |= (try i.number(0, 7)) << 5;
                }
                return i.co(w, r[4] == 1);
            },
            .mcrr => {
                var w = r[2] | try i.coprocessor();
                try i.comma();
                w |= (try i.number(0, 15)) << 4;
                try i.comma();
                w |= (try i.reg()) << 12;
                try i.comma();
                w |= (try i.reg()) << 16;
                try i.comma();
                w |= try i.kind(.c);
                return i.co(w, r[4] == 1);
            },
            .cdp => {
                var w = r[2] | try i.coprocessor();
                try i.comma();
                w |= (try i.number(0, 15)) << 20;
                for ([_]u5{ 12, 16, 0 }) |at| {
                    try i.comma();
                    w |= (try i.kind(.c)) << at;
                }
                if (i.more()) {
                    try i.comma();
                    w |= (try i.number(0, 7)) << 5;
                }
                return i.co(w, r[4] == 1);
            },
            .ldc => {
                var w = r[2] | try i.coprocessor();
                try i.comma();
                w |= (try i.kind(.c)) << 12;
                try i.comma();
                // [r0], {5}
                l.skip();
                const save = l.i;
                if (l.eat('[')) {
                    const n = try i.reg();
                    if (l.eat(']') and l.eat(',') and l.eat('{')) {
                        const v = try i.number(0, 255);
                        if (!l.eat('}')) return a.fail("missing '}}'", .{});
                        return i.co(w | upBit(true) | (n << 16) | v, r[4] == 1);
                    }
                }
                l.i = save;
                const m = try i.address();
                if (m.index != null) return a.fail("this address is not possible here", .{});
                if (m.imm > 1020 or m.imm & 3 != 0) return i.tooFar(&m);
                return i.co(w | way(&m) | (if (m.back) @as(u32, 1 << 21) else 0) | (m.base << 16) | @as(u32, @intCast(m.imm >> 2)), r[4] == 1);
            },
            .v_three => {
                const double = try i.isDouble();
                const d = try i.freg(double);
                try i.comma();
                var n = try i.freg(double);
                var m = n;
                if (i.more()) {
                    try i.comma();
                    m = try i.freg(double);
                } else n = d;
                return i.co(r[2] | wide(double) | inD(d, double) | inN(n, double) | inM(m, double), false);
            },
            .v_two => {
                const double = try i.isDouble();
                const d = try i.freg(double);
                try i.comma();
                return i.co(r[2] | wide(double) | inD(d, double) | inM(try i.freg(double), double), false);
            },
            .v_compare => {
                const double = try i.isDouble();
                const d = try i.freg(double);
                try i.comma();
                const w = r[2] | wide(double) | inD(d, double);
                if (l.peek() == '#') {
                    if (try i.floatNumber() != 0) return a.fail("'{s}' knows only the number 0", .{i.name});
                    return i.co(w | 0x0001_0000, false);
                }
                return i.co(w | inM(try i.freg(double), double), false);
            },
            .v_convert => return i.convert(r[4] == 1),
            .v_mov => return i.vmov(),
            .v_memory => return i.floatMemory(r),
            .v_multiple => {
                const n = try i.reg();
                const back = l.eat('!');
                try i.comma();
                const x = try i.floats();
                if (r[4] == 1 and !back) return a.fail("'{s}' needs a '!' after its address", .{i.name});
                return i.co(r[2] | wide(x.double) | (if (back) @as(u32, 1 << 21) else 0) | (n << 16) | inD(x.first, x.double) | (x.count << @intFromBool(x.double)), false);
            },
            .v_push => {
                const x = try i.floats();
                return i.co(r[2] | wide(x.double) | inD(x.first, x.double) | (x.count << @intFromBool(x.double)), false);
            },
            .v_status => {
                const t = try i.regOrFlags();
                try i.comma();
                return i.co(0x0ef0_0a10 | (t << 12) | try i.floatSystem(), false);
            },
            .v_set => {
                const n = try i.floatSystem();
                try i.comma();
                return i.co(0x0ee0_0a10 | n | ((try i.reg()) << 12), false);
            },
            .v_flags => return i.co(0x0ef1_fa10, false),
        }
    }
};

fn isIt(w: []const u8) bool {
    if (w.len < 2 or w.len > 5 or w[0] != 'i' or w[1] != 't') return false;
    for (w[2..]) |c| if (c != 't' and c != 'e') return false;
    return true;
}
fn itBlock(a: *Asm, w: []const u8, l: *Lex) Error!void {
    var buf: [32]u8 = undefined;
    const given = l.word();
    const cc = condition(lower(given, &buf)) orelse return a.fail("not a condition: '{s}'", .{given});
    const s = &a.arm;
    // In A32 the instructions have their conditions themselves.
    if (!s.thumb) return;
    if (s.it_left != 0) return a.fail("an it inside of an it block", .{});
    if (s.thumb1) return a.fail("this processor has no it", .{});
    var mask: u32 = 0;
    s.it[0] = cc;
    for (w[2..], 1..) |c, k| {
        const other = c == 'e';
        if (other and cc == 14) return a.fail("al has no opposite", .{});
        s.it[k] = cc ^ @intFromBool(other);
        mask |= (s.it[k] & 1) << @intCast(4 - k);
    }
    const n: u32 = @intCast(w.len - 1);
    mask |= @as(u32, 1) << @intCast(4 - n);
    s.it_left = n;
    s.it_at = 0;
    return a.int(0xbf00 | (cc << 4) | mask, 2);
}

const Parsed = struct { row: Row, cc: u32 = 14, s: bool = false };
/// The name before the first dot: with a condition, with `s`, with both in this order.
fn parse(name: []const u8) ?Parsed {
    if (name.len == 0) return null;
    if (rowOf(name)) |r| return .{ .row = r };
    const n = name.len;
    if (n > 2) if (condition(name[n - 2 ..])) |cc| {
        const root = name[0 .. n - 2];
        if (rowOf(root)) |r| return .{ .row = r, .cc = cc };
        if (root[root.len - 1] == 's') if (rowOf(root[0 .. root.len - 1])) |r| {
            if (takesS(r)) return .{ .row = r, .cc = cc, .s = true };
        };
    };
    if (name[n - 1] == 's') if (rowOf(name[0 .. n - 1])) |r| {
        if (takesS(r)) return .{ .row = r, .s = true };
    };
    return null;
}

pub fn instruction(a: *Asm, w: []const u8, l: *Lex) Error!void {
    const s = &a.arm;
    s.code = true;
    defer s.code = false;
    try mark(a);
    var buf: [32]u8 = undefined;
    const given = lower(w, &buf);
    if (isIt(given)) return itBlock(a, given, l);
    var room: [40]u8 = undefined;
    const all = try more_.begin(a, given, l, &room) orelse return;
    if (try more_.instruction(a, all, l)) return;
    if (try simd.instruction(a, all, l)) return;

    const dot = std.mem.indexOfScalar(u8, all, '.') orelse all.len;
    const p = parse(all[0..dot]) orelse {
        if (more_.find(all).len != 0) return a.fail("'{s}' does not exist with these operands", .{w});
        return a.unsupported("unknown instruction '{s}'", .{w});
    };
    const r = p.row;
    var i: Inst = .{ .a = a, .l = l, .thumb = s.thumb, .name = r[0], .cc = p.cc, .s = p.s };
    if (dot < all.len) {
        var t = all[dot + 1 ..];
        if (eql(u8, t, "w") or std.mem.endsWith(u8, t, ".w")) i.size = .wide;
        if (eql(u8, t, "n") or std.mem.endsWith(u8, t, ".n")) i.size = .narrow;
        if (i.size != .any) t = t[0 .. t.len - @min(t.len, 2)];
        i.types = t;
        if (t.len != 0 and all[0] != 'v') return a.unsupported("unknown instruction '{s}'", .{w});
        if (i.size == .narrow and !s.thumb) return a.fail("A32 has no short forms", .{});
    }
    if (s.thumb) {
        if (s.it_left != 0) {
            const want = s.it[s.it_at];
            s.it_at += 1;
            s.it_left -= 1;
            i.in_it = true;
            if (i.cc != want and r[1] != .bkpt) return a.fail("'{s}' has another condition than its it block", .{w});
            switch (r[1]) {
                .cbz => return a.fail("'{s}' inside of an it block", .{w}),
                .b, .bl, .blx, .bx, .table => if (s.it_left != 0) return a.fail("a jump inside of an it block must be its last instruction", .{}),
                else => {},
            }
        } else if (i.cc != 14 and r[1] != .b) {
            // Sources for both instruction sets leave the it to the assembler.
            if (s.thumb1) return a.fail("this processor has no '{s}'", .{w});
            if (r[1] == .cbz or r[1] == .bkpt) return a.fail("'{s}' cannot have a condition", .{w});
            try a.int(0xbf08 | (i.cc << 4), 2);
            i.in_it = true;
        }
    }
    try i.one(r);
}

/// The symbols $a, $t and $d: what kind of bytes begins here.
pub fn mark(a: *Asm) Error!void {
    const want: u8 = if (!a.arm.code) 'd' else if (a.arm.thumb) 't' else 'a';
    const c = a.chains.at(a.cur);
    // Inline assembly needs them only where instructions and data have different orders of bytes.
    if (c.map == want or (a.loose and !a.target.isBig()) or !a.elf() or !a.isCode(a.section())) return;
    c.map = want;
    const f = try a.dataFrag();
    const i = try a.symbols.add(&a.arena, .{ .name = switch (want) {
        'd' => "$d",
        't' => "$t",
        else => "$a",
    }, .line = a.line });
    try a.defineAt(i, f, a.frags.at(f).len);
}

/// A label has been defined here.
pub fn label(a: *Asm, i: u32) void {
    const s = a.symbols.at(i);
    s.in_thumb = a.arm.thumb;
    if (!a.arm.func or s.name.len == 0 or s.temporary) return;
    a.arm.func = false;
    s.thumb = true;
    s.kind = .func;
}
/// Before the layout: which names are functions in Thumb.
pub fn settle(a: *Asm) Error!void {
    if (a.arm.start != none) return a.fail("a .fnstart has no .fnend", .{});
    for (0..a.symbols.len) |k| {
        const s = a.symbols.at(@intCast(k));
        if (s.state == .label and s.in_thumb and s.kind == .func) s.thumb = true;
    }
    try writeAttributes(a);
}

/// `x(GOT)`: the operator after a name, whose '(' is next.
pub fn operator(l: *Lex) ?Mod {
    const all = [_]struct { []const u8, Mod }{
        .{ "PLT", .plt },         .{ "GOT", .got },           .{ "GOTOFF", .gotoff },   .{ "GOT_PREL", .got_prel },
        .{ "TPOFF", .tpoff },     .{ "GOTTPOFF", .gottpoff }, .{ "TLSGD", .tlsgd },     .{ "TLSLDM", .tlsldm },
        .{ "TLSLDO", .tlsldo },   .{ "TLSDESC", .tlsdesc },   .{ "TLSCALL", .tlscall }, .{ "TARGET1", .target1 },
        .{ "TARGET2", .target2 }, .{ "PREL31", .prel31 },     .{ "SBREL", .sbrel },
    };
    const save = l.i;
    if (l.eat('(')) {
        const w = l.word();
        if (l.eat(')')) for (all) |x| if (std.ascii.eqlIgnoreCase(x[0], w)) return x[1];
    }
    l.i = save;
    return null;
}

// -------------------------------------------------------------------- jumps whose size is open

/// `Frag.value`: 0 for a jump; 256 + register for a load; 512 + register for adr.
fn relaxedKind(f: *const Frag) u64 {
    return f.value >> 8;
}
pub fn measure(a: *Asm, f: *Frag) Error!u64 {
    if (f.flag) return 4;
    const v = try a.eval(f.expr);
    if (v.plus != none and v.minus == none and v.mod == .none) if (a.locate(v.plus)) |x| {
        const what = relaxedKind(f);
        a.aux_now = 0;
        if (known(a, jumpFix(f), a.symbols.at(v.plus)) and a.sectionOfFrag(x.frag) == a.chains.at(f.chain).section) {
            var from = @as(i64, @bitCast(f.addr)) +% 4;
            if (what != 0) from &= ~@as(i64, 3);
            const d = a.addressOf(x) +% v.off -% from;
            const fits = if (what != 0) d >= 0 and d <= 1020 and d & 3 == 0 else if (f.cc == 14) d >= -2048 and d <= 2046 else d >= -256 and d <= 254;
            if (fits) return 2;
        }
    };
    f.flag = true;
    return 4;
}
pub fn putJump(b: []u8, f: *const Frag, order: std.lang.Endian) void {
    const r: u32 = @intCast(f.value & 15);
    const cc: u32 = f.cc;
    if (!f.flag) {
        const w: u32 = switch (relaxedKind(f)) {
            0 => if (cc == 14) 0xe000 else 0xd000 | (cc << 8),
            1 => 0x4800 | (r << 8),
            else => 0xa000 | (r << 8),
        };
        return std.mem.writeInt(u16, b[0..2], @intCast(w), order);
    }
    putT32(b[0..4], order, switch (relaxedKind(f)) {
        0 => if (cc == 14) 0xf000_b800 else 0xf000_8000 | (cc << 22),
        1 => 0xf85f_0000 | (r << 12),
        else => 0xf20f_0000 | (r << 8),
    });
}
pub fn jumpFix(f: *const Frag) Fix {
    return switch (relaxedKind(f)) {
        0 => if (f.cc == 14) (if (f.flag) .t_b24 else .t_b11) else if (f.flag) .t_b20 else .t_b8,
        1 => if (f.flag) .t_ldr12 else .t_ldr8,
        else => if (f.flag) .t_adr12 else .t_adr8,
    };
}

/// Whether a distance inside of one section is a number already. What the linker has to change
/// (a call into the other instruction set) or to complete (the lowest bit of a Thumb function's
/// address) is none. `Asm.aux_now` is the fixup's `aux`.
pub fn known(a: *Asm, kind: Fix, s: *const core.Sym) bool {
    if (s.kind == .ifunc) return false;
    if (s.kind == .func) switch (kind) {
        .m_b24 => if (s.in_thumb or a.aux_now == 2) return false,
        .t_b24, .t_b20, .t_b11, .t_b8, .t_cbz, .t_loop => if (!s.in_thumb or a.aux_now == 2) return false,
        .p32, .m_movw_rel, .m_movt_rel, .t_movw_rel, .t_movt_rel => if (s.in_thumb) return false,
        else => {},
    };
    return s.binding == .local or switch (kind) {
        // There are no relocations for these.
        .m_ldr12, .m_ldr8, .m_vldr, .m_adr, .t_ldr12, .t_ldr8, .t_ldrd8, .t_adr12, .t_adr8, .t_cbz, .t_loop => s.binding != .weak,
        else => false,
    };
}

pub fn relocation(a: *Asm, kind: Fix, mod: Mod, how: u8) Error!Asm.Relocation {
    const call = mod == .none or mod == .plt;
    const k: ?u32 = switch (kind) {
        .m_b24 => if (mod == .tlscall and how == 1) 91 else if (!call) null else if (how == 0) 29 else 28,
        .t_b24 => if (mod == .tlscall and how == 1) 93 else if (!call) null else if (how == 0) 30 else 10,
        .t_b20 => if (call) 51 else null,
        .t_b11 => if (call) 102 else null,
        .t_b8 => if (call) 103 else null,
        .m_movw => if (mod == .lower16) 43 else null,
        .m_movt => if (mod == .upper16) 44 else null,
        .m_movw_rel => if (mod == .lower16) 45 else null,
        .m_movt_rel => if (mod == .upper16) 46 else null,
        .t_movw => if (mod == .lower16) 47 else null,
        .t_movt => if (mod == .upper16) 48 else null,
        .t_movw_rel => if (mod == .lower16) 49 else null,
        .t_movt_rel => if (mod == .upper16) 50 else null,
        .m_prel31 => return .{ .kind = 42 },
        .m_ldr12, .m_ldr8, .m_vldr, .m_adr, .t_ldr12, .t_ldr8, .t_ldrd8, .t_adr12, .t_adr8, .t_cbz, .t_loop => return a.fail("the label must be in this section", .{}),
        else => null,
    };
    // The linker looks at the symbol to see which instruction set it is in; and an addend has
    // only sixteen bits in movw.
    return .{ .kind = k orelse return a.fail("this instruction cannot hold such an address", .{}), .by_symbol = true };
}

pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    const near = kind == .p32;
    if (kind == .d32 or near) switch (mod) {
        .none => return if (near) 3 else 2,
        .gotpc => return if (near) 25 else 2,
        .got_prel => return 96,
        .gottpoff => return 107,
        .tlsgd => return 104,
        .tlsldm => return 105,
        .tlsdesc => return 90,
        .prel31 => return 42,
        .target2 => return 41,
        .plt => return 27,
        .got => if (!near) return 26,
        .gotoff => if (!near) return 24,
        .tpoff => if (!near) return 108,
        .tlsldo, .dtpoff => if (!near) return 106,
        .target1 => if (!near) return 38,
        .sbrel => if (!near) return 9,
        else => {},
    } else if (mod == .none) switch (kind) {
        .d16 => return 5,
        .d8 => return 8,
        else => {},
    };
    return a.unsupported("there is no relocation for this value", .{});
}

// -------------------------------------------------------------------- numbers in instructions

fn getT32(b: *const [4]u8, order: std.lang.Endian) u32 {
    return (@as(u32, std.mem.readInt(u16, b[0..2], order)) << 16) | std.mem.readInt(u16, b[2..4], order);
}
fn putT32(b: *[4]u8, order: std.lang.Endian, w: u32) void {
    std.mem.writeInt(u16, b[0..2], @intCast(w >> 16), order);
    std.mem.writeInt(u16, b[2..4], @truncate(w), order);
}
/// The 25 bits of bl, blx and b.w.
fn longJump(w: u32, x: i64) ?u32 {
    if (x < -(1 << 24) or x >= (1 << 24) or x & 1 != 0) return null;
    const v = bits(x);
    const s = (v >> 24) & 1;
    const j1 = ((v >> 23) & 1) ^ s ^ 1;
    const j2 = ((v >> 22) & 1) ^ s ^ 1;
    return (w & 0xf800_d000) | (s << 26) | (((v >> 12) & 0x3ff) << 16) | (j1 << 13) | (j2 << 11) | ((v >> 1) & 0x7ff);
}
/// The 21 bits of b<c>.w.
fn conditionalJump(w: u32, x: i64) ?u32 {
    if (x < -(1 << 20) or x >= (1 << 20) or x & 1 != 0) return null;
    const v = bits(x);
    return (w & 0xfbc0_d000) | (((v >> 20) & 1) << 26) | (((v >> 12) & 63) << 16) | (((v >> 18) & 1) << 13) | (((v >> 19) & 1) << 11) | ((v >> 1) & 0x7ff);
}

pub fn patch(a: *Asm, f: *const Fixup, b: []u8, x0: i64, mod: Mod) Error!void {
    const far = "the label is too far away for this instruction";
    var x = x0;
    const order = a.codeOrder();
    // These count from a multiple of 4 in Thumb.
    const place = a.frags.at(f.frag).addr + f.at;
    switch (f.kind) {
        .t_ldr12, .t_ldrd8, .t_adr12, .t_ldr8, .t_adr8 => x += @intCast(place & 2),
        .t_b24 => if (f.aux == 2) {
            x += @intCast(place & 2);
        },
        else => {},
    }
    const v = bits(x);
    const size: u32 = @intCast(@min(@abs(x), 0xffff_ffff));
    const plus: u32 = if (x >= 0) 1 << 23 else 0;
    if (f.kind.size() == 2) {
        const add: u32 = switch (f.kind) {
            .t_b11 => if (x < -2048 or x > 2046 or x & 1 != 0) return a.fail(far, .{}) else (v >> 1) & 0x7ff,
            .t_b8 => if (x < -256 or x > 254 or x & 1 != 0) return a.fail(far, .{}) else (v >> 1) & 0xff,
            .t_cbz => if (x < 0 or x > 126 or x & 1 != 0) return a.fail(far, .{}) else (((v >> 6) & 1) << 9) | (((v >> 1) & 31) << 3),
            .t_ldr8, .t_adr8 => if (x < 0 or x > 1020 or x & 3 != 0) return a.fail(far, .{}) else v >> 2,
            else => return a.fail("the value cannot be put here", .{}),
        };
        return std.mem.writeInt(u16, b[0..2], @intCast(std.mem.readInt(u16, b[0..2], order) | add), order);
    }
    const w = std.mem.readInt(u32, b[0..4], order);
    const t = getT32(b[0..4], order);
    switch (f.kind) {
        .m_b24 => {
            if (x < -(1 << 25) or x >= (1 << 25)) return a.fail(far, .{});
            if (x & (if (f.aux == 2) @as(i64, 1) else 3) != 0) return a.fail("the target of this jump is not at a multiple of 4", .{});
            const h = if (f.aux == 2) ((v >> 1) & 1) << 24 else 0;
            std.mem.writeInt(u32, b[0..4], w | h | ((v >> 2) & 0xff_ffff), order);
        },
        .m_ldr12 => {
            if (size > 0xfff) return a.fail(far, .{});
            std.mem.writeInt(u32, b[0..4], w | plus | size, order);
        },
        .m_ldr8 => {
            if (size > 0xff) return a.fail(far, .{});
            std.mem.writeInt(u32, b[0..4], w | plus | ((size >> 4) << 8) | (size & 15), order);
        },
        .m_vldr => {
            if (size > 1020 or size & 3 != 0) return a.fail(far, .{});
            std.mem.writeInt(u32, b[0..4], w | plus | (size >> 2), order);
        },
        .m_adr => {
            // add or sub with pc
            const e = turned(size) orelse return a.fail("the distance {d} is not possible for adr", .{x});
            std.mem.writeInt(u32, b[0..4], w | (if (x >= 0) @as(u32, 0x0080_0000) else 0x0040_0000) | e, order);
        },
        .m_movw, .m_movt, .t_movw, .t_movt, .m_movw_rel, .m_movt_rel, .t_movw_rel, .t_movt_rel => {
            const n = switch (mod) {
                .lower16 => v & 0xffff,
                .upper16 => v >> 16,
                else => if (x < 0 or x > 0xffff) return a.fail("{d} is not between 0 and 65535", .{x}) else v,
            };
            switch (f.kind) {
                .m_movw, .m_movt, .m_movw_rel, .m_movt_rel => std.mem.writeInt(u32, b[0..4], w | sixteen(n, false), order),
                else => putT32(b[0..4], order, t | sixteen(n, true)),
            }
        },
        .m_prel31 => {
            if (x < -0x4000_0000 or x >= 0x4000_0000) return a.fail(far, .{});
            std.mem.writeInt(u32, b[0..4], (w & 0x8000_0000) | (v & 0x7fff_ffff), order);
        },
        .t_b24 => {
            if (f.aux == 2 and x & 3 != 0) return a.fail("the target of blx is not at a multiple of 4", .{});
            putT32(b[0..4], order, longJump(t, x) orelse return a.fail(far, .{}));
        },
        .t_b20 => putT32(b[0..4], order, conditionalJump(t, x) orelse return a.fail(far, .{})),
        .t_loop => putT32(b[0..4], order, t | (more_.loop(x, f.aux != 0) orelse return a.fail(far, .{}))),
        .t_ldr12 => {
            if (size > 0xfff) return a.fail(far, .{});
            putT32(b[0..4], order, t | plus | size);
        },
        .t_ldrd8 => {
            if (size > 1020 or size & 3 != 0) return a.fail(far, .{});
            putT32(b[0..4], order, t | plus | (size >> 2));
        },
        .t_adr12 => {
            // addw or subw with pc
            if (size > 0xfff) return a.fail(far, .{});
            putT32(b[0..4], order, t | (if (x < 0) @as(u32, 0x00a0_0000) else 0) | spread(size));
        },
        else => return a.fail("the value cannot be put here", .{}),
    }
}

/// ELF for ARM has the addends in the bytes: puts one there. `b` begins at the relocation.
pub fn putAddend(kind: u32, b: []u8, x: i64, order: std.lang.Endian) Error!void {
    const v = bits(x);
    const size: usize = switch (kind) {
        0, 40 => return if (x == 0) {} else error.Unsupported,
        8 => 1,
        5, 102, 103 => 2,
        else => 4,
    };
    if (b.len < size) return error.Unsupported;
    if (size == 1) {
        if (x < -128 or x > 255) return error.Unsupported;
        b[0] = @truncate(v);
        return;
    }
    if (size == 2) {
        const w = std.mem.readInt(u16, b[0..2], order);
        const min: i64, const max: i64, const mask: u16 = switch (kind) {
            5 => .{ -0x8000, 0xffff, 0xffff },
            102 => .{ -2048, 2047, 0x7ff },
            else => .{ -256, 255, 0xff },
        };
        if (x < min or x > max or (kind != 5 and x & 1 != 0)) return error.Unsupported;
        const n: u16 = @truncate(if (kind == 5) v else v >> 1);
        return std.mem.writeInt(u16, b[0..2], (w & ~mask) | (n & mask), order);
    }
    const w = std.mem.readInt(u32, b[0..4], order);
    const t = getT32(b[0..4], order);
    switch (kind) {
        2, 3, 9, 24, 25, 26, 38, 41, 90, 96, 104, 105, 106, 107, 108 => {
            if (x < -0x8000_0000 or x > 0xffff_ffff) return error.Unsupported;
            std.mem.writeInt(u32, b[0..4], v, order);
        },
        42 => {
            if (x < -0x4000_0000 or x >= 0x4000_0000) return error.Unsupported;
            std.mem.writeInt(u32, b[0..4], (w & 0x8000_0000) | (v & 0x7fff_ffff), order);
        },
        1, 27, 28, 29, 91 => {
            if (x < -(1 << 25) or x >= (1 << 25) or x & 3 != 0) return error.Unsupported;
            std.mem.writeInt(u32, b[0..4], (w & 0xff00_0000) | ((v >> 2) & 0xff_ffff), order);
        },
        10, 30, 93 => putT32(b[0..4], order, longJump(t, x) orelse return error.Unsupported),
        51 => putT32(b[0..4], order, conditionalJump(t, x) orelse return error.Unsupported),
        // The same sixteen bits for both halves.
        43, 44, 45, 46 => {
            if (x < -0x8000 or x > 0x7fff) return error.Unsupported;
            std.mem.writeInt(u32, b[0..4], (w & 0xfff0_f000) | sixteen(v & 0xffff, false), order);
        },
        47, 48, 49, 50 => {
            if (x < -0x8000 or x > 0x7fff) return error.Unsupported;
            putT32(b[0..4], order, (t & 0xfbf0_8f00) | sixteen(v & 0xffff, true));
        },
        else => return error.Unsupported,
    }
}

pub fn nops(b: []u8, thumb: bool, order: std.lang.Endian) void {
    // mov r8, r8 and mov r0, r0: every processor has them.
    const one: []const u8 = if (order == .big)
        (if (thumb) &.{ 0x46, 0xc0 } else &.{ 0xe1, 0xa0, 0x00, 0x00 })
    else if (thumb) &.{ 0xc0, 0x46 } else &.{ 0x00, 0x00, 0xa0, 0xe1 };
    const lead = b.len % one.len;
    @memset(b[0..lead], 0);
    for (b[lead..], 0..) |*p, k| p.* = one[k % one.len];
}

// -------------------------------------------------------------------- directives

/// .eabi_attribute 28, 1 or Tag_ABI_VFP_args, 1
fn attribute(a: *Asm, l: *Lex) Error!void {
    const c = l.peek();
    const tag: i64 = if (std.ascii.isAlphabetic(c)) blk: {
        const w = l.word();
        break :blk attributes.tagNumber(w) orelse return a.unsupported("unknown attribute '{s}'", .{w});
    } else try a.absolute(l);
    if (tag < 0 or tag > 0xffff) return a.fail("{d} is no attribute", .{tag});
    if (!l.eat(',')) return a.fail("an attribute needs a value", .{});
    var number: ?u32 = null;
    var text: []const u8 = "";
    if (l.peek() == '"') text = try a.name(l) else {
        const v = try a.absolute(l);
        if (v < 0 or v > 0xffff_ffff) return a.fail("an attribute cannot have the value {d}", .{v});
        number = @intCast(v);
    }
    a.arm.attributes.attribute(@intCast(tag), number, text) catch |err| return switch (err) {
        error.UnknownTag => a.unsupported("unknown attribute {d}", .{tag}),
        error.NeedsNumber => a.fail("the attribute {d} needs a number", .{tag}),
        error.NeedsText => a.fail("the attribute {d} needs a text", .{tag}),
    };
}
fn writeAttributes(a: *Asm) Error!void {
    const v = &a.arm.attributes;
    if (!v.any or a.loose or !a.elf()) return;
    const texts = v.raw_name.len + v.cpu_name.len + v.conformance.len;
    const b = try a.arena.alloc(u8, 1024 + texts);
    const all = v.writeIn(b, a.codeOrder()) catch return error.NoSpace;
    const cur = a.cur;
    try a.enterSection(try a.findSection(.{ .name = attributes.name, .kind = attributes.kind, .flags = 0 }, 0), 0);
    try a.bytes(all);
    a.cur = cur;
}

pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    const s = &a.arm;
    if (eql(u8, w, ".syntax")) {
        if (!eql(u8, l.word(), "unified")) return a.unsupported("only .syntax unified is supported", .{});
    } else if (eql(u8, w, ".arm") or eql(u8, w, ".thumb") or eql(u8, w, ".force_thumb") or eql(u8, w, ".code")) {
        s.thumb = !eql(u8, w, ".arm");
        if (eql(u8, w, ".code")) {
            const n = try a.absolute(l);
            if (n != 16 and n != 32) return a.fail(".code needs 16 or 32", .{});
            s.thumb = n == 16;
        }
        s.it_left = 0;
    } else if (eql(u8, w, ".thumb_func")) {
        s.thumb = true;
        if (l.done()) s.func = true else {
            const y = a.symbols.at(try a.symbol(try a.name(l)));
            y.thumb = true;
            y.kind = .func;
        }
    } else if (eql(u8, w, ".thumb_set")) {
        const nm = try a.name(l);
        if (!l.eat(',')) return a.fail(".thumb_set needs a name and a value", .{});
        try directives.assign(a, nm, l, .set);
        const y = a.symbols.at(try a.symbol(nm));
        y.thumb = true;
        y.kind = .func;
    } else if (eql(u8, w, ".arch") or eql(u8, w, ".cpu")) {
        const x = l.rest();
        const short_only = [_][]const u8{
            "armv4t",     "armv5t",       "armv5te",       "armv5tej",  "armv6",    "armv6k",   "armv6kz",    "armv6z",     "armv6-m",      "armv6s-m",
            "cortex-m0",  "cortex-m0+",   "cortex-m0plus", "cortex-m1", "arm7tdmi", "arm9tdmi", "arm926ej-s", "arm1136j-s", "arm1136jf-s",
            "arm1176jz-s", "arm1176jzf-s",
        };
        attributes.processor(&s.attributes, x, eql(u8, w, ".cpu"));
        s.thumb1 = for (short_only) |y| {
            if (std.ascii.eqlIgnoreCase(x, y)) break true;
        } else false;
        s.base8 = for ([_][]const u8{ "armv8-m.base", "cortex-m23" }) |y| {
            if (std.ascii.eqlIgnoreCase(x, y)) break true;
        } else false;
        if (s.base8) s.thumb1 = true;
    } else if (eql(u8, w, ".fpu")) {
        const x = l.rest();
        if (!attributes.floats(&s.attributes, x)) return a.unsupported("unknown .fpu '{s}'", .{x});
    } else if (eql(u8, w, ".eabi_attribute")) {
        try attribute(a, l);
    } else if (eql(u8, w, ".arch_extension") or eql(u8, w, ".object_arch")) {
        // Everything known is allowed.
        const x = l.rest();
        if (eql(u8, w, ".arch_extension")) {
            if (eql(u8, x, "idiv")) s.attributes.put(.DIV_use, 2);
            if (eql(u8, x, "mp")) s.attributes.put(.MPextension_use, 1);
        } else {
            var other: attributes.Values = .{};
            attributes.processor(&other, x, false);
            const k = @backingInt(attributes.Tag.CPU_arch);
            if (!other.set[k]) return a.unsupported("unknown architecture '{s}'", .{x});
            s.attributes.any = true;
            s.attributes.set[k] = true;
            s.attributes.fixed[k] = true;
            s.attributes.value[k] = other.value[k];
        }
    } else if (std.mem.startsWith(u8, w, ".inst")) {
        const how = w[5..];
        const narrow = eql(u8, how, ".n");
        const long = eql(u8, how, ".w");
        if (how.len != 0 and !narrow and !long) return false;
        s.code = true;
        defer s.code = false;
        while (true) {
            const v = try a.absolute(l);
            if (v < 0 or v > 0xffff_ffff) return a.fail("{d} is no instruction", .{v});
            const x = bits(v);
            if (!s.thumb) {
                if (how.len != 0) return a.fail("{s} is for Thumb", .{w});
                try a.word32(x);
            } else {
                const is_long = x >= 0xe800_0000;
                if ((!is_long and x >= 0xe800) or (narrow and is_long) or (long and !is_long)) return a.fail("0x{x} is no instruction of this size", .{x});
                if (is_long) {
                    var b: [4]u8 = undefined;
                    putT32(&b, a.codeOrder(), x);
                    try a.bytes(&b);
                } else try a.int(x, 2);
            }
            if (!l.eat(',')) break;
        }
    } else if (eql(u8, w, ".even")) {
        try a.alignTo(2, null, 1, 0);
    } else if (eql(u8, w, ".unreq")) {
        const nm = l.word();
        var i = a.aliases.len;
        while (i > 0) {
            i -= 1;
            const x = a.aliases.at(i);
            if (!x.gone and std.ascii.eqlIgnoreCase(x.name, nm)) {
                x.gone = true;
                break;
            }
        } else return a.fail("no register is called '{s}'", .{nm});
    } else if (!try unwind(a, w, l)) return false;
    if (!l.done()) return a.fail("unexpected '{s}' after {s}", .{ l.rest(), w });
    return true;
}

// The unwind tables. Each directive says what the start of the function did; the table says how to
// undo it, the last one first.

const Ops = struct {
    b: [80]u8 = @splat(0),
    n: usize = 0,

    fn put(o: *Ops, x: u32) void {
        o.b[o.n] = @truncate(x);
        o.n += 1;
    }
    /// The stack pointer goes up by `by`, or down.
    fn move(o: *Ops, a: *Asm, by: i64) Error!void {
        if (by & 3 != 0 or by < -0x1000 or by > 0x7fff_ffff) return a.fail("{d} is not possible for the stack pointer", .{by});
        var v = by;
        while (v < 0) {
            const x = @min(-v, 0x100);
            o.put(0x40 | (bits(x - 4) >> 2));
            v += x;
        }
        if (v > 0x200) {
            o.put(0xb2);
            var u = bits(v - 0x204) >> 2;
            while (true) {
                o.put((u & 127) | (if (u > 127) @as(u32, 128) else 0));
                u >>= 7;
                if (u == 0) return;
            }
        }
        while (v > 0) {
            const x = @min(v, 0x100);
            o.put(bits(x - 4) >> 2);
            v -= x;
        }
    }
};

fn unwind(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    const s = &a.arm;
    if (eql(u8, w, ".fnstart")) {
        if (s.start != none) return a.fail(".fnstart inside of a function", .{});
        if (!a.elf()) return a.unsupported("{s} is for ELF", .{w});
        s.start = try a.here();
        s.cantunwind = false;
        s.personality = none;
        s.extab = none;
        s.ops_len = 0;
        s.groups_len = 0;
        return true;
    }
    const names = [_][]const u8{ ".fnend", ".cantunwind", ".save", ".vsave", ".pad", ".setfp", ".personality", ".personalityindex", ".handlerdata", ".movsp", ".unwind_raw" };
    const which = for (names, 0..) |x, k| {
        if (eql(u8, x, w)) break k;
    } else return false;
    if (s.start == none) return a.fail("{s} outside of .fnstart and .fnend", .{w});
    var i: Inst = .{ .a = a, .l = l, .thumb = false, .name = w };
    var o: Ops = .{};
    switch (which) {
        0 => {
            try writeUnwind(a);
            return true;
        },
        1 => {
            s.cantunwind = true;
            return true;
        },
        2 => {
            const all = try i.list();
            if (all & (1 << 13) != 0) return a.fail(".save cannot have sp", .{});
            // The lowest registers are at the lowest addresses.
            if (all & 15 != 0) {
                o.put(0xb1);
                o.put(all & 15);
            }
            const high = all >> 4;
            if (high != 0) {
                const run = high & ~@as(u32, 1 << 10);
                if (run != 0 and run <= 0xff and run & (run + 1) == 0) {
                    o.put((if (run != high) @as(u32, 0xa8) else 0xa0) | (@as(u32, @popCount(run)) - 1));
                } else {
                    o.put(0x80 | (high >> 8));
                    o.put(high & 0xff);
                }
            }
        },
        3 => {
            const x = try i.floats();
            if (!x.double) return a.fail(".vsave needs doubles", .{});
            if (x.first >= 16) {
                o.put(0xc8);
                o.put(((x.first - 16) << 4) | (x.count - 1));
            } else if (x.first + x.count > 16) {
                return a.unsupported(".vsave across d15 is not supported", .{});
            } else if (x.first == 8) o.put(0xd0 | (x.count - 1)) else {
                o.put(0xc9);
                o.put((x.first << 4) | (x.count - 1));
            }
        },
        4 => {
            i.hash();
            try o.move(a, try a.absolute(l));
        },
        5 => {
            const fp = try i.reg();
            try i.comma();
            if (try i.reg() != 13 or fp == 13 or fp == 15) return a.unsupported(".setfp is supported from sp only", .{});
            o.put(0x90 | fp);
            if (i.more()) {
                try i.comma();
                i.hash();
                try o.move(a, 0 -% try a.absolute(l));
            }
        },
        6 => {
            s.personality = try a.symbol(try a.name(l));
            return true;
        },
        8 => {
            try handlerData(a);
            return true;
        },
        else => return a.unsupported("{s} is not supported", .{w}),
    }
    if (s.extab != none) return a.fail("{s} behind .handlerdata", .{w});
    if (s.groups_len == s.groups.len or o.n > s.ops.len - s.ops_len) return a.fail("the unwind table of this function is too long", .{});
    s.groups[s.groups_len] = s.ops_len;
    s.groups_len += 1;
    @memcpy(s.ops[s.ops_len..][0..o.n], o.b[0..o.n]);
    s.ops_len += @intCast(o.n);
    return true;
}
fn prel31(a: *Asm, sym: u32) Error!void {
    try a.int(0, 4);
    try a.fixup(.m_prel31, 4, try a.refer(sym), 0, 0);
}
/// Changes to the table that goes with the function's section.
fn enterTable(a: *Asm, start: []const u8, kind: u32, flags: u64) Error!u32 {
    const code = a.sections.at(a.sectionOfFrag(a.symbols.at(a.arm.start).frag));
    const from = code.out.name;
    var name = start;
    if (!eql(u8, from, ".text")) {
        const m = try a.arena.alloc(u8, start.len + from.len);
        @memcpy(m[0..start.len], start);
        @memcpy(m[start.len..], from);
        name = m;
    }
    const grouped: u64 = if (code.out.group.len != 0) 0x200 else 0;
    const i = try a.findSection(.{ .name = name, .kind = kind, .flags = flags | grouped, .group = code.out.group, .selection = code.out.selection }, code.unique);
    try a.enterSection(i, 0);
    try a.alignTo(4, 0, 1, 0);
    return i;
}
/// The operations, the last directive first, filled up with "finish"; how many there are.
fn operations(a: *const Asm, ops: *[132]u8) usize {
    const s = &a.arm;
    ops.* = @splat(0xb0);
    var n: usize = 0;
    var g = s.groups_len;
    var end = s.ops_len;
    while (g > 0) {
        g -= 1;
        const from = s.groups[g];
        @memcpy(ops[n..][0 .. end - from], s.ops[from..end]);
        n += end - from;
        end = from;
    }
    return n;
}
/// The entry for a function with a personality function of its own. What the source writes next
/// belongs to it, up to `.fnend`.
fn handlerData(a: *Asm) Error!void {
    const s = &a.arm;
    if (s.personality == none) return a.unsupported(".handlerdata is supported behind .personality only", .{});
    if (s.extab != none or s.cantunwind) return a.fail(".handlerdata is not expected here", .{});
    var ops: [132]u8 = undefined;
    const n = operations(a, &ops);
    s.back = .{ a.cur, a.previous };
    _ = try enterTable(a, ".ARM.extab", 1, 2);
    s.extab = try a.here();
    try prel31(a, s.personality);
    // The number of further words, and then the operations.
    const words = n / 4;
    try a.int((@as(u32, @intCast(words)) << 24) | (@as(u32, ops[0]) << 16) | (@as(u32, ops[1]) << 8) | ops[2], 4);
    for (0..words) |k| try a.int(std.mem.readInt(u32, ops[3 + (4 * k) ..][0..4], .big), 4);
}
fn writeUnwind(a: *Asm) Error!void {
    const s = &a.arm;
    if (s.personality != none and s.extab == none) try handlerData(a);
    const own = s.extab != none;
    const cur = if (own) s.back[0] else a.cur;
    const previous = if (own) s.back[1] else a.previous;
    var ops: [132]u8 = undefined;
    const n = operations(a, &ops);
    if (s.cantunwind and n != 0) return a.fail(".cantunwind with .save, .pad or .setfp", .{});
    const long = n > 3 or own;
    var table: u32 = s.extab;
    if (long and !own) {
        _ = try enterTable(a, ".ARM.extab", 1, 2);
        table = try a.here();
        const words = (n - 2 + 3) / 4;
        try a.int(0x8100_0000 | (@as(u32, @intCast(words)) << 16) | (@as(u32, ops[0]) << 8) | ops[1], 4);
        for (0..words) |k| try a.int(std.mem.readInt(u32, ops[2 + (4 * k) ..][0..4], .big), 4);
        // No descriptors.
        try a.int(0, 4);
    }
    const i = try enterTable(a, ".ARM.exidx", 0x7000_0001, 0x82);
    const x = a.sections.at(i);
    if (x.link_symbol == none) x.link_symbol = s.start;
    try prel31(a, s.start);
    if (!s.cantunwind and !own) {
        // Keeps the function that reads this entry in the program: R_ARM_NONE.
        const y = try a.symbol(if (long) "__aeabi_unwind_cpp_pr1" else "__aeabi_unwind_cpp_pr0");
        try a.fixup(.raw, 4, try a.refer(y), 0, 0);
    }
    if (s.cantunwind) try a.int(1, 4) else if (long) try prel31(a, table) else try a.int(0x8000_0000 | (@as(u32, ops[0]) << 16) | (@as(u32, ops[1]) << 8) | ops[2], 4);
    a.cur = cur;
    a.previous = previous;
    s.start = none;
}

// -------------------------------------------------------------------- tests

const testing = std.testing;
const entry = @import("assembler.sig");
const object = @import("object.sig");

const Room = struct {
    var mem: [2 << 20]u8 align(16) = undefined;
    var file: [256 << 10]u8 = undefined;
};
pub const a32_elf: types.Target = .{ .arch = .arm, .format = .elf };
pub const t32_elf: types.Target = .{ .arch = .thumb, .format = .elf };

fn assembled(source: []const u8, target: types.Target) !types.Output {
    var diag: types.Diag = .{};
    return entry.assemble(source, .{ .target = target }, &Room.mem, &diag) catch |err| {
        std.debug.print("{t}, line {d}: {s}\n{s}\n", .{ target.arch, diag.line, diag.message(), source });
        return err;
    };
}
/// `unit` 4: words of A32. 2: the halves of Thumb, each 32-bit instruction as two.
pub fn expectCode(source: []const u8, target: types.Target, want: []const u32, unit: usize) !void {
    const out = try assembled(source, target);
    const got = out.sections[0].bytes;
    var buf: [256]u8 = undefined;
    for (want, 0..) |w, k| for (0..unit) |j| {
        buf[(k * unit) + j] = @truncate(w >> @intCast(j * 8));
    };
    testing.expectEqualSlices(u8, buf[0 .. want.len * unit], got) catch |err| {
        std.debug.print("{t}: {s}\n", .{ target.arch, source });
        return err;
    };
}
pub fn expectRefused(source: []const u8, target: types.Target) !void {
    var diag: types.Diag = .{};
    if (entry.assemble(source, .{ .target = target }, &Room.mem, &diag)) |_| {
        std.debug.print("not refused: {s}\n", .{source});
        return error.TestUnexpectedResult;
    } else |err| try testing.expect(err != error.NoSpace and diag.message().len > 0);
}
/// One relocation in the first section.
fn expectReloc(source: []const u8, target: types.Target, offset: u64, number: u32, addend: i64) !void {
    const out = try assembled(source, target);
    const list = out.relocsOf(0);
    testing.expectEqual(@as(usize, 1), list.len) catch |err| {
        std.debug.print("{s}\n", .{source});
        return err;
    };
    testing.expectEqual(number, list[0].kind) catch |err| {
        std.debug.print("{s}\n", .{source});
        return err;
    };
    try testing.expectEqual(offset, list[0].offset);
    try testing.expectEqual(addend, list[0].addend);
}

test "constants" {
    try testing.expectEqual(@as(?u32, 0x4ff), turned(0xff00_0000));
    try testing.expectEqual(@as(?u32, 0xfff), turned(0x3fc));
    try testing.expectEqual(@as(?u32, null), turned(0x1fe));
    try testing.expectEqual(@as(?u32, null), turned(0x101));
    try testing.expectEqual(@as(?u32, 0x1ff), pattern(0x00ff_00ff));
    try testing.expectEqual(@as(?u32, 0x2ab), pattern(0xab00_ab00));
    try testing.expectEqual(@as(?u32, 0x3ab), pattern(0xabab_abab));
    try testing.expectEqual(@as(?u32, 0xc7f), pattern(0xff00));
    try testing.expectEqual(@as(?u32, null), pattern(0x1234));
    try testing.expectEqual(@as(?u32, 0x70), floatBits(1));
    try testing.expectEqual(@as(?u32, 0x00), floatBits(2));
    try testing.expectEqual(@as(?u32, 0x80), floatBits(-2));
    try testing.expectEqual(@as(?u32, 0x60), floatBits(0.5));
    try testing.expectEqual(@as(?u32, null), floatBits(0));
}

test "A32 encodings" {
    const all = [_]struct { []const u8, u32 }{
        .{ "push {r4-r7}", 0xe92d_00f0 },
        .{ "push {r4}", 0xe52d_4004 },
        .{ "pop {pc}", 0xe49d_f004 },
        .{ "stmfd sp!,{r4,r5,r6,r7}", 0xe92d_00f0 },
        .{ "ldmfd sp!, {r4, pc}", 0xe8bd_8010 },
        .{ "ldmfd ip,{r2,r3,r4,r5,r6}", 0xe89c_007c },
        .{ "ldmia ip!, {v1,v2,v3,v4,v5,v6,sl,fp}", 0xe8bc_0ff0 },
        .{ "mov r7, #120", 0xe3a0_7078 },
        .{ "mov r7, 190", 0xe3a0_70be },
        .{ "mov r0, #-1", 0xe3e0_0000 },
        .{ "mvn r0, #0", 0xe3e0_0000 },
        .{ "mov r0, #0x1234", 0xe301_0234 },
        .{ "bic r1, r1, #15", 0xe3c1_100f },
        .{ "and r1,r1,#-16", 0xe3c1_100f },
        .{ "add r0, r1, r2, lsl #3", 0xe081_0182 },
        .{ "add r0, r0, r1, lsl r2", 0xe080_0211 },
        .{ "sub sp, sp, #8", 0xe24d_d008 },
        .{ "add r0, r0, #-4", 0xe240_0004 },
        .{ "add lr,pc,#1", 0xe28f_e001 },
        .{ "addseq r0, r1", 0x0090_0001 },
        .{ "rsbs r0, r0, #0", 0xe270_0000 },
        .{ "cmp r0, #0", 0xe350_0000 },
        .{ "cmp r0, #-1", 0xe370_0001 },
        .{ "cmn r0, #1", 0xe370_0001 },
        .{ "tst r1,#0x260", 0xe311_0e26 },
        .{ "teqeq r0,#1", 0x0330_0001 },
        .{ "lsr r0, r1, #32", 0xe1a0_0021 },
        .{ "rrx r0, r1", 0xe1a0_0061 },
        .{ "lsl r0, r1, r2", 0xe1a0_0211 },
        .{ "movw r3, #0x89ab", 0xe308_39ab },
        .{ "movt r3, #0x1234", 0xe341_3234 },
        .{ "ldr r2, [sp, #16]", 0xe59d_2010 },
        .{ "ldr r3,[r0,#-4]", 0xe510_3004 },
        .{ "ldr r4,[r0,#260+8]", 0xe590_410c },
        .{ "ldr ip,[r3,r1,LSL #2]", 0xe793_c101 },
        .{ "ldrb r3, [r0], #1", 0xe4d0_3001 },
        .{ "ldrh r1, [r2, #2]", 0xe1d2_10b2 },
        .{ "ldrsb r0, [r1, r2]", 0xe191_00d2 },
        .{ "ldrd r0, r1, [r2]", 0xe1c2_00d0 },
        .{ "strd r4, [sp, #-8]!", 0xe16d_40f8 },
        .{ "ldrex r0,[r2]", 0xe192_0f9f },
        .{ "strexeq r0,r1,[r2]", 0x0182_0f91 },
        .{ "ldrexd r0, r1, [r2]", 0xe1b2_0f9f },
        .{ "mul r0, r1, r2", 0xe000_0291 },
        .{ "umull r0, r1, r2, r3", 0xe081_0392 },
        .{ "sdiv r0, r1, r2", 0xe710_f211 },
        .{ "clz r0, r1", 0xe16f_0f11 },
        .{ "rev r0, r0", 0xe6bf_0f30 },
        .{ "uxtb r0, r1", 0xe6ef_0071 },
        .{ "bfi r0, r1, #4, #8", 0xe7cb_0211 },
        .{ "ubfx r0, r1, #4, #8", 0xe7e7_0251 },
        .{ "bx lr", 0xe12f_ff1e },
        .{ "blx r3", 0xe12f_ff33 },
        .{ "b .", 0xeaff_fffe },
        .{ "bne .", 0x1aff_fffe },
        .{ "svc 0", 0xef00_0000 },
        .{ "swi 0x0", 0xef00_0000 },
        .{ "nop", 0xe320_f000 },
        .{ "udf #0", 0xe7f0_00f0 },
        .{ "bkpt #1", 0xe120_0071 },
        .{ "dmb ish", 0xf57f_f05b },
        .{ "clrex", 0xf57f_f01f },
        .{ "mrs r0, cpsr", 0xe10f_0000 },
        .{ "msr cpsr_c, #0xd3", 0xe321_f0d3 },
        .{ "cpsid if", 0xf10c_00c0 },
        .{ "mrc p15,0,r0,c13,c0,3", 0xee1d_0f70 },
        .{ "mcr p15,0,r0,c7,c10,5", 0xee07_0fba },
        .{ "ldc p2, cr4, [ip], #48", 0xecbc_420c },
        .{ "ldc2 p1, cr8, [r0], #4", 0xfcb0_8101 },
        .{ "stcl p1, cr10, [ip], #8", 0xecec_a102 },
        .{ "vmov r0, r1, d0", 0xec51_0b10 },
        .{ "vmov d0, r0, r1", 0xec41_0b10 },
        .{ "vmov s1, r2", 0xee00_2a90 },
        .{ "vmov.f64 d0, #1.0", 0xeeb7_0b00 },
        .{ "vmov.f64 d1, d2", 0xeeb0_1b42 },
        .{ "vadd.f64 d0, d1, d2", 0xee31_0b02 },
        .{ "vsub.f32 s0, s1, s2", 0xee30_0ac1 },
        .{ "vldr d0, [sp, #8]", 0xed9d_0b02 },
        .{ "vstr s3, [r1, #-4]", 0xed41_1a01 },
        .{ "vpush {d8-d15}", 0xed2d_8b10 },
        .{ "vldmia ip!, {d8-d15}", 0xecbc_8b10 },
        .{ "vldmia r0, {d0-d15}", 0xec90_0b20 },
        .{ "vldmia r0, {d16-d31}", 0xecd0_0b20 },
        .{ "vcvt.s32.f64 s0, d0", 0xeebd_0bc0 },
        .{ "vcvt.f64.s32 d0, s0", 0xeeb8_0bc0 },
        .{ "vcmp.f64 d0, d1", 0xeeb4_0b41 },
        .{ "vmrs APSR_nzcv, fpscr", 0xeef1_fa10 },
        .{ "fmrx r3, fpscr", 0xeef1_3a10 },
        .{ "fmxr fpscr, r3", 0xeee1_3a10 },
        .{ ".inst 0xe7f001f0", 0xe7f0_01f0 },
        .{ "it eq; moveq r0, #1", 0x03a0_0001 },
    };
    for (all) |x| try expectCode(x[0], a32_elf, &.{x[1]}, 4);
}

test "Thumb encodings" {
    const one = [_]struct { []const u8, u32 }{
        .{ "push {r4, lr}", 0xb510 },
        .{ "pop {r4, pc}", 0xbd10 },
        .{ "sub sp, #16", 0xb084 },
        .{ "add sp, sp, #16", 0xb004 },
        .{ "movs r0, #1", 0x2001 },
        .{ "adds r0, r0, #1", 0x1c40 },
        .{ "adds r0, #32", 0x3020 },
        .{ "subs r0, #0x30", 0x3830 },
        .{ "subs r0, r0, #1", 0x1e40 },
        .{ "adds r0, r1, r2", 0x1888 },
        .{ "add r0, r1", 0x4408 },
        .{ "add r0, sp, r0", 0x4468 },
        .{ "add r0,r0,pc", 0x4478 },
        .{ "mov r0, r1", 0x4608 },
        .{ "mov r8, r1", 0x4688 },
        .{ "mov sp, r0", 0x4685 },
        .{ "cmp r0, #0", 0x2800 },
        .{ "cmp r8, r1", 0x4588 },
        .{ "tst r0, r1", 0x4208 },
        .{ "lsls r0, r1, #2", 0x0088 },
        .{ "rsbs r0, r1, #0", 0x4248 },
        .{ "muls r0, r1, r0", 0x4348 },
        .{ "ands r0, r1", 0x4008 },
        .{ "mvns r0, r1", 0x43c8 },
        .{ "ldr r0, [r1, #4]", 0x6848 },
        .{ "str r0, [sp, #8]", 0x9002 },
        .{ "ldrb r0, [r1, r2]", 0x5c88 },
        .{ "ldrh r0, [r1, #2]", 0x8848 },
        .{ "ldrsb r0, [r1, r2]", 0x5688 },
        .{ "ldm r0, {r0-r7}", 0xc8ff },
        .{ "ldm r0!, {r1-r4}", 0xc81e },
        .{ "stmia r0!, {r1, r2}", 0xc006 },
        .{ "uxtb r0, r1", 0xb2c8 },
        .{ "rev r0, r1", 0xba08 },
        .{ "bx lr", 0x4770 },
        .{ "blx r3", 0x4798 },
        .{ "b .", 0xe7fe },
        .{ "beq .", 0xd0fe },
        .{ "svc 0", 0xdf00 },
        .{ "bkpt 0", 0xbe00 },
        .{ "udf #255", 0xdeff },
        .{ "nop", 0xbf00 },
        .{ "cpsid i", 0xb672 },
    };
    for (one) |x| try expectCode(x[0], t32_elf, &.{x[1]}, 2);
    const two = [_]struct { []const u8, u32, u32 }{
        .{ "push {r4-r11, lr}", 0xe92d, 0x4ff0 },
        .{ "pop {r4-r11, pc}", 0xe8bd, 0x8ff0 },
        .{ "ldm lr, {r0-r12}", 0xe89e, 0x1fff },
        .{ "mov r0, #1", 0xf04f, 0x0001 },
        .{ "mov r0, #0x00ff00ff", 0xf04f, 0x10ff },
        .{ "mov r0, #0xff00", 0xf44f, 0x407f },
        .{ "movw r3, #0x89ab", 0xf648, 0x13ab },
        .{ "movt r3, #0x89ab", 0xf6c8, 0x13ab },
        .{ "and ip, r0, #-16", 0xf020, 0x0c0f },
        .{ "addw r0, r1, #4095", 0xf601, 0x70ff },
        .{ "add.w r0, r1, r2", 0xeb01, 0x0002 },
        .{ "add r0, r1, r2, lsl #2", 0xeb01, 0x0082 },
        .{ "lsls.w r0, r1, r2", 0xfa11, 0xf002 },
        .{ "ldr r0, [r8]", 0xf8d8, 0x0000 },
        .{ "ldr sp, [lr, #52]", 0xf8de, 0xd034 },
        .{ "ldr r0, [r1, #-4]", 0xf851, 0x0c04 },
        .{ "str r0, [r1], #4", 0xf841, 0x0b04 },
        .{ "ldr.w r0, [r1, r2, lsl #2]", 0xf851, 0x0022 },
        .{ "ldrd r0, r1, [r2]", 0xe9d2, 0x0100 },
        .{ "ldrex r0, [r1]", 0xe851, 0x0f00 },
        .{ "strex r2, r0, [r1]", 0xe841, 0x0200 },
        .{ "clz r0, r1", 0xfab1, 0xf081 },
        .{ "udiv r0, r1, r2", 0xfbb1, 0xf0f2 },
        .{ "mul r0, r1, r2", 0xfb01, 0xf002 },
        .{ "mls r0, r1, r2, r3", 0xfb01, 0x3012 },
        .{ "umull r0, r1, r2, r3", 0xfba2, 0x0103 },
        .{ "ubfx r0, r1, #4, #8", 0xf3c1, 0x1007 },
        .{ "tbb [pc, r0]", 0xe8df, 0xf000 },
        .{ "b.w .", 0xf7ff, 0xbffe },
        .{ "dmb ish", 0xf3bf, 0x8f5b },
        .{ "mrs r0, primask", 0xf3ef, 0x8010 },
        .{ "msr primask, r0", 0xf380, 0x8810 },
        .{ "mrc p15,0,r0,c13,c0,3", 0xee1d, 0x0f70 },
        .{ "vadd.f64 d0, d1, d2", 0xee31, 0x0b02 },
        .{ "it eq; moveq r0, #1", 0xbf08, 0x2001 },
        // Without its it.
        .{ "moveq r0, #1", 0xbf08, 0x2001 },
        .{ "bxne lr", 0xbf18, 0x4770 },
        .{ "cbz r0, 1f; nop; 1:", 0xb100, 0xbf00 },
        .{ ".inst.w 0xf3bf8f5b", 0xf3bf, 0x8f5b },
    };
    for (two) |x| try expectCode(x[0], t32_elf, &.{ x[1], x[2] }, 2);
    try expectCode("ite ne; movne r0, #1; moveq r0, #0", t32_elf, &.{ 0xbf14, 0x2001, 0x2000 }, 2);
    try expectCode("subs r0,r3,r0; strexeq r0,r1,[r2]; teqeq r0,#1", t32_elf, &.{ 0x1a18, 0xbf08, 0xe842, 0x1000, 0xbf08, 0xf090, 0x0f01 }, 2);
}

test "labels" {
    try expectCode("adr r0, 1f; nop; 1:", a32_elf, &.{ 0xe28f_0000, 0xe320_f000 }, 4);
    try expectCode("1: nop; adr r0, 1b", a32_elf, &.{ 0xe320_f000, 0xe24f_000c }, 4);
    try expectCode("ldr r0, 1f; add r0, r0, pc; 2: bx r0; .align 2; 1: .word . - 2b", a32_elf, &.{ 0xe59f_0004, 0xe080_000f, 0xe12f_ff10, 4 }, 4);
    try expectCode("ldr ip, =0xffff0fc0; bx ip", a32_elf, &.{ 0xe59f_c000, 0xe12f_ff1c, 0xffff_0fc0 }, 4);
    try expectCode("ldr r0, =255", a32_elf, &.{0xe3a0_00ff}, 4);
    try expectCode("1: beq 1b; bl 1b", a32_elf, &.{ 0x0aff_fffe, 0xebff_fffd }, 4);
    try expectCode("adr r0, 1f; nop; 1:", t32_elf, &.{ 0xa000, 0xbf00 }, 2);
    try expectCode("ldr r0, =0x12345678", t32_elf, &.{ 0x4800, 0, 0x5678, 0x1234 }, 2);
    // Too far for the short form, which has -256 to 254.
    const out = try assembled("beq 1f; .space 258; 1:", t32_elf);
    try testing.expectEqualSlices(u8, "\x00\xf0\x81\x80", out.sections[0].bytes[0..4]);
    try testing.expectEqual(@as(usize, 262), out.sections[0].bytes.len);
    // Padding in code.
    try expectCode("bx lr; .p2align 2; bx lr", t32_elf, &.{ 0x4770, 0x46c0, 0x4770 }, 2);
    try expectCode("nop; .p2align 3; bx lr", a32_elf, &.{ 0xe320_f000, 0xe1a0_0000, 0xe12f_ff1e }, 4);
}

test "relocations" {
    const all = [_]struct { []const u8, u64, u32, i64 }{
        .{ "bl f", 0, 28, -8 },
        .{ "b f", 0, 29, -8 },
        .{ "bleq f", 0, 29, -8 },
        .{ "bl f(PLT)", 0, 28, -8 },
        .{ "movw r0, #:lower16:x", 0, 43, 0 },
        .{ "movt r0, #:upper16:x+4", 0, 44, 4 },
        .{ "nop; 1: movw r0, #:lower16:(x - (1b + 8))", 4, 45, -8 },
        .{ ".word x", 0, 2, 0 },
        .{ "nop; .word x - .", 4, 3, 0 },
        .{ "2: nop; .word x - 2b", 4, 3, 4 },
        .{ ".word x(GOT)", 0, 26, 0 },
        .{ ".word x(gottpoff)", 0, 107, 0 },
        .{ ".word x(tpoff)", 0, 108, 0 },
        .{ ".word x(tlsgd)", 0, 104, 0 },
        .{ ".L_GOT: .word _GLOBAL_OFFSET_TABLE_ - .L_GOT", 0, 25, 0 },
    };
    for (all) |x| try expectReloc(x[0], a32_elf, x[1], x[2], x[3]);
    const thumb = [_]struct { []const u8, u64, u32, i64 }{
        .{ "bl f", 0, 10, -4 },
        .{ "b f", 0, 30, -4 },
        .{ "beq f", 0, 51, -4 },
        .{ "movw r0, #:lower16:x", 0, 47, 0 },
        .{ "movt r0, #:upper16:x", 0, 48, 0 },
    };
    for (thumb) |x| try expectReloc(x[0], t32_elf, x[1], x[2], x[3]);
    // The linker makes these to blx, and sets the lowest bit of the address.
    try expectReloc("bl f; .thumb; .type f, %function; f: bx lr", a32_elf, 0, 28, -8);
    try expectReloc(".word f; .thumb; .thumb_func; f: bx lr", a32_elf, 0, 2, 0);
    // Known here.
    try testing.expectEqual(@as(usize, 0), (try assembled(".type f, %function; f: bl f; b 1f; 1:", t32_elf)).relocs.len);
}

test "addends in the bytes" {
    const all = [_]struct { u32, []const u8, i64, []const u8 }{
        .{ 28, "\x00\x00\x00\xeb", -8, "\xfe\xff\xff\xeb" },
        .{ 10, "\x00\xf0\x00\xf8", -4, "\xff\xf7\xfe\xff" },
        .{ 30, "\x00\xf0\x00\xb8", -4, "\xff\xf7\xfe\xbf" },
        .{ 51, "\x00\xf0\x00\x80", -4, "\x3f\xf4\xfe\xaf" },
        .{ 102, "\x00\xe0", -4, "\xfe\xe7" },
        .{ 43, "\x00\x00\x00\xe3", 0x1234, "\x34\x02\x01\xe3" },
        .{ 47, "\x40\xf2\x00\x03", 0x89ab, "" },
        .{ 47, "\x40\xf2\x00\x03", 0x09ab, "\x40\xf6\xab\x13" },
        .{ 42, "\x00\x00\x00\x80", -4, "\xfc\xff\xff\xff" },
        .{ 2, "\x00\x00\x00\x00", 4, "\x04\x00\x00\x00" },
        .{ 28, "\x00\x00\x00\xeb", 2, "" },
        .{ 0, "\x00\x00\x00\x00", 4, "" },
    };
    for (all) |x| {
        var b: [4]u8 = undefined;
        @memcpy(b[0..x[1].len], x[1]);
        if (x[3].len == 0) {
            try testing.expectError(error.Unsupported, putAddend(x[0], b[0..x[1].len], x[2], .little));
            continue;
        }
        try putAddend(x[0], b[0..x[1].len], x[2], .little);
        try testing.expectEqualSlices(u8, x[3], b[0..x[3].len]);
    }
    const out = try assembled("nop; bl f", t32_elf);
    const file = try object.write(&out, t32_elf, &Room.file);
    try testing.expect(std.mem.startsWith(u8, file, "\x7fELF\x01\x01\x01"));
    try testing.expect(std.mem.indexOf(u8, file, "\x00\xbf\xff\xf7\xfe\xff") != null);
}

test "the most significant byte first" {
    var a32 = a32_elf;
    a32.big = true;
    var t32 = t32_elf;
    t32.big = true;
    // Instructions turn with the data: a linker turns them back.
    const all = [_]struct { []const u8, []const u8, types.Target }{
        .{ "bx lr; b 1f; .word 0x01020304; 1: .hword 0x0506", "\xe1\x2f\xff\x1e\xea\x00\x00\x00\x01\x02\x03\x04\x05\x06", a32 },
        .{ "bx lr; b.w 1f; .hword 0x0102; 1:", "\x47\x70\xf0\x00\xb8\x01\x01\x02", t32 },
        .{ "bl f", "\xeb\x00\x00\x00", a32 },
    };
    for (all) |x| try testing.expectEqualSlices(u8, x[1], (try assembled(x[0], x[2])).sections[0].bytes);
    const out = try assembled("nop; bl f", t32);
    const file = try object.write(&out, t32, &Room.file);
    try testing.expect(std.mem.startsWith(u8, file, "\x7fELF\x01\x02\x01"));
    try testing.expect(std.mem.indexOf(u8, file, "\xbf\x00\xf7\xff\xff\xfe") != null);
}

test "kinds of bytes" {
    const out = try assembled(".arm; nop; .word 1; .thumb; nop; .data; .word 2", a32_elf);
    var n: u32 = 0;
    for (out.symbols) |*s| {
        const want = [_][]const u8{ "$a", "$d", "$t" };
        if (s.name[0] != '$') continue;
        try testing.expect(n < 3);
        try testing.expectEqualStrings(want[n], s.name);
        try testing.expectEqual(@as(u64, n * 4), s.value);
        n += 1;
    }
    try testing.expectEqual(@as(u32, 3), n);
}

test "unwind tables" {
    const x = try assembled(".fnstart; push {r4, lr}; .save {r4, lr}; pop {r4, pc}; .fnend", a32_elf);
    try testing.expectEqual(@as(usize, 8), x.sections[0].bytes.len);
    const table = for (x.sections, 0..) |*s, k| {
        if (eql(u8, s.name, ".ARM.exidx")) break k;
    } else return error.TestUnexpectedResult;
    const s = &x.sections[table];
    // pop {r4, r14}; finish; finish
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x00\xb0\xb0\xa8\x80", s.bytes);
    try testing.expectEqual(@as(u32, 0x7000_0001), s.kind);
    try testing.expectEqual(@as(?u32, 0), s.link);
    const list = x.relocsOf(@intCast(table));
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqual(@as(u32, 42), list[0].kind);
    try testing.expectEqual(@as(u32, 0), list[1].kind);
    try testing.expect(x.find("__aeabi_unwind_cpp_pr0") != null);

    const y = try assembled(".fnstart; bx lr; .cantunwind; .fnend", a32_elf);
    for (y.sections) |*z| if (eql(u8, z.name, ".ARM.exidx")) try testing.expectEqualSlices(u8, "\x00\x00\x00\x00\x01\x00\x00\x00", z.bytes);

    // More than three operations: a table of its own.
    const z = try assembled(".fnstart; .save {r0, r4, r6}; .pad #8; .setfp r11, sp, #4; .fnend", a32_elf);
    const extab = for (z.sections) |*q| {
        if (eql(u8, q.name, ".ARM.extab")) break q;
    } else return error.TestUnexpectedResult;
    // sp = r11 (9b), sp -= 4 (40), sp += 8 (01), pop {r0} (b1 01), pop {r4, r6} (80 05).
    // The table begins with 81 and the number of words after the first.
    try testing.expectEqualSlices(u8, "\x40\x9b\x02\x81" ++ "\x80\x01\xb1\x01" ++ "\xb0\xb0\xb0\x05" ++ "\x00\x00\x00\x00", extab.bytes);
}

test "unwind table with a personality function" {
    const source =
        \\f:
        \\  .fnstart
        \\  .save {r4, r11, lr}
        \\  .pad #4
        \\  bx lr
        \\  .personality __gxx_personality_v0
        \\  .handlerdata
        \\  .byte 255
        \\  .p2align 2
        \\  .long _ZTIi(TARGET2)
        \\  .fnend
        \\  bx lr
    ;
    const x = try assembled(source, a32_elf);
    // Behind the table the code goes on where it was.
    try testing.expectEqual(@as(usize, 8), x.sections[0].bytes.len);
    var found: u32 = 0;
    for (x.sections, 0..) |*s, k| {
        const list = x.relocsOf(@intCast(k));
        if (eql(u8, s.name, ".ARM.extab")) {
            found |= 1;
            // sp += 4 (00), pop {r4, r11, r14} (84 81), and no more words; then the data.
            try testing.expectEqualSlices(u8, "\x00\x00\x00\x00" ++ "\x81\x84\x00\x00" ++ "\xff\x00\x00\x00" ++ "\x00\x00\x00\x00", s.bytes);
            try testing.expectEqual(@as(usize, 2), list.len);
            try testing.expectEqual(@as(u32, 42), list[0].kind);
            try testing.expectEqual(@as(u32, 41), list[1].kind);
        }
        if (eql(u8, s.name, ".ARM.exidx")) {
            found |= 2;
            // Both words are addresses: the function and its entry.
            try testing.expectEqual(@as(usize, 2), list.len);
            for (list) |r| try testing.expectEqual(@as(u32, 42), r.kind);
        }
    }
    try testing.expectEqual(@as(u32, 3), found);
    try testing.expect(x.find("__aeabi_unwind_cpp_pr0") == null);
}

test "directives and what musl and libunwind write" {
    const source =
        \\.syntax unified
        \\.arch armv7-a
        \\.fpu vfpv3-d16
        \\.arch_extension idiv
        \\.object_arch armv4t
        \\.eabi_attribute 6,2
        \\.text
        \\.global setjmp
        \\.type setjmp,%function
        \\setjmp:
        \\  mov ip,r0
        \\  stmia ip!,{v1,v2,v3,v4,v5,v6,sl,fp}
        \\  mov r2,sp
        \\  stmia ip!,{r2,lr}
        \\  mov r0,#0
        \\  adr r1,1f
        \\  ldr r2,1f
        \\  ldr r1,[r1,r2]
        \\2: tst r1,#0x40
        \\  beq 3f       @ no floats
        \\  .fpu vfp
        \\  vstmia ip!, {d8-d15} // with floats
        \\  .fpu softvfp
        \\  .eabi_attribute 10, 0
        \\3: bx lr
        \\.hidden __hwcap
        \\.align 2
        \\1: .word __hwcap-1b
        \\.global _start
        \\.type _start,#function
        \\_start: .fnstart
        \\  mov fp, #0
        \\  pop { a2 }
        \\  push { a1 }
        \\  ldr sl, .L_GOT
        \\  adr a4, .L_GOT
        \\  ldr a1, .L_GOT+4
        \\  ldr a1, =main
        \\  bl __libc_start_main(PLT)
        \\  .cantunwind
        \\  .fnend
        \\.L_GOT: .word _GLOBAL_OFFSET_TABLE_ - .L_GOT
        \\  .word main(GOT)
        \\  .pool
        \\value .req r5
        \\  mov value, #1
        \\  .unreq value
        \\.size _start, . - _start
        \\.data
        \\.align 2
        \\.word setjmp
        \\.section .note.GNU-stack,"",%progbits
    ;
    for ([_]types.Target{ a32_elf, t32_elf }) |t| {
        const out = try assembled(source, t);
        try testing.expectEqual(t.arch == .thumb, out.find("setjmp").?.thumb);
        _ = try object.write(&out, t, &Room.file);
    }
}

test "processors with the short Thumb instructions" {
    const v6m: types.Target = .{ .arch = .thumb, .format = .elf, .thumb = .v6 };
    const v8m: types.Target = .{ .arch = .thumb, .format = .elf, .thumb = .v8m_base };
    for ([_]types.Target{ v6m, v8m }) |t| {
        // mrs, cpsid, msr and dmb are the long ones that all have.
        try expectCode("mrs r3, primask\ncpsid i\nmsr primask, r3\ndmb", t, &.{ 0xf3ef, 0x8310, 0xb672, 0xf383, 0x8810, 0xf3bf, 0x8f5f }, 2);
        try expectCode("add lr, lr, r1\nmovs r0, #255\nsub sp, #4\nmov r8, r0\nadds r1, r2, r3", t, &.{ 0x448e, 0x20ff, 0xb081, 0x4680, 0x18d1 }, 2);
        for ([_][]const u8{ "add r0, r1, #300", "mov r0, #1", "it eq\nmoveq r0, r1", "ldr r8, [r0]", "ldrd r0, r1, [r2]", "tbb [pc, r0]", "umull r0, r1, r2, r3", "ldrexd r0, r1, [r2]" }) |x| try expectRefused(x, t);
    }
    try expectCode("udiv r0, r1, r2\nsdiv r3, r4, r5\nmovw r0, #1\nmovt r0, #2\nldrexb r1, [r2]\nstrex r0, r1, [r2]", v8m, &.{ 0xfbb1, 0xf0f2, 0xfb94, 0xf3f5, 0xf240, 0x0001, 0xf2c0, 0x0002, 0xe8d2, 0x1f4f, 0xe842, 0x1000 }, 2);
    for ([_][]const u8{ "udiv r0, r1, r2", "movw r0, #1", "ldrex r1, [r2]" }) |x| try expectRefused(x, v6m);
}

test "build attributes" {
    const out = try assembled(
        \\.syntax unified
        \\.cpu cortex-m4
        \\.fpu fpv4-sp-d16
        \\.eabi_attribute Tag_ABI_VFP_args, 1
        \\  bx lr
    , t32_elf);
    const s = out.sections[out.sections.len - 1];
    try testing.expectEqualStrings(".ARM.attributes", s.name);
    try testing.expectEqual(@as(u32, 0x7000_0003), s.kind);
    // The length, 6 bytes for the vendor, then 5+11+12 for the file.
    try testing.expectEqualSlices(u8, "A" ++ "\x26\x00\x00\x00" ++ "aeabi\x00" ++ "\x01\x1c\x00\x00\x00" ++
        "\x05" ++ "cortex-m4\x00" ++ "\x06\x0d\x07\x4d\x09\x02\x0a\x06\x1b\x01\x1c\x01", s.bytes);
    // Without any of the directives there is no such section.
    for ((try assembled("nop", a32_elf)).sections) |x| try testing.expect(x.kind != attributes.kind);
}

test "inline assembly" {
    var diag: types.Diag = .{};
    const operands = [_]entry.inline_asm.Operand{
        .{ .name = "n", .value = .{ .imm = 119 } },
        .{ .name = "r", .value = .{ .reg = "r3" } },
        .{ .name = "m", .value = .{ .mem = .{ .base = "r1", .disp = 8 } } },
        .{ .name = "f", .value = .{ .reg = "d2" }, .size = 4 },
    };
    const out = try entry.inline_asm.assembleInline("mov r7, %[n]\nldr %[r], %[m]\nvmov %[f], %[r]\nsvc #0", &operands, .{ .target = a32_elf, .style = .sig }, &Room.mem, &diag);
    try testing.expectEqualSlices(u8, "\x77\x70\xa0\xe3" ++ "\x08\x30\x91\xe5" ++ "\x10\x3a\x02\xee" ++ "\x00\x00\x00\xef", out.sections[0].bytes);
    try testing.expectEqual(@as(usize, 0), out.symbols.len);
}

test "what must be refused" {
    for ([_][]const u8{
        "mov r0, #0x12345", "add r0, r1, #0x101", "ldrd r1, r2, [r0]", "ldr r0, [r1, #4096]", "vaddeq.i32 d0, d1, d2",
        "frob r0",          "mov r16, #1",        "bl",                "push {r4",            "tbb [pc, r0]",
        "it",               ".save {r4}",         ".fnstart",          ".syntax divided",     "adr r0, x",
        "ldrh pc, [r0]",    "ldr r0, [r1, r2",    "movw r0, #65536",   "movw r0, #x",         "adds.n r0, r1, r2",
    }) |x| try expectRefused(x, a32_elf);
    for ([_][]const u8{
        "ite eq; moveq r0, #1; moveq r0, #0", "ldmib r0, {r1, r2}",  "add r0, r1, r2, lsl r3", "ldr r0, [r1, -r2]", "cbz r8, .",
        "cbz r0, .",                          "rsc r0, r1, r2",      "swp r0, r1, [r2]",       ".arch armv6-m; clz r0, r1",
    }) |x| try expectRefused(x, t32_elf);
}
