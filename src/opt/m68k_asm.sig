//! Motorola 68000 machine code, 68020 to 68060 with the 68881's floats: one instruction at a time.
//!
//! Written after "M68000 Family Programmer's Reference Manual" (M68000PM/AD). An instruction is
//! one to eleven words of 16 bits, each big-endian; the first says what is done and usually holds
//! the first operand, the others are numbers and longer addresses.
//!
//! `s` is read; `d` is read and written, or only written. A comparison is d - s.

const std = @import("std");
const ir = @import("ir.sig");
const Error = ir.Error;

/// Registers from here on are the ones for floats; 0-7 are d0-d7, 8-15 a0-a7.
pub const vec = 16;
pub const a0 = 8;
pub const fp = 14;
pub const sp = 15;
pub const no_reg: u8 = 0xff;
const none = ir.none;

/// How many bytes, or which kind of float.
pub const Size = enum(u8) {
    b,
    w,
    l,
    s,
    d,
    x,

    pub fn bytes(z: Size) u32 {
        return switch (z) {
            .b => 1,
            .w => 2,
            .l, .s => 4,
            .d => 8,
            .x => 12,
        };
    }
};

/// How an instruction names a symbol. What is counted from the program counter is counted from
/// the word in front of the number (`Fix.off` has the difference already).
pub const How = enum(u8) {
    /// Its address.
    absolute,
    /// The distance to it.
    relative,
    /// The distance to a function, or to a jump to it.
    plt,
    /// The distance to the place in the linker's table that has its address.
    got,
    /// The distance to the table itself; there is no symbol.
    table,
    /// Of a thread-local variable: its distance from the thread pointer.
    thread,
    /// Where in the table that distance is, from the table's beginning.
    thread_table,
    /// Where in the table the pair for `__tls_get_addr` is.
    thread_pair,
    /// Where in the table the pair for this module is, and the distance behind what it gives.
    module_pair,
    module,
    /// 16 and 8 bits, for assembly.
    absolute16,
    absolute8,
    relative16,
    relative8,

    /// The program counter takes part in the address.
    pub fn isNear(h: How) bool {
        return switch (h) {
            .relative, .plt, .got, .table => true,
            else => false,
        };
    }
};

/// [base + (index << scale) + disp + sym]. A data register can be the base too.
pub const Mem = struct {
    base: u8 = no_reg,
    index: u8 = no_reg,
    scale: u8 = 0,
    /// Only the lower 16 bits of the index, with their sign (for assembly).
    short: bool = false,
    /// `-(base)` and `(base)+`.
    step: enum(u8) { no, before, after } = .no,
    disp: i32 = 0,
    sym: u32 = none,
    how: How = .absolute,
    /// Counted from the program counter, even without a symbol that says so.
    pc: bool = false,
};
/// The number `off` behind what `how` says of a symbol, as a constant of 32 bits.
pub const Named = struct { how: How, sym: u32, off: i64 };
pub const Ea = union(enum) { none, reg: u8, imm: i64, mem: Mem, name: Named };

pub const Op = enum(u8) {
    nop,
    move,
    lea,
    pea,
    exg,
    swap,
    clr,
    // d <- d op s
    add,
    sub,
    @"and",
    @"or",
    eor,
    /// Both data registers, with X.
    addx,
    subx,
    neg,
    negx,
    not,
    cmp,
    tst,
    /// To 16 bits; to 32 from 16; to 32 from 8.
    extw,
    extl,
    extbl,
    /// s: how far, a number from 1 to 8 or a data register.
    asl,
    asr,
    lsl,
    lsr,
    rol,
    ror,
    roxl,
    roxr,
    /// 32 bits; r: where the upper half goes, no_reg: nowhere.
    mulu,
    muls,
    /// 16 times 16 bits, 32 by 16.
    muluw,
    mulsw,
    divuw,
    divsw,
    /// d <- d / s; r: the rest, no_reg: nowhere. imm 1: r:d is divided.
    divu,
    divs,
    // bits of s; `imm`: the first one from the top << 6 | how many. bfins: d into s
    bftst,
    bfchg,
    bfclr,
    bfset,
    bfextu,
    bfexts,
    bfffo,
    bfins,
    // bit s of d
    btst,
    bchg,
    bclr,
    bset,
    /// All ones or zeros, 8 bits.
    scc,
    /// To the block `aux`, or without one `imm` instructions on.
    bcc,
    bra,
    bsr,
    jmp,
    jsr,
    dbcc,
    rts,
    rtd,
    rte,
    rtr,
    link,
    unlk,
    /// imm: which registers, bit 0 is d0. To d, or from s.
    movem_out,
    movem_in,
    /// r is written to d if s is there; s gets what was there.
    cas,
    tas,
    trap,
    illegal,
    trapv,
    // floats
    /// Between registers with 80 bits; from memory or a data register; to memory or one.
    fmove,
    fadd,
    fsub,
    fmul,
    fdiv,
    fsqrt,
    fabs,
    fneg,
    fint,
    fintrz,
    // rounded to 32 or 64 bits: 68040 and 68060
    fsmove,
    fsadd,
    fssub,
    fsmul,
    fsdiv,
    fssqrt,
    fdmove,
    fdadd,
    fdsub,
    fdmul,
    fddiv,
    fdsqrt,
    fcmp,
    ftst,
    /// The register that says how to round.
    fpcr_out,
    fpcr_in,
    fbcc,
    fscc,
    /// imm: which registers, bit 0 is fp0. d is `-(a)` or a place, s `(a)+` or a place.
    fmovem_out,
    fmovem_in,
    // of the symbol `aux`, by way of `how`
    call_sym,
    jmp_sym,
};

pub const M = struct {
    op: Op,
    size: Size = .l,
    s: Ea = .none,
    d: Ea = .none,
    r: u8 = no_reg,
    /// `cond`; of floats a predicate.
    cc: u8 = 0,
    how: How = .absolute,
    aux: u32 = none,
    imm: i64 = 0,
    loc: u32 = 0,
};

pub const eq = 7;
pub const ne = 6;
/// The number a condition has in an instruction; its lowest bit turns it around.
pub fn cond(c: ir.Cc) u8 {
    return switch (c) {
        .eq => eq,
        .ne => ne,
        .slt => 13,
        .sle => 15,
        .sgt => 14,
        .sge => 12,
        .ult => 5,
        .ule => 3,
        .ugt => 2,
        .uge => 4,
    };
}
/// For floats: only `.ne` holds for what is no number. x ^ 15 is its opposite.
pub fn predicate(c: ir.Cc) Error!u8 {
    return switch (c) {
        .eq => 1,
        .ne => 14,
        .ugt => 2,
        .uge => 3,
        .ult => 4,
        .ule => 5,
        else => error.Unsupported,
    };
}

pub fn fits8(x: i64) bool {
    return x >= -0x80 and x <= 0x7f;
}
pub fn fits16(x: i64) bool {
    return x >= -0x8000 and x <= 0x7fff;
}

/// A place in an instruction where the address of a symbol goes, as 32 bits unless `how` says
/// otherwise.
pub const Fix = struct { at: u8, how: How, sym: u32, off: i64 };
/// One instruction as words.
pub const Out = struct {
    w: [12]u16 = undefined,
    n: u8 = 0,
    fix: [2]Fix = undefined,
    nf: u8 = 0,

    pub fn len(o: *const Out) u32 {
        return 2 * @as(u32, o.n);
    }
    fn word(o: *Out, x: u32) Error!void {
        if (o.n == o.w.len) return error.Unsupported;
        o.w[o.n] = @truncate(x);
        o.n += 1;
    }
    fn long(o: *Out, x: i64) Error!void {
        const u: u32 = @bitCast(@as(i32, @truncate(x)));
        try o.word(u >> 16);
        try o.word(u);
    }
    fn fixup(o: *Out, how: How, sym: u32, off: i64) Error!void {
        if (o.nf == o.fix.len) return error.Unsupported;
        o.fix[o.nf] = .{ .at = 2 * o.n, .how = how, .sym = sym, .off = off };
        o.nf += 1;
    }
    /// The six bits that name an operand; what more it needs becomes words. `z`: of a constant.
    fn place(o: *Out, p: Ea, z: Size) Error!u32 {
        switch (p) {
            .none => return error.Unsupported,
            .reg => |g| {
                if (g >= vec) return error.Unsupported;
                return g;
            },
            .imm => |v| {
                switch (z) {
                    .b => try o.word(@as(u8, @truncate(@as(u64, @bitCast(v))))),
                    .w => try o.word(@as(u16, @truncate(@as(u64, @bitCast(v))))),
                    .l, .s => try o.long(v),
                    .d => {
                        try o.long(v >> 32);
                        try o.long(v);
                    },
                    .x => return error.Unsupported,
                }
                return 0o74;
            },
            .mem => |m| return o.memory(m),
            .name => |x| {
                if (z != .l) return error.Unsupported;
                try o.fixup(x.how, x.sym, x.off);
                try o.long(0);
                return 0o74;
            },
        }
    }
    fn memory(o: *Out, m0: Mem) Error!u32 {
        var m = m0;
        if (m.scale > 3) return error.Unsupported;
        if (m.step != .no) {
            if (m.base < a0 or m.base > sp or m.index != no_reg or m.disp != 0 or m.sym != none) return error.Unsupported;
            return (if (m.step == .before) @as(u32, 0o40) else 0o30) | (m.base - a0);
        }
        const symbolic = m.sym != none or m.how == .table;
        const near = m.pc or (symbolic and m.how.isNear());
        if (near) {
            if (m.base != no_reg) return error.Unsupported;
            if (m.index == no_reg and m.how == .relative16) {
                try o.fixup(m.how, m.sym, m.disp);
                try o.word(0);
                return 0o72;
            }
            if (!symbolic and m.index == no_reg and fits16(m.disp)) {
                try o.word(@as(u16, @bitCast(@as(i16, @intCast(m.disp)))));
                return 0o72;
            }
            if (!symbolic and m.index != no_reg and fits8(m.disp)) {
                try o.word(try indexOf(m) | @as(u8, @bitCast(@as(i8, @intCast(m.disp)))));
                return 0o73;
            }
            var x: u32 = 0x0130;
            if (m.index == no_reg) x |= 0x40 else x |= try indexOf(m);
            try o.word(x);
            // From the word that was just written.
            if (symbolic) {
                try o.fixup(m.how, m.sym, @as(i64, m.disp) + 2);
                try o.long(0);
            } else try o.long(m.disp);
            return 0o73;
        }
        // A data register is an index without a base.
        if (m.base < a0) {
            if (m.index == no_reg) {
                m.index = m.base;
                m.base = no_reg;
                m.scale = 0;
            } else if (m.index >= a0 and m.index <= sp and m.scale == 0 and !m.short) {
                std.mem.swap(u8, &m.base, &m.index);
            } else return error.Unsupported;
        } else if (m.base > sp and m.base != no_reg) return error.Unsupported;
        if (m.index == no_reg and m.base == no_reg) {
            if (!symbolic and fits16(m.disp)) {
                try o.word(@as(u16, @bitCast(@as(i16, @intCast(m.disp)))));
                return 0o70;
            }
            if (symbolic and m.how == .absolute16) {
                try o.fixup(m.how, m.sym, m.disp);
                try o.word(0);
                return 0o70;
            }
            if (symbolic) {
                try o.fixup(m.how, m.sym, m.disp);
                try o.long(0);
            } else try o.long(m.disp);
            return 0o71;
        }
        const base: u32 = if (m.base == no_reg) 0 else m.base - a0;
        if (!symbolic and m.index == no_reg) {
            if (m.disp == 0) return 0o20 | base;
            if (fits16(m.disp)) {
                try o.word(@as(u16, @bitCast(@as(i16, @intCast(m.disp)))));
                return 0o50 | base;
            }
        }
        if (symbolic and m.index == no_reg and m.how == .absolute16) {
            try o.fixup(m.how, m.sym, m.disp);
            try o.word(0);
            return 0o50 | base;
        }
        if (!symbolic and m.base != no_reg and fits8(m.disp)) {
            try o.word(try indexOf(m) | @as(u8, @bitCast(@as(i8, @intCast(m.disp)))));
            return 0o60 | base;
        }
        var x: u32 = 0x0100;
        if (m.base == no_reg) x |= 0x80;
        if (m.index == no_reg) x |= 0x40 else x |= try indexOf(m);
        if (symbolic) {
            try o.word(x | 0x30);
            try o.fixup(m.how, m.sym, m.disp);
            try o.long(0);
        } else if (m.disp == 0) {
            try o.word(x | 0x10);
        } else if (fits16(m.disp)) {
            try o.word(x | 0x20);
            try o.word(@as(u16, @bitCast(@as(i16, @intCast(m.disp)))));
        } else {
            try o.word(x | 0x30);
            try o.long(m.disp);
        }
        return 0o60 | base;
    }
    /// The upper byte of the word that says which index.
    fn indexOf(m: Mem) Error!u32 {
        if (m.index > sp) return error.Unsupported;
        return (@as(u32, m.index) << 12) | @as(u32, if (m.short) 0 else 0x0800) | (@as(u32, m.scale) << 9);
    }
};

fn isData(x: Ea) bool {
    return x == .reg and x.reg < a0;
}
fn isAddress(x: Ea) bool {
    return x == .reg and x.reg >= a0 and x.reg <= sp;
}
fn isFloat(x: Ea) bool {
    return x == .reg and x.reg >= vec and x.reg < vec + 8;
}
fn data(x: Ea) Error!u32 {
    return if (isData(x)) x.reg else error.Unsupported;
}
fn address(x: Ea) Error!u32 {
    return if (isAddress(x)) x.reg - a0 else error.Unsupported;
}
fn float(x: Ea) Error!u32 {
    return if (isFloat(x)) x.reg - vec else error.Unsupported;
}
/// Two bits for bytes, words and longs.
fn width(z: Size) Error!u32 {
    return switch (z) {
        .b => 0,
        .w => 1,
        .l => 2,
        else => error.Unsupported,
    };
}
/// Can be written.
fn alterable(x: Ea) bool {
    return switch (x) {
        .reg => |g| g < a0,
        .mem => |m| !m.pc and !((m.sym != none or m.how == .table) and m.how.isNear()),
        else => false,
    };
}

/// The words of `m`, without `call_sym` and `jmp_sym`. A jump to a block gets a distance
/// of zero, in as many bytes as `size` says.
pub fn encode(m: M) Error!Out {
    var o: Out = .{};
    // The first word is only known when the operands are done.
    try o.word(0);
    o.w[0] = @truncate(try first(m, &o));
    return o;
}
fn first(m: M, o: *Out) Error!u32 {
    switch (m.op) {
        .nop => return 0x4e71,
        .rts => return 0x4e75,
        .rte => return 0x4e73,
        .rtr => return 0x4e77,
        .trapv => return 0x4e76,
        .illegal => return 0x4afc,
        .rtd => {
            if (!fits16(m.imm)) return error.Unsupported;
            try o.word(@as(u16, @bitCast(@as(i16, @intCast(m.imm)))));
            return 0x4e74;
        },
        .trap => {
            if (m.imm < 0 or m.imm > 15) return error.Unsupported;
            return 0x4e40 | @as(u32, @intCast(m.imm));
        },
        .move => {
            const z = try width(m.size);
            if (m.size == .b and (isAddress(m.s) or isAddress(m.d))) return error.Unsupported;
            if (m.s == .imm and isData(m.d) and m.size == .l and fits8(m.s.imm)) {
                return 0x7000 | ((try data(m.d)) << 9) | @as(u8, @bitCast(@as(i8, @intCast(m.s.imm))));
            }
            const s = try o.place(m.s, m.size);
            if (!isAddress(m.d) and !alterable(m.d)) return error.Unsupported;
            const d = try o.place(m.d, m.size);
            return ([3]u32{ 0x1000, 0x3000, 0x2000 })[z] | ((d & 7) << 9) | ((d >> 3) << 6) | s;
        },
        .lea => {
            if (m.s != .mem or m.s.mem.step != .no) return error.Unsupported;
            const d = try address(m.d);
            return 0x41c0 | (d << 9) | try o.place(m.s, .l);
        },
        .pea => {
            if (m.s != .mem or m.s.mem.step != .no) return error.Unsupported;
            return 0x4840 | try o.place(m.s, .l);
        },
        .exg => {
            if (isData(m.s) and isData(m.d)) return 0xc140 | (@as(u32, m.d.reg) << 9) | m.s.reg;
            if (isAddress(m.s) and isAddress(m.d)) return 0xc148 | ((try address(m.d)) << 9) | try address(m.s);
            const x = if (isData(m.d)) m.d else m.s;
            const y = if (isData(m.d)) m.s else m.d;
            return 0xc188 | ((try data(x)) << 9) | try address(y);
        },
        .swap => return 0x4840 | try data(m.d),
        .clr, .neg, .negx, .not, .tst => {
            const z = try width(m.size);
            if (m.op == .tst) {
                if (m.d == .imm or m.d == .name or (m.size == .b and isAddress(m.d))) return error.Unsupported;
            } else if (!alterable(m.d)) return error.Unsupported;
            const x: u32 = switch (m.op) {
                .clr => 0x4200,
                .neg => 0x4400,
                .negx => 0x4000,
                .not => 0x4600,
                else => 0x4a00,
            };
            return x | (z << 6) | try o.place(m.d, m.size);
        },
        .add, .sub, .cmp => {
            const z = try width(m.size);
            const x: u32 = switch (m.op) {
                .add => 0xd000,
                .sub => 0x9000,
                else => 0xb000,
            };
            if (m.size == .b and isAddress(m.s)) return error.Unsupported;
            // A small number, which leaves the flags alone when d is an address register.
            if (m.op != .cmp and m.s == .imm and m.s.imm >= 1 and m.s.imm <= 8 and !(isAddress(m.d) and m.size == .b)) {
                if (!isAddress(m.d) and !alterable(m.d)) return error.Unsupported;
                const n: u32 = @intCast(m.s.imm & 7);
                return @as(u32, if (m.op == .add) 0x5000 else 0x5100) | (n << 9) | (z << 6) | try o.place(m.d, m.size);
            }
            if (isAddress(m.d)) {
                if (m.size == .b) return error.Unsupported;
                return x | ((try address(m.d)) << 9) | (if (m.size == .w) @as(u32, 0xc0) else 0x1c0) | try o.place(m.s, m.size);
            }
            if (m.s == .imm or m.s == .name) {
                if (m.op == .cmp) {
                    if (m.d == .imm) return error.Unsupported;
                } else if (!alterable(m.d)) return error.Unsupported;
                _ = try o.place(m.s, m.size);
                return @as(u32, switch (m.op) {
                    .add => 0x0600,
                    .sub => 0x0400,
                    else => 0x0c00,
                }) | (z << 6) | try o.place(m.d, m.size);
            }
            if (isData(m.d)) return x | (@as(u32, m.d.reg) << 9) | (z << 6) | try o.place(m.s, m.size);
            if (m.op == .cmp) {
                // (a)+, (b)+
                if (m.s != .mem or m.d != .mem or m.s.mem.step != .after or m.d.mem.step != .after) return error.Unsupported;
                return 0xb108 | (@as(u32, m.d.mem.base - a0) << 9) | (z << 6) | (m.s.mem.base - a0);
            }
            if (!alterable(m.d)) return error.Unsupported;
            return x | ((try data(m.s)) << 9) | 0x100 | (z << 6) | try o.place(m.d, m.size);
        },
        .@"and", .@"or", .eor => {
            const z = try width(m.size);
            if (isAddress(m.s) or !alterable(m.d)) return error.Unsupported;
            if (m.s == .imm or m.s == .name) {
                _ = try o.place(m.s, m.size);
                return @as(u32, switch (m.op) {
                    .@"and" => 0x0200,
                    .@"or" => 0x0000,
                    else => 0x0a00,
                }) | (z << 6) | try o.place(m.d, m.size);
            }
            const x: u32 = switch (m.op) {
                .@"and" => 0xc000,
                .@"or" => 0x8000,
                else => 0xb000,
            };
            if (m.op != .eor and isData(m.d)) return x | (@as(u32, m.d.reg) << 9) | (z << 6) | try o.place(m.s, m.size);
            return x | ((try data(m.s)) << 9) | 0x100 | (z << 6) | try o.place(m.d, m.size);
        },
        .addx, .subx => {
            const x = @as(u32, if (m.op == .addx) 0xd100 else 0x9100) | ((try width(m.size)) << 6);
            if (m.s == .mem and m.d == .mem and m.s.mem.step == .before and m.d.mem.step == .before)
                return x | 8 | (@as(u32, m.d.mem.base - a0) << 9) | (m.s.mem.base - a0);
            return x | ((try data(m.d)) << 9) | try data(m.s);
        },
        .extw => return 0x4880 | try data(m.d),
        .extl => return 0x48c0 | try data(m.d),
        .extbl => return 0x49c0 | try data(m.d),
        .asl, .asr, .lsl, .lsr, .rol, .ror, .roxl, .roxr => {
            const kind: u32 = switch (m.op) {
                .asl, .asr => 0,
                .lsl, .lsr => 1,
                .roxl, .roxr => 2,
                else => 3,
            };
            const left: u32 = switch (m.op) {
                .asl, .lsl, .rol, .roxl => 0x100,
                else => 0,
            };
            if (m.d == .mem) {
                // Of 16 bits, by one.
                if (m.size != .w or m.s != .imm or m.s.imm != 1 or !alterable(m.d)) return error.Unsupported;
                return 0xe0c0 | (kind << 9) | left | try o.place(m.d, .w);
            }
            const x = 0xe000 | left | ((try width(m.size)) << 6) | (kind << 3) | try data(m.d);
            if (m.s == .imm) {
                if (m.s.imm < 1 or m.s.imm > 8) return error.Unsupported;
                return x | (@as(u32, @intCast(m.s.imm & 7)) << 9);
            }
            return x | ((try data(m.s)) << 9) | 0x20;
        },
        .mulu, .muls, .divu, .divs => {
            if (isAddress(m.s)) return error.Unsupported;
            const signed: u32 = if (m.op == .muls or m.op == .divs) 0x800 else 0;
            const d = try data(m.d);
            const mul = m.op == .mulu or m.op == .muls;
            const both = if (mul) m.r != no_reg else m.imm != 0;
            const r = if (m.r == no_reg) d else try data(.{ .reg = m.r });
            try o.word((d << 12) | signed | @as(u32, if (both) 0x400 else 0) | (if (mul and !both) 0 else r));
            return @as(u32, if (mul) 0x4c00 else 0x4c40) | try o.place(m.s, .l);
        },
        .muluw, .mulsw, .divuw, .divsw => {
            if (isAddress(m.s)) return error.Unsupported;
            return @as(u32, switch (m.op) {
                .muluw => 0xc0c0,
                .mulsw => 0xc1c0,
                .divuw => 0x80c0,
                else => 0x81c0,
            }) | ((try data(m.d)) << 9) | try o.place(m.s, .w);
        },
        .bftst, .bfchg, .bfclr, .bfset, .bfextu, .bfexts, .bfffo, .bfins => {
            const from: u32 = @intCast((m.imm >> 6) & 31);
            const count: u32 = @intCast(m.imm & 63);
            if (count < 1 or count > 32 or !(isData(m.s) or (m.s == .mem and m.s.mem.step == .no))) return error.Unsupported;
            const d: u32 = switch (m.op) {
                .bfextu, .bfexts, .bfffo, .bfins => try data(m.d),
                else => 0,
            };
            // `r`: the first bit is what this register says.
            if (m.r != no_reg) {
                try o.word((d << 12) | 0x800 | ((try data(.{ .reg = m.r })) << 6) | (count & 31));
            } else try o.word((d << 12) | (from << 6) | (count & 31));
            return @as(u32, switch (m.op) {
                .bftst => 0xe8c0,
                .bfextu => 0xe9c0,
                .bfchg => 0xeac0,
                .bfexts => 0xebc0,
                .bfclr => 0xecc0,
                .bfffo => 0xedc0,
                .bfset => 0xeec0,
                else => 0xefc0,
            }) | try o.place(m.s, .l);
        },
        .btst, .bchg, .bclr, .bset => {
            const x: u32 = switch (m.op) {
                .btst => 0,
                .bchg => 0x40,
                .bclr => 0x80,
                else => 0xc0,
            };
            if (isAddress(m.d) or m.d == .none or (m.op != .btst and !alterable(m.d))) return error.Unsupported;
            if (m.s == .imm) {
                if (m.s.imm < 0 or m.s.imm > 255 or m.d == .imm) return error.Unsupported;
                try o.word(@intCast(m.s.imm));
                return 0x0800 | x | try o.place(m.d, .b);
            }
            return 0x0100 | ((try data(m.s)) << 9) | x | try o.place(m.d, .b);
        },
        .scc => {
            if (!alterable(m.d)) return error.Unsupported;
            return 0x50c0 | (@as(u32, m.cc & 15) << 8) | try o.place(m.d, .b);
        },
        .tas => {
            if (!alterable(m.d)) return error.Unsupported;
            return 0x4ac0 | try o.place(m.d, .b);
        },
        .dbcc => {
            try o.word(0);
            return 0x50c8 | (@as(u32, m.cc & 15) << 8) | try data(m.d);
        },
        .bcc, .bra, .bsr => {
            const x: u32 = switch (m.op) {
                .bcc => 0x6000 | (@as(u32, m.cc & 15) << 8),
                .bra => 0x6000,
                else => 0x6100,
            };
            if (m.op == .bcc and (m.cc & 15) < 2) return error.Unsupported;
            switch (m.size) {
                .b => return x,
                .w => {
                    try o.word(0);
                    return x;
                },
                .l => {
                    try o.long(0);
                    return x | 0xff;
                },
                else => return error.Unsupported,
            }
        },
        .jmp, .jsr => {
            if (m.d != .mem or m.d.mem.step != .no) return error.Unsupported;
            return @as(u32, if (m.op == .jmp) 0x4ec0 else 0x4e80) | try o.place(m.d, .l);
        },
        .link => {
            const g = try address(m.d);
            if (fits16(m.imm)) {
                try o.word(@as(u16, @bitCast(@as(i16, @intCast(m.imm)))));
                return 0x4e50 | g;
            }
            try o.long(m.imm);
            return 0x4808 | g;
        },
        .unlk => return 0x4e58 | try address(m.d),
        .movem_out, .movem_in => {
            const out = m.op == .movem_out;
            const x = if (out) m.d else m.s;
            if (x != .mem or (m.size != .w and m.size != .l)) return error.Unsupported;
            const down = x.mem.step == .before;
            if ((out and x.mem.step == .after) or (!out and down) or (out and !alterable(x))) return error.Unsupported;
            var list: u16 = @truncate(@as(u64, @bitCast(m.imm)));
            if (down) list = @bitReverse(list);
            try o.word(list);
            return @as(u32, if (out) 0x4880 else 0x4c80) | @as(u32, if (m.size == .l) 0x40 else 0) | try o.place(x, .l);
        },
        .cas => {
            const z = try width(m.size);
            if (m.d != .mem or !alterable(m.d)) return error.Unsupported;
            try o.word(((try data(.{ .reg = m.r })) << 6) | try data(m.s));
            return 0x08c0 | ((z + 1) << 9) | try o.place(m.d, m.size);
        },
        .fmove, .fadd, .fsub, .fmul, .fdiv, .fsqrt, .fabs, .fneg, .fint, .fintrz, .fcmp, .ftst, .fsmove, .fsadd, .fssub, .fsmul, .fsdiv, .fssqrt, .fdmove, .fdadd, .fdsub, .fdmul, .fddiv, .fdsqrt => {
            if (m.op == .fmove and !isFloat(m.d)) {
                if (!alterable(m.d) or (isData(m.d) and (m.size == .d or m.size == .x))) return error.Unsupported;
                try o.word(0x6000 | ((try format(m.size)) << 10) | ((try float(m.s)) << 7));
                return 0xf200 | try o.place(m.d, m.size);
            }
            const d: u32 = if (m.op == .ftst) 0 else try float(m.d);
            const x: u32 = (d << 7) | opmode(m.op);
            if (isFloat(m.s)) {
                try o.word(((try float(m.s)) << 10) | x);
                return 0xf200;
            }
            if (isAddress(m.s) or (isData(m.s) and (m.size == .d or m.size == .x))) return error.Unsupported;
            try o.word(0x4000 | ((try format(m.size)) << 10) | x);
            return 0xf200 | try o.place(m.s, m.size);
        },
        .fpcr_out => {
            if (!alterable(m.d)) return error.Unsupported;
            try o.word(0xb000);
            return 0xf200 | try o.place(m.d, .l);
        },
        .fpcr_in => {
            if (isAddress(m.s)) return error.Unsupported;
            try o.word(0x9000);
            return 0xf200 | try o.place(m.s, .l);
        },
        .fbcc => {
            switch (m.size) {
                .b, .w => {
                    try o.word(0);
                    return 0xf280 | @as(u32, m.cc & 63);
                },
                .l => {
                    try o.long(0);
                    return 0xf2c0 | @as(u32, m.cc & 63);
                },
                else => return error.Unsupported,
            }
        },
        .fscc => {
            if (!alterable(m.d)) return error.Unsupported;
            try o.word(m.cc & 63);
            return 0xf240 | try o.place(m.d, .b);
        },
        .fmovem_out, .fmovem_in => {
            const out = m.op == .fmovem_out;
            const x = if (out) m.d else m.s;
            if (x != .mem) return error.Unsupported;
            const down = x.mem.step == .before;
            if ((out and x.mem.step == .after) or (!out and down) or (out and !alterable(x))) return error.Unsupported;
            var list: u8 = @truncate(@as(u64, @bitCast(m.imm)));
            if (!down) list = @bitReverse(list);
            try o.word(@as(u32, if (out) 0xe000 else 0xc000) | @as(u32, if (down) 0 else 0x1000) | list);
            return 0xf200 | try o.place(x, .x);
        },
        .call_sym, .jmp_sym => return error.Unsupported,
    }
}
fn format(z: Size) Error!u32 {
    return switch (z) {
        .l => 0,
        .s => 1,
        .x => 2,
        .w => 4,
        .d => 5,
        .b => 6,
    };
}
fn opmode(op: Op) u32 {
    return switch (op) {
        .fmove => 0x00,
        .fint => 0x01,
        .fintrz => 0x03,
        .fsqrt => 0x04,
        .fabs => 0x18,
        .fneg => 0x1a,
        .fdiv => 0x20,
        .fadd => 0x22,
        .fmul => 0x23,
        .fsub => 0x28,
        .fcmp => 0x38,
        .ftst => 0x3a,
        .fsmove => 0x40,
        .fssqrt => 0x41,
        .fdmove => 0x44,
        .fdsqrt => 0x45,
        .fsdiv => 0x60,
        .fsadd => 0x62,
        .fsmul => 0x63,
        .fddiv => 0x64,
        .fdadd => 0x66,
        .fdmul => 0x67,
        .fssub => 0x68,
        .fdsub => 0x6c,
        else => unreachable,
    };
}

fn expect(want: []const u16, m: M) !void {
    const o = try encode(m);
    try std.testing.expectEqualSlices(u16, want, o.w[0..o.n]);
}
fn at(base: u8, disp: i32) Ea {
    return .{ .mem = .{ .base = base, .disp = disp } };
}
fn data_(n: u8) Ea {
    return .{ .reg = n };
}

test "moves and addresses" {
    const push: Ea = .{ .mem = .{ .base = sp, .step = .before } };
    const pop: Ea = .{ .mem = .{ .base = sp, .step = .after } };
    try expect(&.{ 0x202e, 0x0008 }, .{ .op = .move, .s = at(fp, 8), .d = data_(0) });
    try expect(&.{0x2f00}, .{ .op = .move, .s = data_(0), .d = push });
    try expect(&.{0x241f}, .{ .op = .move, .s = pop, .d = data_(2) });
    try expect(&.{0x70ff}, .{ .op = .move, .s = .{ .imm = -1 }, .d = data_(0) });
    try expect(&.{ 0x203c, 0x1234, 0x5678 }, .{ .op = .move, .s = .{ .imm = 0x1234_5678 }, .d = data_(0) });
    try expect(&.{ 0x206f, 0x0004 }, .{ .op = .move, .s = at(sp, 4), .d = data_(8) });
    try expect(&.{ 0x1d40, 0xfffb }, .{ .op = .move, .size = .b, .s = data_(0), .d = at(fp, -5) });
    try expect(&.{ 0x4fef, 0x0004 }, .{ .op = .lea, .s = at(sp, 4), .d = data_(sp) });
    // (4,%a0,%d1.l*4)
    try expect(&.{ 0x2030, 0x1c04 }, .{ .op = .move, .s = .{ .mem = .{ .base = 8, .index = 1, .scale = 2, .disp = 4 } }, .d = data_(0) });
    // (0x12345,%a0,%d1.l)
    try expect(&.{ 0x2030, 0x1930, 0x0001, 0x2345 }, .{ .op = .move, .s = .{ .mem = .{ .base = 8, .index = 1, .disp = 0x12345 } }, .d = data_(0) });
    // (%d3.l) and (0x100,%d3.l*8)
    try expect(&.{ 0x2030, 0x3990 }, .{ .op = .move, .s = at(3, 0), .d = data_(0) });
    try expect(&.{ 0x2030, 0x3fa0, 0x0100 }, .{ .op = .move, .s = .{ .mem = .{ .index = 3, .scale = 3, .disp = 0x100 } }, .d = data_(0) });
    try expect(&.{ 0x48e7, 0x3f3e }, .{ .op = .movem_out, .d = push, .imm = 0x7cfc });
    try expect(&.{ 0x4cdf, 0x7cfc }, .{ .op = .movem_in, .s = pop, .imm = 0x7cfc });
    try expect(&.{ 0x4e56, 0xfff8 }, .{ .op = .link, .d = data_(fp), .imm = -8 });
    try expect(&.{0xc389}, .{ .op = .exg, .s = data_(1), .d = data_(9) });
    const o = try encode(.{ .op = .lea, .s = .{ .mem = .{ .sym = 5, .how = .relative, .disp = 12 } }, .d = data_(8) });
    try std.testing.expectEqualSlices(u16, &.{ 0x41fb, 0x0170, 0, 0 }, o.w[0..o.n]);
    try std.testing.expectEqualDeep(Fix{ .at = 4, .how = .relative, .sym = 5, .off = 14 }, o.fix[0]);
}
test "arithmetic" {
    try expect(&.{0xd081}, .{ .op = .add, .s = data_(1), .d = data_(0) });
    try expect(&.{0xd1c0}, .{ .op = .add, .s = data_(0), .d = data_(8) });
    try expect(&.{0x5088}, .{ .op = .add, .s = .{ .imm = 8 }, .d = data_(8) });
    try expect(&.{0x5381}, .{ .op = .sub, .s = .{ .imm = 1 }, .d = data_(1) });
    try expect(&.{ 0x0681, 0x0001, 0x0000 }, .{ .op = .add, .s = .{ .imm = 0x10000 }, .d = data_(1) });
    try expect(&.{ 0x0280, 0x0000, 0x00ff }, .{ .op = .@"and", .s = .{ .imm = 255 }, .d = data_(0) });
    try expect(&.{0xb380}, .{ .op = .eor, .s = data_(1), .d = data_(0) });
    try expect(&.{0xb081}, .{ .op = .cmp, .s = data_(1), .d = data_(0) });
    try expect(&.{ 0x0c00, 0x0007 }, .{ .op = .cmp, .size = .b, .s = .{ .imm = 7 }, .d = data_(0) });
    try expect(&.{0xe588}, .{ .op = .lsl, .s = .{ .imm = 2 }, .d = data_(0) });
    try expect(&.{0xe2a0}, .{ .op = .asr, .s = data_(1), .d = data_(0) });
    try expect(&.{0xd383}, .{ .op = .addx, .s = data_(3), .d = data_(1) });
    try expect(&.{0x49c0}, .{ .op = .extbl, .d = data_(0) });
    try expect(&.{ 0x4c02, 0x0401 }, .{ .op = .mulu, .s = data_(2), .d = data_(0), .r = 1 });
    try expect(&.{ 0x4c42, 0x0801 }, .{ .op = .divs, .s = data_(2), .d = data_(0), .r = 1 });
    try expect(&.{ 0x4c42, 0x0000 }, .{ .op = .divu, .s = data_(2), .d = data_(0) });
    try expect(&.{ 0xedc0, 0x1000 }, .{ .op = .bfffo, .s = data_(0), .d = data_(1), .imm = 32 });
    try expect(&.{ 0x0ed0, 0x0040 }, .{ .op = .cas, .s = data_(0), .r = 1, .d = at(8, 0) });
    try expect(&.{0x57c0}, .{ .op = .scc, .cc = eq, .d = data_(0) });
    try expect(&.{ 0x0857, 0x0007 }, .{ .op = .bchg, .size = .b, .s = .{ .imm = 7 }, .d = at(sp, 0) });
}
test "floats" {
    try expect(&.{ 0xf200, 0x0422 }, .{ .op = .fadd, .size = .x, .s = data_(17), .d = data_(16) });
    try expect(&.{ 0xf22e, 0x5400, 0x0008 }, .{ .op = .fmove, .size = .d, .s = at(fp, 8), .d = data_(16) });
    try expect(&.{ 0xf22e, 0x6500, 0xfff8 }, .{ .op = .fmove, .size = .s, .s = data_(18), .d = at(fp, -8) });
    try expect(&.{ 0xf23c, 0x9000, 0x0000, 0x0080 }, .{ .op = .fpcr_in, .s = .{ .imm = 0x80 } });
    try expect(&.{ 0xf227, 0xe00c }, .{ .op = .fmovem_out, .d = .{ .mem = .{ .base = sp, .step = .before } }, .imm = 0x0c });
    try expect(&.{ 0xf21f, 0xd030 }, .{ .op = .fmovem_in, .s = .{ .mem = .{ .base = sp, .step = .after } }, .imm = 0x0c });
    try expect(&.{ 0xf241, 0x0001 }, .{ .op = .fscc, .cc = 1, .d = data_(1) });
}
