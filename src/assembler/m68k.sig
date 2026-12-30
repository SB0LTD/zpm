//! Instructions of the Motorola 68020 and later: `move.l 8(%a0),%d0` and `move.l (8,%a0),%d0`,
//! and the older `movel %a0@(8),%d0`. A register is written with `%`; without it too, where no
//! symbol has the name. The words themselves come from ../opt/m68k_asm.sig.
//!
//! `|` begins a comment. A jump without a size is as long as it has to be; the distance of a
//! symbol has 32 bits unless `.w` or `:w` says otherwise.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const words = @import("opt").m68k_asm;

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Mod = core.Mod;
const none = types.none;
const eql = std.mem.eql;
const Ea = words.Ea;
const M = words.M;
const Size = words.Size;

const Reg = union(enum) {
    /// Data, address and floating-point registers, as the encoder numbers them.
    plain: u8,
    pc,
    sr,
    ccr,
    usp,
    /// Bits of the word that names it: fpcr, fpsr, fpiar.
    control: u16,
};

/// d0 to d7, a0 to a7, sp, fp and fp0 to fp7.
pub fn register(w: []const u8) ?u8 {
    var buf: [4]u8 = undefined;
    if (w.len < 2 or w.len > 3) return null;
    _ = std.ascii.lowerString(buf[0..w.len], w);
    const s = buf[0..w.len];
    if (eql(u8, s, "sp")) return words.sp;
    if (eql(u8, s, "fp")) return words.fp;
    const n = s[s.len - 1] -% '0';
    if (n > 7) return null;
    if (s.len == 2) return switch (s[0]) {
        'd' => n,
        'a' => words.a0 + n,
        else => null,
    };
    return if (eql(u8, s[0..2], "fp")) words.vec + n else null;
}
fn special(w: []const u8) ?Reg {
    const all = [_]struct { []const u8, Reg }{
        .{ "pc", .pc },                       .{ "sr", .sr },
        .{ "ccr", .ccr },                     .{ "usp", .usp },
        .{ "fpcr", .{ .control = 0x1000 } },  .{ "fpsr", .{ .control = 0x0800 } },
        .{ "fpiar", .{ .control = 0x0400 } },
    };
    for (&all) |*x| if (std.ascii.eqlIgnoreCase(x[0], w)) return x[1];
    return null;
}
/// The number DWARF has for it.
pub fn dwarf(w: []const u8) ?u32 {
    if (std.ascii.eqlIgnoreCase(w, "pc")) return return_column;
    return if (register(w)) |n| n else null;
}
pub const return_column = 24;

/// `@GOT` and the others, by the names that GNU's assembler has for this processor, and LLVM's.
pub fn operator(w: []const u8) ?Mod {
    const all = [_]struct { []const u8, Mod }{
        .{ "GOTPC", .gotpc },    .{ "GOTPCREL", .gotpc }, .{ "GOT", .got },        .{ "GOTOFF", .got },
        .{ "PLTPC", .plt },      .{ "PLT", .pltoff },     .{ "TLSGD", .tlsgd },    .{ "TLSLDM", .tlsldm },
        .{ "TLSLDO", .dtpoff },  .{ "DTPOFF", .dtpoff },  .{ "TLSIE", .gottpoff }, .{ "GOTTPOFF", .gottpoff },
        .{ "TLSLE", .tpoff },    .{ "TPOFF", .tpoff },
    };
    for (&all) |*x| if (std.ascii.eqlIgnoreCase(x[0], w)) return x[1];
    return null;
}

const conditions = [_][]const u8{ "t", "f", "hi", "ls", "cc", "cs", "ne", "eq", "vc", "vs", "pl", "mi", "ge", "lt", "gt", "le" };
fn condition(w: []const u8) ?u8 {
    if (eql(u8, w, "hs")) return 4;
    if (eql(u8, w, "lo")) return 5;
    for (conditions, 0..) |c, n| if (eql(u8, c, w)) return @intCast(n);
    return null;
}
const predicates = [_][]const u8{
    "f",  "eq",  "ogt", "oge", "olt", "ole", "ogl", "or",  "un",   "ueq", "ugt", "uge", "ult", "ule", "ne",  "t",
    "sf", "seq", "gt",  "ge",  "lt",  "le",  "gl",  "gle", "ngle", "ngl", "nle", "nlt", "nge", "ngt", "sne", "st",
};
fn predicateOf(w: []const u8) ?u8 {
    for (predicates, 0..) |c, n| if (eql(u8, c, w)) return @intCast(n);
    return null;
}

const Field = struct {
    /// `none`: `from` says it.
    reg: u8 = words.no_reg,
    from: u8 = 0,
    count: u8,
};
const Operand = struct {
    ea: Ea = .none,
    /// The second register of `d1:d0`; `ea` is the first.
    low: ?u8 = null,
    /// More than one register: bits as the encoder has them, those of floats from 16 on.
    list: u32 = 0,
    special: ?Reg = null,
    field: ?Field = null,
    /// A plain number.
    fn number(o: *const Operand) ?i64 {
        return if (o.ea == .imm) o.ea.imm else null;
    }
    fn plain(o: *const Operand) ?u8 {
        return if (o.ea == .reg and o.low == null and o.field == null and o.special == null) o.ea.reg else null;
    }
    /// One register is a list too.
    fn registers(o: *const Operand) ?u32 {
        if (o.list != 0) return o.list;
        return if (o.plain()) |g| @as(u32, 1) << @intCast(g) else null;
    }
};

/// The parts of an address.
const Parts = struct {
    m: words.Mem = .{},
    /// What stands in front of the registers.
    e: u32 = none,
    /// 16 bits for it.
    narrow: bool = false,
    regs: u32 = 0,
};

const Inst = struct {
    a: *Asm,
    l: *Lex,

    fn at(i: *Inst, c: u8) bool {
        return i.l.peek() == c;
    }
    /// A register, or nothing, and then the lexer has not moved.
    fn reg(i: *Inst) ?Reg {
        const l = i.l;
        const save = l.i;
        const percent = l.eat('%');
        if (percent or core.isIdent(l.peek())) {
            const start = l.i;
            while (std.ascii.isAlphanumeric(l.at(0)) or l.at(0) == '_') l.i += 1;
            const w = l.s[start..l.i];
            // Behind it only the size of an index.
            const ends = !core.isIdent(l.at(0)) or l.at(0) == '.';
            if (ends and (percent or i.a.lookup(w) == null)) {
                if (register(w)) |n| return .{ .plain = n };
                if (special(w)) |s| return s;
            }
        }
        l.i = save;
        return null;
    }
    fn general(i: *Inst) ?u8 {
        const save = i.l.i;
        if (i.reg()) |r| if (r == .plain) return r.plain;
        i.l.i = save;
        return null;
    }

    /// `.w*4`, `:l:4`, `*2` behind an index.
    fn index(i: *Inst, p: *Parts, g: u8) Error!void {
        if (p.m.index != words.no_reg) return i.a.fail("an address has only one index", .{});
        if (g > words.sp) return i.a.fail("this register cannot be an index", .{});
        p.m.index = g;
        const l = i.l;
        const mit = l.at(0) == ':';
        if (mit or l.at(0) == '.') {
            l.i += 1;
            const start = l.i;
            while (std.ascii.isAlphabetic(l.at(0))) l.i += 1;
            const w = l.s[start..l.i];
            if (std.ascii.eqlIgnoreCase(w, "w")) p.m.short = true else if (!std.ascii.eqlIgnoreCase(w, "l")) return i.a.fail("an index has 'w' or 'l'", .{});
        }
        if (l.eat('*') or (mit and l.eat(':'))) {
            const c = l.peek();
            l.i += 1;
            p.m.scale = switch (c) {
                '1' => 0,
                '2' => 1,
                '4' => 2,
                '8' => 3,
                else => return i.a.fail("the factor of an index is 1, 2, 4 or 8", .{}),
            };
        }
    }
    fn place(i: *Inst, p: *Parts, r: Reg) Error!void {
        p.regs += 1;
        switch (r) {
            .plain => |g| {
                const c = i.l.at(0);
                const first = p.m.base == words.no_reg and !p.m.pc;
                if (first and g >= words.a0 and g <= words.sp and c != '.' and c != '*' and c != ':') {
                    p.m.base = g;
                    return;
                }
                try i.index(p, g);
            },
            .pc => {
                if (p.m.pc or (p.m.base != words.no_reg and p.m.index != words.no_reg)) return i.a.fail("an address has only one base", .{});
                // `(%a0,%pc)`: what stands in front was the index.
                if (p.m.base != words.no_reg) {
                    p.m.index = p.m.base;
                    p.m.base = words.no_reg;
                }
                p.m.pc = true;
            },
            else => return i.a.fail("this register cannot be part of an address", .{}),
        }
    }
    /// What stands between parentheses, to the closing one.
    fn inside(i: *Inst, p: *Parts) Error!void {
        const l = i.l;
        while (true) {
            if (i.at('[')) return i.a.unsupported("addresses from memory are not supported", .{});
            if (i.reg()) |r| {
                try i.place(p, r);
            } else {
                if (p.e != none) return i.a.fail("an address has only one distance", .{});
                try i.distance(p);
            }
            if (l.eat(')')) return;
            if (!l.eat(',')) return i.a.fail("missing ')'", .{});
        }
    }
    /// `:w`, `.w`: how many bits a distance or an address has.
    fn width(i: *Inst, p: *Parts) Error!void {
        const l = i.l;
        if (l.at(0) != ':' and l.at(0) != '.') return;
        const save = l.i;
        l.i += 1;
        const w = l.word();
        if (std.ascii.eqlIgnoreCase(w, "w")) {
            p.narrow = true;
        } else if (!std.ascii.eqlIgnoreCase(w, "l")) l.i = save;
    }
    fn address(i: *Inst, p: *Parts) Error!Ea {
        var m = p.m;
        if (p.e != none) {
            const v = try i.a.eval(p.e);
            if (v.isConst()) {
                m.disp = if (v.off >= -0x8000_0000 and v.off <= 0xffff_ffff) @truncate(v.off) else return i.a.fail("{d} does not fit in 32 bits", .{v.off});
                if (p.narrow and !words.fits16(m.disp)) return i.a.fail("{d} does not fit in 16 bits", .{v.off});
            } else {
                if (p.narrow and m.index != words.no_reg) return i.a.unsupported("a distance of 16 bits with an index is not supported", .{});
                // The expression stands for the symbol; its operator decides later.
                m.sym = p.e;
                m.how = if (m.pc) (if (p.narrow) .relative16 else .relative) else if (p.narrow) .absolute16 else .absolute;
            }
        }
        return .{ .mem = m };
    }

    fn operand(i: *Inst) Error!Operand {
        var o = try i.bare();
        if (!i.l.eat('{')) return o;
        var f: Field = .{ .count = 0 };
        if (i.general()) |g| {
            if (g >= words.a0) return i.a.fail("a data register is needed here", .{});
            f.reg = g;
        } else {
            _ = i.l.eat('#');
            const v = try i.a.absolute(i.l);
            if (v < 0 or v > 31) return i.a.fail("{d} is not between 0 and 31", .{v});
            f.from = @intCast(v);
        }
        if (!i.l.eat(':')) return i.a.fail("missing ':' in the field", .{});
        if (i.general() != null) return i.a.unsupported("the size of a field must be a number", .{});
        _ = i.l.eat('#');
        const v = try i.a.absolute(i.l);
        if (v < 1 or v > 32) return i.a.fail("{d} is not between 1 and 32", .{v});
        f.count = @intCast(v);
        if (!i.l.eat('}')) return i.a.fail("missing '}}'", .{});
        o.field = f;
        return o;
    }
    fn bare(i: *Inst) Error!Operand {
        const l = i.l;
        const start = l.i;
        if (l.eat('#')) {
            const e = try i.a.expr(l);
            const v = try i.a.eval(e);
            return .{ .ea = if (v.isConst()) .{ .imm = v.off } else .{ .name = .{ .how = .absolute, .sym = e, .off = 0 } } };
        }
        if (l.eat('-')) {
            if (l.eat('(')) if (i.general()) |g| if (l.eat(')')) {
                if (g < words.a0 or g > words.sp) return i.a.fail("an address register is needed here", .{});
                return .{ .ea = .{ .mem = .{ .base = g, .step = .before } } };
            };
            l.i = start;
        }
        if (i.reg()) |r| {
            if (l.at(0) == '@') return i.old(r);
            if (r != .plain) return .{ .special = r };
            const g = r.plain;
            if (l.eat(':')) {
                const low = i.general() orelse return i.a.fail("the second register is missing", .{});
                return .{ .ea = .{ .reg = g }, .low = low };
            }
            if (!i.at('-') and !i.at('/')) return .{ .ea = .{ .reg = g } };
            return .{ .list = try i.list(g) };
        }
        var p: Parts = .{};
        if (i.at('(')) {
            l.i += 1;
            try i.inside(&p);
            const c = l.peek();
            if (p.regs == 0) {
                if (c == '.' or c == ':') {
                    try i.width(&p);
                    return .{ .ea = try i.address(&p) };
                }
                if (c == 0 or c == ',') return .{ .ea = try i.address(&p) };
                // The parentheses were a part of an expression.
                l.i = start;
                p = .{};
            } else {
                if (c == '+') {
                    if (p.regs != 1 or p.e != none or p.m.base == words.no_reg) return i.a.fail("only an address register can move on", .{});
                    l.i += 1;
                    p.m.step = .after;
                }
                return .{ .ea = try i.address(&p) };
            }
        }
        try i.distance(&p);
        if (l.eat('(')) try i.inside(&p);
        return .{ .ea = try i.address(&p) };
    }
    /// An expression, and how many bits it may have: `name`, `name.w`, `name:w`.
    fn distance(i: *Inst, p: *Parts) Error!void {
        const l = i.l;
        l.skip();
        // The size is no part of the name.
        const cut = stop(l.s, l.i);
        const sized = cut > l.i + 2 and l.s[cut - 2] == '.' and std.mem.indexOfScalar(u8, "wWlL", l.s[cut - 1]) != null;
        var part: Lex = .{ .s = if (sized) l.s[0 .. cut - 2] else l.s, .i = l.i };
        p.e = try i.a.expr(&part);
        l.i = part.i;
        if (!sized or l.i != cut - 2) return i.width(p);
        p.narrow = std.ascii.toLower(l.s[cut - 1]) == 'w';
        l.i = cut;
    }
    /// Where the expression that begins at `from` ends.
    fn stop(s: []const u8, from: usize) usize {
        var depth: u32 = 0;
        var quoted = false;
        const end = for (s[from..], from..) |c, k| if (quoted or c == '"') {
            if (c == '"') quoted = !quoted;
        } else switch (c) {
            '(' => {
                if (depth == 0 and k > from and (core.isIdent(s[k - 1]) or s[k - 1] == ')')) break k;
                depth += 1;
            },
            ')' => {
                if (depth == 0) break k;
                depth -= 1;
            },
            ',' => if (depth == 0) break k,
            else => {},
        } else s.len;
        return std.mem.trimEnd(u8, s[0..end], " \t\r").len;
    }
    /// `a0@`, `a0@+`, `a0@-`, `a0@(8,d0:l:4)`
    fn old(i: *Inst, r: Reg) Error!Operand {
        const l = i.l;
        l.i += 1;
        var p: Parts = .{};
        if (r == .plain and (r.plain < words.a0 or r.plain > words.sp)) return i.a.fail("an address register is needed here", .{});
        try i.place(&p, r);
        if (l.at(0) == '+' or l.at(0) == '-') {
            if (p.m.base == words.no_reg) return i.a.fail("only an address register can move on", .{});
            p.m.step = if (l.at(0) == '+') .after else .before;
            l.i += 1;
        } else if (l.at(0) == '(') {
            l.i += 1;
            try i.inside(&p);
            if (l.at(0) == '@') return i.a.unsupported("addresses from memory are not supported", .{});
        }
        return .{ .ea = try i.address(&p) };
    }
    /// `d0-d3/a2`, whose first register has been read.
    fn list(i: *Inst, first: u8) Error!u32 {
        var from = first;
        var mask: u32 = 0;
        while (true) {
            var to = from;
            if (i.l.eat('-')) to = i.general() orelse return i.a.fail("a register is missing", .{});
            if (to < from or to >= words.vec + 8) return i.a.fail("these registers are no range", .{});
            for (from..@as(usize, to) + 1) |g| mask |= @as(u32, 1) << @intCast(g);
            if (!i.l.eat('/')) return mask;
            from = i.general() orelse return i.a.fail("a register is missing", .{});
        }
    }

    fn comma(i: *Inst) Error!void {
        if (!i.l.eat(',')) return i.a.fail("an operand is missing", .{});
    }
    fn data(i: *Inst, o: *const Operand) Error!u8 {
        const g = o.plain() orelse return i.a.fail("a data register is needed here", .{});
        return if (g < words.a0) g else i.a.fail("a data register is needed here", .{});
    }

    fn put(i: *Inst, m: M) Error!void {
        const o = words.encode(m) catch return i.a.fail("'{s}' cannot have these operands", .{@tagName(m.op)});
        return i.write(&o);
    }
    fn write(i: *Inst, o: *const words.Out) Error!void {
        const a = i.a;
        const b = try a.room(o.len());
        for (o.w[0..o.n], 0..) |w, k| std.mem.writeInt(u16, b[2 * k ..][0..2], w, .big);
        a.advance(o.len());
        for (o.fix[0..o.nf]) |f| {
            const kind: Fix = switch (f.how) {
                .absolute => .d32,
                .absolute16 => .d16,
                .relative => .p32,
                .relative16 => .p16,
                else => return a.fail("this address is not supported", .{}),
            };
            try a.fixup(kind, o.len() - f.at, f.sym, @intCast(f.off), 0);
        }
    }
    /// An instruction whose first word is `first` and six bits for an operand of 16 bits.
    fn raw(i: *Inst, first: u16, ea: Ea) Error!void {
        // Multiplication takes everything but address registers.
        var o = words.encode(.{ .op = .muluw, .s = ea, .d = .{ .reg = 0 } }) catch return i.a.fail("the instruction cannot have this operand", .{});
        o.w[0] = first | (o.w[0] & 63);
        return i.write(&o);
    }
    fn plainWords(i: *Inst, list_: []const u16) Error!void {
        for (list_) |w| try i.a.int(w, 2);
    }

    /// The target of a jump of `size`; `null`: as long as it has to be.
    fn jump(i: *Inst, m0: M, size: ?Size) Error!void {
        const e = try i.a.expr(i.l);
        if (i.a.constOf(e) != null) return i.a.fail("a jump needs a label", .{});
        var m = m0;
        if (size) |z| {
            m.size = switch (z) {
                .b, .s => .b,
                .w => .w,
                .l => .l,
                else => return i.a.fail("a jump has no such size", .{}),
            };
            if (m.op == .fbcc and m.size == .b) return i.a.fail("this jump has at least 16 bits", .{});
            try i.put(m);
            return switch (m.size) {
                // From behind the first word.
                .b => i.a.fixup(.p8, 1, e, -1, short_jump),
                .w => i.a.fixup(.p16, 2, e, 0, 0),
                else => i.a.fixup(.p32, 4, e, 0, 0),
            };
        }
        m.size = .w;
        const o = words.encode(m) catch return i.a.fail("there is no such jump", .{});
        return i.a.relaxed(0, o.w[0], e);
    }
};
/// `Fixup.aux` of a jump whose distance is a part of the first word.
pub const short_jump = 1;
/// Whether the distance `x` can be where `f` is; other numbers may be without a sign.
pub fn check(a: *Asm, f: *const Fixup, x: i64) Error!void {
    if (f.kind == .p16 and !words.fits16(x)) return a.fail("the distance {d} does not fit in 16 bits", .{x});
    // 0 and -1 say that the distance follows.
    if (f.kind == .p8 and f.aux == short_jump and (x == 0 or x == -1 or !words.fits8(x))) return a.fail("the target of this jump is too near or too far away for 8 bits", .{});
}

// Jumps that the layout makes longer: `Frag.value` is the first word of the form with 16 bits.

fn isFloat(f: *const core.Frag) bool {
    return f.value >> 12 == 0xf;
}
pub fn measure(a: *Asm, f: *const core.Frag) Error!u64 {
    if (f.size >= 6) return 6;
    const v = try a.eval(f.expr);
    if (v.plus != none and v.minus == none and v.mod == .none) if (a.locate(v.plus)) |x| {
        const s = a.symbols.at(v.plus);
        if (s.binding == .local and s.kind != .ifunc and a.sectionOfFrag(x.frag) == a.chains.at(f.chain).section) {
            const d = a.addressOf(x) +% v.off -% @as(i64, @bitCast(f.addr)) -% 2;
            // Only longer than before, or this may not end.
            if (f.size <= 2 and !isFloat(f) and d != 0 and d != -1 and words.fits8(d)) return 2;
            if (words.fits16(d)) return 4;
        }
    };
    return 6;
}
pub fn putJump(b: []u8, f: *const core.Frag) void {
    @memset(b, 0);
    const long: u16 = if (isFloat(f)) 0x40 else 0xff;
    std.mem.writeInt(u16, b[0..2], @as(u16, @intCast(f.value)) | (if (f.size == 6) long else 0), .big);
}
pub fn jumpWidth(f: *const core.Frag) u32 {
    return if (f.size == 2) 1 else @intCast(f.size - 2);
}
pub fn jumpFix(f: *const core.Frag) Fix {
    return switch (f.size) {
        2 => .p8,
        4 => .p16,
        else => .p32,
    };
}

/// The shape of the operands.
const F = enum {
    fixed,
    /// ea -> d
    one,
    /// s, d
    two,
    /// The same, 32 bits.
    lea,
    quick,
    pea,
    long, // one data register
    ext,
    shift,
    mul,
    div,
    field,
    field_to,
    field_from,
    bit,
    byte,
    jump,
    link,
    unlk,
    number, // rtd, trap
    movem,
    fmovem,
    cas,
    logic,
    move,
    float,
    float_one,
    float_move,
    ftst,
};
const Entry = struct { []const u8, words.Op, F };
const table = [_]Entry{
    .{ "nop", .nop, .fixed },            .{ "rts", .rts, .fixed },          .{ "rte", .rte, .fixed },          .{ "rtr", .rtr, .fixed },
    .{ "trapv", .trapv, .fixed },        .{ "illegal", .illegal, .fixed },  .{ "rtd", .rtd, .number },         .{ "trap", .trap, .number },
    .{ "move", .move, .move },           .{ "movea", .move, .two },         .{ "moveq", .move, .quick },       .{ "lea", .lea, .lea },
    .{ "pea", .pea, .pea },              .{ "exg", .exg, .lea },            .{ "swap", .swap, .long },         .{ "clr", .clr, .one },
    .{ "neg", .neg, .one },              .{ "negx", .negx, .one },          .{ "not", .not, .one },            .{ "tst", .tst, .one },
    .{ "add", .add, .two },              .{ "adda", .add, .two },           .{ "addi", .add, .two },           .{ "addq", .add, .two },
    .{ "sub", .sub, .two },              .{ "suba", .sub, .two },           .{ "subi", .sub, .two },           .{ "subq", .sub, .two },
    .{ "cmp", .cmp, .two },              .{ "cmpa", .cmp, .two },           .{ "cmpi", .cmp, .two },           .{ "cmpm", .cmp, .two },
    .{ "and", .@"and", .logic },         .{ "andi", .@"and", .logic },      .{ "or", .@"or", .logic },         .{ "ori", .@"or", .logic },
    .{ "eor", .eor, .logic },            .{ "eori", .eor, .logic },         .{ "addx", .addx, .two },          .{ "subx", .subx, .two },
    .{ "ext", .extw, .ext },             .{ "extb", .extbl, .ext },         .{ "asl", .asl, .shift },          .{ "asr", .asr, .shift },
    .{ "lsl", .lsl, .shift },            .{ "lsr", .lsr, .shift },          .{ "rol", .rol, .shift },          .{ "ror", .ror, .shift },
    .{ "roxl", .roxl, .shift },          .{ "roxr", .roxr, .shift },        .{ "mulu", .mulu, .mul },          .{ "muls", .muls, .mul },
    .{ "divu", .divu, .div },            .{ "divs", .divs, .div },          .{ "divul", .divu, .div },         .{ "divsl", .divs, .div },
    .{ "bftst", .bftst, .field },        .{ "bfchg", .bfchg, .field },      .{ "bfclr", .bfclr, .field },      .{ "bfset", .bfset, .field },
    .{ "bfextu", .bfextu, .field_from }, .{ "bfexts", .bfexts, .field_from }, .{ "bfffo", .bfffo, .field_from }, .{ "bfins", .bfins, .field_to },
    .{ "btst", .btst, .bit },            .{ "bchg", .bchg, .bit },          .{ "bclr", .bclr, .bit },          .{ "bset", .bset, .bit },
    .{ "tas", .tas, .byte },             .{ "jmp", .jmp, .jump },           .{ "jsr", .jsr, .jump },           .{ "link", .link, .link },
    .{ "unlk", .unlk, .unlk },           .{ "movem", .movem_out, .movem },  .{ "fmovem", .fmovem_out, .fmovem }, .{ "cas", .cas, .cas },
    .{ "fmove", .fmove, .float_move },   .{ "fadd", .fadd, .float },        .{ "fsub", .fsub, .float },        .{ "fmul", .fmul, .float },
    .{ "fdiv", .fdiv, .float },          .{ "fcmp", .fcmp, .float },        .{ "ftst", .ftst, .ftst },         .{ "fsqrt", .fsqrt, .float_one },
    .{ "fabs", .fabs, .float_one },      .{ "fneg", .fneg, .float_one },    .{ "fint", .fint, .float_one },    .{ "fintrz", .fintrz, .float_one },
    .{ "fsmove", .fsmove, .float },      .{ "fsadd", .fsadd, .float },      .{ "fssub", .fssub, .float },      .{ "fsmul", .fsmul, .float },
    .{ "fsdiv", .fsdiv, .float },        .{ "fssqrt", .fssqrt, .float_one }, .{ "fdmove", .fdmove, .float },    .{ "fdadd", .fdadd, .float },
    .{ "fdsub", .fdsub, .float },        .{ "fdmul", .fdmul, .float },      .{ "fddiv", .fddiv, .float },      .{ "fdsqrt", .fdsqrt, .float_one },
};
fn sizeOf(c: u8) ?Size {
    return switch (c) {
        'b' => .b,
        'w' => .w,
        'l' => .l,
        's' => .s,
        'd' => .d,
        'x' => .x,
        else => null,
    };
}
fn find(w: []const u8) ?*const Entry {
    for (&table) |*t| if (eql(u8, t[0], w)) return t;
    return null;
}

pub fn instruction(a: *Asm, name: []const u8, l: *Lex) Error!void {
    var buf: [12]u8 = undefined;
    if (name.len > buf.len) return a.unsupported("unknown instruction '{s}'", .{name});
    _ = std.ascii.lowerString(buf[0..name.len], name);
    const all = buf[0..name.len];
    var i: Inst = .{ .a = a, .l = l };
    // `move.l` or `movel`
    if (std.mem.indexOfScalar(u8, all, '.')) |dot| {
        if (dot + 2 != all.len) return a.unsupported("unknown instruction '{s}'", .{name});
        const z = sizeOf(all[dot + 1]) orelse return a.fail("unknown size '{s}'", .{all[dot..]});
        if (try mnemonic(&i, all[0..dot], z, false)) return;
    } else {
        if (try mnemonic(&i, all, null, true)) return;
        if (all.len > 1) if (sizeOf(all[all.len - 1])) |z| if (try mnemonic(&i, all[0 .. all.len - 1], z, false)) return;
    }
    return a.unsupported("unknown instruction '{s}'", .{name});
}
/// `joined`: a size may still be a part of the name.
fn mnemonic(i: *Inst, w: []const u8, z: ?Size, joined: bool) Error!bool {
    const a = i.a;
    if (find(w)) |t| {
        // `divul` alone is `divu.l`.
        const old = joined and (eql(u8, w, "divul") or eql(u8, w, "divsl"));
        try one(i, t[1], t[2], if (old) .l else z, !old and w.len == 5 and t[2] == .div);
        return true;
    }
    if (eql(u8, w, "bra") or eql(u8, w, "jra")) {
        try i.jump(.{ .op = .bra }, z);
        return true;
    }
    if (eql(u8, w, "bsr") or eql(u8, w, "jbsr")) {
        try i.jump(.{ .op = .bsr }, z);
        return true;
    }
    if (w.len >= 3 and (w[0] == 'b' or w[0] == 'j')) if (condition(w[1..])) |c| if (c >= 2) {
        try i.jump(.{ .op = .bcc, .cc = c }, z);
        return true;
    };
    if (w.len >= 3 and w[0] == 'd' and w[1] == 'b') if (if (eql(u8, w, "dbra")) @as(?u8, 1) else condition(w[2..])) |c| {
        if (z) |x| if (x != .w) return a.fail("this jump has 16 bits", .{});
        const n = i.general() orelse return a.fail("a data register is needed here", .{});
        try i.comma();
        const e = try a.expr(i.l);
        if (a.constOf(e) != null) return a.fail("a jump needs a label", .{});
        try i.put(.{ .op = .dbcc, .cc = c, .d = .{ .reg = n } });
        try a.fixup(.p16, 2, e, 0, 0);
        return true;
    };
    if (w.len >= 2 and w[0] == 's') if (condition(w[1..])) |c| {
        if (z) |x| if (x != .b) return a.fail("the result has 8 bits", .{});
        try i.put(.{ .op = .scc, .size = .b, .cc = c, .d = (try i.operand()).ea });
        return true;
    };
    if (w.len >= 3 and w[0] == 'f') {
        if (w[1] == 'b' or w[1] == 'j') if (predicateOf(w[2..])) |c| {
            try i.jump(.{ .op = .fbcc, .cc = c }, z);
            return true;
        };
        if (w[1] == 's') if (predicateOf(w[2..])) |c| {
            if (z) |x| if (x != .b) return a.fail("the result has 8 bits", .{});
            try i.put(.{ .op = .fscc, .size = .b, .cc = c, .d = (try i.operand()).ea });
            return true;
        };
    }
    if (z != null) return false;
    if (eql(u8, w, "fnop")) {
        try i.plainWords(&.{ 0xf280, 0 });
    } else if (eql(u8, w, "reset")) {
        try i.plainWords(&.{0x4e70});
    } else if (eql(u8, w, "stop") or eql(u8, w, "bkpt")) {
        const o = try i.operand();
        const v = o.number() orelse return a.fail("a number is needed here", .{});
        if (w[0] == 'b') {
            if (v < 0 or v > 7) return a.fail("{d} is not between 0 and 7", .{v});
            try i.plainWords(&.{0x4848 | @as(u16, @intCast(v))});
        } else {
            if (v < -0x8000 or v > 0xffff) return a.fail("{d} does not fit in 16 bits", .{v});
            try i.plainWords(&.{ 0x4e72, @as(u16, @truncate(@as(u64, @bitCast(v)))) });
        }
    } else if (eql(u8, w, "fsave")) {
        try i.raw(0xf300, (try i.operand()).ea);
    } else if (eql(u8, w, "frestore")) {
        try i.raw(0xf340, (try i.operand()).ea);
    } else return false;
    return true;
}

fn one(i: *Inst, op: words.Op, f: F, size: ?Size, rest: bool) Error!void {
    const a = i.a;
    const integer = size == null or size.? == .b or size.? == .w or size.? == .l;
    const z = size orelse .w;
    switch (f) {
        .float, .float_one, .float_move, .ftst, .fmovem => {},
        else => if (!integer) return a.fail("this instruction has no such size", .{}),
    }
    switch (f) {
        .fixed => {
            if (size != null) return a.fail("this instruction has no size", .{});
            return i.put(.{ .op = op });
        },
        .number => {
            const o = try i.operand();
            const v = o.number() orelse return a.fail("a number is needed here", .{});
            return i.put(.{ .op = op, .imm = v });
        },
        .one => return i.put(.{ .op = op, .size = z, .d = try simple(i) }),
        .two, .lea => {
            const s = if (op == .lea) try addressed(i) else try simple(i);
            try i.comma();
            const d = try simple(i);
            return i.put(.{ .op = op, .size = if (f == .lea) .l else z, .s = s, .d = d });
        },
        .quick => {
            const s = try i.operand();
            const v = s.number() orelse return a.fail("a number is needed here", .{});
            if (v < -128 or v > 255) return a.fail("{d} does not fit in 8 bits", .{v});
            try i.comma();
            return i.put(.{ .op = op, .s = .{ .imm = @as(i8, @truncate(v)) }, .d = .{ .reg = try i.data(&try i.operand()) } });
        },
        .pea => return i.put(.{ .op = op, .s = try addressed(i) }),
        .long => return i.put(.{ .op = op, .d = try simple(i) }),
        .ext => {
            const o: words.Op = if (op == .extbl) (if (size == null or z == .l) .extbl else return a.fail("this instruction has 32 bits", .{})) else switch (z) {
                .w => .extw,
                .l => .extl,
                else => return a.fail("this instruction has no such size", .{}),
            };
            return i.put(.{ .op = o, .d = try simple(i) });
        },
        .shift => {
            const s = try simple(i);
            // One operand: by one.
            if (!i.l.eat(',')) return i.put(.{ .op = op, .size = z, .s = .{ .imm = 1 }, .d = s });
            return i.put(.{ .op = op, .size = z, .s = s, .d = try simple(i) });
        },
        .mul, .div => {
            const s = try simple(i);
            try i.comma();
            const d = try i.operand();
            if (z == .b) return a.fail("this instruction has no such size", .{});
            const mul = f == .mul;
            if (z == .w and !rest) {
                const o: words.Op = switch (op) {
                    .mulu => .muluw,
                    .muls => .mulsw,
                    .divu => .divuw,
                    else => .divsw,
                };
                return i.put(.{ .op = o, .s = s, .d = .{ .reg = try i.data(&d) } });
            }
            const low = d.low orelse return i.put(.{ .op = op, .s = s, .d = .{ .reg = try i.data(&d) } });
            const h = d.ea.reg;
            if (mul and h == low) return a.fail("the result is undefined: the two registers are the same", .{});
            return i.put(.{ .op = op, .s = s, .d = .{ .reg = low }, .r = h, .imm = @intFromBool(!mul and !rest) });
        },
        .field, .field_from, .field_to => {
            var d: Operand = .{};
            if (f == .field_to) {
                d = try i.operand();
                try i.comma();
            }
            const s = try i.operand();
            const x = s.field orelse return a.fail("the field is missing: {{offset:width}}", .{});
            if (f == .field_from) {
                try i.comma();
                d = try i.operand();
            }
            return i.put(.{ .op = op, .s = s.ea, .d = if (f == .field) .none else .{ .reg = try i.data(&d) }, .r = x.reg, .imm = (@as(i64, x.from) << 6) | x.count });
        },
        .bit => {
            const s = try simple(i);
            try i.comma();
            return i.put(.{ .op = op, .s = s, .d = try simple(i) });
        },
        .byte => {
            if (size != null and z != .b) return a.fail("this instruction has 8 bits", .{});
            return i.put(.{ .op = op, .size = .b, .d = try simple(i) });
        },
        .jump => {
            if (size != null) return a.fail("this instruction has no size", .{});
            return i.put(.{ .op = op, .d = try addressed(i) });
        },
        .link => {
            const g = try simple(i);
            try i.comma();
            const o = try i.operand();
            const v = o.number() orelse return a.fail("a number is needed here", .{});
            if (v < -0x8000_0000 or v > 0x7fff_ffff or (size != null and z == .w and !words.fits16(v))) return a.fail("{d} is too large", .{v});
            return i.put(.{ .op = op, .d = g, .imm = v });
        },
        .unlk => return i.put(.{ .op = op, .d = try simple(i) }),
        .movem, .fmovem => {
            const s = try i.operand();
            try i.comma();
            const d = try i.operand();
            const floats = f == .fmovem;
            if (floats and size != null and size.? != .x) return a.unsupported("only whole registers can be stored together", .{});
            if (!floats and z == .b) return a.fail("this instruction has no such size", .{});
            const out = s.registers() != null;
            const regs = s.registers() orelse d.registers() orelse return a.fail("a list of registers is needed", .{});
            const where = if (out) d.ea else s.ea;
            if (where != .mem or (if (floats) regs & 0xffff != 0 else regs >> 16 != 0)) return a.fail("the instruction cannot have these operands", .{});
            const o: words.Op = if (floats) (if (out) .fmovem_out else .fmovem_in) else if (out) .movem_out else .movem_in;
            const mask = if (floats) regs >> 16 else regs;
            return i.put(.{ .op = o, .size = if (floats) .x else z, .s = if (out) .none else where, .d = if (out) where else .none, .imm = mask });
        },
        .cas => {
            const c = try i.data(&try i.operand());
            try i.comma();
            const u = try i.data(&try i.operand());
            try i.comma();
            return i.put(.{ .op = op, .size = z, .s = .{ .reg = c }, .r = u, .d = try simple(i) });
        },
        .logic => {
            const s = try simple(i);
            try i.comma();
            const d = try i.operand();
            const t = d.special orelse return i.put(.{ .op = op, .size = z, .s = s, .d = d.ea });
            const first: u16 = switch (op) {
                .@"and" => 0x023c,
                .@"or" => 0x003c,
                else => 0x0a3c,
            };
            if (s != .imm or (t != .sr and t != .ccr) or s.imm < -0x8000 or s.imm > 0xffff) return a.fail("the instruction cannot have these operands", .{});
            const v: u16 = @truncate(@as(u64, @bitCast(s.imm)));
            return i.plainWords(&.{ first | @as(u16, if (t == .sr) 0x40 else 0), if (t == .sr) v else v & 0xff });
        },
        .move => {
            const s = try i.operand();
            try i.comma();
            const d = try i.operand();
            if (s.list != 0 or d.list != 0 or s.low != null or d.low != null) return a.fail("'move' cannot have these operands", .{});
            const t = s.special orelse d.special orelse return i.put(.{ .op = op, .size = z, .s = s.ea, .d = d.ea });
            const out = s.special != null;
            const other = if (out) &d else &s;
            if (other.special != null) return a.fail("'move' cannot have these operands", .{});
            switch (t) {
                .usp => {
                    const g = other.plain() orelse 0;
                    if (g < words.a0 or g > words.sp) return a.fail("an address register is needed here", .{});
                    return i.plainWords(&.{@as(u16, if (out) 0x4e68 else 0x4e60) | (g - words.a0)});
                },
                .sr => return i.raw(if (out) 0x40c0 else 0x46c0, other.ea),
                .ccr => return i.raw(if (out) 0x42c0 else 0x44c0, other.ea),
                else => return a.fail("'move' cannot have these operands", .{}),
            }
        },
        .float, .float_one, .ftst => {
            const s = try floatOperandOf(i, size);
            const x = size orelse .x;
            if (f == .ftst) return i.put(.{ .op = op, .size = x, .s = s.ea });
            if (f == .float_one and !i.at(',')) return i.put(.{ .op = op, .size = x, .s = s.ea, .d = s.ea });
            try i.comma();
            return i.put(.{ .op = op, .size = x, .s = s.ea, .d = try simple(i) });
        },
        .float_move => {
            const s = try floatOperandOf(i, size);
            try i.comma();
            const d = try i.operand();
            const x = size orelse .x;
            const t = s.special orelse d.special orelse return i.put(.{ .op = op, .size = x, .s = s.ea, .d = d.ea });
            if (t != .control or (size != null and x != .l)) return a.fail("'fmove' cannot have these operands", .{});
            const out = s.special != null;
            var o = words.encode(if (out) .{ .op = .fpcr_out, .d = d.ea } else .{ .op = .fpcr_in, .s = s.ea }) catch return a.fail("'fmove' cannot have these operands", .{});
            o.w[1] = @as(u16, if (out) 0xa000 else 0x8000) | t.control;
            return i.write(&o);
        },
    }
}
/// An operand that is nothing but a place, a register or a number.
fn simple(i: *Inst) Error!Ea {
    const o = try i.operand();
    if (o.list != 0 or o.low != null or o.special != null or o.field != null) return i.a.fail("the instruction cannot have this operand", .{});
    return o.ea;
}
/// An operand whose address is meant. A symbol that inline assembly puts here has a `#` in front.
fn addressed(i: *Inst) Error!Ea {
    const o = try simple(i);
    return if (o == .name) .{ .mem = .{ .sym = o.name.sym, .how = o.name.how } } else o;
}

fn floatOperandOf(i: *Inst, size: ?Size) Error!Operand {
    const l = i.l;
    const save = l.i;
    const bits = l.eat('#') and l.peek() == '0' and (l.at(1) == 'x' or l.at(1) == 'X');
    l.i = save;
    const o = try i.operand();
    // A float is only taken as its bits: `#1` could mean two things.
    if (o.ea == .imm and !bits and (size == null or size.? == .s or size.? == .d or size.? == .x))
        return i.a.unsupported("a float must be written as its bits, '#0x...'", .{});
    if (o.list != 0 or o.low != null or o.field != null) return i.a.fail("the instruction cannot have this operand", .{});
    return o;
}

pub const Relocation = core.Asm.Relocation;
pub fn relocation(a: *Asm, _: Fix, _: Mod) Error!Relocation {
    return a.unsupported("there is no relocation for this value here", .{});
}
pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    const near = kind.relative();
    const base: ?u32 = switch (mod) {
        .none => if (near) 4 else 1,
        .gotpc => if (near) 7 else null,
        .got => if (near) 7 else 10,
        .plt => if (near) 13 else null,
        .pltoff => if (near) 13 else 16,
        .tlsgd => if (near) null else 25,
        .tlsldm => if (near) null else 28,
        .dtpoff => if (near) null else 31,
        .gottpoff => if (near) null else 34,
        .tpoff => if (near) null else 37,
        else => null,
    };
    // For 32, 16 and 8 bits, in this order.
    const k: ?u32 = switch (kind) {
        .d32, .p32 => 0,
        .d16, .p16 => 1,
        .d8, .p8 => 2,
        else => null,
    };
    if (base != null and k != null) return base.? + k.?;
    return a.unsupported("there is no relocation for this value", .{});
}

pub fn nops(b: []u8) void {
    var k: usize = b.len & 1;
    if (k != 0) b[0] = 0;
    while (k < b.len) : (k += 2) std.mem.writeInt(u16, b[k..][0..2], 0x4e71, .big);
}

pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    if (eql(u8, w, ".even")) {
        try a.alignTo(2, null, 1, 0);
        return true;
    }
    // Which processor: every instruction here is one of all from the 68020 on, or refused by
    // those that lack it.
    if (eql(u8, w, ".cpu") or eql(u8, w, ".arch")) {
        const n = l.word();
        const all = [_][]const u8{ "68020", "68030", "68040", "68060", "m68020", "m68030", "m68040", "m68060" };
        for (all) |x| if (std.ascii.eqlIgnoreCase(x, n)) return true;
        return a.unsupported("the processor '{s}' is not supported; it is one of 68020 to 68060", .{n});
    }
    return false;
}

test "names" {
    try std.testing.expectEqual(@as(?u8, 15), register("SP"));
    try std.testing.expectEqual(@as(?u8, 23), register("fp7"));
    try std.testing.expectEqual(@as(?u8, null), register("d8"));
    try std.testing.expectEqual(@as(?u8, 26), predicateOf("nle"));
    try std.testing.expectEqual(Mod.pltoff, operator("plt").?);
}
