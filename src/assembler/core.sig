//! The part of the assembler that knows no processor: statements, macros, expressions, symbols,
//! sections, layout and relocations. directives.sig has the directives; x86.sig, arm64.sig,
//! arm.sig, riscv.sig, loongarch.sig, mips.sig, powerpc.sig, s390x.sig,
//! avr.sig, m68k.sig, bpf.sig and wasm.sig the instructions.
//!
//! A section is a chain of fragments. Most hold bytes; the others have a size that is only known
//! once the addresses are (alignment, `.org`, jumps with a short and a long form, LEB128). What an
//! instruction or directive wants from a symbol is a fixup: after the layout each fixup either
//! changes bytes or becomes a relocation.

const std = @import("std");
const types = @import("types.sig");
const directives = @import("directives.sig");
const x86 = @import("x86.sig");
const arm64 = @import("arm64.sig");
const arm = @import("arm.sig");
const riscv = @import("riscv.sig");
const s390x = @import("s390x.sig");
const avr = @import("avr.sig");
const bpf = @import("bpf.sig");
const m68k = @import("m68k.sig");
const wasm = @import("wasm.sig");
const mips = @import("mips.sig");
const loongarch = @import("loongarch.sig");
const powerpc = @import("powerpc.sig");
const sparc64 = @import("sparc64.sig");
const cfi = @import("cfi.sig");
const lines = @import("lines.sig");
const codeview = @import("codeview.sig");

pub const none = types.none;
pub const Error = types.Error;
const Arena = types.Arena;
const Pool = types.Pool;
const eql = std.mem.eql;

/// What follows `@` in a name, or stands between colons before one.
pub const Mod = enum(u8) {
    none,
    // x86 (ELF)
    plt,
    got,
    gotpcrel,
    gotpcrel_norelax,
    gottpoff,
    tpoff,
    ntpoff,
    dtpoff,
    dtpmod,
    tlsgd,
    tlsld,
    tlsldm,
    gotoff,
    gotntpoff,
    indntpoff,
    tlsdesc,
    tlscall,
    size,
    pltoff,
    gotplt,
    /// `_GLOBAL_OFFSET_TABLE_` itself.
    gotpc,
    // COFF
    secrel32,
    imgrel,
    // Mach-O
    tlvp,
    page,
    pageoff,
    gotpage,
    gotpageoff,
    tlvppage,
    tlvppageoff,
    // ARM64 (ELF), also COFF secrel
    lo12,
    abs_g0,
    abs_g0_nc,
    abs_g0_s,
    abs_g1,
    abs_g1_nc,
    abs_g1_s,
    abs_g2,
    abs_g2_nc,
    abs_g2_s,
    abs_g3,
    prel_g0,
    prel_g0_nc,
    prel_g1,
    prel_g1_nc,
    prel_g2,
    prel_g2_nc,
    prel_g3,
    pg_hi21,
    pg_hi21_nc,
    got_page, // :got:
    got_lo12,
    gotpage_lo15,
    dtprel_g2,
    dtprel_g1,
    dtprel_g1_nc,
    dtprel_g0,
    dtprel_g0_nc,
    dtprel_hi12,
    dtprel_lo12,
    dtprel_lo12_nc,
    tprel_g2,
    tprel_g1,
    tprel_g1_nc,
    tprel_g0,
    tprel_g0_nc,
    tprel_hi12,
    tprel_lo12,
    tprel_lo12_nc,
    gottprel,
    gottprel_lo12,
    gottprel_g1,
    gottprel_g0_nc,
    tlsdesc_page, // :tlsdesc:
    tlsdesc_lo12,
    tlsgd_page, // :tlsgd:
    tlsgd_lo12,
    tlsldm_page, // :tlsldm:
    tlsldm_lo12,
    secrel_lo12,
    secrel_hi12,
    // RISC-V
    hi,
    lo,
    pcrel_hi,
    pcrel_lo,
    got_pcrel_hi,
    tprel_hi,
    tprel_lo,
    tprel_add,
    tls_ie_pcrel_hi,
    tls_gd_pcrel_hi,
    // s390x
    gotent,
    // MIPS, with `hi`, `lo` and others from above
    higher,
    highest,
    call16,
    got_disp,
    got_page16,
    got_ofst,
    got_hi,
    got_lo,
    call_hi,
    call_lo,
    gp_rel,
    /// %hi(%neg(%gp_rel(x)))
    gp_neg_hi,
    gp_neg_lo,
    dtprel_hi,
    dtprel_lo,
    // LoongArch
    la_pc_hi,
    la_pc_lo,
    la_got_hi,
    la_got_lo,
    /// The upper half of an address: 20 bits, 12 bits.
    la_pc64_lo,
    la_pc64_hi,
    la_got64_lo,
    la_got64_hi,
    la_ie_hi,
    la_ie_lo,
    la_le_hi,
    la_le_lo,
    la_gd_hi,
    la_ld_hi,
    la_abs_hi,
    la_abs_lo,
    // 32-bit ARM
    got_prel,
    tlsldo,
    target1,
    target2,
    prel31,
    sbrel,
    lower16, // :lower16:
    upper16,
    // PowerPC, `powerpc.operators`
    p_l,
    p_h,
    p_ha,
    p_high,
    p_higha,
    p_higher,
    p_highera,
    p_highest,
    p_highesta,
    p_toc,
    p_toc_l,
    p_toc_h,
    p_toc_ha,
    p_got,
    p_got_l,
    p_got_h,
    p_got_ha,
    p_tprel,
    p_tprel_l,
    p_tprel_h,
    p_tprel_ha,
    p_tprel_higher,
    p_tprel_highera,
    p_tprel_highest,
    p_tprel_highesta,
    p_dtprel,
    p_dtprel_l,
    p_dtprel_h,
    p_dtprel_ha,
    p_got_tprel,
    p_got_tprel_l,
    p_got_tprel_h,
    p_got_tprel_ha,
    p_got_tlsgd,
    p_got_tlsgd_l,
    p_got_tlsgd_h,
    p_got_tlsgd_ha,
    p_got_tlsld,
    p_got_tlsld_l,
    p_got_tlsld_h,
    p_got_tlsld_ha,
    p_tls,
    p_tlsgd,
    p_tlsld,
    p_local,
    p_notoc,
    p_pcrel,
    p_got_pcrel,
    p_dtpmod,
    p_tocbase,
    // AVR, `avr.operators`; n: of the negative
    b_lo8,
    b_hi8,
    b_hh8,
    b_hhi8,
    b_lo8n,
    b_hi8n,
    b_hh8n,
    b_hhi8n,
    b_pm_lo8,
    b_pm_hi8,
    b_pm_hh8,
    b_pm_lo8n,
    b_pm_hi8n,
    b_pm_hh8n,
    b_gs_lo8,
    b_gs_hi8,
    b_pm,
    b_gs,
    // WebAssembly: from the bases of position-independent code, and a function by its number
    w_tlsrel,
    w_mbrel,
    w_tbrel,
    w_funcindex,
};

const mod_names = [_]struct { []const u8, Mod }{
    .{ "PLT", .plt },                 .{ "GOT", .got },
    .{ "GOTPCREL", .gotpcrel },       .{ "GOTPCREL_NORELAX", .gotpcrel_norelax },
    .{ "GOTTPOFF", .gottpoff },       .{ "TPOFF", .tpoff },
    .{ "NTPOFF", .ntpoff },           .{ "DTPOFF", .dtpoff },
    .{ "DTPMOD", .dtpmod },           .{ "TLSGD", .tlsgd },
    .{ "TLSLD", .tlsld },             .{ "TLSLDM", .tlsldm },
    .{ "GOTOFF", .gotoff },           .{ "GOTNTPOFF", .gotntpoff },
    .{ "INDNTPOFF", .indntpoff },     .{ "TLSDESC", .tlsdesc },
    .{ "TLSCALL", .tlscall },         .{ "SIZE", .size },
    .{ "PLTOFF", .pltoff },           .{ "GOTPLT", .gotplt },
    .{ "SECREL32", .secrel32 },       .{ "IMGREL", .imgrel },
    .{ "TLVP", .tlvp },               .{ "PAGE", .page },
    .{ "PAGEOFF", .pageoff },         .{ "GOTPAGE", .gotpage },
    .{ "GOTPAGEOFF", .gotpageoff },   .{ "TLVPPAGE", .tlvppage },
    .{ "TLVPPAGEOFF", .tlvppageoff }, .{ "GOTENT", .gotent },
    .{ "TLSREL", .w_tlsrel },         .{ "MBREL", .w_mbrel },
    .{ "TBREL", .w_tbrel },           .{ "FUNCINDEX", .w_funcindex },
};

pub const Op = enum(u8) {
    con,
    sym,
    /// `a` with the operator `mod` around it.
    wrap,
    neg,
    not,
    lnot,
    add,
    sub,
    mul,
    div,
    rem,
    shl,
    shr,
    @"and",
    @"or",
    xor,
    orn,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    land,
    lor,
};
pub const Node = struct { op: Op, mod: Mod = .none, a: u32 = none, b: u32 = none, val: i64 = 0 };

pub const Value = struct {
    off: i64 = 0,
    plus: u32 = none,
    minus: u32 = none,
    mod: Mod = .none,

    pub fn isConst(v: Value) bool {
        return v.plus == none and v.minus == none and v.mod == .none;
    }
};

pub const Fix = enum(u8) {
    d8,
    d16,
    d32,
    d64,
    // the same, relative to the place
    p8,
    p16,
    p32,
    p64,
    secrel32,
    secidx,
    imgrel32,
    symidx,
    /// `.reloc`: aux32 is the number.
    raw,
    // x86
    x_abs8,
    x_abs16,
    x_abs32,
    x_abs32s,
    x_abs64,
    x_rip32,
    x_rip32_relax,
    x_rip32_rex_relax,
    x_call32,
    x_jmp32,
    x_rel8,
    x_rel16,
    x_tlscall,
    // ARM64; aux: log2 of the access size for a_ldst
    a_adrp,
    a_adr,
    a_add,
    a_ldst,
    a_ldst_pair,
    a_movw,
    a_b26,
    a_bl26,
    a_b19,
    a_b14,
    a_b9,
    a_ldr19,
    a_tlsdesc_call,
    // RISC-V
    r_branch,
    r_jal,
    r_call,
    r_hi20,
    r_lo12i,
    r_lo12s,
    r_pcrel_hi20,
    r_tprel_add,
    r_short_branch,
    r_short_jump,
    // s390x: distances in halves, displacements, numbers
    z_pc16dbl,
    z_pc32dbl,
    z_disp12,
    z_disp20,
    z_imm16,
    z_imm32,
    // MIPS; aux of m_16: the number has no sign
    m_pc16,
    m_pc19,
    m_pc21,
    m_pc26,
    m_26,
    m_16,
    // LoongArch
    l_b16,
    l_b21,
    l_b26,
    l_call36,
    l_hi20,
    l_lo12,
    // ARM; aux of the jumps: 1 for bl, 2 for blx
    m_b24,
    m_ldr12,
    m_ldr8,
    m_vldr,
    m_adr,
    m_movw,
    m_movt,
    m_movw_rel,
    m_movt_rel,
    m_prel31,
    // Thumb
    t_b24,
    t_b20,
    t_b11,
    t_b8,
    t_cbz,
    // the loops of ARMv8.1-M; aux 1: back
    t_loop,
    t_ldr12,
    t_ldr8,
    t_ldrd8,
    t_adr12,
    t_adr8,
    t_movw,
    t_movt,
    t_movw_rel,
    t_movt_rel,
    // PowerPC: jumps, half an instruction, one that is a multiple of 4, one relative to its place,
    // and what the instruction is for
    p_b24,
    p_b14,
    p_d16,
    p_ds16,
    p_r16,
    // the 34 bits of an instruction with a prefix, relative to it
    p_r34,
    p_mark,
    // SPARC; aux: the relocation, which says what field it is
    v_abs,
    v_pc,
    // AVR: short jumps, an address in the second word, one of an instruction, distances, places
    // of `in` and `sbi`, a byte
    b_7,
    b_13,
    b_16,
    b_call,
    b_6,
    b_adiw,
    b_port5,
    b_port6,
    b_ldi,
    // BPF: the whole instruction; distances from the next one, in places, and an address
    f_jump,
    f_jal,
    f_call,
    f_lddw,
    // WebAssembly: a LEB128 number of 5 and of 10 bytes; aux: `wasm.Use`
    w_leb,
    w_leb64,

    pub fn relative(f: Fix) bool {
        return switch (f) {
            .p8, .p16, .p32, .p64 => true,
            .x_rip32, .x_rip32_relax, .x_rip32_rex_relax, .x_call32, .x_jmp32, .x_rel8, .x_rel16 => true,
            .a_adrp, .a_adr, .a_b26, .a_bl26, .a_b19, .a_b14, .a_b9, .a_ldr19 => true,
            .r_branch, .r_jal, .r_call, .r_pcrel_hi20, .r_short_branch, .r_short_jump => true,
            .z_pc16dbl, .z_pc32dbl => true,
            .m_pc16, .m_pc19, .m_pc21, .m_pc26 => true,
            .l_b16, .l_b21, .l_b26, .l_call36 => true,
            .m_b24, .m_ldr12, .m_ldr8, .m_vldr, .m_adr, .m_movw_rel, .m_movt_rel, .m_prel31 => true,
            .t_b24, .t_b20, .t_b11, .t_b8, .t_cbz, .t_loop, .t_ldr12, .t_ldr8, .t_ldrd8, .t_adr12, .t_adr8, .t_movw_rel, .t_movt_rel => true,
            .p_b24, .p_b14, .p_r16, .p_r34 => true,
            .v_pc => true,
            .b_7, .b_13 => true,
            .f_jump, .f_jal, .f_call => true,
            else => false,
        };
    }
    pub fn size(f: Fix) u32 {
        return switch (f) {
            .d8, .p8, .x_abs8, .x_rel8 => 1,
            .d16, .p16, .secidx, .x_abs16, .x_rel16, .z_pc16dbl, .z_disp12, .z_imm16, .p_d16, .p_ds16, .p_r16 => 2,
            .t_b11, .t_b8, .t_cbz, .t_ldr8, .t_adr8, .r_short_branch, .r_short_jump => 2,
            .b_7, .b_13, .b_16, .b_6, .b_adiw, .b_port5, .b_port6, .b_ldi => 2,
            .d64, .p64, .x_abs64, .r_call, .l_call36, .f_jump, .f_jal, .f_call, .p_r34 => 8,
            .f_lddw => 16,
            .w_leb => 5,
            .w_leb64 => 10,
            .raw, .x_tlscall, .p_mark => 0,
            else => 4,
        };
    }
};

pub const Fixup = struct {
    frag: u32,
    at: u32,
    kind: Fix,
    aux: u8 = 0,
    aux32: u32 = 0,
    /// Added to the expression: x86 has the end of the instruction as its base.
    adj: i32 = 0,
    expr: u32,
    line: u32,
    /// `.reloc` at a label that comes later: where, as an expression. `frag` is not there yet.
    place: u32 = none,
};

pub const FragKind = enum(u8) {
    data,
    /// Up to a multiple of `value`.
    @"align",
    /// `expr` times `width` bytes of `value`.
    fill,
    /// Up to offset `expr` of the section.
    org,
    /// x86 jump: `cc` (0xff: always) to `expr`. Thumb: see `relaxedKind` in arm.sig. 68020:
    /// `value` is the first word.
    jump,
    uleb,
    sleb,
    /// Bytes that come after the layout of the other sections (codeview.sig).
    later,
};
pub const Frag = struct {
    kind: FragKind,
    chain: u32,
    next: u32 = none,
    ptr: [*]u8 = undefined,
    len: u32 = 0,
    cap: u32 = 0,
    addr: u64 = 0,
    size: u64 = 0,
    expr: u32 = none,
    value: u64 = 0,
    max: u32 = 0,
    width: u8 = 1,
    cc: u8 = 0,
    /// align: with instructions that do nothing. jump: the long form.
    flag: bool = false,
    line: u32 = 0,
};

pub const Chain = struct { section: u32, number: i64, first: u32 = none, last: u32 = none, next: u32 = none, cap: u32 = 32, map: u8 = 0 };

pub const Section = struct {
    out: types.Section,
    chain: u32 = none,
    /// ELF `unique`, 0 without.
    unique: u32 = 0,
    link_symbol: u32 = none,
    /// Generated after the layout of the others.
    synthetic: bool = false,
    placed: bool = false,
    /// Where in the image.
    base: usize = 0,
    index: u32 = none,
};

pub const State = enum(u8) { undefined, label, value, common };
pub const Sym = struct {
    name: []const u8,
    state: State = .undefined,
    binding: types.Binding = .local,
    binding_set: bool = false,
    visibility: types.Visibility = .default,
    kind: types.Kind = .none,
    frag: u32 = none,
    off: u32 = 0,
    /// Labels are numbered as they are defined: of two at one address the first can be the end of
    /// what is before it, the second the start of what follows.
    seq: u32 = 0,
    expr: u32 = none,
    size: u64 = 0,
    size_expr: u32 = none,
    alignment: u32 = 1,
    temporary: bool = false,
    /// Named by a directive or an expression.
    known: bool = false,
    needed: bool = false,
    /// `.set` may change it.
    changeable: bool = false,
    /// A later `.set` has taken the name.
    old: bool = false,
    busy: bool = false,
    dropped: bool = false,
    thumb: bool = false,
    /// ARM: a label in Thumb code.
    in_thumb: bool = false,
    /// `.symver` with `local` or `hidden`: what the name itself becomes.
    version_local: bool = false,
    version_hidden: bool = false,
    /// `.weakref`: only used through the other name so far.
    weakref: bool = false,
    other: u8 = 0,
    desc: u16 = 0,
    class: u8 = 0,
    coff_type: u16 = 0,
    fallback: u32 = none,
    line: u32 = 0,
    out: u32 = none,
    next: u32 = none,
    /// WebAssembly: what more is known, in `wasm.State.infos`.
    wasm: u32 = none,
};
pub const Loc = struct {
    frag: u32,
    off: i64,
    /// `Sym.seq` of the label it comes from; a place in the bytes is after all labels there.
    seq: u32 = none,
};

const Local = struct { number: u32, last: u32 = none, next: u32 = none };
pub const Param = struct { name: []const u8, default: []const u8 = "", required: bool = false, rest: bool = false };
const Macro = struct { name: []const u8, params: []const Param, body: []const u8, gone: bool = false };
pub const Cond = struct { active: bool, taken: bool, outer: bool, seen_else: bool = false };
pub const Version = struct { sym: u32, name: []const u8, keep: bool };
const Literal = struct { expr: u32, size: u8, label: u32, chain: u32, done: bool = false, line: u32 };
pub const LineRow = struct { frag: u32, off: u32, file: u32, line: u32, column: u32, stmt: bool, prologue_end: bool, epilogue_begin: bool, block: bool, isa: u32, discriminator: u32 };
pub const SourceFile = struct { number: u32, dir: []const u8, name: []const u8, md5: ?[16]u8 = null };

/// Text being read.
pub const Source = struct {
    text: []const u8,
    pos: usize = 0,
    /// The file itself: its lines count.
    top: bool = false,
    line_start: bool = true,
};

/// One statement.
pub const Lex = struct {
    s: []const u8,
    i: usize = 0,

    pub fn skip(l: *Lex) void {
        while (l.i < l.s.len) switch (l.s[l.i]) {
            ' ', '\t', '\r', 0x0c, 0x0b => l.i += 1,
            '/' => {
                if (l.i + 1 >= l.s.len or l.s[l.i + 1] != '*') return;
                l.i = if (std.mem.indexOfPos(u8, l.s, l.i + 2, "*/")) |e| e + 2 else l.s.len;
            },
            else => return,
        };
    }
    /// The next character, 0 at the end.
    pub fn peek(l: *Lex) u8 {
        l.skip();
        return if (l.i < l.s.len) l.s[l.i] else 0;
    }
    pub fn at(l: *const Lex, n: usize) u8 {
        return if (l.i + n < l.s.len) l.s[l.i + n] else 0;
    }
    pub fn eat(l: *Lex, c: u8) bool {
        if (l.peek() != c or c == 0) return false;
        l.i += 1;
        return true;
    }
    pub fn done(l: *Lex) bool {
        l.skip();
        return l.i >= l.s.len;
    }
    pub fn rest(l: *Lex) []const u8 {
        l.skip();
        const r = std.mem.trimEnd(u8, l.s[l.i..], " \t\r");
        l.i = l.s.len;
        return r;
    }
    /// Letters, digits, `_`, `.`, `$` and everything beyond ASCII; empty when there is none.
    pub fn word(l: *Lex) []const u8 {
        l.skip();
        const start = l.i;
        while (l.i < l.s.len and isIdent(l.s[l.i])) l.i += 1;
        return l.s[start..l.i];
    }
    /// A word that must be `w`, in small or capital letters.
    pub fn eatWord(l: *Lex, w: []const u8) bool {
        l.skip();
        const save = l.i;
        if (std.ascii.eqlIgnoreCase(l.word(), w)) return true;
        l.i = save;
        return false;
    }
};

pub fn isIdent(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '$', 0x80...0xff => true,
        else => false,
    };
}
fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

pub const Asm = struct {
    target: types.Target,
    opt: types.Options,
    arena: Arena,
    diag: *types.Diag,
    line: u32 = 0,

    // reading
    comment: u8,
    separator: u8,
    depth: u32 = 0,
    expr_depth: u32 = 0,
    conds: [64]Cond = undefined,
    conds_len: u32 = 0,
    leave_macro: bool = false,
    macro_count: u32 = 0,
    in_macro: u32 = 0,
    ended: bool = false,

    symbols: Pool(Sym, 6) = .{},
    hash: []u32 = &.{},
    nodes: Pool(Node, 6) = .{},
    frags: Pool(Frag, 5) = .{},
    chains: Pool(Chain, 3) = .{},
    sections: Pool(Section, 3) = .{},
    fixups: Pool(Fixup, 5) = .{},
    locals: Pool(Local, 3) = .{},
    macros: Pool(Macro, 3) = .{},
    versions: Pool(Version, 3) = .{},
    literals: Pool(Literal, 3) = .{},
    frames: Pool(cfi.Frame, 3) = .{},
    cfi_ops: Pool(cfi.Op, 5) = .{},
    seh_frames: Pool(cfi.SehFrame, 2) = .{},
    seh_ops: Pool(cfi.SehOp, 4) = .{},
    seh_epilogues: Pool(cfi.Epilogue, 4) = .{},
    rows: Pool(LineRow, 5) = .{},
    files: Pool(SourceFile, 3) = .{},
    cv: codeview.State = .{},
    aliases: Pool(struct { name: []const u8, text: []const u8, gone: bool = false }, 2) = .{},

    /// The current chain and the one before it.
    cur: u32 = 0,
    previous: u32 = 0,
    stack: [64][2]u32 = undefined,
    stack_len: u32 = 0,

    // state of the directives
    coff_def: u32 = none,
    frame: u32 = none,
    seh: u32 = none,
    seh_epilog: bool = false,
    eh_frame: bool = true,
    debug_frame: bool = false,
    b_key: bool = false,
    is_stmt: bool = true,
    pending_line: ?LineRow = null,
    atoms: bool = false,
    file: []const u8 = "",
    flags: u32 = 0,
    platform: u32 = 0,
    min_version: u32 = 0,
    sdk_version: u32 = 0,
    /// After the layout: addresses are final.
    laid_out: bool = false,
    /// The last round of the layout changed nothing.
    settled: bool = false,
    /// Mach-O: the names that begin a piece the linker may move, by address.
    atom_list: []Atom = &.{},
    /// How many labels there are.
    labels: u32 = 0,
    /// Of the fixup in work.
    aux_now: u8 = 0,

    // state of the processors
    intel: bool,
    /// Intel syntax, and names of registers need a `%`.
    prefix: bool = false,
    code32: bool,
    x86_prefix: x86.Prefixes = .{},
    rv_compressed: bool = false,
    mips: mips.State = .{},
    /// `.L` labels that are not defined stay undefined symbols: the text of one inline `asm`.
    loose: bool = false,
    /// After `.option pic`: `la` goes through the GOT.
    rv_pic: bool = false,
    arm: arm.State = .{},
    wasm: wasm.State = .{},

    pub fn fail(a: *Asm, comptime fmt: []const u8, args: anytype) Error {
        @branchHint(.cold);
        a.diag.set(a.line, fmt, args);
        return error.Invalid;
    }
    pub fn unsupported(a: *Asm, comptime fmt: []const u8, args: anytype) Error {
        @branchHint(.cold);
        a.diag.set(a.line, fmt, args);
        return error.Unsupported;
    }
    pub fn arch(a: *const Asm) types.Arch {
        return a.target.arch;
    }
    pub fn elf(a: *const Asm) bool {
        return a.target.format == .elf;
    }
    pub fn coff(a: *const Asm) bool {
        return a.target.format == .coff;
    }
    pub fn macho(a: *const Asm) bool {
        return a.target.format == .macho;
    }
    pub fn pointerSize(a: *const Asm) u8 {
        // Four for AVR too: RAM is at 0x80_0000 in its files.
        return if (a.target.arch.is64()) 8 else 4;
    }

    // ---------------------------------------------------------------- statements

    pub fn run(a: *Asm, text: []const u8, top: bool) Error!void {
        if (a.depth >= 100) return a.fail("macros, repetitions and included files are nested too deeply", .{});
        a.depth += 1;
        defer a.depth -= 1;
        const conds = a.conds_len;
        var s: Source = .{ .text = text, .top = top };
        while (a.next(&s)) |stmt| {
            try a.statement(&s, stmt);
            if (a.ended) return;
            if (a.leave_macro) {
                a.conds_len = conds;
                return;
            }
        }
        if (a.conds_len != conds) return a.fail("an .if has no .endif", .{});
    }

    /// The next statement without its end; comments inside it stay.
    pub fn next(a: *Asm, s: *Source) ?[]const u8 {
        const t = s.text;
        while (s.line_start and s.pos < t.len) {
            // `#` at the start of a line: from the preprocessor, or a comment.
            var i = s.pos;
            while (i < t.len and (t[i] == ' ' or t[i] == '\t')) i += 1;
            if (i >= t.len or t[i] != '#') break;
            const end = std.mem.indexOfScalarPos(u8, t, i, '\n') orelse t.len;
            if (s.top) {
                a.line += 1;
                i += 1;
                while (i < end and t[i] == ' ') i += 1;
                if (end - i > 4 and eql(u8, t[i..][0..4], "line")) i += 4;
                while (i < end and t[i] == ' ') i += 1;
                var n: u32 = 0;
                const first = i;
                while (i < end and isDigit(t[i]) and i - first < 9) : (i += 1) n = n * 10 + (t[i] - '0');
                if (i > first and i < end and t[i] == ' ' and n > 0) a.line = n - 1;
            }
            s.pos = @min(end + 1, t.len);
        }
        if (s.pos >= t.len) return null;
        if (s.line_start and s.top) a.line += 1;
        s.line_start = false;
        const start = s.pos;
        var newlines: u32 = 0;
        var i = start;
        while (i < t.len) : (i += 1) {
            const c = t[i];
            if (c == '\n') {
                s.line_start = true;
                break;
            }
            if (c == '"') {
                i += 1;
                while (i < t.len and t[i] != '"' and t[i] != '\n') : (i += 1) {
                    if (t[i] == '\\' and i + 1 < t.len and t[i + 1] != '\n') i += 1;
                }
                if (i >= t.len) break;
                if (t[i] == '\n') {
                    s.line_start = true;
                    break;
                }
                continue;
            }
            if (c == '\'' and i + 1 < t.len and t[i + 1] != '\n') {
                i += 1;
                if (t[i] == '\\' and i + 1 < t.len and t[i + 1] != '\n') i += 1;
                if (i + 1 < t.len and t[i + 1] == '\'') i += 1;
                continue;
            }
            if (c == '/' and i + 1 < t.len and t[i + 1] == '*') {
                const e = std.mem.indexOfPos(u8, t, i + 2, "*/") orelse t.len;
                for (t[i..e]) |x| newlines += @intFromBool(x == '\n');
                i = @min(e + 1, t.len);
                continue;
            }
            if (c == a.comment or (c == '/' and i + 1 < t.len and t[i + 1] == '/')) {
                s.pos = std.mem.indexOfScalarPos(u8, t, i, '\n') orelse t.len;
                if (s.pos < t.len) s.pos += 1;
                s.line_start = true;
                if (s.top) a.line += newlines;
                return t[start..i];
            }
            if (a.separator == 0) {
                if (c == '%' and i + 1 < t.len and t[i + 1] == '%') {
                    s.pos = i + 2;
                    if (s.top) a.line += newlines;
                    return t[start..i];
                }
            } else if (c == a.separator) break;
        }
        const end = @min(i, t.len);
        s.pos = @min(end + 1, t.len);
        if (s.top) a.line += newlines;
        return t[start..end];
    }

    fn statement(a: *Asm, s: *Source, stmt: []const u8) Error!void {
        var l: Lex = .{ .s = stmt };
        a.x86_prefix = .{};
        while (true) {
            if (l.done()) return;
            const start = l.i;
            const active = a.conds_len == 0 or a.conds[a.conds_len - 1].active;
            const c = l.peek();
            if (isDigit(c)) {
                const w = l.word();
                if (l.peek() != ':') return if (active) a.fail("not a statement: '{s}'", .{std.mem.trim(u8, stmt[start..], " \t\r")}) else {};
                l.i += 1;
                if (!active) continue;
                const n = std.fmt.parseInt(u32, w, 10) catch return a.fail("not a label: '{s}'", .{w});
                try a.localLabel(n);
                continue;
            }
            if (c == '{') {
                // Intel's {vex}, {evex}, ...
                const e = std.mem.indexOfScalarPos(u8, stmt, l.i, '}') orelse return a.fail("missing '}}'", .{});
                if (active) {
                    if (!a.arch().isX86()) return a.fail("not a statement: '{s}'", .{std.mem.trim(u8, stmt[start..], " \t\r")});
                    try x86.pseudoPrefix(a, stmt[l.i .. e + 1]);
                }
                l.i = e + 1;
                continue;
            }
            // `r1 = 5` is an instruction there.
            if (active and a.arch().isBpf() and bpf.begins(&l)) return a.instruction("", &l);
            const quoted = c == '"';
            const w = if (quoted) try a.name(&l) else blk: {
                const w = l.word();
                // PE names: _name@8, ?name@@YAXXZ
                if (a.coff() and (l.at(0) == '@' or l.at(0) == '?')) {
                    l.i = start;
                    break :blk try a.name(&l);
                }
                break :blk w;
            };
            if (w.len == 0) return if (active) a.fail("not a statement: '{s}'", .{std.mem.trim(u8, stmt[start..], " \t\r")}) else {};
            const n = l.peek();
            if (n == ':' and l.at(1) != ':') {
                l.i += 1;
                if (active) try a.defineLabel(w);
                continue;
            }
            if (!active) return directives.condition(a, w, &l, false);
            // On BPF `=` never gives a symbol its value: `r11 = 0` names no register.
            if (n == '=' and !a.arch().isBpf()) {
                l.i += 1;
                const strict = l.at(0) == '=';
                if (strict) l.i += 1;
                return directives.assign(a, w, &l, if (strict) .equiv else .set);
            }
            if (quoted) return a.fail("not a statement: '{s}'", .{std.mem.trim(u8, stmt[start..], " \t\r")});
            if (a.findMacro(w)) |m| return a.expandMacro(m, &l);
            if (w[0] == '.' and w.len > 1) {
                if (isConditional(w)) return directives.condition(a, w, &l, true);
                // Its `.set` and `.end` are others.
                if (a.arch().isMips() and try mips.directive(a, w, &l)) return;
                // Its `.local` is another one as well.
                if (a.arch().isWasm() and try wasm.directive(a, w, &l)) return;
                if (try directives.run(a, s, w, &l)) return;
                if (a.arch() == .aarch64 and try arm64.directive(a, w, &l)) return;
                if (a.arch().isRiscv() and try riscv.directive(a, w, &l)) return;
                if (a.arch() == .s390x and try s390x.directive(a, w, &l)) return;
                if (a.arch().isArm32() and try arm.directive(a, w, &l)) return;
                if (a.arch().isPpc() and try powerpc.directive(a, w, &l)) return;
                if (a.arch().isSparc() and try sparc64.directive(a, w, &l)) return;
                if (a.arch() == .avr and try avr.directive(a, w, &l)) return;
                if (a.arch() == .m68k and try m68k.directive(a, w, &l)) return;
                return a.unsupported("unknown directive '{s}'", .{w});
            }
            // Name .req register
            if (!a.arch().isX86()) {
                const save = l.i;
                if (eql(u8, l.word(), ".req")) {
                    _ = try a.aliases.add(&a.arena, .{ .name = w, .text = l.rest() });
                    return;
                }
                l.i = save;
            }
            return a.instruction(w, &l);
        }
    }

    pub fn instruction(a: *Asm, w: []const u8, l: *Lex) Error!void {
        const sec = a.section();
        if (sec.out.nobits) return a.fail("an instruction in a section without contents", .{});
        if (a.pending_line) |row| {
            _ = try a.room(1);
            var r = row;
            r.frag = a.chains.at(a.cur).last;
            r.off = a.frags.at(r.frag).len;
            _ = try a.rows.add(&a.arena, r);
            a.pending_line = null;
        }
        if (a.cv.pending != null) {
            _ = try a.room(1);
            const f = a.chains.at(a.cur).last;
            try codeview.placed(a, f, a.frags.at(f).len);
        }
        switch (a.arch()) {
            .x86_64, .x86 => try x86.instruction(a, w, l),
            .aarch64 => try arm64.instruction(a, w, l),
            .riscv64, .riscv32 => try riscv.instruction(a, w, l),
            .s390x => try s390x.instruction(a, w, l),
            .mips, .mipsel, .mips64, .mips64el => try mips.instruction(a, w, l),
            .loongarch64, .loongarch32 => try loongarch.instruction(a, w, l),
            .arm, .thumb => try arm.instruction(a, w, l),
            .powerpc64, .powerpc64le, .powerpc, .powerpcle => try powerpc.instruction(a, w, l),
            .sparc64, .sparc => try sparc64.instruction(a, w, l),
            .avr => try avr.instruction(a, w, l),
            .m68k => try m68k.instruction(a, w, l),
            .bpfel, .bpfeb => try bpf.instruction(a, w, l),
            .wasm32, .wasm64 => try wasm.instruction(a, w, l),
        }
        if (!l.done()) return a.fail("unexpected '{s}' after the instruction", .{l.rest()});
    }

    fn isConditional(w: []const u8) bool {
        return std.mem.startsWith(u8, w, ".if") or std.mem.startsWith(u8, w, ".else") or eql(u8, w, ".endif");
    }

    // ---------------------------------------------------------------- macros

    fn findMacro(a: *Asm, w: []const u8) ?u32 {
        var i = a.macros.len;
        while (i > 0) {
            i -= 1;
            const m = a.macros.at(i);
            if (!m.gone and std.ascii.eqlIgnoreCase(m.name, w)) return i;
        }
        return null;
    }
    pub fn purgeMacro(a: *Asm, w: []const u8) Error!void {
        const m = a.findMacro(w) orelse return a.fail("no macro '{s}'", .{w});
        a.macros.at(m).gone = true;
    }

    /// Text up to the end directive that belongs to the start already read.
    pub fn body(a: *Asm, s: *Source, comptime starts: []const []const u8, end: []const u8) Error![]const u8 {
        const from = s.pos;
        const line = a.line;
        var depth: u32 = 0;
        while (true) {
            const before = s.pos;
            const stmt = a.next(s) orelse {
                a.line = line;
                return a.fail("no '{s}'", .{end});
            };
            var l: Lex = .{ .s = stmt };
            const w = l.word();
            if (eql(u8, w, end)) {
                if (depth == 0) return s.text[from..before];
                depth -= 1;
            } else for (starts) |x| {
                if (eql(u8, w, x)) depth += 1;
            }
        }
    }

    pub fn defineMacro(a: *Asm, s: *Source, l: *Lex) Error!void {
        const nm = l.word();
        if (nm.len == 0) return a.fail(".macro needs a name", .{});
        _ = l.eat(',');
        var params: [64]Param = undefined;
        var n: usize = 0;
        while (!l.done()) {
            if (n == params.len) return a.fail("a macro can have {d} parameters", .{params.len});
            const p = l.word();
            if (p.len == 0) return a.fail("not a parameter: '{s}'", .{l.rest()});
            params[n] = .{ .name = p };
            if (l.eat(':')) {
                const q = l.word();
                if (eql(u8, q, "req")) params[n].required = true else if (eql(u8, q, "vararg")) params[n].rest = true else return a.fail("unknown kind of parameter '{s}'", .{q});
            }
            if (l.eat('=')) params[n].default = unquote(a.argument(l));
            n += 1;
            _ = l.eat(',');
        }
        const text = try a.body(s, &.{".macro"}, ".endm");
        const own = try a.arena.alloc(Param, n);
        @memcpy(own, params[0..n]);
        if (a.findMacro(nm) != null) return a.fail("macro '{s}' is already defined", .{nm});
        _ = try a.macros.add(&a.arena, .{ .name = nm, .params = own, .body = text });
    }

    /// One argument of a macro: to a comma, or to a space with no operator next to it.
    pub fn argument(a: *Asm, l: *Lex) []const u8 {
        _ = a;
        l.skip();
        const start = l.i;
        var depth: u32 = 0;
        var end = l.i;
        while (l.i < l.s.len) {
            const c = l.s[l.i];
            switch (c) {
                '"' => {
                    l.i += 1;
                    while (l.i < l.s.len and l.s[l.i] != '"') : (l.i += 1) {
                        if (l.s[l.i] == '\\') l.i += 1;
                    }
                    l.i = @min(l.i + 1, l.s.len);
                    end = l.i;
                },
                '(', '[' => {
                    depth += 1;
                    l.i += 1;
                    end = l.i;
                },
                ')', ']' => {
                    depth -|= 1;
                    l.i += 1;
                    end = l.i;
                },
                ',' => {
                    if (depth == 0) return l.s[start..end];
                    l.i += 1;
                    end = l.i;
                },
                ' ', '\t', '\r' => {
                    l.skip();
                    if (l.i >= l.s.len or depth > 0) continue;
                    const x = l.s[l.i];
                    const before = if (end > start) l.s[end - 1] else ' ';
                    // `a + b` is one argument, `a -b` two.
                    const joins = isOperator(before) or (isOperator(x) and x != '%' and x != '$' and
                        (l.i + 1 >= l.s.len or l.s[l.i + 1] == ' ' or l.s[l.i + 1] == '=' or isOperator(l.s[l.i + 1])));
                    if (!joins and x != ',') return l.s[start..end];
                },
                else => {
                    l.i += 1;
                    end = l.i;
                },
            }
        }
        return l.s[start..end];
    }
    fn isOperator(c: u8) bool {
        return switch (c) {
            '+', '-', '*', '/', '|', '&', '^', '<', '>', '=', '!', '~' => true,
            else => false,
        };
    }

    fn expandMacro(a: *Asm, index: u32, l: *Lex) Error!void {
        const m = a.macros.at(index).*;
        var values: [64][]const u8 = @splat("");
        var given: [64]bool = @splat(false);
        // Darwin's macros without parameters: $0, $1, ... $n
        const positional = m.params.len == 0 and a.macho();
        var n: usize = 0;
        while (!l.done()) {
            if (n < m.params.len and m.params[n].rest) {
                values[n] = l.rest();
                given[n] = true;
                n += 1;
                break;
            }
            if (n >= (if (positional) values.len else m.params.len)) {
                // name=value may still set one.
                const save = l.i;
                const w = l.word();
                const keyed = w.len > 0 and l.peek() == '=';
                l.i = save;
                if (!keyed) return a.fail("too many arguments for macro '{s}'", .{m.name});
            }
            const save = l.i;
            const w = l.word();
            if (w.len > 0 and l.peek() == '=' and l.at(1) != '=') {
                const k = for (m.params, 0..) |p, k| {
                    if (eql(u8, p.name, w)) break k;
                } else null;
                if (k) |x| {
                    l.i += 1;
                    values[x] = unquote(a.argument(l));
                    given[x] = true;
                    _ = l.eat(',');
                    continue;
                }
            }
            l.i = save;
            const v = unquote(a.argument(l));
            values[n] = v;
            given[n] = v.len > 0;
            n += 1;
            _ = l.eat(',');
        }
        for (m.params, 0..) |p, k| if (!given[k]) {
            if (p.required) return a.fail("macro '{s}' needs '{s}'", .{ m.name, p.name });
            values[k] = p.default;
        };
        const text = try a.substitute(m.body, m.params, values[0..@max(m.params.len, n)], if (positional) n else null);
        a.macro_count += 1;
        a.in_macro += 1;
        try a.run(text, false);
        a.in_macro -= 1;
        a.leave_macro = false;
    }

    /// Without the quotes around it.
    fn unquote(s: []const u8) []const u8 {
        return if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') s[1 .. s.len - 1] else s;
    }

    /// `text` with the parameters replaced.
    pub fn substitute(a: *Asm, text: []const u8, params: []const Param, values: []const []const u8, positional: ?usize) Error![]const u8 {
        // Twice: to count, then to write.
        var size: usize = 0;
        var out: []u8 = &.{};
        for (0..2) |pass| {
            var o: usize = 0;
            var i: usize = 0;
            while (i < text.len) {
                var part: []const u8 = text[i..][0..1];
                var digits: [12]u8 = undefined;
                var skip: usize = 1;
                if (text[i] == '\\' and i + 1 < text.len) {
                    const c = text[i + 1];
                    if (c == '@') {
                        part = std.fmt.bufPrint(&digits, "{d}", .{a.macro_count}) catch unreachable;
                        skip = 2;
                    } else if (c == '(' and i + 2 < text.len and text[i + 2] == ')') {
                        part = "";
                        skip = 3;
                    } else {
                        var e = i + 1;
                        while (e < text.len and isIdent(text[e]) and text[e] != '$') e += 1;
                        // The longest parameter that begins here: `\a.b` can be `\a` and `.b`.
                        while (e > i + 1) : (e -= 1) {
                            const k = for (params, 0..) |p, k| {
                                if (eql(u8, p.name, text[i + 1 .. e])) break k;
                            } else continue;
                            // Only at the end of a name or before a dot.
                            if (e < text.len and isIdent(text[e]) and text[e] != '.' and text[e] != '$') continue;
                            part = values[k];
                            skip = e - i;
                            break;
                        }
                    }
                } else if (positional) |count| if (text[i] == '$' and i + 1 < text.len) {
                    const c = text[i + 1];
                    if (isDigit(c)) {
                        part = if (c - '0' < count) values[c - '0'] else "";
                        skip = 2;
                    } else if (c == 'n') {
                        part = std.fmt.bufPrint(&digits, "{d}", .{count}) catch unreachable;
                        skip = 2;
                    } else if (c == '$') skip = 2;
                };
                if (pass == 1) @memcpy(out[o..][0..part.len], part);
                o += part.len;
                i += skip;
            }
            if (pass == 0) {
                size = o;
                out = try a.arena.alloc(u8, size);
            }
        }
        return out;
    }

    // ---------------------------------------------------------------- symbols

    fn hashOf(s: []const u8) u32 {
        var h: u32 = 0x811c9dc5;
        for (s) |c| h = (h ^ c) *% 0x01000193;
        return h;
    }
    /// The symbol of this name, made if there is none.
    pub fn symbol(a: *Asm, nm: []const u8) Error!u32 {
        if (a.lookup(nm)) |i| return i;
        if (a.symbols.len >= a.hash.len / 2) {
            const bigger = try a.arena.alloc(u32, @max(256, a.hash.len * 2));
            @memset(bigger, none);
            a.hash = bigger;
            for (0..a.symbols.len) |k| {
                const s = a.symbols.at(@intCast(k));
                if (s.name.len > 0 and !s.old) a.enter(@intCast(k));
            }
        }
        const i = try a.symbols.add(&a.arena, .{ .name = nm, .temporary = a.isTemporary(nm), .line = a.line });
        a.enter(i);
        return i;
    }
    fn enter(a: *Asm, i: u32) void {
        const s = a.symbols.at(i);
        const slot = &a.hash[hashOf(s.name) & (a.hash.len - 1)];
        s.next = slot.*;
        slot.* = i;
    }
    pub fn lookup(a: *Asm, nm: []const u8) ?u32 {
        if (a.hash.len == 0) return null;
        var i = a.hash[hashOf(nm) & (a.hash.len - 1)];
        while (i != none) {
            const s = a.symbols.at(i);
            if (!s.old and eql(u8, s.name, nm)) return i;
            i = s.next;
        }
        return null;
    }
    fn isTemporary(a: *Asm, nm: []const u8) bool {
        if (a.macho() or (a.coff() and a.arch() == .x86)) return nm.len > 0 and nm[0] == 'L';
        return std.mem.startsWith(u8, nm, ".L");
    }
    pub fn anonymous(a: *Asm) Error!u32 {
        return a.symbols.add(&a.arena, .{ .name = "", .temporary = true, .line = a.line });
    }

    pub fn defineAt(a: *Asm, i: u32, frag: u32, off: u32) Error!void {
        const s = a.symbols.at(i);
        if (s.state != .undefined) return a.fail("'{s}' is already defined", .{s.name});
        s.state = .label;
        s.frag = frag;
        s.off = off;
        s.seq = a.labels;
        a.labels += 1;
        s.line = a.line;
        s.known = true;
        const sec = &a.sections.at(a.chains.at(a.frags.at(frag).chain).section).out;
        if (a.elf() and sec.flags & 0x400 != 0 and s.kind == .none) s.kind = .tls;
    }
    /// Here.
    pub fn defineHere(a: *Asm, i: u32) Error!void {
        const f = try a.dataFrag();
        try a.defineAt(i, f, a.frags.at(f).len);
        if (a.arch().isArm32()) arm.label(a, i);
    }
    pub fn defineLabel(a: *Asm, nm: []const u8) Error!void {
        try a.defineHere(try a.symbol(nm));
    }
    pub fn here(a: *Asm) Error!u32 {
        const i = try a.anonymous();
        try a.defineHere(i);
        return i;
    }
    fn local(a: *Asm, n: u32) Error!*Local {
        for (0..a.locals.len) |i| {
            const x = a.locals.at(@intCast(i));
            if (x.number == n) return x;
        }
        return a.locals.at(try a.locals.add(&a.arena, .{ .number = n }));
    }
    fn localLabel(a: *Asm, n: u32) Error!void {
        const x = try a.local(n);
        const i = if (x.next != none) x.next else try a.anonymous();
        try a.defineHere(i);
        x.last = i;
        x.next = none;
    }

    /// A name: a word or a string in quotes.
    pub fn name(a: *Asm, l: *Lex) Error![]const u8 {
        if (l.peek() == '"') {
            const start = l.i + 1;
            const e = std.mem.indexOfScalarPos(u8, l.s, start, '"') orelse return a.fail("missing '\"'", .{});
            l.i = e + 1;
            if (std.mem.indexOfScalar(u8, l.s[start..e], '\\') != null) return a.unsupported("a backslash in a name is not supported", .{});
            if (e == start) return a.fail("an empty name", .{});
            return l.s[start..e];
        }
        l.skip();
        const start = l.i;
        while (l.i < l.s.len) : (l.i += 1) {
            const c = l.s[l.i];
            if (isIdent(c)) continue;
            // _name@8 and ?name@@YAXXZ
            if (a.coff() and (c == '?' or (c == '@' and l.i > start and (l.s[start] == '?' or isDigit(l.at(1)))))) continue;
            break;
        }
        if (l.i == start) return a.fail("expected a name, found '{s}'", .{l.rest()});
        return l.s[start..l.i];
    }

    // ---------------------------------------------------------------- expressions

    pub fn node(a: *Asm, n: Node) Error!u32 {
        return a.nodes.add(&a.arena, n);
    }
    pub fn constant(a: *Asm, v: i64) Error!u32 {
        return a.node(.{ .op = .con, .val = v });
    }
    pub fn refer(a: *Asm, sym: u32) Error!u32 {
        return a.node(.{ .op = .sym, .a = sym });
    }
    pub fn constOf(a: *Asm, e: u32) ?i64 {
        const n = a.nodes.at(e);
        return if (n.op == .con) n.val else null;
    }

    const Operator = struct { op: Op, len: u8, prec: u8 };
    fn operator(a: *Asm, l: *Lex) ?Operator {
        const c = l.peek();
        const d = l.at(1);
        const dar = a.macho();
        const mul: u8 = 6;
        const add: u8 = if (dar) 5 else 4;
        const bit: u8 = if (dar) 2 else 5;
        const shift: u8 = if (dar) 4 else 6;
        return switch (c) {
            '+' => .{ .op = .add, .len = 1, .prec = add },
            '-' => .{ .op = .sub, .len = 1, .prec = add },
            '*' => .{ .op = .mul, .len = 1, .prec = mul },
            '/' => .{ .op = .div, .len = 1, .prec = mul },
            '%' => if (a.separator == 0 and d == '%') null else .{ .op = .rem, .len = 1, .prec = mul },
            '&' => if (d == '&') .{ .op = .land, .len = 2, .prec = 1 } else .{ .op = .@"and", .len = 1, .prec = bit },
            '|' => if (d == '|') .{ .op = .lor, .len = 2, .prec = if (dar) 1 else 0 } else .{ .op = .@"or", .len = 1, .prec = bit },
            '^' => .{ .op = .xor, .len = 1, .prec = bit },
            '!' => if (d == '=') .{ .op = .ne, .len = 2, .prec = 3 } else .{ .op = .orn, .len = 1, .prec = bit },
            '=' => if (d == '=') .{ .op = .eq, .len = 2, .prec = 3 } else null,
            '<' => switch (d) {
                '<' => .{ .op = .shl, .len = 2, .prec = shift },
                '=' => .{ .op = .le, .len = 2, .prec = 3 },
                '>' => .{ .op = .ne, .len = 2, .prec = 3 },
                else => .{ .op = .lt, .len = 1, .prec = 3 },
            },
            '>' => switch (d) {
                '>' => .{ .op = .shr, .len = 2, .prec = shift },
                '=' => .{ .op = .ge, .len = 2, .prec = 3 },
                else => .{ .op = .gt, .len = 1, .prec = 3 },
            },
            else => null,
        };
    }

    pub fn expr(a: *Asm, l: *Lex) Error!u32 {
        return a.binary(l, 0);
    }
    pub fn binary(a: *Asm, l: *Lex, min: u8) Error!u32 {
        if (a.expr_depth >= 200) return a.fail("the expression is nested too deeply", .{});
        a.expr_depth += 1;
        defer a.expr_depth -= 1;
        return a.continued(l, try a.unary(l), min);
    }
    /// What follows `left` when that has been read already.
    pub fn continued(a: *Asm, l: *Lex, first: u32, min: u8) Error!u32 {
        var left = first;
        while (true) {
            const o = a.operator(l) orelse break;
            if (o.prec < min) break;
            l.i += o.len;
            const right = try a.binary(l, o.prec + 1);
            left = try a.combine(o.op, left, right);
        }
        return left;
    }
    pub fn combine(a: *Asm, op: Op, x: u32, y: u32) Error!u32 {
        if (a.constOf(x)) |p| if (a.constOf(y)) |q| return a.constant(try a.calculate(op, p, q));
        return a.node(.{ .op = op, .a = x, .b = y });
    }
    fn calculate(a: *Asm, op: Op, p: i64, q: i64) Error!i64 {
        const truth = struct {
            fn f(b: bool) i64 {
                return if (b) -1 else 0;
            }
        }.f;
        return switch (op) {
            .add => p +% q,
            .sub => p -% q,
            .mul => p *% q,
            .div => if (q == 0) a.fail("division by zero", .{}) else if (q == -1) 0 -% p else @divTrunc(p, q),
            .rem => if (q == 0) a.fail("division by zero", .{}) else if (q == -1) 0 else @rem(p, q),
            .shl => if (q < 0 or q > 63) 0 else @as(i64, @bitCast(@as(u64, @bitCast(p)) << @as(u6, @intCast(q)))),
            .shr => if (q < 0 or q > 63) 0 else if (a.macho()) p >> @as(u6, @intCast(q)) else @as(i64, @bitCast(@as(u64, @bitCast(p)) >> @as(u6, @intCast(q)))),
            .@"and" => p & q,
            .@"or" => p | q,
            .xor => p ^ q,
            .orn => p | ~q,
            .eq => truth(p == q),
            .ne => truth(p != q),
            .lt => truth(p < q),
            .le => truth(p <= q),
            .gt => truth(p > q),
            .ge => truth(p >= q),
            .land => @intFromBool(p != 0 and q != 0),
            .lor => @intFromBool(p != 0 or q != 0),
            else => a.fail("not an operator", .{}),
        };
    }

    pub fn unary(a: *Asm, l: *Lex) Error!u32 {
        const c = l.peek();
        switch (c) {
            '-', '~', '!', '+' => {
                if (a.expr_depth >= 200) return a.fail("the expression is nested too deeply", .{});
                a.expr_depth += 1;
                defer a.expr_depth -= 1;
                l.i += 1;
                const x = try a.unary(l);
                if (c == '+') return x;
                if (a.constOf(x)) |v| return a.constant(switch (c) {
                    '-' => 0 -% v,
                    '~' => ~v,
                    else => @intFromBool(v == 0),
                });
                return a.node(.{ .op = switch (c) {
                    '-' => .neg,
                    '~' => .not,
                    else => .lnot,
                }, .a = x });
            },
            '(' => {
                l.i += 1;
                const x = try a.binary(l, 0);
                if (!l.eat(')')) return a.fail("missing ')'", .{});
                return x;
            },
            '\'' => {
                l.i += 1;
                var v: u8 = l.at(0);
                l.i += 1;
                if (v == '\\') {
                    v = switch (l.at(0)) {
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        'b' => 8,
                        'f' => 12,
                        '0' => 0,
                        else => |x| x,
                    };
                    l.i += 1;
                }
                if (l.at(0) == '\'') l.i += 1;
                return a.constant(v);
            },
            '0'...'9' => return a.number(l),
            0 => return a.fail("an expression is missing", .{}),
            else => {},
        }
        if (c == '.' and !isIdent(l.at(1))) {
            l.i += 1;
            return a.refer(try a.here());
        }
        const nm = try a.name(l);
        if (a.arch() == .avr) if (try avr.operator(a, l, nm)) |x| return x;
        return a.named(l, nm);
    }
    /// A symbol whose name has been read, with its `@` operator.
    pub fn named(a: *Asm, l: *Lex, nm: []const u8) Error!u32 {
        var i = try a.symbol(nm);
        var s = a.symbols.at(i);
        s.known = true;
        if (s.state == .value and s.changeable) {
            // The value of now.
            const v = try a.eval(s.expr);
            if (v.isConst() and l.at(0) != '@') return a.constant(v.off);
        }
        if (s.weakref) {
            const e = s.expr;
            i = a.nodes.at(e).a;
            s = a.symbols.at(i);
        }
        const x = try a.refer(i);
        if (a.arch().isArm32()) {
            if (arm.operator(l)) |m| a.nodes.at(x).mod = m else if (eql(u8, nm, "_GLOBAL_OFFSET_TABLE_")) a.nodes.at(x).mod = .gotpc;
            return x;
        }
        // PowerPC's operators belong to the whole expression.
        if (l.at(0) == '@' and !a.arch().isPpc()) {
            const save = l.i;
            l.i += 1;
            const w = l.word();
            if (a.arch() == .m68k) if (m68k.operator(w)) |m| {
                a.nodes.at(x).mod = m;
                return x;
            };
            for (mod_names) |m| if (std.ascii.eqlIgnoreCase(m[0], w)) {
                a.nodes.at(x).mod = m[1];
                return x;
            };
            l.i = save;
            return a.fail("unknown operator '@{s}'", .{w});
        }
        return x;
    }

    fn number(a: *Asm, l: *Lex) Error!u32 {
        const start = l.i;
        const w = l.word();
        // 1b, 2f
        const last = w[w.len - 1];
        if (w.len > 1 and (last == 'b' or last == 'f' or last == 'B' or last == 'F')) {
            const digits = for (w[0 .. w.len - 1]) |c| {
                if (!isDigit(c)) break false;
            } else true;
            if (digits) {
                const n = std.fmt.parseInt(u32, w[0 .. w.len - 1], 10) catch return a.fail("not a label: '{s}'", .{w});
                const x = try a.local(n);
                if (last == 'b' or last == 'B') {
                    if (x.last == none) return a.fail("no label '{d}:' before this", .{n});
                    return a.refer(x.last);
                }
                if (x.next == none) x.next = try a.anonymous();
                return a.refer(x.next);
            }
        }
        if (parseNumber(w)) |v| return a.constant(@bitCast(v));
        if (a.intel and (last == 'h' or last == 'H')) {
            if (std.fmt.parseInt(u64, w[0 .. w.len - 1], 16)) |v| return a.constant(@bitCast(v)) else |_| {}
        }
        l.i = start;
        return a.fail("not a number: '{s}'", .{w});
    }

    pub fn parseNumber(w: []const u8) ?u64 {
        if (w.len == 0) return null;
        if (w[0] == '0' and w.len > 1) {
            if (w[1] == 'x' or w[1] == 'X') return std.fmt.parseInt(u64, w[2..], 16) catch null;
            if (w[1] == 'b' or w[1] == 'B') return std.fmt.parseInt(u64, w[2..], 2) catch null;
            return std.fmt.parseInt(u64, w[1..], 8) catch null;
        }
        // An underscore is no part of a number here.
        for (w) |c| if (!isDigit(c)) return null;
        return std.fmt.parseInt(u64, w, 10) catch null;
    }

    pub fn eval(a: *Asm, e: u32) Error!Value {
        if (a.expr_depth >= 400) return a.fail("the expression is nested too deeply", .{});
        a.expr_depth += 1;
        defer a.expr_depth -= 1;
        const n = a.nodes.at(e).*;
        switch (n.op) {
            .con => return .{ .off = n.val },
            .sym => {
                const s = a.symbols.at(n.a);
                if (s.state == .value) {
                    if (s.busy) return a.fail("'{s}' is defined by itself", .{s.name});
                    s.busy = true;
                    defer s.busy = false;
                    const v = try a.eval(s.expr);
                    if (v.isConst() and n.mod == .none) return v;
                    // A name for an expression that is no address stands for that expression.
                    if (v.minus != none and n.mod == .none) return v;
                }
                return .{ .plus = n.a, .mod = n.mod };
            },
            .wrap => {
                var v = try a.eval(n.a);
                if (v.mod != .none) return a.fail("two operators for one symbol", .{});
                v.mod = n.mod;
                return v;
            },
            .neg, .not, .lnot => {
                const v = try a.eval(n.a);
                if (n.op == .neg) {
                    if (v.mod != .none) return a.fail("the expression is too complex", .{});
                    return .{ .off = 0 -% v.off, .plus = v.minus, .minus = v.plus };
                }
                if (!v.isConst()) return a.fail("the operator needs a number that is known here", .{});
                return .{ .off = if (n.op == .not) ~v.off else @intFromBool(v.off == 0) };
            },
            .add, .sub => {
                const x = try a.eval(n.a);
                var y = try a.eval(n.b);
                if (n.op == .sub) {
                    if (y.mod != .none) return a.fail("the expression is too complex", .{});
                    y.off = 0 -% y.off;
                    // One by one: a struct literal that reads `y` while it is written into `y`
                    // would lose one of the two.
                    std.mem.swap(u32, &y.plus, &y.minus);
                }
                if (x.mod != .none and y.mod != .none) return a.fail("two operators in one expression", .{});
                var r: Value = .{ .off = x.off +% y.off, .mod = if (x.mod != .none) x.mod else y.mod };
                var plus = [2]u32{ x.plus, y.plus };
                var minus = [2]u32{ x.minus, y.minus };
                if (r.mod == .none) for (&plus) |*p| for (&minus) |*m| {
                    if (p.* == none or m.* == none) continue;
                    if (a.distance(p.*, m.*)) |d| {
                        r.off +%= d;
                        p.* = none;
                        m.* = none;
                    }
                };
                if ((plus[0] != none and plus[1] != none) or (minus[0] != none and minus[1] != none))
                    return a.fail("the expression has more symbols than a relocation can hold", .{});
                r.plus = @min(plus[0], plus[1]);
                r.minus = @min(minus[0], minus[1]);
                return r;
            },
            else => {
                const x = try a.eval(n.a);
                const y = try a.eval(n.b);
                if (x.isConst() and y.isConst()) return .{ .off = try a.calculate(n.op, x.off, y.off) };
                switch (n.op) {
                    .eq, .ne, .lt, .le, .gt, .ge => if (x.plus != none and y.plus != none and x.minus == none and y.minus == none) {
                        if (a.distance(x.plus, y.plus)) |d| return .{ .off = try a.calculate(n.op, d +% x.off, y.off) };
                    },
                    else => {},
                }
                return a.fail("the expression needs a number that is known here", .{});
            },
        }
    }

    /// Where a symbol is, through its other names; null when it is not in this file.
    pub fn locate(a: *Asm, i: u32) ?Loc {
        const s = a.symbols.at(i);
        switch (s.state) {
            .label => return .{ .frag = s.frag, .off = s.off, .seq = s.seq },
            .value => {
                if (s.busy) return null;
                s.busy = true;
                defer s.busy = false;
                const saved = a.diag.*;
                const v = a.eval(s.expr) catch {
                    a.diag.* = saved;
                    return null;
                };
                if (v.plus == none or v.minus != none or v.mod != .none) return null;
                const x = a.locate(v.plus) orelse return null;
                return .{ .frag = x.frag, .off = x.off +% v.off, .seq = x.seq };
            },
            else => return null,
        }
    }
    pub fn sectionOfFrag(a: *Asm, f: u32) u32 {
        return a.chains.at(a.frags.at(f).chain).section;
    }
    pub fn addressOf(a: *Asm, x: Loc) i64 {
        return @as(i64, @bitCast(a.frags.at(x.frag).addr)) +% x.off;
    }

    /// p - m when both are at a known distance.
    fn distance(a: *Asm, p: u32, m: u32) ?i64 {
        if (p == m) return 0;
        const x = a.locate(p) orelse return null;
        const y = a.locate(m) orelse return null;
        if (a.sectionOfFrag(x.frag) != a.sectionOfFrag(y.frag)) return null;
        // Also within one fragment: it can hold several atoms.
        if (a.laid_out and a.atoms and !a.sameAtom(x, y)) return null;
        if (x.frag == y.frag) return x.off -% y.off;
        if (a.laid_out) {
            return a.addressOf(x) -% a.addressOf(y);
        }
        if (a.frags.at(x.frag).chain != a.frags.at(y.frag).chain) return null;
        // Fragments are numbered in the order they were made, which in one chain is their order.
        const forward = x.frag > y.frag;
        const from = if (forward) y.frag else x.frag;
        const to = if (forward) x.frag else y.frag;
        var d: i64 = 0;
        var f = from;
        while (f != to) {
            if (f == none) return null;
            const fr = a.frags.at(f);
            switch (fr.kind) {
                .data => d += fr.len,
                .fill => {
                    const count = a.constOf(fr.expr) orelse return null;
                    d +%= count *% fr.width;
                },
                else => return null,
            }
            f = fr.next;
        }
        return if (forward) d +% x.off -% y.off else (0 -% d) +% x.off -% y.off;
    }

    /// Mach-O: whether the linker keeps both places together. An atom begins at each name that
    /// is not temporary.
    fn sameAtom(a: *Asm, x: Loc, y: Loc) bool {
        const p = a.atomOf(x);
        const q = a.atomOf(y);
        if (p == none or q == none) return p == q;
        // Two names for one address are one atom.
        return a.atom_list[p].section == a.atom_list[q].section and a.atom_list[p].address == a.atom_list[q].address;
    }
    /// The name that begins the atom of `x`, or none.
    fn atomName(a: *Asm, x: Loc) u32 {
        const i = a.atomOf(x);
        return if (i == none) none else a.atom_list[i].symbol;
    }
    /// The place at an address, in the section of the fragment `f`.
    fn placeAt(a: *Asm, f: u32, address: u64) Loc {
        return .{ .frag = f, .off = @bitCast(address -% a.frags.at(f).addr) };
    }
    fn atomOf(a: *Asm, x: Loc) u32 {
        const list = a.atom_list;
        const sec = a.sectionOfFrag(x.frag);
        const address = a.addressOf(x);
        // The last atom of the section that is not after `x`.
        var lo: usize = 0;
        var hi: usize = list.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const e = list[mid];
            if (e.section < sec or (e.section == sec and (e.address < address or (e.address == address and e.seq <= x.seq)))) lo = mid + 1 else hi = mid;
        }
        if (lo == 0 or list[lo - 1].section != sec) return none;
        return @intCast(lo - 1);
    }
    pub const Atom = struct { section: u32, address: i64, seq: u32, symbol: u32 };

    fn listAtoms(a: *Asm) Error!void {
        var n: usize = 0;
        for (0..2) |pass| {
            n = 0;
            for (0..a.symbols.len) |i| {
                const s = a.symbols.at(@intCast(i));
                if (s.state != .label or s.temporary or s.desc & 0x200 != 0) continue; // N_ALT_ENTRY
                if (pass == 1) a.atom_list[n] = .{
                    .section = a.sectionOfFrag(s.frag),
                    .address = a.addressOf(.{ .frag = s.frag, .off = s.off }),
                    .seq = s.seq,
                    .symbol = @intCast(i),
                };
                n += 1;
            }
            if (pass == 0 and a.atom_list.len != n) a.atom_list = try a.arena.alloc(Atom, n);
        }
        std.sort.heap(Atom, a.atom_list, {}, struct {
            fn less(_: void, x: Atom, y: Atom) bool {
                if (x.section != y.section) return x.section < y.section;
                if (x.address != y.address) return x.address < y.address;
                return x.seq < y.seq;
            }
        }.less);
    }

    /// The number an expression must have here.
    pub fn absolute(a: *Asm, l: *Lex) Error!i64 {
        const e = try a.expr(l);
        const v = try a.eval(e);
        if (!v.isConst()) return a.fail("the expression must be a number that is known here", .{});
        return v.off;
    }

    // ---------------------------------------------------------------- sections and bytes

    pub fn section(a: *Asm) *Section {
        return a.sections.at(a.chains.at(a.cur).section);
    }

    /// Changes to chain `number` of a section.
    pub fn enterSection(a: *Asm, index: u32, number_: i64) Error!void {
        const old = a.cur;
        const s = a.sections.at(index);
        var p: ?*u32 = &s.chain;
        while (p) |x| {
            if (x.* == none or a.chains.at(x.*).number > number_) {
                const after = x.*;
                x.* = try a.chains.add(&a.arena, .{ .section = index, .number = number_, .next = after });
                a.cur = x.*;
                break;
            }
            const c = a.chains.at(x.*);
            if (c.number == number_) {
                a.cur = x.*;
                break;
            }
            p = &c.next;
        }
        a.previous = old;
    }
    /// The section of this name and group, made if there is none.
    pub fn findSection(a: *Asm, want: types.Section, unique: u32) Error!u32 {
        for (0..a.sections.len) |i| {
            const s = a.sections.at(@intCast(i));
            if (s.unique == unique and eql(u8, s.out.name, want.name) and eql(u8, s.out.segment, want.segment) and
                eql(u8, s.out.group, want.group)) return @intCast(i);
        }
        return a.sections.add(&a.arena, .{ .out = want, .unique = unique });
    }

    fn addFrag(a: *Asm, f: Frag) Error!u32 {
        const i = try a.frags.add(&a.arena, f);
        const n = a.frags.at(i);
        n.chain = a.cur;
        n.line = a.line;
        const c = a.chains.at(a.cur);
        if (c.last == none) c.first = i else a.frags.at(c.last).next = i;
        c.last = i;
        return i;
    }
    pub fn laterFrag(a: *Asm) Error!u32 {
        return a.addFrag(.{ .kind = .later, .chain = a.cur });
    }
    /// The last fragment, which holds bytes.
    pub fn dataFrag(a: *Asm) Error!u32 {
        const c = a.chains.at(a.cur);
        if (c.last != none and a.frags.at(c.last).kind == .data) return c.last;
        return a.addFrag(.{ .kind = .data, .chain = a.cur });
    }
    /// Room for n more bytes in one piece; they count once `advance` is called.
    pub fn room(a: *Asm, n: u32) Error![]u8 {
        const c = a.chains.at(a.cur);
        if (c.last != none) {
            const f = a.frags.at(c.last);
            if (f.kind == .data) {
                if (f.cap - f.len >= n) return f.ptr[f.len..][0..n];
                if (f.len == 0) {
                    const m = try a.arena.alloc(u8, @max(n, c.cap));
                    f.ptr = m.ptr;
                    f.cap = @intCast(m.len);
                    return m[0..n];
                }
            }
        }
        const m = try a.arena.alloc(u8, @max(n, c.cap));
        c.cap = @min(c.cap * 2, 4096);
        _ = try a.addFrag(.{ .kind = .data, .chain = a.cur, .ptr = m.ptr, .cap = @intCast(m.len) });
        return m[0..n];
    }
    pub fn advance(a: *Asm, n: u32) void {
        a.frags.at(a.chains.at(a.cur).last).len += n;
    }
    pub fn bytes(a: *Asm, b: []const u8) Error!void {
        if (a.arch().isArm32() and b.len > 0) try arm.mark(a);
        var left = b;
        while (left.len > 0) {
            const n: u32 = @intCast(@min(left.len, 4096));
            @memcpy(try a.room(n), left[0..n]);
            a.advance(n);
            left = left[n..];
        }
    }
    /// The same for bytes that stay until the output is written: many of them are not copied.
    pub fn kept(a: *Asm, b: []const u8) Error!void {
        if (b.len < 1 << 16) return a.bytes(b);
        if (b.len > std.math.maxInt(u32)) return error.NoSpace;
        if (a.arch().isArm32()) try arm.mark(a);
        // Full from the start: nobody writes into it.
        _ = try a.addFrag(.{ .kind = .data, .chain = a.cur, .ptr = @constCast(b.ptr), .len = @intCast(b.len), .cap = @intCast(b.len) });
    }
    pub fn int(a: *Asm, v: u64, size: u32) Error!void {
        var b: [8]u8 = undefined;
        if (a.target.isBig()) {
            std.mem.writeInt(u64, &b, v, .big);
            return a.bytes(b[8 - size ..]);
        }
        std.mem.writeInt(u64, &b, v, .little);
        try a.bytes(b[0..size]);
    }
    /// A 32-bit instruction.
    pub fn word32(a: *Asm, v: u32) Error!void {
        try a.code(v, 4);
    }
    /// An instruction, or a part of one, of `size` bytes.
    pub fn code(a: *Asm, v: u32, size: u32) Error!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, if (a.codeOrder() == .big) v << @intCast(8 * (4 - size)) else v, a.codeOrder());
        try a.bytes(b[0..size]);
    }
    /// The first byte of an instruction. ARM64 and RISC-V have one order for all.
    pub fn codeOrder(a: *const Asm) std.lang.Endian {
        return if (a.target.isBig() and a.target.arch != .aarch64 and !a.target.arch.isRiscv()) .big else .little;
    }
    /// A fixup for bytes that begin `back` before the end of what is written.
    pub fn fixup(a: *Asm, kind: Fix, back: u32, e: u32, adj: i32, aux: u8) Error!void {
        const f = a.chains.at(a.cur).last;
        _ = try a.fixups.add(&a.arena, .{
            .frag = f,
            .at = a.frags.at(f).len - back,
            .kind = kind,
            .aux = aux,
            .adj = adj,
            .expr = e,
            .line = a.line,
        });
    }
    /// A number of `size` bytes that may name symbols.
    pub fn data(a: *Asm, e: u32, size: u8) Error!void {
        if (a.constOf(e)) |v| {
            if (size < 8) {
                const bits: u6 = @intCast(@as(u32, size) * 8);
                const top = v >> (bits - 1);
                if (top != 0 and top != -1 and (v >> bits) != 0) return a.fail("{d} does not fit in {d} bytes", .{ v, size });
            }
            return a.int(@bitCast(v), size);
        }
        try a.int(0, size);
        try a.fixup(switch (size) {
            1 => .d8,
            2 => .d16,
            4 => .d32,
            8 => .d64,
            else => return a.fail("a symbol does not fit here", .{}),
        }, size, e, 0, 0);
    }
    pub fn uleb(a: *Asm, v0: u64) Error!void {
        var v = v0;
        while (true) {
            const more = v >= 128;
            try a.int((v & 127) | (if (more) @as(u64, 128) else 0), 1);
            v >>= 7;
            if (!more) return;
        }
    }
    pub fn sleb(a: *Asm, v0: i64) Error!void {
        var v = v0;
        while (true) {
            const low: u64 = @bitCast(v & 127);
            v >>= 7;
            const last = (v == 0 and low & 64 == 0) or (v == -1 and low & 64 != 0);
            try a.int(low | (if (last) @as(u64, 0) else 128), 1);
            if (last) return;
        }
    }
    pub fn lebExpr(a: *Asm, e: u32, signed: bool) Error!void {
        if (a.constOf(e)) |v| return if (signed) a.sleb(v) else a.uleb(@bitCast(v));
        _ = try a.addFrag(.{ .kind = if (signed) .sleb else .uleb, .chain = a.cur, .expr = e, .size = 1 });
    }
    /// `fill` null: zeros, or in code instructions that do nothing. `max` 0: no limit.
    pub fn alignTo(a: *Asm, alignment: u64, fill: ?u64, width: u8, max: u32) Error!void {
        if (alignment <= 1) return;
        if (!std.math.isPowerOfTwo(alignment) or alignment > (1 << 31)) return a.fail("{d} is no alignment", .{alignment});
        const s = a.section();
        // Functions are not at addresses.
        if (a.arch().isWasm() and a.isCode(s)) return;
        s.out.alignment = @max(s.out.alignment, @as(u32, @intCast(alignment)));
        _ = try a.addFrag(.{
            .kind = .@"align",
            .chain = a.cur,
            .value = alignment,
            .expr = if (fill) |x| try a.constant(@bitCast(x)) else none,
            .width = width,
            .max = max,
            .flag = fill == null and a.isCode(s),
            .cc = @intFromBool(a.arm.thumb),
        });
    }
    pub fn isCode(a: *Asm, s: *const Section) bool {
        return switch (a.target.format) {
            .elf => s.out.flags & 4 != 0,
            .coff => s.out.flags & 0x20 != 0,
            .macho => s.out.flags & 0x8000_0400 != 0,
        };
    }
    pub fn fillExpr(a: *Asm, count: u32, width: u8, value: u64) Error!void {
        if (a.constOf(count)) |n| {
            if (n < 0 or n > (1 << 40)) return a.fail("{d} is no size", .{n});
            if (n *% width <= 64 and !a.section().out.nobits) {
                for (0..@intCast(n)) |_| try a.int(value, width);
                return;
            }
        }
        _ = try a.addFrag(.{ .kind = .fill, .chain = a.cur, .expr = count, .width = width, .value = value });
    }
    pub fn orgTo(a: *Asm, e: u32, value: u64) Error!void {
        _ = try a.addFrag(.{ .kind = .org, .chain = a.cur, .expr = e, .value = value });
    }
    /// A jump whose length the layout decides.
    pub fn jump(a: *Asm, cc: u8, e: u32) Error!void {
        _ = try a.addFrag(.{ .kind = .jump, .chain = a.cur, .expr = e, .cc = cc, .size = 2 });
    }

    /// Thumb: a jump, or an instruction that makes or reads an address, whose length the layout
    /// decides.
    pub fn relaxed(a: *Asm, cc: u8, value: u64, e: u32) Error!void {
        _ = try a.addFrag(.{ .kind = .jump, .chain = a.cur, .expr = e, .cc = cc, .value = value, .size = 2 });
    }

    // literal pools of `ldr reg, =value`

    pub fn literal(a: *Asm, e: u32, size: u8) Error!u32 {
        const chain = a.cur;
        const v = a.constOf(e);
        for (0..a.literals.len) |i| {
            const x = a.literals.at(@intCast(i));
            if (x.done or x.chain != chain or x.size != size) continue;
            const same = if (v) |n| a.constOf(x.expr) == n else blk: {
                const p = a.nodes.at(x.expr).*;
                const q = a.nodes.at(e).*;
                break :blk p.op == .sym and q.op == .sym and p.a == q.a and p.mod == q.mod;
            };
            if (same) return x.label;
        }
        const label = try a.anonymous();
        _ = try a.literals.add(&a.arena, .{ .expr = e, .size = size, .label = label, .chain = chain, .line = a.line });
        return label;
    }
    /// Writes the waiting literals of the current section here.
    pub fn flushLiterals(a: *Asm) Error!void {
        const line = a.line;
        defer a.line = line;
        for ([_]u8{ 16, 8, 4 }) |size| {
            var first = true;
            for (0..a.literals.len) |i| {
                const x = a.literals.at(@intCast(i));
                if (x.done or x.chain != a.cur or x.size != size) continue;
                if (first) try a.alignTo(size, 0, 1, 0);
                first = false;
                a.line = x.line;
                try a.defineHere(x.label);
                try a.data(x.expr, @min(size, 8));
                if (size == 16) try a.int(0, 8);
                x.done = true;
            }
        }
    }

    // ---------------------------------------------------------------- the end

    /// The size of a fragment at its address.
    fn measure(a: *Asm, f: *Frag) Error!u64 {
        switch (f.kind) {
            .data, .later => return f.len,
            .@"align" => {
                const pad = (0 -% f.addr) & (f.value - 1);
                return if (f.max != 0 and pad > f.max) 0 else pad;
            },
            .fill => {
                const v = try a.eval(f.expr);
                if (!v.isConst()) return a.fail("the size must be a number", .{});
                if (v.off < 0 or v.off > (1 << 40)) return a.fail("{d} is no size", .{v.off});
                return @as(u64, @intCast(v.off)) * f.width;
            },
            .org => {
                const v = try a.eval(f.expr);
                var to = v.off;
                if (v.plus != none) {
                    const x = a.locate(v.plus) orelse return a.fail(".org to a place outside of the section", .{});
                    if (v.minus != none or v.mod != .none or a.sectionOfFrag(x.frag) != a.chains.at(f.chain).section)
                        return a.fail(".org to a place outside of the section", .{});
                    to +%= a.addressOf(x);
                }
                const from: i64 = @bitCast(f.addr);
                if (to < from) {
                    // It may still move forward: an address after this one has not been placed yet.
                    if (!a.settled) return 0;
                    return a.fail(".org goes back", .{});
                }
                return @intCast(to - from);
            },
            .jump => {
                if (a.arch().isArm32()) return arm.measure(a, f);
                if (a.arch() == .m68k) return m68k.measure(a, f);
                if (f.flag) return x86.longJump(a, f.cc);
                const v = try a.eval(f.expr);
                if (v.plus != none and v.minus == none and v.mod == .none) if (a.locate(v.plus)) |x| {
                    if (a.sectionOfFrag(x.frag) == a.chains.at(f.chain).section and a.resolvesHere(v.plus, f)) {
                        const d = a.addressOf(x) +% v.off -% @as(i64, @bitCast(f.addr)) -% 2;
                        if (d >= -128 and d <= 127) return 2;
                    }
                };
                f.flag = true;
                return x86.longJump(a, f.cc);
            },
            .uleb, .sleb => {
                const v = try a.eval(f.expr);
                if (!v.isConst()) return a.fail("LEB128 needs a number", .{});
                return @max(f.size, lebSize(v.off, f.kind == .sleb));
            },
        }
    }
    fn lebSize(v0: i64, signed: bool) u64 {
        var n: u64 = 1;
        if (signed) {
            var v = v0;
            while (v < -64 or v > 63) : (v >>= 7) n += 1;
        } else {
            var v: u64 = @bitCast(v0);
            while (v > 127) : (v >>= 7) n += 1;
        }
        return n;
    }

    /// Whether a jump from `f` to the symbol, in the same section, needs no relocation.
    fn resolvesHere(a: *Asm, sym: u32, f: *const Frag) bool {
        const s = a.symbols.at(sym);
        if (s.kind == .ifunc) return false;
        if (a.macho()) {
            if (!a.atoms) return s.binding != .weak and s.desc & 0x80 == 0;
            const x = a.locate(sym) orelse return false;
            return a.sameAtom(x, a.placeAt(a.chains.at(f.chain).first, f.addr));
        }
        return s.binding == .local;
    }

    pub fn layout(a: *Asm, synthetic: bool) Error!void {
        a.laid_out = true;
        a.settled = false;
        var round: u32 = 0;
        while (true) : (round += 1) {
            if (round > 10_000) return a.fail("the addresses do not settle", .{});
            var changed = false;
            if (a.atoms) try a.listAtoms();
            // What depends on the distance of labels is measured while all addresses are of the
            // same round. In the first there are none yet, and everything is at its smallest.
            if (round == 0) changed = true else for (0..a.frags.len) |i| {
                const fr = a.frags.at(@intCast(i));
                switch (fr.kind) {
                    .data, .later, .@"align", .org => continue,
                    else => {},
                }
                if (a.sections.at(a.chains.at(fr.chain).section).synthetic != synthetic) continue;
                a.line = fr.line;
                const size = try a.measure(fr);
                if (size != fr.size) {
                    fr.size = size;
                    changed = true;
                }
            }
            for (0..a.sections.len) |i| {
                const s = a.sections.at(@intCast(i));
                if (s.synthetic != synthetic) continue;
                var addr: u64 = 0;
                var c = s.chain;
                while (c != none) : (c = a.chains.at(c).next) {
                    var f = a.chains.at(c).first;
                    while (f != none) {
                        const fr = a.frags.at(f);
                        if (fr.addr != addr) {
                            fr.addr = addr;
                            changed = true;
                        }
                        a.line = fr.line;
                        switch (fr.kind) {
                            .data, .later, .@"align", .org => {
                                const size = if (round == 0 and fr.kind == .org) 0 else try a.measure(fr);
                                if (size != fr.size) {
                                    fr.size = size;
                                    changed = true;
                                }
                            },
                            else => {},
                        }
                        addr += fr.size;
                        f = fr.next;
                    }
                }
                s.out.size = addr;
                s.placed = true;
            }
            if (!changed) {
                if (a.settled) return;
                a.settled = true;
            } else a.settled = false;
        }
    }

    /// After the last statement: layout, bytes, relocations, symbols.
    pub fn finish(a: *Asm) Error!types.Output {
        const line = a.line;
        // Literals wait at the end of their sections.
        for (0..a.literals.len) |i| {
            const x = a.literals.at(@intCast(i));
            if (x.done) continue;
            a.cur = x.chain;
            try a.flushLiterals();
        }
        for (0..a.fixups.len) |i| {
            const f = a.fixups.at(@intCast(i));
            if (f.place == none) continue;
            a.line = f.line;
            const v = try a.eval(f.place);
            const x = (if (v.plus != none and v.minus == none) a.locate(v.plus) else null) orelse return a.fail("the place of this .reloc is not defined", .{});
            const off = x.off +% v.off;
            if (off < 0 or off > 0xffff_ffff) return a.fail(".reloc outside of the section", .{});
            f.frag = x.frag;
            f.at = @intCast(off);
            f.place = none;
        }
        if (a.arch().isArm32()) try arm.settle(a);
        if (a.arch().isPpc()) try powerpc.settle(a);
        if (a.frame != none) return a.fail("a .cfi_startproc has no .cfi_endproc", .{});
        if (a.seh != none) return a.fail("a .seh_proc has no .seh_endproc", .{});
        for (0..a.versions.len) |i| {
            const v = a.versions.at(@intCast(i));
            a.symbols.at(v.sym).known = true;
        }
        try a.layout(false);
        // These need the addresses, and mark the sections they write as synthetic.
        try cfi.write(a);
        try cfi.checkSeh(a);
        try lines.write(a);
        try codeview.write(a);
        a.line = line;
        for (0..a.sections.len) |i| if (a.sections.at(@intCast(i)).synthetic) {
            try a.layout(true);
            break;
        };
        return a.collect();
    }

    fn collect(a: *Asm) Error!types.Output {
        const arena = &a.arena;
        if (a.atoms or a.macho()) try a.listAtoms();
        // Sections and their bytes.
        const sections = try arena.alloc(types.Section, a.sections.len);
        for (sections, 0..) |*o, i| {
            const s = a.sections.at(@intCast(i));
            s.index = @intCast(i);
            if (!s.out.nobits) {
                if (s.out.size > (1 << 32)) return a.fail("section '{s}' is too large", .{s.out.name});
                const b = try arena.alloc(u8, @intCast(s.out.size));
                try a.fillSection(s, b);
                s.out.bytes = b;
                o.* = s.out;
            } else {
                try a.checkEmpty(s);
                o.* = s.out;
            }
            if (a.elf() and o.flags & 0x80 != 0 and s.link_symbol == none) return a.fail("section '{s}' has the flag o, but no symbol to go with", .{o.name});
            if (s.link_symbol != none) {
                const x = a.locate(s.link_symbol) orelse {
                    a.line = a.symbols.at(s.link_symbol).line;
                    return a.fail("the section '{s}' belongs to an undefined symbol", .{s.out.name});
                };
                o.link = a.sectionOfFrag(x.frag);
            }
        }
        // Fixups change bytes or become relocations.
        const relocs = try arena.alloc(types.Reloc, a.fixups.len);
        var n: usize = 0;
        for (0..a.fixups.len) |i| {
            const f = a.fixups.at(@intCast(i));
            a.line = f.line;
            if (try a.resolve(f, sections)) |r| {
                relocs[n] = r;
                n += 1;
            }
        }
        // Jumps have theirs in themselves.
        const jumps = try a.jumpRelocs(sections);
        const all = try arena.alloc(types.Reloc, n + jumps.len);
        @memcpy(all[0..n], relocs[0..n]);
        @memcpy(all[n..], jumps);
        std.sort.block(types.Reloc, all, {}, struct {
            fn less(_: void, x: types.Reloc, y: types.Reloc) bool {
                return if (x.section != y.section) x.section < y.section else x.offset < y.offset;
            }
        }.less);
        {
            var k: usize = 0;
            for (sections, 0..) |*o, i| {
                const start = k;
                while (k < all.len and all[k].section == i) k += 1;
                o.first_reloc = @intCast(start);
                o.reloc_count = @intCast(k - start);
            }
        }
        const symbols = try a.collectSymbols();
        const more: types.Wasm = if (a.arch().isWasm()) try wasm.collect(a, symbols, sections) else .{};
        for (all) |*r| {
            switch (r.target) {
                .symbol => |x| {
                    const s = a.symbols.at(x);
                    if (s.out == none) return a.fail("a relocation needs '{s}', which has been redefined", .{s.name});
                    r.target = .{ .symbol = s.out };
                },
                else => {},
            }
            if (r.minus) |x| r.minus = a.symbols.at(x).out;
        }
        return .{
            .sections = sections,
            .symbols = symbols,
            .relocs = all,
            .flags = a.flags | @as(u32, @intFromBool(a.atoms and a.macho())),
            .platform = a.platform,
            .min_version = a.min_version,
            .sdk_version = a.sdk_version,
            .file = a.file,
            .wasm = more,
        };
    }
    fn fillSection(a: *Asm, s: *Section, out: []u8) Error!void {
        var c = s.chain;
        while (c != none) : (c = a.chains.at(c).next) {
            var i = a.chains.at(c).first;
            while (i != none) : (i = a.frags.at(i).next) {
                const f = a.frags.at(i);
                const b = out[@intCast(f.addr)..][0..@intCast(f.size)];
                a.line = f.line;
                switch (f.kind) {
                    .data, .later => @memcpy(b, f.ptr[0..f.len]),
                    .@"align" => if (f.flag) switch (a.arch()) {
                        .x86_64, .x86 => x86.nops(b),
                        .aarch64 => arm64.nops(b),
                        .riscv64, .riscv32 => riscv.nops(b, a.rv_compressed),
                        .s390x => s390x.nops(b),
                        .mips, .mipsel, .mips64, .mips64el => @memset(b, 0),
                        .loongarch64, .loongarch32 => loongarch.nops(b),
                        .arm, .thumb => arm.nops(b, f.cc != 0, a.codeOrder()),
                        .powerpc64, .powerpc64le, .powerpc, .powerpcle => powerpc.nops(b, a.target.isBig()),
                        .sparc64, .sparc => sparc64.nops(b),
                        .avr => @memset(b, 0),
                        .m68k => m68k.nops(b),
                        .bpfel, .bpfeb => bpf.nops(b),
                        .wasm32, .wasm64 => @memset(b, 1),
                    } else {
                        const v: u64 = if (f.expr == none) 0 else @bitCast(a.constOf(f.expr) orelse 0);
                        repeat(b, v, f.width, a.target.isBig());
                    },
                    .fill, .org => repeat(b, f.value, f.width, a.target.isBig()),
                    .jump => if (a.arch().isArm32()) arm.putJump(b, f, a.codeOrder()) else if (a.arch() == .m68k) m68k.putJump(b, f) else x86.putJump(b, f.cc, f.flag),
                    .uleb, .sleb => {
                        const v = (try a.eval(f.expr)).off;
                        var u: u64 = @bitCast(v);
                        var x = v;
                        for (b, 0..) |*p, k| {
                            p.* = @intCast(if (f.kind == .uleb) u & 127 else @as(u64, @bitCast(x & 127)));
                            u >>= 7;
                            x >>= 7;
                            if (k + 1 < b.len) p.* |= 128;
                        }
                    },
                }
            }
        }
    }
    fn repeat(b: []u8, v: u64, width: u8, big: bool) void {
        var x: [8]u8 = undefined;
        std.mem.writeInt(u64, &x, v, .little);
        // A rest that is no whole element comes first, as zeros.
        const w: usize = @max(width, 1);
        const lead = b.len % w;
        @memset(b[0..lead], 0);
        for (b[lead..], 0..) |*p, i| {
            const k = if (big) w - 1 - (i % w) else i % w;
            p.* = if (k < 8) x[k] else 0;
        }
    }
    fn checkEmpty(a: *Asm, s: *Section) Error!void {
        var c = s.chain;
        while (c != none) : (c = a.chains.at(c).next) {
            var i = a.chains.at(c).first;
            while (i != none) : (i = a.frags.at(i).next) {
                const f = a.frags.at(i);
                a.line = f.line;
                const zero = switch (f.kind) {
                    .data => for (f.ptr[0..f.len]) |x| {
                        if (x != 0) break false;
                    } else true,
                    .@"align", .fill, .org => f.value == 0 or f.kind == .@"align",
                    else => false,
                };
                if (!zero) return a.fail("contents in section '{s}', which has none", .{s.out.name});
            }
        }
    }

    /// Changes the bytes and returns null, or says which relocation is needed.
    fn resolve(a: *Asm, f: *const Fixup, sections: []types.Section) Error!?types.Reloc {
        const sec = a.sectionOfFrag(f.frag);
        const place = a.frags.at(f.frag).addr + f.at;
        const s = &sections[sec];
        if (f.kind == .raw) {
            if (a.arch().isWasm()) return a.unsupported(".reloc is not supported for WebAssembly", .{});
            const v = try a.eval(f.expr);
            const r = try a.reference(v, sec, false);
            return .{ .section = sec, .offset = place, .kind = f.aux32, .target = r.target, .addend = r.addend };
        }
        if (s.nobits) return a.fail("contents in section '{s}', which has none", .{s.name});
        const b = @constCast(s.bytes)[@intCast(place)..][0..f.kind.size()];
        if (a.arch().isWasm()) return wasm.resolve(a, f, b, sec, place);
        var v = try a.eval(f.expr);
        v.off +%= f.adj;
        a.aux_now = f.aux;
        switch (try a.settle(&v, f.kind, sec, place)) {
            .number => |x| {
                try a.patch(f, b, x, v.mod);
                return null;
            },
            .reloc => |k| {
                const ref = try a.reference(v, sec, k.by_symbol);
                return .{
                    .section = sec,
                    .offset = place,
                    .kind = k.kind,
                    .special = k.special,
                    .target = ref.target,
                    .addend = ref.addend,
                    .minus = if (k.minus) v.minus else null,
                };
            },
        }
    }

    pub const Relocation = struct {
        kind: u32,
        special: types.Special = .none,
        /// The relocation is about the symbol, not about an address: GOT, PLT, thread-local.
        by_symbol: bool = false,
        minus: bool = false,
    };
    const Settled = union(enum) { number: i64, reloc: Relocation };

    fn settle(a: *Asm, v: *Value, kind0: Fix, sec: u32, place: u64) Error!Settled {
        var kind = kind0;
        if (v.minus != none) {
            // `a - .` and `a - label` are relative to the place when the label is in this section.
            const m = a.locate(v.minus);
            const relative: ?Fix = switch (kind) {
                .d8, .x_abs8 => .p8,
                .d16, .x_abs16 => .p16,
                .d32, .x_abs32, .x_abs32s => .p32,
                .d64, .x_abs64 => .p64,
                .m_movw => .m_movw_rel,
                .m_movt => .m_movt_rel,
                .t_movw => .t_movw_rel,
                .t_movt => .t_movt_rel,
                .p_d16 => .p_r16,
                else => null,
            };
            if (relative != null and m != null and a.sectionOfFrag(m.?.frag) == sec and !(a.macho() and a.arch() != .x86)) {
                v.off +%= @as(i64, @bitCast(place)) -% a.addressOf(m.?);
                v.minus = none;
                kind = relative.?;
            } else if (a.macho() and (kind == .d32 or kind == .d64)) {
                if (v.mod != .none and v.mod != .got) return a.fail("the expression is too complex", .{});
                if (v.plus == none) return a.fail("a negative address cannot be relocated", .{});
                // Mach-O has a pair of relocations for this. The second symbol must have a name.
                const at = a.symbols.at(v.minus);
                if (at.temporary) {
                    const x = m orelse return a.fail("'{s}' is not defined", .{at.name});
                    const atom = a.atomName(x);
                    if (atom == none) return a.fail("a difference needs a symbol before its second label", .{});
                    const t = a.symbols.at(atom);
                    v.off -%= a.addressOf(x) -% a.addressOf(.{ .frag = t.frag, .off = t.off });
                    v.minus = atom;
                }
                a.symbols.at(v.minus).needed = true;
                return .{ .reloc = .{ .kind = try a.dataReloc(kind, v.mod, false), .minus = true, .by_symbol = v.mod != .none } };
            } else {
                return a.fail("the distance to '{s}' is not known here", .{a.symbols.at(v.minus).name});
            }
        }
        if (v.plus == none and !kind.relative()) {
            switch (kind) {
                .secrel32, .secidx, .imgrel32, .symidx => return a.fail("a symbol is needed", .{}),
                else => return .{ .number = v.off },
            }
        }
        // `.long _GLOBAL_OFFSET_TABLE_-.` has a relocation of its own.
        if (a.arch() == .x86 and kind == .p32 and v.mod == .none and v.plus != none and eql(u8, a.symbols.at(v.plus).name, "_GLOBAL_OFFSET_TABLE_")) v.mod = .gotpc;
        if (kind == .z_pc32dbl and v.mod == .none and v.plus != none and eql(u8, a.symbols.at(v.plus).name, "_GLOBAL_OFFSET_TABLE_")) v.mod = .gotpc;
        const whole = v.mod == .none or v.mod == .lower16 or v.mod == .upper16;
        if (kind.relative() and v.plus != none and whole and kind != .a_adrp) {
            if (a.locate(v.plus)) |x| if (a.sectionOfFrag(x.frag) == sec) {
                const s = a.symbols.at(v.plus);
                const near = if (a.arch().isArm32())
                    arm.known(a, kind, s)
                else if (a.macho() and a.atoms)
                    a.sameAtom(x, a.placeAt(x.frag, place))
                else
                    s.binding == .local or (a.macho() and s.binding != .weak);
                // A function with a second entry: the linker knows which one is meant.
                if (near and s.kind != .ifunc and !(a.arch().isPpc() and s.other != 0)) return .{ .number = a.addressOf(x) +% v.off -% @as(i64, @bitCast(place)) };
            };
        }
        switch (kind) {
            .d8, .d16, .d32, .d64, .p8, .p16, .p32, .p64, .secrel32, .secidx, .imgrel32, .symidx => {
                switch (kind) {
                    .secrel32 => return .{ .reloc = .{ .kind = 0, .special = .secrel32 } },
                    .secidx => return .{ .reloc = .{ .kind = 0, .special = .secidx } },
                    .imgrel32 => return .{ .reloc = .{ .kind = 0, .special = .imgrel32 } },
                    .symidx => return .{ .reloc = .{ .kind = 0, .special = .symidx, .by_symbol = true } },
                    else => {},
                }
                if (a.macho() and a.sections.at(sec).synthetic and kind.relative() and v.mod == .none and v.plus != none and a.locate(v.plus) != null)
                    return .{ .reloc = .{ .kind = if (kind == .p64) 8 else 4, .special = .in_place } };
                if (a.coff()) {
                    if (v.mod == .imgrel and kind == .d32) return .{ .reloc = .{ .kind = 0, .special = .imgrel32 } };
                    if (v.mod == .secrel32 and kind == .d32) return .{ .reloc = .{ .kind = 0, .special = .secrel32 } };
                }
                const by_symbol = v.mod != .none;
                // Mach-O counts from the end of the four bytes here: `x@GOTPCREL+4` is the distance itself.
                if (a.macho() and v.mod == .gotpcrel and kind == .d32) v.off -%= 4;
                return .{ .reloc = .{ .kind = try a.dataReloc(kind, v.mod, by_symbol), .by_symbol = by_symbol } };
            },
            else => {},
        }
        return .{ .reloc = switch (a.arch()) {
            .x86_64, .x86 => try x86.relocation(a, kind, v.mod),
            .aarch64 => try arm64.relocation(a, kind, v.mod, a.aux_now),
            .riscv64, .riscv32 => try riscv.relocation(a, kind, v.mod),
            .s390x => try s390x.relocation(a, kind, v.mod),
            .mips, .mipsel, .mips64, .mips64el => try mips.relocation(a, kind, v.mod),
            .loongarch64, .loongarch32 => try loongarch.relocation(a, kind, v.mod),
            .arm, .thumb => try arm.relocation(a, kind, v.mod, a.aux_now),
            .powerpc64, .powerpc64le, .powerpc, .powerpcle => try powerpc.relocation(a, kind, v.mod),
            .sparc64, .sparc => try sparc64.relocation(a, kind, v.mod, a.aux_now),
            .avr => try avr.relocation(a, kind, v.mod),
            .m68k => try m68k.relocation(a, kind, v.mod),
            .bpfel, .bpfeb => try bpf.relocation(a, kind, v.mod),
            .wasm32, .wasm64 => return a.fail("there is no such relocation", .{}),
        } };
    }

    fn dataReloc(a: *Asm, kind: Fix, mod: Mod, _: bool) Error!u32 {
        return switch (a.arch()) {
            .x86_64, .x86 => x86.dataReloc(a, kind, mod),
            .aarch64 => arm64.dataReloc(a, kind, mod),
            .riscv64, .riscv32 => riscv.dataReloc(a, kind, mod),
            .s390x => s390x.dataReloc(a, kind, mod),
            .mips, .mipsel, .mips64, .mips64el => mips.dataReloc(a, kind, mod),
            .loongarch64, .loongarch32 => loongarch.dataReloc(a, kind, mod),
            .arm, .thumb => arm.dataReloc(a, kind, mod),
            .powerpc64, .powerpc64le, .powerpc, .powerpcle => powerpc.dataReloc(a, kind, mod),
            .sparc64, .sparc => sparc64.dataReloc(a, kind, mod),
            .avr => avr.dataReloc(a, kind, mod),
            .m68k => m68k.dataReloc(a, kind, mod),
            .bpfel, .bpfeb => bpf.dataReloc(a, kind, mod),
            .wasm32, .wasm64 => a.fail("there is no such relocation", .{}),
        };
    }

    pub const Reference = struct { target: types.Ref, addend: i64 };
    /// Which symbol or section a relocation names.
    pub fn reference(a: *Asm, v: Value, sec: u32, by_symbol: bool) Error!Reference {
        _ = sec;
        if (v.plus == none) return .{ .target = .none, .addend = v.off };
        var i = v.plus;
        var off = v.off;
        // A local name for something else stands for that.
        var s = a.symbols.at(i);
        while (s.state == .value and (s.binding == .local or (!a.elf() and !s.binding_set))) {
            const w = try a.eval(s.expr);
            if (w.plus == none) return .{ .target = .none, .addend = off +% w.off };
            if (w.minus != none or w.mod != .none) return a.fail("'{s}' is too complex for a relocation", .{s.name});
            i = w.plus;
            off +%= w.off;
            s = a.symbols.at(i);
        }
        if (!by_symbol and s.state == .label) {
            const x = Loc{ .frag = s.frag, .off = s.off, .seq = s.seq };
            const home = a.sectionOfFrag(s.frag);
            const o = &a.sections.at(home).out;
            switch (a.target.format) {
                .elf => {
                    const merge = o.flags & 0x10 != 0;
                    const special = s.kind == .tls or s.kind == .ifunc or s.thumb or (a.arch().isRiscv() and !s.temporary);
                    if (s.binding == .local and !merge and !special and s.other == 0)
                        return .{ .target = .{ .section = home }, .addend = off +% a.addressOf(x) };
                },
                .coff => if (s.temporary and s.binding == .local) {
                    return .{ .target = .{ .section = home }, .addend = off +% a.addressOf(x) };
                },
                .macho => if (s.temporary) {
                    // The atom it is in, and the way from there.
                    const address = a.addressOf(x);
                    const atom = a.atomName(x);
                    if (atom == none) return .{ .target = .{ .section = home }, .addend = off +% address };
                    const t = a.symbols.at(atom);
                    t.needed = true;
                    return .{ .target = .{ .symbol = atom }, .addend = off +% address -% a.addressOf(.{ .frag = t.frag, .off = t.off }) };
                },
            }
        }
        s.needed = true;
        if (s.name.len == 0) {
            const x = a.locate(i) orelse return a.fail("a numeric label is not defined", .{});
            return .{ .target = .{ .section = a.sectionOfFrag(x.frag) }, .addend = off +% a.addressOf(x) };
        }
        return .{ .target = .{ .symbol = i }, .addend = off };
    }

    fn jumpRelocs(a: *Asm, sections: []types.Section) Error![]types.Reloc {
        var list: []types.Reloc = &.{};
        for (0..2) |pass| {
            var n: usize = 0;
            for (0..a.frags.len) |i| {
                const f = a.frags.at(@intCast(i));
                if (f.kind != .jump) continue;
                a.line = f.line;
                const sec = a.chains.at(f.chain).section;
                const is_arm = a.arch().isArm32();
                const is_m68k = a.arch() == .m68k;
                const width: u32 = if (is_arm) @intCast(f.size) else if (is_m68k) m68k.jumpWidth(f) else if (!f.flag) 1 else if (a.x86Code16()) 2 else 4;
                const place = f.addr + f.size - width;
                var v = try a.eval(f.expr);
                // The 68020 counts from behind the first word.
                v.off -%= if (is_arm) 4 else if (is_m68k) @intFromBool(width == 1) else width;
                const kind: Fix = if (is_arm) arm.jumpFix(f) else if (is_m68k) m68k.jumpFix(f) else if (f.flag) .x_jmp32 else .x_rel8;
                a.aux_now = 0;
                switch (try a.settle(&v, kind, sec, place)) {
                    .number => |x| if (pass == 1) {
                        const b = @constCast(sections[sec].bytes)[@intCast(place)..][0..width];
                        const fx: Fixup = .{ .frag = @intCast(i), .at = 0, .kind = kind, .expr = f.expr, .line = f.line };
                        try a.patch(&fx, b, x, v.mod);
                    },
                    .reloc => |k| {
                        if (pass == 1) {
                            const ref = try a.reference(v, sec, k.by_symbol);
                            list[n] = .{ .section = sec, .offset = place, .kind = k.kind, .special = k.special, .target = ref.target, .addend = ref.addend };
                        }
                        n += 1;
                    },
                }
            }
            if (pass == 0) list = try a.arena.alloc(types.Reloc, n);
        }
        return list;
    }
    fn x86Code16(a: *Asm) bool {
        _ = a;
        return false;
    }

    /// Puts a number into the bytes of a fixup.
    fn patch(a: *Asm, f: *const Fixup, b: []u8, number_: i64, mod: Mod) Error!void {
        const x = if (a.arch() == .avr) avr.piece(mod, number_) else number_;
        const order: std.lang.Endian = if (a.target.isBig()) .big else .little;
        if (a.arch() == .m68k) try m68k.check(a, f, x);
        switch (f.kind) {
            .d8, .p8, .x_abs8 => {
                if (x < -128 or x > 255) return a.fail("{d} does not fit in a byte", .{x});
                b[0] = @truncate(@as(u64, @bitCast(x)));
            },
            .x_rel8 => {
                if (x < -128 or x > 127) return a.fail("the target of this jump is too far away", .{});
                b[0] = @truncate(@as(u64, @bitCast(x)));
            },
            .d16, .p16, .x_abs16, .x_rel16 => {
                if (x < -0x8000 or x > 0xffff) return a.fail("{d} does not fit in 2 bytes", .{x});
                std.mem.writeInt(u16, b[0..2], @truncate(@as(u64, @bitCast(x))), order);
            },
            .d32, .p32, .x_abs32 => {
                if (x < -0x8000_0000 or x > 0xffff_ffff) return a.fail("{d} does not fit in 4 bytes", .{x});
                std.mem.writeInt(u32, b[0..4], @truncate(@as(u64, @bitCast(x))), order);
            },
            .x_abs32s, .x_rip32, .x_rip32_relax, .x_rip32_rex_relax, .x_call32, .x_jmp32 => {
                if (b.len == 2) return std.mem.writeInt(u16, b[0..2], @truncate(@as(u64, @bitCast(x))), order);
                if (x < -0x8000_0000 or x > 0x7fff_ffff) return a.fail("{d} does not fit in 4 bytes with a sign", .{x});
                std.mem.writeInt(u32, b[0..4], @truncate(@as(u64, @bitCast(x))), order);
            },
            .d64, .p64, .x_abs64 => std.mem.writeInt(u64, b[0..8], @bitCast(x), order),
            else => switch (a.arch()) {
                .aarch64 => try arm64.patch(a, f, b, x, mod),
                .riscv64, .riscv32 => try riscv.patch(a, f, b, x, mod),
                .s390x => try s390x.patch(a, f, b, x, mod),
                .mips, .mipsel, .mips64, .mips64el => try mips.patch(a, f, b, x, mod),
                .loongarch64, .loongarch32 => try loongarch.patch(a, f, b, x, mod),
                .arm, .thumb => try arm.patch(a, f, b, x, mod),
                .powerpc64, .powerpc64le, .powerpc, .powerpcle => try powerpc.patch(a, f, b, x, mod),
                .sparc64, .sparc => try sparc64.patch(a, f, b, x, mod),
                .avr => try avr.patch(a, f, b, x, mod),
                .bpfel, .bpfeb => try bpf.patch(a, f, b, x, mod),
                else => return a.fail("the value cannot be put here", .{}),
            },
        }
    }

    // ---------------------------------------------------------------- the symbol table

    fn collectSymbols(a: *Asm) Error![]const types.Symbol {
        // What is still pointed at by a kept symbol is needed as well.
        const extra = a.versions.len;
        const list = try a.arena.alloc(types.Symbol, a.symbols.len + extra);
        var n: u32 = 0;
        for (0..a.versions.len) |i| {
            const v = a.versions.at(@intCast(i));
            const s = a.symbols.at(v.sym);
            if (s.state == .undefined or !v.keep) s.dropped = true;
        }
        // Local ones first, as ELF wants them.
        for (0..2) |round| for (0..a.symbols.len) |k| {
            const s = a.symbols.at(@intCast(k));
            if (s.old or s.name.len == 0 or s.weakref) continue;
            if (!s.known and !s.needed and !s.binding_set) continue;
            if (s.temporary and !s.needed) continue;
            if (s.state == .undefined and !s.needed and !s.binding_set and (s.class == 0 or a.elf())) {
                // Only named by a directive such as .type, or by an expression that became a number.
                continue;
            }
            // `memcpy = other`: only what this file says to the assembler. `reference` names the other one.
            if (s.state == .value and !s.binding_set and !s.needed and a.isOutside(@intCast(k))) continue;
            var o = try a.outSymbol(@intCast(k));
            if (s.version_local) o.binding = .local;
            if (s.version_hidden) o.visibility = .hidden;
            if (@intFromBool(o.binding != .local) != round) continue;
            if (s.dropped) {
                // Its version takes its place.
                s.out = none;
                continue;
            }
            s.out = n;
            list[n] = o;
            n += 1;
        };
        for (0..a.versions.len) |i| {
            const v = a.versions.at(@intCast(i));
            const s = a.symbols.at(v.sym);
            var o = try a.outSymbol(v.sym);
            // name@@@V: one @ when it is not defined here, two when it is.
            o.name = v.name;
            if (std.mem.indexOf(u8, v.name, "@@@")) |p| {
                const keep: usize = if (s.state == .undefined) 1 else 2;
                const m = try a.arena.alloc(u8, v.name.len - 3 + keep);
                @memcpy(m[0 .. p + keep], v.name[0 .. p + keep]);
                @memcpy(m[p + keep ..], v.name[p + 3 ..]);
                o.name = m;
            }
            if (o.binding == .local) o.binding = .global;
            if (s.dropped and s.out == none) s.out = n;
            list[n] = o;
            n += 1;
        }
        const out = list[0..n];
        for (out) |*o| if (o.fallback) |x| {
            const f = a.symbols.at(x).out;
            o.fallback = if (f == none) null else f;
        };
        return out;
    }

    /// Whether symbol `i` stands for one that this file does not have.
    fn isOutside(a: *Asm, first: u32) bool {
        var i = first;
        for (0..100) |_| {
            const s = a.symbols.at(i);
            if (s.state != .value) return s.state == .undefined;
            const saved = a.diag.*;
            const v = a.eval(s.expr) catch {
                a.diag.* = saved;
                return false;
            };
            if (v.plus == none or v.minus != none or v.mod != .none) return false;
            i = v.plus;
        }
        return false;
    }
    fn outSymbol(a: *Asm, i: u32) Error!types.Symbol {
        const s = a.symbols.at(i);
        var o: types.Symbol = .{
            .name = s.name,
            .binding = s.binding,
            .kind = s.kind,
            .visibility = s.visibility,
            .size = s.size,
            .alignment = s.alignment,
            .other = s.other,
            .desc = s.desc,
            .class = s.class,
            .coff_type = s.coff_type,
            .fallback = if (s.fallback == none) null else s.fallback,
            .thumb = s.thumb,
        };
        a.line = s.line;
        if (a.elf()) o.class = 0;
        switch (s.state) {
            .undefined => {
                if (o.binding == .local) {
                    if (s.temporary and !a.loose) return a.fail("'{s}' is not defined", .{s.name});
                    o.binding = .global;
                }
            },
            .label => {
                o.place = .section;
                o.section = a.sectionOfFrag(s.frag);
                o.value = @bitCast(a.addressOf(.{ .frag = s.frag, .off = s.off }));
            },
            .common => {
                o.place = .common;
                if (o.binding == .local) o.binding = .global;
            },
            .value => {
                const v = try a.eval(s.expr);
                if (v.isConst()) {
                    o.place = .absolute;
                    o.value = @bitCast(v.off);
                } else if (a.locate(i)) |x| {
                    o.place = .section;
                    o.section = a.sectionOfFrag(x.frag);
                    o.value = @bitCast(a.addressOf(x));
                    // An alias is what it names, unless it says otherwise.
                    if (v.plus != none) {
                        const t = a.symbols.at(v.plus);
                        if (o.kind == .none) o.kind = t.kind;
                        if (o.size == 0 and s.size_expr == none) o.size = try a.sizeOf(t);
                        o.thumb = o.thumb or t.thumb;
                        if (o.coff_type == 0) o.coff_type = t.coff_type;
                    }
                } else if (a.coff() and s.binding == .weak and v.plus != none and v.minus == none and v.off == 0) {
                    o.place = .undefined;
                    o.fallback = v.plus;
                } else {
                    return a.fail("'{s}' stands for something outside of this file", .{s.name});
                }
            },
        }
        if (s.size_expr != none) o.size = try a.sizeOf(s);
        if (a.elf() and o.place == .section and a.sections.at(o.section).out.flags & 0x400 != 0) o.kind = .tls;
        return o;
    }
    fn sizeOf(a: *Asm, s: *const Sym) Error!u64 {
        if (s.size_expr == none) return s.size;
        const atoms = a.atoms;
        a.atoms = false;
        defer a.atoms = atoms;
        const v = try a.eval(s.size_expr);
        if (!v.isConst() or v.off < 0) return a.fail("the size of '{s}' is not a number", .{s.name});
        return @intCast(v.off);
    }
};

/// Begins an assembly in `mem`.
pub fn init(o: types.Options, mem: []align(16) u8, diag: *types.Diag) Error!Asm {
    const t = o.target;
    var a: Asm = .{
        .target = t,
        .opt = o,
        .arena = .{ .buf = mem },
        .diag = diag,
        .comment = switch (t.arch) {
            .x86_64, .x86, .riscv64, .riscv32, .loongarch64, .loongarch32, .s390x => '#',
            .mips, .mipsel, .mips64, .mips64el, .powerpc64, .powerpc64le, .powerpc, .powerpcle => '#',
            .sparc64, .sparc => '!',
            .avr => ';',
            .m68k => '|',
            .wasm32, .wasm64, .bpfel, .bpfeb => '#',
            .aarch64 => if (t.format == .macho) ';' else 0,
            .arm, .thumb => '@',
        },
        .separator = if (t.arch == .aarch64 and t.format == .macho) 0 else if (t.arch == .avr) '$' else ';',
        .intel = o.intel,
        .code32 = t.arch == .x86,
        .arm = .{ .thumb = t.arch == .thumb, .thumb1 = t.thumb != .all, .base8 = t.thumb == .v8m_base },
    };
    if (t.format == .macho and (t.arch == .x86)) return a.unsupported("32-bit Mach-O is not supported", .{});
    if (t.format != .elf and t.arch == .s390x) return a.unsupported("s390x has only ELF", .{});
    if (t.arch.isMips()) {
        if (t.format != .elf) return a.unsupported("MIPS has only ELF", .{});
        a.flags = mips.flags(t.arch, t.release6);
        a.mips.now.six = t.release6;
        if (o.pic) {
            a.mips.now.pic = true;
            a.flags |= 6;
        }
    }
    if (t.format != .elf and (t.arch.isRiscv() or t.arch.isLoong())) return a.unsupported("this processor has only ELF", .{});
    if (t.format != .elf and t.arch.isArm32()) return a.unsupported("32-bit ARM has only ELF", .{});
    if (t.format != .elf and t.arch.isPpc()) return a.unsupported("PowerPC has only ELF", .{});
    if (t.format != .elf and t.arch.isSparc()) return a.unsupported("SPARC has only ELF", .{});
    if (t.arch == .sparc and t.v8plus) a.flags = 0x100;
    if (t.format != .elf and t.arch == .m68k) return a.unsupported("68020 has only ELF", .{});
    if (t.format != .elf and t.arch.isWasm()) return a.unsupported("WebAssembly has one format", .{});
    if (t.arch.isBpf()) {
        if (t.format != .elf) return a.unsupported("BPF has only ELF", .{});
        // Nobody walks its stack, and there is no relocation for such a table.
        a.eh_frame = false;
        a.flags = switch (t.bpf) {
            .kernel, .sbpf0 => 0,
            .sbpf1 => 1,
            .sbpf2 => 2,
            .sbpf3 => 3,
        };
    }
    if (t.arch == .avr) {
        if (t.format != .elf) return a.unsupported("AVR has only ELF", .{});
        a.flags = 2;
    }
    try directives.start(&a);
    return a;
}
