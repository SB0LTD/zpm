//! Instructions of SPARC V9: all of a problem program, with the older names, and of the visual
//! extensions what compilers use. No privileged instructions but the ones that end a trap.
//!
//! For 32 bits (`.sparc`) they are the same words: whether the processor is a V8, which knows only
//! the older ones, is not looked at.
//!
//! `table` lists them by the shape of their operands, each as name:opcode.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Mod = core.Mod;
const none = types.none;
const eql = std.mem.eql;

const F = enum {
    three, // rs1, rs2 or 13 bits, rd
    shift, // rs1, rs2 or 6 bits, rd; from 0x1000 on of 64 bits
    unary, // rs2 or 13 bits, rd
    load, // [address], rd
    store, // rd, [address]
    load_alt, // [rs1+rs2] space, rd or [rs1+13 bits] %asi, rd
    store_alt,
    cas_alt, // [rs1] space, rs2, rd
    cas, // [rs1], rs2, rd; space and all in the opcode
    ss, // floats: rs2, rd, by size
    dd,
    qq,
    ds, // from a double to a single
    sd,
    dq,
    qd,
    sq,
    qs,
    sss, // rs1, rs2, rd
    ddd,
    qqq,
    ssd,
    ddq,
    ssss, // rs1, rs2, rs3, rd
    dddd,
    cmp_s, // perhaps %fccN, rs1, rs2
    cmp_d,
    cmp_q,
    // The visual extensions
    v_ddd,
    v_sss,
    v_dd,
    v_ss,
    v_ddg, // rd is a general register
    v_ggg,
    v_ggd,
    v_gg,
    v_dg,
    v_sg,
    v_gd,
    v_gs,
    v_d, // rd
    v_s,
    fixed,
};
const table = [_]struct { F, []const u8 }{
    .{ .three, "add:00 and:01 or:02 xor:03 sub:04 andn:05 orn:06 xnor:07 addc:08 addx:08 mulx:09 umul:0a smul:0b subc:0c subx:0c udivx:0d udiv:0e sdiv:0f sdivx:2d " ++
        "addcc:10 andcc:11 orcc:12 xorcc:13 subcc:14 andncc:15 orncc:16 xnorcc:17 addccc:18 addxcc:18 umulcc:1a smulcc:1b subccc:1c subxcc:1c udivcc:1e sdivcc:1f " ++
        "taddcc:20 tsubcc:21 taddcctv:22 tsubcctv:23 mulscc:24" },
    .{ .shift, "sll:025 srl:026 sra:027 sllx:125 srlx:126 srax:127" },
    .{ .unary, "popc:2e" },
    .{ .load, "lduw:00 ldub:01 lduh:02 ldsw:08 ldsb:09 ldsh:0a ldstub:0d swap:0f" },
    .{ .store, "stw:04 stuw:04 stsw:04 stb:05 stub:05 stsb:05 sth:06 stuh:06 stsh:06" },
    .{ .load_alt, "lduwa:10 lduba:11 lduha:12 ldda:13 ldswa:18 ldsba:19 ldsha:1a ldxa:1b ldstuba:1d swapa:1f lda:10" },
    .{ .store_alt, "stwa:14 stba:15 stha:16 stda:17 stxa:1e sta:14" },
    .{ .cas_alt, "casa:3c casxa:3e" },
    .{ .cas, "cas:3c80 casx:3e80 casl:3c88 casxl:3e88" },
    .{ .ss, "fmovs:01 fnegs:05 fabss:09 fsqrts:29 fitos:c4 fstoi:d1" },
    .{ .dd, "fmovd:02 fnegd:06 fabsd:0a fsqrtd:2a fdtox:82 fxtod:88" },
    .{ .qq, "fmovq:03 fnegq:07 fabsq:0b fsqrtq:2b" },
    .{ .ds, "fxtos:84 fdtos:c6 fdtoi:d2" },
    .{ .sd, "fstox:81 fitod:c8 fstod:c9" },
    .{ .dq, "fxtoq:8c fdtoq:ce" },
    .{ .qd, "fqtox:83 fqtod:cb" },
    .{ .sq, "fitoq:cc fstoq:cd" },
    .{ .qs, "fqtos:c7 fqtoi:d3" },
    .{ .sss, "fadds:41 fsubs:45 fmuls:49 fdivs:4d" },
    .{ .ddd, "faddd:42 fsubd:46 fmuld:4a fdivd:4e" },
    .{ .qqq, "faddq:43 fsubq:47 fmulq:4b fdivq:4f" },
    .{ .ssd, "fsmuld:69" },
    .{ .ddq, "fdmulq:6e" },
    .{ .ssss, "fmadds:1 fmsubs:5 fnmsubs:9 fnmadds:d" },
    .{ .dddd, "fmaddd:2 fmsubd:6 fnmsubd:a fnmaddd:e" },
    .{ .cmp_s, "fcmps:51 fcmpes:55" },
    .{ .cmp_d, "fcmpd:52 fcmped:56" },
    .{ .cmp_q, "fcmpq:53 fcmpeq:57" },
    .{ .v_ddd, "faligndata:048 fpadd16:050 fpadd32:052 fpsub16:054 fpsub32:056 fandd:070 fand:070 fxor:06c for:07c fnand:06e fnor:062 fxnor:072 fandnot1:068 fandnot2:064 fornot1:07a fornot2:076 " ++
        "bshuffle:04c fmul8ulx16:037 fmul8sux16:036 pdist:03e fpadd64:042 fpsub64:046" },
    .{ .v_sss, "fpadd16s:051 fpadd32s:053 fpsub16s:055 fpsub32s:057 fands:071 fxors:06d fors:07d fnands:06f fnors:063 fxnors:073 fandnot1s:069 fandnot2s:065 fornot1s:07b fornot2s:077" },
    .{ .v_dd, "fsrc1:074 fsrc2:078 fnot1:06a fnot2:066" },
    .{ .v_ss, "fsrc1s:075 fsrc2s:079 fnot1s:06b fnot2s:067" },
    .{ .v_ddg, "fcmpgt16:028 fcmpgt32:02c fcmple16:020 fcmple32:024 fcmpne16:022 fcmpne32:026 fcmpeq16:02a fcmpeq32:02e" },
    .{ .v_ggg, "edge8:000 edge8l:002 edge16:004 edge16l:006 edge32:008 edge32l:00a array8:010 array16:012 array32:014 alignaddr:018 alignaddrl:01a bmask:019 addxc:011 addxccc:013 umulxhi:016" },
    .{ .v_gg, "lzcnt:017 lzd:017" },
    .{ .v_dg, "movdtox:110" },
    .{ .v_sg, "movstouw:111 movstosw:113" },
    .{ .v_gd, "movxtod:118" },
    .{ .v_gs, "movwtos:119" },
    .{ .v_d, "fzero:060 fone:07e" },
    .{ .v_s, "fzeros:061 fones:07f" },
    .{ .fixed, "nop:01000000 ret:81c7e008 retl:81c3e008 flushw:81580000 stbar:8143c000 done:81f00000 retry:83f00000 saved:81880000 restored:83880000" },
};

const Name = struct { []const u8, u4 };
/// Conditions of whole numbers and of floats, and their numbers; the first in each has no name
/// of its own in a jump.
const int_conds = [_]Name{
    .{ "", 8 },  .{ "a", 8 },  .{ "n", 0 },   .{ "ne", 9 },  .{ "nz", 9 }, .{ "e", 1 },    .{ "z", 1 },
    .{ "g", 10 }, .{ "le", 2 }, .{ "ge", 11 }, .{ "l", 3 },   .{ "gu", 12 }, .{ "leu", 4 }, .{ "cc", 13 },
    .{ "geu", 13 }, .{ "cs", 5 }, .{ "lu", 5 }, .{ "pos", 14 }, .{ "neg", 6 }, .{ "vc", 15 }, .{ "vs", 7 },
};
const float_conds = [_]Name{
    .{ "", 8 },   .{ "a", 8 },  .{ "n", 0 },   .{ "u", 7 },   .{ "g", 6 },   .{ "ug", 5 }, .{ "l", 4 },
    .{ "ul", 3 }, .{ "lg", 2 }, .{ "ne", 1 },  .{ "nz", 1 },  .{ "e", 9 },   .{ "z", 9 },  .{ "ue", 10 },
    .{ "ge", 11 }, .{ "uge", 12 }, .{ "le", 13 }, .{ "ule", 14 }, .{ "o", 15 },
};
/// Of a register against 0.
const reg_conds = [_]Name{ .{ "z", 1 }, .{ "e", 1 }, .{ "lez", 2 }, .{ "lz", 3 }, .{ "nz", 5 }, .{ "ne", 5 }, .{ "gz", 6 }, .{ "gez", 7 } };
fn condition(list: []const Name, w: []const u8) ?u32 {
    for (list) |c| if (eql(u8, c[0], w)) return c[1];
    return null;
}
/// What comes behind `%f` in "%fcc", "%icc"; as `movcc` counts them, all of floats first.
fn code(w: []const u8) ?u32 {
    if (eql(u8, w, "icc")) return 4;
    if (eql(u8, w, "xcc")) return 6;
    if (w.len == 4 and eql(u8, w[0..3], "fcc") and w[3] >= '0' and w[3] <= '3') return w[3] - '0';
    return null;
}

/// `%hi(x)` and the others: the relocation, and what a number becomes.
const Part = struct { []const u8, u8, Kind };
const Kind = enum {
    plain,
    /// Relative to the instruction.
    pc,
    /// Of a symbol, whatever its address: the GOT, thread-local storage.
    got,
    /// It only marks the instruction, for a linker that makes it faster.
    mark,
};
const parts = [_]Part{
    .{ "hi", 9, .plain },              .{ "lo", 12, .plain },             .{ "uhi", 34, .plain },            .{ "hh", 34, .plain },
    .{ "ulo", 35, .plain },            .{ "hm", 35, .plain },             .{ "lm", 36, .plain },             .{ "hix", 48, .plain },
    .{ "lox", 49, .plain },            .{ "h44", 50, .plain },            .{ "m44", 51, .plain },            .{ "l44", 52, .plain },
    .{ "h34", 85, .plain },            .{ "pc22", 17, .pc },              .{ "pc10", 16, .pc },              .{ "pc_hh22", 37, .pc },
    .{ "pc_hm10", 38, .pc },           .{ "pc_lm22", 39, .pc },           .{ "got22", 15, .got },            .{ "got10", 13, .got },
    .{ "got13", 14, .got },            .{ "hiplt22", 25, .got },          .{ "loplt10", 26, .got },          .{ "tgd_hi22", 56, .got },
    .{ "tgd_lo10", 57, .got },         .{ "tgd_add", 58, .mark },         .{ "tgd_call", 59, .mark },        .{ "tldm_hi22", 60, .got },
    .{ "tldm_lo10", 61, .got },        .{ "tldm_add", 62, .mark },        .{ "tldm_call", 63, .mark },       .{ "tldo_hix22", 64, .got },
    .{ "tldo_lox10", 65, .got },       .{ "tldo_add", 66, .mark },        .{ "tie_hi22", 67, .got },         .{ "tie_lo10", 68, .got },
    .{ "tie_ld", 69, .mark },          .{ "tie_ldx", 70, .mark },         .{ "tie_add", 71, .mark },         .{ "tle_hix22", 72, .got },
    .{ "tle_lox10", 73, .got },        .{ "gdop_hix22", 82, .got },       .{ "gdop_lox10", 83, .got },       .{ "gdop", 84, .mark },
    .{ "gdata_hix22", 80, .got },      .{ "gdata_lox10", 81, .got },
};
fn partOf(w: []const u8) ?*const Part {
    for (&parts) |*p| if (eql(u8, p[0], w)) return p;
    return null;
}

/// How a relocation puts a value into an instruction: which bits of it, and where they go.
const Field = struct { shift: u6 = 0, bits: u6, turned: bool = false, high: bool = false, check: enum { none, signed, unsigned } = .none };
fn field(number: u32) ?Field {
    return switch (number) {
        7, 18 => .{ .shift = 2, .bits = 30, .check = .signed },
        8 => .{ .shift = 2, .bits = 22, .check = .signed },
        41 => .{ .shift = 2, .bits = 19, .check = .signed },
        40 => .{ .shift = 2, .bits = 16, .check = .signed },
        9, 17 => .{ .shift = 10, .bits = 22 },
        12, 16 => .{ .bits = 10 },
        10 => .{ .bits = 22, .check = .unsigned },
        11 => .{ .bits = 13, .check = .signed },
        31 => .{ .bits = 11, .check = .signed },
        30 => .{ .bits = 10, .check = .signed },
        43 => .{ .bits = 7, .check = .unsigned },
        44 => .{ .bits = 5, .check = .unsigned },
        45 => .{ .bits = 6, .check = .unsigned },
        34, 37 => .{ .shift = 42, .bits = 22 },
        35, 38 => .{ .shift = 32, .bits = 10 },
        36, 39 => .{ .shift = 10, .bits = 22 },
        48 => .{ .shift = 10, .bits = 22, .turned = true },
        49 => .{ .bits = 10, .high = true },
        50 => .{ .shift = 22, .bits = 22 },
        51 => .{ .shift = 12, .bits = 10 },
        52 => .{ .bits = 12 },
        85 => .{ .shift = 12, .bits = 22 },
        else => null,
    };
}

const Found = struct { f: F, op: u32 };
fn find(w: []const u8) ?Found {
    if (w.len == 0) return null;
    for (&table) |*t| {
        const s = t[1];
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, s, i, w)) |at| {
            i = at + w.len;
            if ((at != 0 and s[at - 1] != ' ') or i >= s.len or s[i] != ':') continue;
            var op: u32 = 0;
            i += 1;
            while (i < s.len and s[i] != ' ') : (i += 1) op = (op << 4) | (std.fmt.charToDigit(s[i], 16) catch return null);
            return .{ .f = t[0], .op = op };
        }
    }
    return null;
}

fn small(w: []const u8, last: u32) ?u32 {
    if (w.len == 0 or w.len > 2 or (w.len == 2 and w[0] == '0')) return null;
    const n = std.fmt.parseInt(u32, w, 10) catch return null;
    return if (n <= last) n else null;
}
/// g1, o0, sp, r14
pub fn general(w: []const u8) ?u32 {
    if (eql(u8, w, "sp")) return 14;
    if (eql(u8, w, "fp")) return 30;
    if (w.len < 2) return null;
    return switch (w[0]) {
        'g' => small(w[1..], 7),
        'o' => 8 + (small(w[1..], 7) orelse return null),
        'l' => 16 + (small(w[1..], 7) orelse return null),
        'i' => 24 + (small(w[1..], 7) orelse return null),
        'r' => small(w[1..], 31),
        else => null,
    };
}
/// f0 to f63
pub fn float(w: []const u8) ?u32 {
    return if (w.len > 1 and w[0] == 'f') small(w[1..], 63) else null;
}
/// The number DWARF has for it.
pub fn dwarf(w: []const u8) ?u32 {
    if (general(w)) |n| return n;
    return if (float(w)) |n| 32 + n else small(w, 95);
}

/// The registers that `rd` and `wr` know, by number.
fn special(w: []const u8) ?u32 {
    const names = [_]struct { []const u8, u32 }{ .{ "y", 0 }, .{ "ccr", 2 }, .{ "asi", 3 }, .{ "tick", 4 }, .{ "pc", 5 }, .{ "fprs", 6 }, .{ "gsr", 19 }, .{ "stick", 24 } };
    for (names) |n| if (eql(u8, n[0], w)) return n[1];
    return if (w.len > 3 and eql(u8, w[0..3], "asr")) small(w[3..], 31) else null;
}

const Size = enum { s, d, q };
const Inst = struct {
    a: *Asm,
    l: *Lex,
    first: bool = true,
    /// What a relocation wants of the instruction, once it is there.
    fix: ?struct { e: u32, number: u8, pc: bool } = null,

    /// %fsr
    fn state(i: *Inst) bool {
        const save = i.l.i;
        if (i.l.eat('%') and eql(u8, i.l.word(), "fsr")) return true;
        i.l.i = save;
        return false;
    }
    fn comma(i: *Inst) Error!void {
        if (i.first) {
            i.first = false;
            return;
        }
        if (!i.l.eat(',')) return i.a.fail("an operand is missing", .{});
    }
    fn more(i: *Inst) bool {
        return if (i.first) !i.l.done() else i.l.peek() == ',';
    }
    /// The word behind a '%', if there is one and `f` knows it.
    fn try_(i: *Inst, comptime f: fn ([]const u8) ?u32) ?u32 {
        const save = i.l.i;
        if (i.l.eat('%')) if (f(i.l.word())) |n| return n;
        i.l.i = save;
        return null;
    }
    fn reg(i: *Inst) Error!u32 {
        try i.comma();
        return i.bareReg();
    }
    fn bareReg(i: *Inst) Error!u32 {
        return i.try_(general) orelse {
            const w = std.mem.trim(u8, i.l.rest(), " \t");
            return i.a.fail("not a register: '{s}'", .{w});
        };
    }
    /// A float register as an instruction names it: bit 5 of the number is the lowest one.
    fn freg(i: *Inst, size: Size) Error!u32 {
        try i.comma();
        return i.bareFloat(size);
    }
    fn bareFloat(i: *Inst, size: Size) Error!u32 {
        const n = i.try_(float) orelse {
            const w = std.mem.trim(u8, i.l.rest(), " \t");
            return i.a.fail("not a floating-point register: '{s}'", .{w});
        };
        if (size == .s) {
            if (n > 31) return i.a.fail("%f{d} is no register for 32 bits", .{n});
            return n;
        }
        if (n % @as(u32, if (size == .d) 2 else 4) != 0) return i.a.fail("%f{d} does not begin a register of this size", .{n});
        return (n & 31) | (n >> 5);
    }

    /// A number or `%hi(x)`, for a field with the relocation `plain`.
    fn value(i: *Inst, plain: u8) Error!u32 {
        const a = i.a;
        const l = i.l;
        var number = plain;
        var e: u32 = undefined;
        var pc = false;
        if (l.eat('%')) {
            const w = l.word();
            const p = partOf(w) orelse return a.fail("neither a register nor an operator: '%{s}'", .{w});
            if (p[2] == .mark) return a.fail("'%{s}' has no value", .{w});
            if (!l.eat('(')) return a.fail("missing '(' after '%{s}'", .{w});
            e = try a.expr(l);
            if (!l.eat(')')) return a.fail("missing ')' after '%{s}'", .{w});
            number = p[1];
            pc = p[2] == .pc;
            if (p[2] == .got) e = try a.node(.{ .op = .wrap, .a = e, .mod = .got });
            if (number == 9 or number == 12) {
                const x = try a.eval(e);
                if (x.plus != none and x.minus == none and x.mod == .none) {
                    if (eql(u8, a.symbols.at(x.plus).name, "_GLOBAL_OFFSET_TABLE_")) {
                        // Everybody means the distance from here.
                        number = if (number == 9) 17 else 16;
                        pc = true;
                    } else if (a.opt.pic) {
                        number = if (number == 9) 15 else 13;
                        e = try a.node(.{ .op = .wrap, .a = e, .mod = .got });
                    }
                }
            }
            // %lo(x)+8
            if (p[2] == .plain and (l.peek() == '+' or l.peek() == '-')) {
                const more_ = try a.expr(l);
                const v = try a.eval(e);
                const y = try a.eval(more_);
                if (!v.isConst() or !y.isConst()) return a.unsupported("a number behind '%{s}(...)' is not supported", .{w});
                const f = field(number).?;
                return a.constant(((v.off >> f.shift) & ((@as(i64, 1) << f.bits) - 1)) + y.off);
            }
        } else e = try a.expr(l);
        const v = try a.eval(e);
        const f = field(number);
        // A number without an operator stays one.
        if (v.isConst() and number == plain) return e;
        if (v.isConst() and !pc and f != null) {
            const u: u64 = if (f.?.turned) ~@as(u64, @bitCast(v.off)) else @bitCast(v.off);
            const x: i64 = @intCast((u >> f.?.shift) & ((@as(u64, 1) << f.?.bits) - 1));
            return a.constant(if (f.?.high) x - 0x400 else x);
        }
        if (i.fix != null) return a.fail("only one symbol fits into an instruction", .{});
        i.fix = .{ .e = e, .number = number, .pc = pc };
        return a.constant(0);
    }
    /// The second operand: a register or `bits` bits with a sign, and the bit that says so.
    fn second(i: *Inst, bits: u6, plain: u8) Error!u32 {
        try i.comma();
        return i.bareSecond(bits, plain);
    }
    fn bareSecond(i: *Inst, bits: u6, plain: u8) Error!u32 {
        if (i.try_(general)) |n| return n;
        return i.immediate(try i.value(plain), bits);
    }
    fn immediate(i: *Inst, e: u32, bits: u6) Error!u32 {
        const v = try i.a.eval(e);
        const top = @as(i64, 1) << (bits - 1);
        if (v.off < -top or v.off >= top) return i.a.fail("{d} does not fit in {d} bits", .{ v.off, bits });
        return 0x2000 | (@as(u32, @truncate(@as(u64, @bitCast(v.off)))) & ((@as(u32, 1) << @intCast(bits)) - 1));
    }
    /// The register and the second operand of an address without its brackets.
    fn address(i: *Inst) Error!u32 {
        const l = i.l;
        if (i.try_(general)) |b| {
            if (l.eat('+')) return (b << 14) | (try i.bareSecond(13, 11));
            if (l.peek() == '-') return (b << 14) | (try i.immediate(try i.value(11), 13));
            return (b << 14);
        }
        // An address near 0, or below the end.
        const x = try i.immediate(try i.value(11), 13);
        return if (l.eat('+')) ((try i.bareReg()) << 14) | x else x;
    }
    fn memory(i: *Inst) Error!u32 {
        try i.comma();
        if (!i.l.eat('[')) return i.a.fail("missing '['", .{});
        const w = try i.address();
        if (!i.l.eat(']')) return i.a.fail("missing ']'", .{});
        return w;
    }
    /// An address and the space it is in: `[%o0] 0x80`, `[%o0] #ASI_P`, `[%o0+8] %asi`.
    fn spaced(i: *Inst) Error!u32 {
        const a = i.a;
        const l = i.l;
        const w = try i.memory();
        if (l.eat('%')) {
            if (!eql(u8, l.word(), "asi")) return a.fail("'%asi' or a number is needed", .{});
            return w | 0x2000;
        }
        if (w & 0x2000 != 0) return a.fail("an address with a number needs '%asi'", .{});
        return w | ((try i.space()) << 5);
    }
    fn space(i: *Inst) Error!u32 {
        const a = i.a;
        const l = i.l;
        if (l.eat('#')) {
            const names = [_]struct { []const u8, u32 }{
                .{ "ASI_AIUP", 0x10 },   .{ "ASI_AIUS", 0x11 },   .{ "ASI_AIUP_L", 0x18 }, .{ "ASI_AIUS_L", 0x19 },
                .{ "ASI_P", 0x80 },      .{ "ASI_PRIMARY", 0x80 }, .{ "ASI_S", 0x81 },      .{ "ASI_SECONDARY", 0x81 },
                .{ "ASI_PNF", 0x82 },    .{ "ASI_SNF", 0x83 },    .{ "ASI_P_L", 0x88 },    .{ "ASI_PRIMARY_LITTLE", 0x88 },
                .{ "ASI_S_L", 0x89 },    .{ "ASI_PNF_L", 0x8a },  .{ "ASI_SNF_L", 0x8b },  .{ "ASI_PRIMARY_NOFAULT", 0x82 },
            };
            const w = l.word();
            for (names) |n| if (eql(u8, n[0], w)) return n[1];
            return a.fail("unknown address space '#{s}'", .{w});
        }
        const v = try a.absolute(l);
        if (v < 0 or v > 255) return a.fail("there is no address space {d}", .{v});
        return @intCast(v);
    }

    fn emit(i: *Inst, w: u32) Error!void {
        try i.a.word32(w);
        const f = i.fix orelse return;
        i.fix = null;
        try i.a.fixup(if (f.pc) .v_pc else .v_abs, 4, f.e, 0, f.number);
    }
    /// The distance to a label in the last field of `w`.
    fn label(i: *Inst, w: u32, number: u8) Error!void {
        try i.comma();
        const e = try i.a.expr(i.l);
        try i.emit(w);
        try i.a.fixup(.v_pc, 4, e, 0, number);
    }
    /// `%tie_ldx(x)` and the like behind the operands.
    fn marks(i: *Inst) Error!void {
        const a = i.a;
        const l = i.l;
        while (l.peek() == ',') {
            const save = l.i;
            _ = l.eat(',');
            if (!l.eat('%')) {
                l.i = save;
                return;
            }
            const w = l.word();
            const p = partOf(w) orelse return a.fail("unknown operator '%{s}'", .{w});
            if (p[2] != .mark) return a.fail("'%{s}' does not mark an instruction", .{w});
            if (!l.eat('(')) return a.fail("missing '(' after '%{s}'", .{w});
            const e = try a.expr(l);
            if (!l.eat(')')) return a.fail("missing ')' after '%{s}'", .{w});
            const f = a.chains.at(a.cur).last;
            _ = try a.fixups.add(&a.arena, .{ .frag = f, .at = a.frags.at(f).len - 4, .kind = .raw, .aux32 = p[1], .expr = e, .line = a.line });
        }
    }
};

fn arith(op3: u32) u32 {
    return 0x8000_0000 | (op3 << 19);
}
fn fpop(op3: u32, opf: u32) u32 {
    return 0x8000_0000 | (op3 << 19) | (opf << 5);
}
fn mem(op3: u32) u32 {
    return 0xc000_0000 | (op3 << 19);
}

pub fn instruction(a: *Asm, name: []const u8, l: *Lex) Error!void {
    var buf: [16]u8 = undefined;
    if (name.len > buf.len) return a.unsupported("unknown instruction '{s}'", .{name});
    for (buf[0..name.len], name) |*o, c| o.* = std.ascii.toLower(c);
    const w: []const u8 = buf[0..name.len];
    var i: Inst = .{ .a = a, .l = l };
    if (find(w)) |r| {
        try one(&i, r);
    } else if (!try other(&i, w) and !try jump(&i, w) and !try move(&i, w)) {
        return a.unsupported("unknown instruction '{s}'", .{name});
    }
    try i.marks();
    if (!l.done()) return a.fail("unexpected '{s}' after the operands of '{s}'", .{ l.rest(), name });
}

fn one(i: *Inst, r: Found) Error!void {
    const Kinds = struct { d: ?Size, a: ?Size };
    switch (r.f) {
        .three => {
            const x = try i.reg();
            // %lo(x) may be the first one: `or %lo(x), %o0, %o0`.
            const y = try i.second(13, 11);
            return i.emit(arith(r.op) | ((try i.reg()) << 25) | (x << 14) | y);
        },
        .shift => {
            const x = try i.reg();
            const wide = r.op & 0x100 != 0;
            try i.comma();
            const y = i.try_(general) orelse blk: {
                const v = try i.a.absolute(i.l);
                if (v < 0 or v > @as(i64, if (wide) 63 else 31)) return i.a.fail("a distance of {d} is not possible", .{v});
                break :blk 0x2000 | @as(u32, @intCast(v));
            };
            return i.emit(arith(r.op & 0xff) | ((try i.reg()) << 25) | (x << 14) | (@as(u32, @intFromBool(wide)) << 12) | y);
        },
        .unary => {
            const y = try i.second(13, 11);
            return i.emit(arith(r.op) | ((try i.reg()) << 25) | y);
        },
        .load => {
            const x = try i.memory();
            return i.emit(mem(r.op) | ((try i.reg()) << 25) | x);
        },
        .store => {
            // clrb and the like come here with %g0.
            const d = try i.reg();
            return i.emit(mem(r.op) | (d << 25) | (try i.memory()));
        },
        .load_alt => {
            const x = try i.spaced();
            try i.comma();
            var op = r.op;
            // lda and ldda know both kinds of registers.
            const d = i.try_(general) orelse blk: {
                if (op != 0x10 and op != 0x13) return i.a.fail("a general register is needed", .{});
                const d = try i.bareFloat(if (op == 0x10) .s else .d);
                op |= 0x20;
                break :blk d;
            };
            return i.emit(mem(op) | (d << 25) | x);
        },
        .store_alt => {
            try i.comma();
            var op = r.op;
            const d = i.try_(general) orelse blk: {
                if (op != 0x14 and op != 0x17) return i.a.fail("a general register is needed", .{});
                const d = try i.bareFloat(if (op == 0x14) .s else .d);
                op |= 0x20;
                break :blk d;
            };
            return i.emit(mem(op) | (d << 25) | (try i.spaced()));
        },
        .cas, .cas_alt => {
            try i.comma();
            if (!i.l.eat('[')) return i.a.fail("missing '['", .{});
            const x = try i.bareReg();
            if (!i.l.eat(']')) return i.a.fail("missing ']'", .{});
            var op = r.op;
            var y: u32 = undefined;
            if (r.f == .cas) {
                y = (op & 0xff) << 5;
                op >>= 8;
            } else if (i.l.eat('%')) {
                if (!eql(u8, i.l.word(), "asi")) return i.a.fail("'%asi' or a number is needed", .{});
                y = 0x2000;
            } else y = (try i.space()) << 5;
            const b = try i.reg();
            return i.emit(mem(op) | ((try i.reg()) << 25) | (x << 14) | y | b);
        },
        .ss, .dd, .qq, .ds, .sd, .dq, .qd, .sq, .qs => {
            const k: struct { Size, Size } = switch (r.f) {
                .ss => .{ .s, .s },
                .dd => .{ .d, .d },
                .qq => .{ .q, .q },
                .ds => .{ .d, .s },
                .sd => .{ .s, .d },
                .dq => .{ .d, .q },
                .qd => .{ .q, .d },
                .sq => .{ .s, .q },
                else => .{ .q, .s },
            };
            const x = try i.freg(k[0]);
            return i.emit(fpop(0x34, r.op) | ((try i.freg(k[1])) << 25) | x);
        },
        .sss, .ddd, .qqq, .ssd, .ddq, .v_sss, .v_ddd => {
            const k: struct { Size, Size } = switch (r.f) {
                .sss, .v_sss => .{ .s, .s },
                .ddd, .v_ddd => .{ .d, .d },
                .qqq => .{ .q, .q },
                .ssd => .{ .s, .d },
                else => .{ .d, .q },
            };
            const x = try i.freg(k[0]);
            const y = try i.freg(k[0]);
            const op3: u32 = if (r.f == .v_sss or r.f == .v_ddd) 0x36 else 0x34;
            return i.emit(fpop(op3, r.op) | ((try i.freg(k[1])) << 25) | (x << 14) | y);
        },
        .ssss, .dddd => {
            const size: Size = if (r.f == .ssss) .s else .d;
            const x = try i.freg(size);
            const y = try i.freg(size);
            const z = try i.freg(size);
            return i.emit(fpop(0x37, r.op) | ((try i.freg(size)) << 25) | (x << 14) | (z << 9) | y);
        },
        .cmp_s, .cmp_d, .cmp_q => {
            const size: Size = if (r.f == .cmp_s) .s else if (r.f == .cmp_d) .d else .q;
            var c: u32 = 0;
            const save = i.l.i;
            if (i.try_(code)) |n| {
                if (n > 3) {
                    i.l.i = save;
                    return i.a.fail("floats have %fcc0 to %fcc3", .{});
                }
                c = n;
                i.first = false;
            }
            const x = try i.freg(size);
            return i.emit(fpop(0x35, r.op) | (c << 25) | (x << 14) | (try i.freg(size)));
        },
        .v_ddg, .v_ggg, .v_ggd => {
            const k: Kinds = switch (r.f) {
                .v_ddg => .{ .a = .d, .d = null },
                .v_ggg => .{ .a = null, .d = null },
                else => .{ .a = null, .d = .d },
            };
            const x = if (k.a) |s| try i.freg(s) else try i.reg();
            const y = if (k.a) |s| try i.freg(s) else try i.reg();
            const d = if (k.d) |s| try i.freg(s) else try i.reg();
            return i.emit(fpop(0x36, r.op) | (d << 25) | (x << 14) | y);
        },
        .v_dd, .v_ss, .v_gg, .v_dg, .v_sg, .v_gd, .v_gs => {
            const k: Kinds = switch (r.f) {
                .v_dd => .{ .a = .d, .d = .d },
                .v_ss => .{ .a = .s, .d = .s },
                .v_gg => .{ .a = null, .d = null },
                .v_dg => .{ .a = .d, .d = null },
                .v_sg => .{ .a = .s, .d = null },
                .v_gd => .{ .a = null, .d = .d },
                else => .{ .a = null, .d = .s },
            };
            const x = if (k.a) |s| try i.freg(s) else try i.reg();
            const d = if (k.d) |s| try i.freg(s) else try i.reg();
            // fsrc1 and fnot1 have their operand where the first of two is.
            const early = switch (r.op) {
                0x74, 0x75, 0x6a, 0x6b => true,
                else => false,
            };
            return i.emit(fpop(0x36, r.op) | (d << 25) | (x << @as(u5, if (early) 14 else 0)));
        },
        .v_d, .v_s => return i.emit(fpop(0x36, r.op) | ((try i.freg(if (r.f == .v_d) .d else .s)) << 25)),
        .fixed => return i.emit(r.op),
    }
}

/// Instructions with a form of their own, and short names for others.
fn other(i: *Inst, w: []const u8) Error!bool {
    const a = i.a;
    const l = i.l;
    const G = enum { ld, ldd, ldx, ldq, st, std, stx, stq, save, restore, jmp, jmpl, @"return", call, sethi, set, setuw, setsw, setx, mov, clr, clrb, clrh, clrx, cmp, tst, neg, not, inc, dec, inccc, deccc, btst, bset, bclr, btog, signx, clruw, rd, wr, membar, prefetch, prefetcha, flush, iflush, illtrap, unimp, t };
    const g = std.meta.stringToEnum(G, w) orelse return false;
    switch (g) {
        .ld, .ldd, .ldx, .ldq => {
            const x = try i.memory();
            try i.comma();
            if (i.try_(general)) |d| {
                if (g == .ldq) return a.fail("a floating-point register is needed", .{});
                if (g == .ldd and d & 1 != 0) return a.fail("ldd needs a register with an even number", .{});
                try i.emit(mem(if (g == .ld) 0 else if (g == .ldd) 3 else 0x0b) | (d << 25) | x);
                return true;
            }
            if ((g == .ld or g == .ldx) and i.state()) {
                try i.emit(mem(0x21) | (@as(u32, @intFromBool(g == .ldx)) << 25) | x);
                return true;
            }
            if (g == .ldx) return a.fail("a general register is needed", .{});
            const d = try i.bareFloat(if (g == .ld) .s else if (g == .ldd) .d else .q);
            try i.emit(mem(if (g == .ld) 0x20 else if (g == .ldd) 0x23 else 0x22) | (d << 25) | x);
        },
        .st, .std, .stx, .stq => {
            try i.comma();
            if (i.try_(general)) |d| {
                if (g == .stq) return a.fail("a floating-point register is needed", .{});
                if (g == .std and d & 1 != 0) return a.fail("std needs a register with an even number", .{});
                const x = try i.memory();
                try i.emit(mem(if (g == .st) 4 else if (g == .std) 7 else 0x0e) | (d << 25) | x);
                return true;
            }
            if ((g == .st or g == .stx) and i.state()) {
                const x = try i.memory();
                try i.emit(mem(0x25) | (@as(u32, @intFromBool(g == .stx)) << 25) | x);
                return true;
            }
            if (g == .stx) return a.fail("a general register is needed", .{});
            const d = try i.bareFloat(if (g == .st) .s else if (g == .std) .d else .q);
            const x = try i.memory();
            try i.emit(mem(if (g == .st) 0x24 else if (g == .std) 0x27 else 0x26) | (d << 25) | x);
        },
        .save, .restore => {
            const op: u32 = if (g == .save) 0x3c else 0x3d;
            if (!i.more()) {
                try i.emit(arith(op));
                return true;
            }
            const x = try i.reg();
            const y = try i.second(13, 11);
            try i.emit(arith(op) | ((try i.reg()) << 25) | (x << 14) | y);
        },
        .jmp, .jmpl, .@"return" => {
            i.first = false;
            const x = try i.address();
            const d = if (g == .jmpl) try i.reg() else 0;
            try i.emit(arith(if (g == .@"return") 0x39 else 0x38) | (d << 25) | x);
        },
        .call => {
            const save = l.i;
            const reg = i.try_(general) != null;
            l.i = save;
            if (reg) {
                i.first = false;
                const x = try i.address();
                try i.emit(arith(0x38) | (15 << 25) | x);
            } else try i.label(0x4000_0000, if (a.opt.pic) 18 else 7);
            // How many arguments there are, which nobody asks for.
            const at = l.i;
            if (l.eat(',') and l.peek() != '%') {
                _ = try a.absolute(l);
            } else l.i = at;
        },
        .sethi => {
            try i.comma();
            const v = try a.eval(try i.value(10));
            if (v.off < 0 or v.off > 0x3f_ffff) return a.fail("{d} does not fit in 22 bits", .{v.off});
            try i.emit(0x0100_0000 | ((try i.reg()) << 25) | @as(u32, @intCast(v.off)));
        },
        .set, .setuw, .setsw => {
            try i.comma();
            const e = try a.expr(l);
            const d = try i.reg();
            const v = try a.eval(e);
            if (!v.isConst()) {
                // Two instructions, wherever it turns out to be.
                i.fix = .{ .e = e, .number = 9, .pc = false };
                try i.emit(0x0100_0000 | (d << 25));
                i.fix = .{ .e = e, .number = 12, .pc = false };
                try i.emit(arith(2) | (d << 25) | (d << 14) | 0x2000);
                return true;
            }
            const x = v.off;
            if (x < -0x8000_0000 or x > 0xffff_ffff) return a.fail("{d} does not fit in 32 bits", .{x});
            if (x >= -4096 and x < 4096) {
                try i.emit(arith(2) | (d << 25) | (try i.immediate(e, 13)));
                return true;
            }
            const u: u32 = @truncate(@as(u64, @bitCast(x)));
            try i.emit(0x0100_0000 | (d << 25) | (u >> 10));
            if (u & 0x3ff != 0) try i.emit(arith(2) | (d << 25) | (d << 14) | 0x2000 | (u & 0x3ff));
            if (x < 0 and g == .setsw) try i.emit(arith(0x27) | (d << 25) | (d << 14));
        },
        .setx => {
            // setx x, %temp, %rd
            try i.comma();
            const e = try a.expr(l);
            const t = try i.reg();
            const d = try i.reg();
            if (t == d) return a.fail("setx needs two registers", .{});
            for ([_]struct { u8, u32 }{ .{ 34, 0x0100_0000 | (t << 25) }, .{ 35, arith(2) | (t << 25) | (t << 14) | 0x2000 }, .{ 0, arith(0x25) | (t << 25) | (t << 14) | 0x3020 }, .{ 36, 0x0100_0000 | (d << 25) }, .{ 12, arith(2) | (d << 25) | (d << 14) | 0x2000 }, .{ 0, arith(2) | (d << 25) | (d << 14) | t } }) |x| {
                if (x[0] != 0) i.fix = .{ .e = e, .number = x[0], .pc = false };
                try i.emit(x[1]);
            }
        },
        .mov => {
            try i.comma();
            // From a special register, or to one.
            if (i.try_(special)) |s| {
                try i.emit(arith(0x28) | ((try i.reg()) << 25) | (s << 14));
                return true;
            }
            const y = try i.bareSecond(13, 11);
            try i.comma();
            if (i.try_(special)) |s| {
                try i.emit(arith(0x30) | (s << 25) | y);
                return true;
            }
            try i.emit(arith(2) | ((try i.bareReg()) << 25) | y);
        },
        .clr => {
            if (l.peek() == '[') {
                try i.emit(mem(4) | (try i.memory()));
            } else try i.emit(arith(2) | ((try i.reg()) << 25));
        },
        .clrb => try i.emit(mem(5) | (try i.memory())),
        .clrh => try i.emit(mem(6) | (try i.memory())),
        .clrx => try i.emit(mem(0x0e) | (try i.memory())),
        .cmp => {
            const x = try i.reg();
            try i.emit(arith(0x14) | (x << 14) | (try i.second(13, 11)));
        },
        .tst => try i.emit(arith(0x12) | try i.reg()),
        .neg => {
            const x = try i.reg();
            try i.emit(arith(4) | ((if (i.more()) try i.reg() else x) << 25) | x);
        },
        .not => {
            const x = try i.reg();
            try i.emit(arith(7) | ((if (i.more()) try i.reg() else x) << 25) | (x << 14));
        },
        .signx, .clruw => {
            const x = try i.reg();
            const d = if (i.more()) try i.reg() else x;
            try i.emit(arith(if (g == .signx) 0x27 else 0x26) | (d << 25) | (x << 14));
        },
        .inc, .dec, .inccc, .deccc => {
            const op: u32 = switch (g) {
                .inc => 0,
                .dec => 4,
                .inccc => 0x10,
                else => 0x14,
            };
            // inc %o0 or inc 4, %o0
            var y: u32 = 0x2001;
            if (l.peek() != '%') y = try i.second(13, 11);
            const d = try i.reg();
            try i.emit(arith(op) | (d << 25) | (d << 14) | y);
        },
        .btst, .bset, .bclr, .btog => {
            const y = try i.second(13, 11);
            const d = try i.reg();
            try i.emit(arith(switch (g) {
                .btst => 0x11,
                .bset => 2,
                .bclr => 5,
                else => 3,
            }) | (if (g == .btst) 0 else d << 25) | (d << 14) | y);
        },
        .rd => {
            try i.comma();
            const s = i.try_(special) orelse return a.unsupported("rd does not know '{s}'", .{l.rest()});
            try i.emit(arith(0x28) | ((try i.reg()) << 25) | (s << 14));
        },
        .wr => {
            const x = try i.reg();
            const save = l.i;
            // wr %o0, %y has no second operand.
            try i.comma();
            var y: u32 = 0;
            if (i.try_(special)) |_| {
                l.i = save;
            } else y = try i.bareSecond(13, 11);
            try i.comma();
            const s = i.try_(special) orelse return a.unsupported("wr does not know '{s}'", .{l.rest()});
            try i.emit(arith(0x30) | (s << 25) | (x << 14) | y);
        },
        .membar => {
            i.first = false;
            var m: u32 = 0;
            while (true) {
                if (l.eat('#')) {
                    const names = [_]struct { []const u8, u32 }{ .{ "LoadLoad", 1 }, .{ "StoreLoad", 2 }, .{ "LoadStore", 4 }, .{ "StoreStore", 8 }, .{ "Lookaside", 0x10 }, .{ "MemIssue", 0x20 }, .{ "Sync", 0x40 } };
                    const x = l.word();
                    m |= for (names) |n| {
                        if (eql(u8, n[0], x)) break n[1];
                    } else return a.fail("unknown barrier '#{s}'", .{x});
                } else {
                    const save = l.i;
                    const v = std.fmt.parseInt(u32, l.word(), 0) catch blk: {
                        l.i = save;
                        break :blk std.math.cast(u32, try a.absolute(l)) orelse 0x80;
                    };
                    if (v > 0x7f) return a.fail("membar has 7 bits", .{});
                    m |= v;
                }
                if (!l.eat('|')) break;
            }
            try i.emit(0x8143_e000 | m);
        },
        .prefetch, .prefetcha => {
            const x = if (g == .prefetch) try i.memory() else try i.spaced();
            try i.comma();
            var n: i64 = undefined;
            if (l.eat('#')) {
                const names = [_]struct { []const u8, u32 }{ .{ "n_reads", 0 }, .{ "one_read", 1 }, .{ "n_writes", 2 }, .{ "one_write", 3 }, .{ "page", 4 } };
                const y = l.word();
                n = for (names) |k| {
                    if (eql(u8, k[0], y)) break k[1];
                } else return a.fail("unknown way to prefetch: '#{s}'", .{y});
            } else n = try a.absolute(l);
            if (n < 0 or n > 31) return a.fail("prefetch has 5 bits", .{});
            try i.emit(mem(if (g == .prefetch) 0x2d else 0x3d) | (@as(u32, @intCast(n)) << 25) | x);
        },
        // `iflush` is its older name.
        .flush, .iflush => {
            i.first = false;
            const bracket = l.eat('[');
            const x = try i.address();
            if (bracket and !l.eat(']')) return a.fail("missing ']'", .{});
            try i.emit(arith(0x3b) | x);
        },
        .illtrap, .unimp => {
            const v = if (l.done()) 0 else try a.absolute(l);
            if (v < 0 or v > 0x3f_ffff) return a.fail("{d} does not fit in 22 bits", .{v});
            try i.emit(@intCast(v));
        },
        .t => try trap(i, 8),
    }
    return true;
}

/// ta 5; ta %icc, %g0 + 5; tne %xcc, 6
fn trap(i: *Inst, c: u32) Error!void {
    var cc: u32 = 0;
    if (i.try_(code)) |n| {
        if (n < 4) return i.a.fail("traps do not look at floats", .{});
        cc = n - 4;
        i.first = false;
        try i.comma();
    }
    const l = i.l;
    var x: u32 = undefined;
    if (i.try_(general)) |b| {
        x = if (l.eat('+')) (b << 14) | (try i.bareSecond(8, 43)) else b;
    } else {
        const v = try i.a.absolute(l);
        if (v < 0 or v > 127) return i.a.fail("there is no trap {d}", .{v});
        x = 0x2000 | @as(u32, @intCast(v));
    }
    try i.emit(arith(0x3a) | (c << 25) | (cc << 11) | x);
}

/// Branches and traps on a condition.
fn jump(i: *Inst, w: []const u8) Error!bool {
    const a = i.a;
    const l = i.l;
    if (w[0] == 't') {
        try trap(i, condition(&int_conds, w[1..]) orelse return false);
        return true;
    }
    const float_ = w.len > 1 and w[0] == 'f' and w[1] == 'b';
    if (!float_ and w[0] != 'b') return false;
    var on_reg = false;
    const c = blk: {
        if (float_) break :blk condition(&float_conds, w[2..]) orelse return false;
        if (w.len > 2 and w[1] == 'r') {
            on_reg = true;
            break :blk condition(&reg_conds, w[2..]) orelse return false;
        }
        break :blk condition(&int_conds, w[1..]) orelse return false;
    };
    // ,a ,pt ,pn
    var annul: u32 = 0;
    var likely: u32 = 1;
    var said = false;
    while (l.eat(',')) {
        const x = l.word();
        if (eql(u8, x, "a")) {
            annul = 1 << 29;
        } else if (eql(u8, x, "pt")) {
            said = true;
        } else if (eql(u8, x, "pn")) {
            said = true;
            likely = 0;
        } else return a.fail("',{s}' is neither ',a' nor ',pt' nor ',pn'", .{x});
    }
    if (on_reg) {
        const r = try i.reg();
        try i.label(0x00c0_0000 | annul | (c << 25) | (likely << 19) | (r << 14), 40);
        return true;
    }
    const head = annul | (c << 25);
    if (i.try_(code)) |n| {
        i.first = false;
        if (float_ != (n < 4)) return a.fail("this branch does not look at that condition", .{});
        const op2: u32 = if (float_) 0x0140_0000 | (n << 20) else 0x0040_0000 | ((n - 4) << 20);
        try i.label(head | op2 | (likely << 19), 41);
        return true;
    }
    // Without a condition code to choose the older instruction reaches further.
    if (said) {
        try i.label(head | @as(u32, if (float_) 0x0140_0000 else 0x0040_0000) | (likely << 19), 41);
    } else try i.label(head | @as(u32, if (float_) 0x0180_0000 else 0x0080_0000), 8);
    return true;
}

/// Moves on a condition: movne %icc, 1, %o0; movrz %o1, %o2, %o0; fmovdne %fcc0, %f0, %f2.
fn move(i: *Inst, w: []const u8) Error!bool {
    const a = i.a;
    const float_ = w.len > 5 and eql(u8, w[0..4], "fmov");
    if (!float_ and !(w.len > 3 and eql(u8, w[0..3], "mov"))) return false;
    const size: Size = if (!float_) .s else switch (w[4]) {
        's' => .s,
        'd' => .d,
        'q' => .q,
        else => return false,
    };
    const c = w[if (float_) 5 else 3..];
    if (c.len > 1 and c[0] == 'r') if (condition(&reg_conds, c[1..])) |n| {
        const x = try i.reg();
        if (float_) {
            const y = try i.freg(size);
            const opf: u32 = 5 + @as(u32, @backingInt(size));
            try i.emit(fpop(0x35, opf) | ((try i.freg(size)) << 25) | (x << 14) | (n << 10) | y);
        } else {
            const y = try i.second(10, 30);
            try i.emit(arith(0x2f) | ((try i.reg()) << 25) | (x << 14) | (n << 10) | y);
        }
        return true;
    };
    const cc = i.try_(code) orelse {
        if (condition(&int_conds, c) == null and condition(&float_conds, c) == null) return false;
        return a.fail("a condition code is needed: %icc, %xcc or %fcc0", .{});
    };
    i.first = false;
    const n = condition(if (cc < 4) &float_conds else &int_conds, c) orelse return a.fail("there is no such condition: '{s}'", .{c});
    if (float_) {
        const y = try i.freg(size);
        const opf: u32 = (cc << 6) | (1 + @as(u32, @backingInt(size)));
        try i.emit(fpop(0x35, opf) | ((try i.freg(size)) << 25) | (n << 14) | y);
    } else {
        const y = try i.second(11, 31);
        try i.emit(arith(0x2c) | ((try i.reg()) << 25) | ((cc >> 2) << 18) | (n << 14) | ((cc & 3) << 11) | y);
    }
    return true;
}

pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    // Which of the global registers a program takes for itself; what was one section.
    for ([_][]const u8{ ".register", ".proc", ".reserve_registers" }) |x| if (eql(u8, w, x)) {
        _ = l.rest();
        return true;
    };
    // Numbers that may stand anywhere, and those with an operator.
    const size: u8 = if (eql(u8, w, ".uahalf")) 2 else if (eql(u8, w, ".uaword")) 4 else if (eql(u8, w, ".uaxword") or eql(u8, w, ".xword")) 8 else if (eql(u8, w, ".nword")) (if (a.arch().is64()) 8 else 4) else return false;
    while (true) {
        if (l.eat('%')) {
            const x = l.word();
            if (!l.eat('(')) return a.fail("missing '(' after '%{s}'", .{x});
            const e = try a.expr(l);
            if (!l.eat(')')) return a.fail("missing ')' after '%{s}'", .{x});
            const kind: Fix = switch (size) {
                2 => .p16,
                4 => .p32,
                else => .p64,
            };
            if (std.mem.startsWith(u8, x, "r_disp")) {
                try a.int(0, size);
                try a.fixup(kind, size, e, 0, 0);
            } else if (eql(u8, x, if (size == 8) "r_tls_dtpoff64" else "r_tls_dtpoff32")) {
                try a.data(try a.node(.{ .op = .wrap, .a = e, .mod = .dtpoff }), size);
            } else return a.unsupported("the operator '%{s}' is not supported in data", .{x});
        } else try a.data(try a.expr(l), size);
        if (!l.eat(',')) break;
    }
    if (!l.done()) return a.fail("unexpected '{s}'", .{l.rest()});
    return true;
}

pub fn nops(b: []u8) void {
    @memset(b, 0);
    var i = b.len & 3;
    while (i < b.len) : (i += 4) b[i] = 1;
}

/// `number` came along with the fixup.
pub fn relocation(a: *Asm, kind: Fix, mod: Mod, number: u8) Error!Asm.Relocation {
    if (kind != .v_abs and kind != .v_pc) return a.unsupported("there is no relocation for this value here", .{});
    if (mod == .plt) {
        if (number != 7 and number != 18) return a.unsupported("only a call goes through the PLT", .{});
        return .{ .kind = 18, .by_symbol = true };
    }
    if (mod != .none and mod != .got) return a.unsupported("there is no relocation for this value here", .{});
    return .{ .kind = number, .by_symbol = mod != .none };
}
pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    const k: ?u32 = switch (mod) {
        .none => switch (kind) {
            .d8 => 1,
            .d16 => 2,
            .d32 => 3,
            .d64 => 32,
            .p8 => 4,
            .p16 => 5,
            .p32 => 6,
            .p64 => 46,
            else => null,
        },
        .plt => switch (kind) {
            .d32 => 24,
            .p32 => 27,
            .d64 => 47,
            else => null,
        },
        .dtpmod => switch (kind) {
            .d32 => 74,
            .d64 => 75,
            else => null,
        },
        .dtpoff => switch (kind) {
            .d32 => 76,
            .d64 => 77,
            else => null,
        },
        .tpoff => switch (kind) {
            .d32 => 78,
            .d64 => 79,
            else => null,
        },
        .size => switch (kind) {
            .d32 => 86,
            .d64 => 87,
            else => null,
        },
        else => null,
    };
    return k orelse a.unsupported("there is no relocation for this value", .{});
}

/// A number that turned out to be known.
pub fn patch(a: *Asm, f: *const Fixup, b: []u8, x: i64, mod: Mod) Error!void {
    if (mod != .none and mod != .plt) return a.fail("this needs a symbol from outside", .{});
    const p = field(f.aux) orelse return a.fail("the value cannot be put here", .{});
    if (f.kind == .v_pc and p.check == .signed and x & 3 != 0) return a.fail("the target is not at a multiple of 4", .{});
    if (p.check != .none) {
        const sign = p.check == .signed;
        const top = @as(i64, 1) << (p.bits + p.shift - @as(u6, if (sign) 1 else 0));
        if (x < @as(i64, if (sign) -top else 0) or x >= top) return a.fail("{d} is too far away, or too large", .{x});
    }
    const u: u64 = if (p.turned) ~@as(u64, @bitCast(x)) else @bitCast(x);
    var v: u32 = @intCast((u >> p.shift) & ((@as(u64, 1) << p.bits) - 1));
    if (p.high) v |= 0x1c00;
    // The distance of a branch on a register is in two pieces.
    var clear: u32 = (@as(u32, 1) << @intCast(p.bits)) - 1;
    if (f.aux == 40) {
        v = ((v >> 14) << 20) | (v & 0x3fff);
        clear = 0x30_3fff;
    }
    const old = std.mem.readInt(u32, b[0..4], .big);
    std.mem.writeInt(u32, b[0..4], (old & ~clear) | v, .big);
}

test "every name once" {
    for (&table) |*t| {
        var it = std.mem.tokenizeScalar(u8, t[1], ' ');
        while (it.next()) |x| {
            const at = std.mem.indexOfScalar(u8, x, ':').?;
            const r = find(x[0..at]).?;
            try std.testing.expectEqual(t[0], r.f);
            try std.testing.expectEqual(try std.fmt.parseInt(u32, x[at + 1 ..], 16), r.op);
        }
    }
}
