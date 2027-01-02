//! Instructions of x86-64 and i386, in AT&T and in Intel syntax. x86_table.sig says which forms
//! each instruction has; the shortest that fits the operands is taken, as the GNU assembler does.
//! What needs an EVEX prefix (AVX-512) is in x86_evex.sig. APX is refused.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const table = @import("x86_table.sig");
const evex = @import("x86_evex.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Mod = core.Mod;
const none = types.none;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

/// {vex}, {vex3} or {evex} before an instruction.
pub const Prefixes = struct { form: enum { any, vex, vex3, evex } = .any };

/// `w` is one of those, with its braces.
pub fn pseudoPrefix(a: *Asm, w: []const u8) Error!void {
    var buf: [32]u8 = undefined;
    const n = lower(w, &buf);
    a.x86_prefix.form = if (eql(u8, n, "{vex}") or eql(u8, n, "{vex2}")) .vex else if (eql(u8, n, "{vex3}")) .vex3 else if (eql(u8, n, "{evex}")) .evex else return a.unsupported("the prefix '{s}' is not supported", .{w});
}

// -------------------------------------------------------------------- registers

/// mask: k0 to k7; tmm: the tiles of AMX
pub const Class = enum { gp, high, seg, cr, dr, st, mm, xmm, ymm, zmm, mask, tmm, ip, iz };
pub const Reg = struct { class: Class, num: u8, size: u8 };

const legacy = [8]*const [2]u8{ "ax", "cx", "dx", "bx", "sp", "bp", "si", "di" };
const segments = [6]*const [2]u8{ "es", "cs", "ss", "ds", "fs", "gs" };
const segment_prefix = [6]u8{ 0x26, 0x2e, 0x36, 0x3e, 0x64, 0x65 };

fn small(w: []const u8) ?u8 {
    if (w.len == 0 or w.len > 2 or (w.len == 2 and w[0] == '0')) return null;
    return std.fmt.parseInt(u8, w, 10) catch null;
}

/// `w` in small letters.
fn byName(w: []const u8) ?Reg {
    if (w.len < 2 or w.len > 5) return null;
    if (w.len == 2) {
        for (legacy, 0..) |x, i| if (eql(u8, w, x)) return .{ .class = .gp, .num = @intCast(i), .size = 2 };
        for (segments, 0..) |x, i| if (eql(u8, w, x)) return .{ .class = .seg, .num = @intCast(i), .size = 2 };
        if (eql(u8, w, "st")) return .{ .class = .st, .num = 0, .size = 10 };
        const letters = "acdb";
        if (std.mem.indexOfScalar(u8, letters, w[0])) |i| {
            if (w[1] == 'l') return .{ .class = .gp, .num = @intCast(i), .size = 1 };
            if (w[1] == 'h') return .{ .class = .high, .num = @intCast(i + 4), .size = 1 };
        }
    }
    if (w.len == 3) {
        if (w[0] == 'r' or w[0] == 'e') {
            const size: u8 = if (w[0] == 'r') 8 else 4;
            for (legacy, 0..) |x, i| if (eql(u8, w[1..], x)) return .{ .class = .gp, .num = @intCast(i), .size = size };
            if (eql(u8, w[1..], "ip")) return .{ .class = .ip, .num = 0, .size = size };
            if (eql(u8, w[1..], "iz")) return .{ .class = .iz, .num = 4, .size = size };
        }
        if (w[2] == 'l') for (legacy[4..], 4..) |x, i| if (eql(u8, w[0..2], x)) return .{ .class = .gp, .num = @intCast(i), .size = 1 };
    }
    if (w[0] == 'r' and w[1] >= '1' and w[1] <= '9') {
        var d = w[1..];
        var size: u8 = 8;
        switch (d[d.len - 1]) {
            'b', 'l' => size = 1,
            'w' => size = 2,
            'd' => size = 4,
            else => {},
        }
        if (size != 8) d = d[0 .. d.len - 1];
        const n = small(d) orelse return null;
        return if (n >= 8 and n <= 15) .{ .class = .gp, .num = n, .size = size } else null;
    }
    const banks = [_]struct { []const u8, Class, u8, u8 }{
        .{ "xmm", .xmm, 16, 32 }, .{ "ymm", .ymm, 32, 32 }, .{ "zmm", .zmm, 64, 32 },
        .{ "mm", .mm, 8, 8 },     .{ "k", .mask, 8, 8 },    .{ "tmm", .tmm, 64, 8 },
        .{ "cr", .cr, 8, 16 },    .{ "dr", .dr, 8, 16 },    .{ "db", .dr, 8, 16 },
        .{ "st", .st, 10, 8 },
    };
    for (banks) |b| if (startsWith(u8, w, b[0])) {
        const n = small(w[b[0].len..]) orelse return null;
        return if (n < b[3]) .{ .class = b[1], .num = n, .size = b[2] } else null;
    };
    return null;
}
fn lower(w: []const u8, buf: *[32]u8) []const u8 {
    const n = @min(w.len, buf.len);
    for (w[0..n], buf[0..n]) |c, *b| b.* = std.ascii.toLower(c);
    return buf[0..n];
}

/// The number of a 64-bit register in an instruction.
pub fn generalNumber(w: []const u8) ?u8 {
    var buf: [32]u8 = undefined;
    const r = byName(lower(w, &buf)) orelse return null;
    return if (r.class == .gp and r.size == 8) r.num else null;
}

/// The number of a register in DWARF.
pub fn dwarf(a: *Asm, w: []const u8) ?u32 {
    var buf: [32]u8 = undefined;
    const n = lower(w, &buf);
    const long = a.arch() == .x86_64;
    if (eql(u8, n, "rflags") or eql(u8, n, "eflags")) return if (long) 49 else 9;
    const r = byName(n) orelse return null;
    const x: u32 = r.num;
    switch (r.class) {
        .gp => {
            if (r.size != a.pointerSize() or (!long and r.num > 7)) return null;
            return if (long) ([_]u32{ 0, 2, 1, 3, 7, 6, 4, 5, 8, 9, 10, 11, 12, 13, 14, 15 })[x] else x;
        },
        .ip => return if (long) 16 else 8,
        // The upper 16 and the masks came later.
        .xmm, .ymm, .zmm => return if (x > 15) 67 + x - 16 else (if (long) @as(u32, 17) else 21) + x,
        .mask => return (if (long) @as(u32, 118) else 93) + x,
        .st => return (if (long) @as(u32, 33) else 11) + x,
        .mm => return (if (long) @as(u32, 41) else 29) + x,
        .seg => return (if (long) @as(u32, 50) else 40) + x,
        else => return null,
    }
}

// -------------------------------------------------------------------- operands

pub const no_reg: u8 = 0xff;
pub const Mem = struct {
    /// The prefix, 0 without.
    seg: u8 = 0,
    base: u8 = no_reg,
    index: u8 = no_reg,
    /// log2
    scale: u8 = 0,
    /// Size of the registers in it, 0 without any.
    addr: u8 = 0,
    rip: bool = false,
    disp: u32 = none,
    val: ?i64 = 0,
    mod: Mod = .none,
    /// Bytes, 0 when not said.
    size: u8 = 0,
    /// The index is a vector register of so many bytes; 0: it is a general one.
    vector: u8 = 0,
    /// N of {1toN}
    copies: u8 = 0,
    /// Intel: neither brackets nor a size; for a jump, where it goes.
    bare: bool = false,

    fn absolute(m: *const Mem) bool {
        return m.base == no_reg and m.index == no_reg and !m.rip;
    }
};
pub const Imm = struct { expr: u32, val: ?i64 };
/// {rn-sae}, {rd-sae}, {ru-sae}, {rz-sae} and {sae}
pub const Round = enum(u8) { nearest, down, up, zero, sae, none };
pub const Operand = struct {
    star: bool = false,
    /// {k1} to {k7}
    mask: u8 = 0,
    /// {z}
    zero: bool = false,
    /// Of the whole instruction; only in the first operand.
    round: Round = .none,
    v: union(enum) { reg: Reg, mem: Mem, imm: Imm },

    /// Something that only instructions with an EVEX prefix have.
    fn special(o: *const Operand) bool {
        return o.mask != 0 or o.zero or o.round != .none or switch (o.v) {
            .reg => |r| r.class == .zmm or ((r.class == .xmm or r.class == .ymm) and r.num > 15),
            .mem => |*m| m.copies != 0 or m.vector == 64 or (m.vector != 0 and m.index > 15),
            .imm => false,
        };
    }
    fn isMem(o: *const Operand) bool {
        return o.v == .mem;
    }
    fn isImm(o: *const Operand) bool {
        return o.v == .imm;
    }
    fn isReg(o: *const Operand, class: Class) bool {
        return switch (o.v) {
            .reg => |r| r.class == class,
            else => false,
        };
    }
};

fn regOperand(r: Reg) Operand {
    return .{ .v = .{ .reg = r } };
}
fn immediate(a: *Asm, e: u32) Error!Operand {
    const v = try a.eval(e);
    return .{ .v = .{ .imm = .{ .expr = e, .val = if (v.isConst()) v.off else null } } };
}
fn setDisp(a: *Asm, m: *Mem, e: u32) Error!void {
    const v = try a.eval(e);
    m.disp = e;
    m.val = if (v.isConst()) v.off else null;
    m.mod = v.mod;
}

/// A register after its `%`, or without one.
fn readReg(a: *Asm, l: *Lex) Error!?Reg {
    const save = l.i;
    var buf: [32]u8 = undefined;
    const w = lower(l.word(), &buf);
    var r = byName(w) orelse {
        l.i = save;
        return null;
    };
    if (eql(u8, w, "st") and l.peek() == '(') {
        l.i += 1;
        const n = try a.absolute(l);
        if (!l.eat(')') or n < 0 or n > 7) return a.fail("not a register: st({d})", .{n});
        r.num = @intCast(n);
    }
    const long_only = switch (r.class) {
        .gp => r.size == 8 or r.num > 7 or (r.size == 1 and r.num > 3),
        .xmm, .ymm, .zmm, .cr, .dr => r.num > 7,
        .tmm => true,
        .ip, .iz => r.size == 8,
        else => false,
    };
    if (a.code32 and long_only) {
        // In Intel syntax it is a name like any other then.
        if (a.intel and !a.prefix) {
            l.i = save;
            return null;
        }
        return a.fail("the register '{s}' does not exist in 32-bit code", .{w});
    }
    return r;
}
fn needReg(a: *Asm, l: *Lex) Error!Reg {
    return try readReg(a, l) orelse return a.fail("not a register: '{s}'", .{l.word()});
}

fn setBase(a: *Asm, m: *Mem, r: Reg) Error!void {
    switch (r.class) {
        .ip => m.rip = true,
        .gp => {
            if (r.size < 4) return a.unsupported("16-bit addresses are not supported", .{});
            m.base = r.num;
        },
        else => return a.fail("this register cannot be part of an address", .{}),
    }
    m.addr = r.size;
}
fn setIndex(a: *Asm, m: *Mem, r: Reg, scale: i64) Error!void {
    const vector = r.class == .xmm or r.class == .ymm or r.class == .zmm;
    if (!vector and m.addr != 0 and m.addr != r.size) return a.fail("the registers of an address must have the same size", .{});
    if (vector) {
        m.index = r.num;
        m.vector = r.size;
    } else if (r.class != .iz) {
        if (r.class != .gp) return a.fail("this register cannot be part of an address", .{});
        if (r.size < 4) return a.unsupported("16-bit addresses are not supported", .{});
        if (r.num == 4) return a.fail("the stack pointer cannot be an index", .{});
        m.index = r.num;
    }
    if (!vector) m.addr = r.size;
    m.scale = switch (scale) {
        1 => 0,
        2 => 1,
        4 => 2,
        8 => 3,
        else => return a.fail("an index can be scaled by 1, 2, 4 and 8, not by {d}", .{scale}),
    };
}
fn checkMem(a: *Asm, m: *const Mem) Error!void {
    if (m.rip and (m.index != no_reg or m.base != no_reg)) return a.fail("an address with the instruction pointer has no other register", .{});
    if (m.rip and a.code32) return a.fail("32-bit code has no addresses relative to the instruction pointer", .{});
}

fn attOperand(a: *Asm, l: *Lex) Error!Operand {
    const star = l.eat('*');
    var m: Mem = .{};
    switch (l.peek()) {
        '$' => {
            l.i += 1;
            return immediate(a, try a.expr(l));
        },
        '%' => {
            l.i += 1;
            const r = try needReg(a, l);
            if (r.class != .seg or l.peek() != ':') return .{ .star = star, .v = .{ .reg = r } };
            l.i += 1;
            m.seg = segment_prefix[r.num];
        },
        else => {},
    }
    if (!opensAddress(l)) try setDisp(a, &m, try a.expr(l));
    if (l.eat('(')) {
        if (l.eat('%')) {
            const r = try needReg(a, l);
            // (%dx) of `in` and `out`
            if (r.class == .gp and r.size == 2 and r.num == 2 and m.disp == none and l.eat(')')) return regOperand(r);
            try setBase(a, &m, r);
        }
        if (l.eat(',')) {
            var r: ?Reg = null;
            if (l.eat('%')) r = try needReg(a, l);
            var scale: i64 = 1;
            if (r == null or l.eat(',')) if (l.peek() != ')') {
                scale = try a.absolute(l);
            };
            if (r) |x| try setIndex(a, &m, x, scale);
        }
        if (!l.eat(')')) return a.fail("missing ')' in the address", .{});
    }
    try checkMem(a, &m);
    m.bare = m.absolute() and m.seg == 0;
    return .{ .star = star, .v = .{ .mem = m } };
}
/// What stands in braces after an operand, or between two of them: {k1}{z}, {1to16}, {rn-sae}.
fn decorate(a: *Asm, l: *Lex, operand: ?*Operand, round: *Round) Error!void {
    while (l.eat('{')) {
        _ = l.eat('%');
        var buf: [32]u8 = undefined;
        const w = lower(l.word(), &buf);
        if (l.eat('-')) {
            const way: Round = if (eql(u8, w, "rn")) .nearest else if (eql(u8, w, "rd")) .down else if (eql(u8, w, "ru")) .up else if (eql(u8, w, "rz")) .zero else return a.fail("not a rounding: '{s}'", .{w});
            if (!l.eatWord("sae")) return a.fail("not a rounding: '{s}'", .{w});
            if (round.* != .none) return a.fail("the rounding is said twice", .{});
            round.* = way;
        } else if (eql(u8, w, "sae")) {
            if (round.* != .none) return a.fail("the rounding is said twice", .{});
            round.* = .sae;
        } else {
            const o = operand orelse return a.fail("'{{{s}}}' belongs after an operand", .{w});
            if (eql(u8, w, "z")) {
                o.zero = true;
            } else if (startsWith(u8, w, "1to")) {
                const n = small(w[3..]) orelse return a.fail("not a number of copies: '{s}'", .{w});
                if (o.v != .mem or @popCount(n) != 1 or n < 2 or n > 32) return a.fail("'{{{s}}}' does not belong here", .{w});
                o.v.mem.copies = n;
            } else {
                const r = byName(w) orelse return a.fail("not a mask: '{s}'", .{w});
                if (r.class != .mask or r.num == 0) return a.fail("not a mask: '{s}'", .{w});
                if (o.mask != 0) return a.fail("an operand has one mask only", .{});
                o.mask = r.num;
            }
        }
        if (!l.eat('}')) return a.fail("missing '}}'", .{});
    }
}
/// Whether `(` begins the registers of an address and not an expression.
fn opensAddress(l: *Lex) bool {
    if (l.peek() != '(') return false;
    var i: usize = 1;
    while (l.at(i) == ' ' or l.at(i) == '\t') i += 1;
    return l.at(i) == '%' or l.at(i) == ',';
}

const sizes = [_]struct { []const u8, u8 }{
    .{ "byte", 1 },     .{ "word", 2 },    .{ "dword", 4 },   .{ "fword", 6 },
    .{ "qword", 8 },    .{ "tbyte", 10 },  .{ "oword", 16 },  .{ "xmmword", 16 },
    .{ "ymmword", 32 }, .{ "mmword", 8 },  .{ "zmmword", 64 },
};

fn intelOperand(a: *Asm, l: *Lex) Error!Operand {
    var m: Mem = .{};
    var sized = false;
    outer: while (true) {
        if (l.peek() == '"') break;
        const save = l.i;
        const w = l.word();
        if (w.len == 0) break;
        for (sizes) |s| if (std.ascii.eqlIgnoreCase(w, s[0])) {
            if (!l.eatWord("ptr")) break;
            m.size = s[1];
            sized = true;
            continue :outer;
        };
        if (std.ascii.eqlIgnoreCase(w, "offset") and !l.done() and l.peek() != ',') {
            if (l.eatWord("flat")) _ = l.eat(':');
            return immediate(a, try a.expr(l));
        }
        if ((std.ascii.eqlIgnoreCase(w, "near") or std.ascii.eqlIgnoreCase(w, "far")) and l.eatWord("ptr")) continue;
        if (std.ascii.eqlIgnoreCase(w, "short") and !l.done()) continue;
        if (std.ascii.eqlIgnoreCase(w, "flat") and l.eat(':')) continue;
        l.i = save;
        break;
    }
    const percent = l.eat('%');
    if (percent or !a.prefix) if (try readReg(a, l)) |r| {
        if (r.class != .seg or l.peek() != ':') return regOperand(r);
        l.i += 1;
        m.seg = segment_prefix[r.num];
        sized = true;
    } else if (percent) return a.fail("not a register: '{s}'", .{l.word()});
    var e: u32 = none;
    if (l.peek() != '[') {
        e = try a.expr(l);
        if (l.peek() != '[') {
            if (!sized and a.constOf(e) != null) return immediate(a, e);
            try setDisp(a, &m, e);
            m.bare = !sized;
            return .{ .v = .{ .mem = m } };
        }
    }
    while (l.eat('[')) {
        var minus = false;
        var first = true;
        while (true) {
            if (l.eat('-')) minus = !minus else if (!l.eat('+') and !first) break;
            first = false;
            const p = l.eat('%');
            const r: ?Reg = if (p or !a.prefix) try readReg(a, l) else null;
            if (p and r == null) return a.fail("not a register: '{s}'", .{l.word()});
            if (r) |x| {
                if (minus) return a.fail("a register cannot be subtracted", .{});
                if (l.eat('*')) {
                    const s = try a.eval(try a.unary(l));
                    if (!s.isConst()) return a.fail("the scale must be a number", .{});
                    try setIndex(a, &m, x, s.off);
                } else try addReg(a, &m, x);
                continue;
            }
            var t = try a.unary(l);
            if (l.peek() == '*') {
                const save = l.i;
                l.i += 1;
                _ = l.eat('%');
                if (try readReg(a, l)) |x| {
                    const s = try a.eval(t);
                    if (!s.isConst() or minus) return a.fail("the scale must be a number", .{});
                    try setIndex(a, &m, x, s.off);
                    minus = false;
                    continue;
                }
                l.i = save;
            }
            // Products and the like belong to this term.
            t = try a.continued(l, t, 6);
            e = if (e == none) (if (minus) try a.combine(.sub, try a.constant(0), t) else t) else try a.combine(if (minus) .sub else .add, e, t);
            minus = false;
        }
        if (!l.eat(']')) return a.fail("missing ']' in the address", .{});
    }
    if (e != none) try setDisp(a, &m, e);
    try checkMem(a, &m);
    return .{ .v = .{ .mem = m } };
}
fn addReg(a: *Asm, m: *Mem, r: Reg) Error!void {
    if (m.index != no_reg and m.base == no_reg and !m.rip) return setBase(a, m, r);
    if (r.class == .xmm or r.class == .ymm or r.class == .zmm) {
        if (m.index != no_reg) return a.fail("an address has at most two registers", .{});
        return setIndex(a, m, r, 1);
    }
    if (m.base == no_reg and !m.rip) {
        const old = m.addr;
        try setBase(a, m, r);
        if (old != 0 and old != m.addr) return a.fail("the registers of an address must have the same size", .{});
        return;
    }
    if (m.index != no_reg) return a.fail("an address has at most two registers", .{});
    if (r.class == .gp and r.num == 4 and m.base != 4) {
        // [rax + rsp]: only the base can be the stack pointer.
        const b = m.base;
        try setBase(a, m, r);
        return setIndex(a, m, .{ .class = .gp, .num = b, .size = r.size }, 1);
    }
    return setIndex(a, m, r, 1);
}

// -------------------------------------------------------------------- matching

fn find(name: []const u8) ?*const table.Name {
    var lo: usize = 0;
    var hi: usize = table.names.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, table.names[mid].name, name)) {
            .eq => return &table.names[mid],
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}

/// Bytes of a general register or of memory of this kind; 0 for the others.
fn plainSize(k: table.Kind) u8 {
    return switch (k) {
        .al, .cl, .r8, .rm8, .m8 => 1,
        .ax, .dx, .r16, .rm16, .m16, .r32_m16, .r64_m16 => 2,
        .eax, .r32, .rm32, .m32 => 4,
        .rax, .r64, .rm64, .m64 => 8,
        .m80 => 10,
        else => 0,
    };
}
/// Bytes of memory of this kind.
fn memSize(k: table.Kind) u8 {
    return switch (k) {
        .rm8, .m8, .r32_m8, .xmm_m8, .k_m8 => 1,
        .rm16, .m16, .r32_m16, .r64_m16, .xmm_m16, .k_m16 => 2,
        .rm32, .m32, .xmm_m32, .k_m32, .vx32, .vy32 => 4,
        .rm64, .m64, .xmm_m64, .mm_m64, .k_m64, .vx64, .vy64 => 8,
        .m80 => 10,
        .m128, .xmm_m128 => 16,
        .m256, .ymm_m256 => 32,
        else => 0,
    };
}

pub const Hint = struct {
    /// From the suffix; 0 without.
    size: u8 = 0,
    /// movabs: a full address or a full number.
    full: bool = false,
    /// Bytes of the vector, from the suffix x, y or z; 0 without.
    length: u8 = 0,
};

fn general(r: Reg, size: u8) bool {
    return (r.class == .gp or r.class == .high) and r.size == size;
}
fn fits(a: *Asm, row: *const table.Row, k: table.Kind, o: *const Operand, h: Hint) bool {
    switch (o.v) {
        .reg => |r| return switch (k) {
            .al => r.class == .gp and r.num == 0 and r.size == 1,
            .ax => r.class == .gp and r.num == 0 and r.size == 2,
            .eax => r.class == .gp and r.num == 0 and r.size == 4,
            .rax => r.class == .gp and r.num == 0 and r.size == 8,
            .cl => r.class == .gp and r.num == 1 and r.size == 1,
            .dx => r.class == .gp and r.num == 2 and r.size == 2,
            .r8, .rm8 => general(r, 1),
            .r16, .rm16 => general(r, 2),
            .r32, .rm32, .r32_m16, .r32_m8 => general(r, 4),
            .r64, .rm64, .r64_m16 => general(r, 8),
            .es, .cs, .ss, .ds, .fs, .gs => r.class == .seg and eql(u8, segments[r.num], @tagName(k)),
            .sreg => r.class == .seg,
            .cr => r.class == .cr,
            .dr => r.class == .dr,
            .st => r.class == .st,
            .st0 => r.class == .st and r.num == 0,
            .mm, .mm_m64 => r.class == .mm,
            .k, .k_m8, .k_m16, .k_m32, .k_m64 => r.class == .mask,
            .tmm => r.class == .tmm,
            // Those from 16 on need an EVEX prefix.
            .xmm, .xmm_m8, .xmm_m16, .xmm_m32, .xmm_m64, .xmm_m128 => r.class == .xmm and r.num < 16,
            .xmm0 => r.class == .xmm and r.num == 0,
            .ymm, .ymm_m256 => r.class == .ymm and r.num < 16,
            else => false,
        },
        .mem => |*m| {
            const vector: u8 = switch (k) {
                .vx32, .vx64 => 16,
                .vy32, .vy64 => 32,
                else => 0,
            };
            if (m.vector != vector) return false;
            if (k == .m or k == .msib) return true;
            if (k == .moffs) return m.absolute() and (h.full or a.code32);
            const size = memSize(k);
            if (size == 0 or h.full) return false;
            if (vector != 0) return m.size == 0 or m.size == size;
            if (m.size != 0) return m.size == size;
            return h.size == 0 or plainSize(k) == 0 or h.size == size;
        },
        .imm => |i| {
            const v = i.val orelse return switch (k) {
                .imm8, .imm16 => true,
                .imm32, .imm32s => !h.full,
                .imm64 => h.full,
                else => false,
            };
            return switch (k) {
                .unity => v == 1,
                .imm8 => v >= -128 and v <= 255,
                .imm8s => blk: {
                    if (v >= -128 and v <= 127) break :blk true;
                    // The same number written without a sign.
                    const bits: u6 = if (row.en == .i) (if (a.code32) 32 else return false) else switch (row.mode) {
                        .none => 32,
                        .short => 16,
                        else => return false,
                    };
                    const top = @as(i64, 1) << bits;
                    break :blk v >= top - 128 and v < top;
                },
                .imm16 => v >= -0x8000 and v <= 0xffff,
                .imm32 => v >= -0x8000_0000 and v <= 0xffff_ffff,
                .imm32s => !h.full and v >= -0x8000_0000 and v <= 0x7fff_ffff,
                .imm64 => true,
                else => false,
            };
        },
    }
}
fn hintFits(a: *Asm, row: *const table.Row, h: Hint) bool {
    if (h.size == 0) return true;
    var any = false;
    for (row.ops) |k| {
        if (k == .m or k == .moffs) return true;
        // movl %eax, %gs: the register is named whole, memory is 2 bytes.
        if ((k == .r32_m16 and h.size == 4) or (k == .r64_m16 and h.size == 8)) return true;
        const s = plainSize(k);
        if (s == h.size) return true;
        if (s != 0) any = true;
    }
    if (any) return false;
    if (row.mode == .short) return h.size == 2;
    if (row.mode == .long) return h.size == 8;
    return h.size == @as(u8, if (a.code32) 4 else 8);
}

/// Memory of a size nobody has said: what these take. 0: that is an error.
pub fn usualSize(a: *Asm, name: []const u8) u8 {
    const native: u8 = if (a.code32) 4 else 8;
    for ([_][]const u8{ "push", "pop", "call", "jmp" }) |x| if (eql(u8, x, name)) return native;
    for ([_][]const u8{ "cvtsi2sd", "cvtsi2ss", "vcvtsi2sd", "vcvtsi2ss", "vcvtsi2sh", "vcvtusi2sd", "vcvtusi2ss", "vcvtusi2sh", "nop", "ptwrite" }) |x| if (eql(u8, x, name)) return 4;
    if (name[0] == 'f' and !a.intel) return if (name[1] == 'i') 2 else 4;
    return 0;
}

pub const Code = struct {
    b: [24]u8 = undefined,
    n: u8 = 0,
    /// Has a VEX prefix.
    vex: bool = false,
    fix: [3]FixAt = undefined,
    fixes: u8 = 0,

    const FixAt = struct { at: u8, kind: Fix, expr: u32, adj: i32 = 0 };

    pub fn put(c: *Code, v: u64, size: u8) void {
        var x = v;
        for (0..size) |_| {
            c.b[c.n] = @truncate(x);
            x >>= 8;
            c.n += 1;
        }
    }
    pub fn need(c: *Code, kind: Fix, e: u32) void {
        c.fix[c.fixes] = .{ .at = c.n, .kind = kind, .expr = e };
        c.fixes += 1;
    }
    fn emit(c: *Code, a: *Asm) Error!void {
        try a.bytes(c.b[0..c.n]);
        for (c.fix[0..c.fixes]) |f| try a.fixup(f.kind, c.n - f.at, f.expr, f.adj, 0);
    }
};

/// The shortest form of `name` for these operands; null when none fits.
fn try_(a: *Asm, name: []const u8, ops: []const Operand, h: Hint) Error!?Code {
    const wide = for (ops) |*o| {
        if (o.special()) break true;
    } else false;
    switch (a.x86_prefix.form) {
        .evex => return evex.encode(a, name, ops, h),
        .vex, .vex3 => {
            if (wide) return null;
            const c = try plain(a, name, ops, h) orelse return null;
            if (!c.vex) return a.fail("'{s}' has no VEX prefix with these operands", .{name});
            return c;
        },
        .any => {},
    }
    if (!wide and !evex.first(name)) if (try plain(a, name, ops, h)) |c| return c;
    if (try evex.encode(a, name, ops, h)) |c| return c;
    if (wide or !evex.first(name)) return null;
    return plain(a, name, ops, h);
}
/// The same without EVEX prefixes.
fn plain(a: *Asm, name: []const u8, ops: []const Operand, h0: Hint) Error!?Code {
    const n = find(name) orelse return null;
    var h = h0;
    var best: ?Code = null;
    var size: u8 = 0;
    var again = false;
    while (true) {
        for (table.rows[n.first..][0..n.count]) |*row| {
            if (row.count() != ops.len) continue;
            switch (row.only) {
                .any => {},
                .code32 => if (!a.code32) continue,
                .code64 => if (a.code32) continue,
            }
            if (row.mode == .long and a.code32) continue;
            // 90 is no `xchg eax, eax` in 64-bit code: it would keep the upper half.
            if (!a.code32 and row.opc[0] == 0x90 and row.len == 1 and ops.len == 2 and row.mode == .none and ops[0].v == .reg and ops[1].v == .reg and ops[0].v.reg.num == ops[1].v.reg.num) continue;
            const ok = for (ops, 0..) |*o, i| {
                if (!fits(a, row, row.ops[i], o, h)) break false;
            } else true;
            if (!ok or !hintFits(a, row, h)) continue;
            for (ops, 0..) |*o, i| if (o.v == .mem and o.v.mem.size == 0 and h.size == 0) {
                const s = memSize(row.ops[i]);
                if (s == 0) continue;
                if (size != 0 and size != s) again = true;
                size = s;
            };
            if (row.en == .rmv and ops[0].isReg(.tmm)) {
                const t = [_]u8{ ops[0].v.reg.num, ops[1].v.reg.num, ops[2].v.reg.num };
                if (t[0] == t[1] or t[0] == t[2] or t[1] == t[2]) return a.fail("'{s}' needs three different tiles", .{name});
            }
            const c = try encode(a, row, ops);
            if (best == null or c.n < best.?.n) best = c;
        }
        if (!again or h.size != 0) return best;
        const usual = usualSize(a, name);
        if (usual == 0) return a.fail("the size of the memory of '{s}' is not said", .{name});
        h.size = usual;
        best = null;
        again = false;
    }
}

// -------------------------------------------------------------------- encoding

fn encode(a: *Asm, row: *const table.Row, ops: []const Operand) Error!Code {
    var c: Code = .{};
    const en = @tagName(row.en);
    var reg: u8 = row.ext;
    var rm: ?*const Operand = null;
    var vvvv: u8 = 0;
    var is4: ?u8 = null;
    var low: u8 = 0;
    var rex = false;
    var high = false;
    var offs: ?*const Mem = null;
    var addr: u8 = 0;
    for (ops, 0..) |*o, i| {
        const role = if (i < en.len) en[i] else 'z';
        switch (o.v) {
            .reg => |r| {
                if (r.class == .high) high = true;
                if (r.class == .gp and r.size == 1 and r.num >= 4) rex = true;
                switch (role) {
                    // The second one is in the upper half of a last byte.
                    'r' => if (i > 1 and en[0] == 'r') {
                        is4 = r.num;
                    } else {
                        reg = r.num;
                    },
                    'm' => rm = o,
                    'v' => vvvv = r.num,
                    'o' => low = r.num,
                    else => {},
                }
            },
            .mem => |*m| {
                addr = m.addr;
                if (m.seg != 0) c.put(m.seg, 1);
                if (row.ops[i] == .moffs) offs = m else rm = o;
            },
            .imm => {},
        }
    }
    if (row.mode == .wait) {
        // Before everything else.
        const seg = c.b[0..c.n];
        const s = if (seg.len == 1) seg[0] else 0;
        c.n = 0;
        c.put(0x9b, 1);
        if (s != 0) c.put(s, 1);
    }
    if (addr != 0 and addr != @as(u8, if (a.code32) 4 else 8)) c.put(0x67, 1);
    const long = row.mode == .long;
    // REX.X and REX.B
    var x: u8 = 0;
    var b: u8 = low >> 3;
    if (rm) |o| switch (o.v) {
        .reg => |r| b = r.num >> 3,
        .mem => |*m| {
            if (m.base != no_reg) b = m.base >> 3;
            if (m.index != no_reg) x = m.index >> 3;
        },
        .imm => {},
    };
    var opc = row.opc[0..row.len];
    var has_rex = false;
    switch (row.mode) {
        .none, .short, .long, .wait, .now => {
            if (row.mode == .short) c.put(0x66, 1);
            if (opc.len > 1 and (opc[0] == 0x66 or opc[0] == 0xf2 or opc[0] == 0xf3)) {
                c.put(opc[0], 1);
                opc = opc[1..];
            }
            const v: u8 = (@as(u8, @intFromBool(long)) << 3) | ((reg >> 3) << 2) | (x << 1) | b;
            if (v != 0 or rex) {
                if (high) return a.fail("ah, bh, ch and dh cannot be used together with the registers of 64-bit code", .{});
                c.put(0x40 | v, 1);
                has_rex = true;
            }
            for (opc) |y| c.put(y, 1);
        },
        else => {
            const xop = row.mode == .xop_128_w0 or row.mode == .xop_128_w1 or row.mode == .xop_256_w0 or row.mode == .xop_256_w1;
            c.vex = !xop;
            var pp: u8 = 0;
            switch (opc[0]) {
                0x66 => pp = 1,
                0xf3 => pp = 2,
                0xf2 => pp = 3,
                else => {},
            }
            if (pp != 0) opc = opc[1..];
            // 0f, 0f38, 0f3a; of XOP the number itself, 8 to 10
            var map: u8 = if (xop) opc[0] else 1;
            opc = opc[1..];
            if (!xop and opc.len > 1 and (opc[0] == 0x38 or opc[0] == 0x3a)) {
                map = if (opc[0] == 0x38) 2 else 3;
                opc = opc[1..];
            }
            const w: u8 = switch (row.mode) {
                .vex_128_w1, .vex_256_w1, .vex_lig_w1, .vex_lz_w1, .xop_128_w1, .xop_256_w1 => 1,
                else => 0,
            };
            const l: u8 = switch (row.mode) {
                .vex_256_w0, .vex_256_w1, .vex_256_wig, .xop_256_w0, .xop_256_w1 => 1,
                else => 0,
            };
            const r = reg >> 3;
            const last = ((~vvvv & 15) << 3) | (l << 2) | pp;
            if (map == 1 and w == 0 and x == 0 and b == 0 and a.x86_prefix.form != .vex3) {
                c.put(0xc5, 1);
                c.put(((r ^ 1) << 7) | last, 1);
            } else {
                c.put(if (xop) 0x8f else 0xc4, 1);
                c.put(((r ^ 1) << 7) | ((x ^ 1) << 6) | ((b ^ 1) << 5) | map, 1);
                c.put((w << 7) | last, 1);
            }
            for (opc) |y| c.put(y, 1);
        },
    }
    if (en[0] == 'o' or (en.len > 1 and en[1] == 'o')) c.b[c.n - 1] += low & 7;
    const opcode = c.b[c.n - 1];
    if (rm) |o| switch (o.v) {
        .reg => |r| c.put(0xc0 | ((reg & 7) << 3) | (r.num & 7), 1),
        .mem => |*m| {
            const got = m.mod == .gotpcrel and row.opc[0] != 0x0f and switch (opcode) {
                0x8b, 0x85, 0x03, 0x0b, 0x13, 0x1b, 0x23, 0x2b, 0x33, 0x3b => true,
                0xff => row.ext == 2 or row.ext == 4,
                0xf7 => row.ext == 0,
                else => false,
            };
            const sib = for (row.ops) |k| {
                if (k == .msib) break true;
            } else false;
            try address(a, &c, m, reg & 7, .{ .relax = got, .rex = has_rex, .sib = sib });
        },
        .imm => {},
    } else if (en.len == 1 and en[0] == 'r') c.put(0xc0 | ((reg & 7) << 3), 1);
    // 3DNow! has the number of the instruction at the end.
    if (row.mode == .now) c.put(row.ext, 1);
    if (offs) |m| {
        const size = if (m.addr != 0) m.addr else a.pointerSize();
        if (m.val) |v| c.put(@bitCast(v), if (a.code32) 4 else size) else {
            c.need(if (a.code32) .x_abs32 else .x_abs64, m.disp);
            c.put(0, if (a.code32) 4 else 8);
        }
    }
    for (ops, 0..) |*o, i| {
        const m = switch (o.v) {
            .imm => |m| m,
            else => continue,
        };
        const size: u8 = switch (row.ops[i]) {
            .imm8, .imm8s => 1,
            .imm16 => 2,
            .imm32, .imm32s => 4,
            .imm64 => 8,
            else => continue,
        };
        if (m.val) |v| {
            c.put(@bitCast(v), size);
            continue;
        }
        var e = m.expr;
        const got = try isGot(a, e);
        if (got) e = try a.node(.{ .op = .wrap, .a = e, .mod = .gotpc });
        c.need(switch (row.ops[i]) {
            .imm8, .imm8s => .x_abs8,
            .imm16 => .x_abs16,
            .imm32 => .x_abs32,
            .imm32s => .x_abs32s,
            else => .x_abs64,
        }, e);
        // The distance is measured from the start of the instruction.
        if (got) c.fix[c.fixes - 1].adj = c.n;
        c.put(0, size);
    }
    if (is4) |r| c.put(r << 4, 1);
    // A distance counts from the end of the instruction.
    for (c.fix[0..c.fixes]) |*f| if (f.kind.relative()) {
        f.adj = @as(i32, f.at) - c.n;
    };
    return c;
}
fn isGot(a: *Asm, e: u32) Error!bool {
    const v = try a.eval(e);
    return v.plus != none and v.minus == none and v.mod == .none and eql(u8, a.symbols.at(v.plus).name, "_GLOBAL_OFFSET_TABLE_");
}

const Addressing = struct {
    /// The linker may turn the access to the GOT into something shorter.
    relax: bool = false,
    rex: bool = false,
    /// Always with a byte for the index.
    sib: bool = false,
    /// What a displacement of one byte counts in.
    unit: u8 = 1,
};
pub fn address(a: *Asm, c: *Code, m: *const Mem, reg: u8, how: Addressing) Error!void {
    const r = reg << 3;
    if (m.mod == .tlscall) {
        // call *x@tlscall(%rax): the relocation only marks the instruction.
        if (m.base == no_reg or m.index != no_reg) return a.fail("@tlscall needs one register", .{});
        c.fix[c.fixes] = .{ .at = 0, .kind = .x_tlscall, .expr = m.disp };
        c.fixes += 1;
        c.put(r | (m.base & 7), 1);
        return;
    }
    if (m.rip) {
        if (how.sib) return a.fail("this instruction has no addresses relative to the instruction pointer", .{});
        c.put(r | 5, 1);
        if (m.val) |v| return displacement(a, c, v);
        var e = m.disp;
        if (try isGot(a, e)) e = try a.node(.{ .op = .wrap, .a = e, .mod = .gotpc });
        c.need(if (!how.relax) .x_rip32 else if (how.rex) .x_rip32_rex_relax else .x_rip32_relax, e);
        c.put(0, 4);
        return;
    }
    const fix: Fix = if (a.code32 or m.addr == 4) .x_abs32 else .x_abs32s;
    if (m.base == no_reg) {
        if (m.index == no_reg) {
            if (a.code32 and !how.sib) c.put(r | 5, 1) else {
                c.put(r | 4, 1);
                c.put(0x25, 1);
            }
        } else {
            c.put(r | 4, 1);
            c.put((m.scale << 6) | ((m.index & 7) << 3) | 5, 1);
        }
        if (m.val) |v| return displacement(a, c, v);
        c.need(fix, m.disp);
        c.put(0, 4);
        return;
    }
    const base = m.base & 7;
    var v = m.val;
    if (v != null and (a.code32 or m.addr == 4) and v.? > 0x7fff_ffff and v.? <= 0xffff_ffff) v = v.? - (1 << 32);
    const mod: u8 = if (v) |d| (if (d == 0 and base != 5) 0 else if (@mod(d, how.unit) == 0 and @divFloor(d, how.unit) >= -128 and @divFloor(d, how.unit) <= 127) 1 else 2) else 2;
    if (m.index != no_reg or base == 4 or how.sib) {
        c.put((mod << 6) | r | 4, 1);
        const index: u8 = if (m.index == no_reg) 4 else m.index & 7;
        c.put((m.scale << 6) | (index << 3) | base, 1);
    } else c.put((mod << 6) | r | base, 1);
    if (v) |d| switch (mod) {
        0 => {},
        1 => c.put(@as(u8, @bitCast(@as(i8, @intCast(@divFloor(d, how.unit))))), 1),
        else => try displacement(a, c, d),
    } else {
        c.need(fix, m.disp);
        c.put(0, 4);
    }
}
fn displacement(a: *Asm, c: *Code, v: i64) Error!void {
    const top: i64 = if (a.code32) 0xffff_ffff else 0x7fff_ffff;
    if (v < -0x8000_0000 or v > top) return a.fail("the address {d} does not fit in 4 bytes", .{v});
    c.put(@as(u64, @bitCast(v)) & 0xffff_ffff, 4);
}

// -------------------------------------------------------------------- instructions

const conditions = [_]struct { []const u8, u8 }{
    .{ "o", 0 },   .{ "no", 1 },  .{ "b", 2 },   .{ "c", 2 },   .{ "nae", 2 }, .{ "ae", 3 },
    .{ "nb", 3 },  .{ "nc", 3 },  .{ "e", 4 },   .{ "z", 4 },   .{ "ne", 5 },  .{ "nz", 5 },
    .{ "be", 6 },  .{ "na", 6 },  .{ "a", 7 },   .{ "nbe", 7 }, .{ "s", 8 },   .{ "ns", 9 },
    .{ "p", 10 },  .{ "pe", 10 }, .{ "np", 11 }, .{ "po", 11 }, .{ "l", 12 },  .{ "nge", 12 },
    .{ "ge", 13 }, .{ "nl", 13 }, .{ "le", 14 }, .{ "ng", 14 }, .{ "g", 15 },  .{ "nle", 15 },
};
fn condition(w: []const u8) ?u8 {
    for (conditions) |c| if (eql(u8, c[0], w)) return c[1];
    return null;
}

const prefixes = [_]struct { []const u8, u8 }{
    .{ "lock", 0xf0 },   .{ "rep", 0xf3 },     .{ "repe", 0xf3 },     .{ "repz", 0xf3 },
    .{ "repne", 0xf2 },  .{ "repnz", 0xf2 },   .{ "data16", 0x66 },   .{ "data32", 0x66 },
    .{ "addr32", 0x67 }, .{ "addr16", 0x67 },  .{ "notrack", 0x3e },  .{ "bnd", 0xf2 },
    .{ "cs", 0x2e },     .{ "ds", 0x3e },      .{ "es", 0x26 },       .{ "ss", 0x36 },
    .{ "fs", 0x64 },     .{ "gs", 0x65 },      .{ "xacquire", 0xf2 }, .{ "xrelease", 0xf3 },
    .{ "rex64", 0x48 },  .{ "rex", 0x40 },     .{ "rex.w", 0x48 },    .{ "rex.r", 0x44 },
    .{ "rex.x", 0x42 },  .{ "rex.b", 0x41 },   .{ "rex.wr", 0x4c },   .{ "rex.wb", 0x49 },
    .{ "rex.wx", 0x4a }, .{ "rex.wrb", 0x4d }, .{ "rex.wrxb", 0x4f }, .{ "rex.rb", 0x45 },
};

const Alias = struct { []const u8, []const u8, u8 };
/// What AT&T calls by another name, and its size.
const aliases = [_]Alias{
    .{ "cbtw", "cbw", 0 },       .{ "cwtl", "cwde", 0 },      .{ "cltq", "cdqe", 0 },
    .{ "cwtd", "cwd", 0 },       .{ "cltd", "cdq", 0 },       .{ "cqto", "cqo", 0 },
    .{ "movsbw", "movsx", 1 },   .{ "movsbl", "movsx", 1 },   .{ "movsbq", "movsx", 1 },
    .{ "movswl", "movsx", 2 },   .{ "movswq", "movsx", 2 },   .{ "movslq", "movsxd", 4 },
    .{ "movzbw", "movzx", 1 },   .{ "movzbl", "movzx", 1 },   .{ "movzbq", "movzx", 1 },
    .{ "movzwl", "movzx", 2 },   .{ "movzwq", "movzx", 2 },   .{ "movsb", "movsx", 1 },
    .{ "movsw", "movsx", 2 },    .{ "movzb", "movzx", 1 },    .{ "movzw", "movzx", 2 },
    .{ "movsl", "movsxd", 4 },   .{ "loopz", "loope", 0 },    .{ "loopnz", "loopne", 0 },
    .{ "fxsaveq", "fxsave64", 0 }, .{ "fxrstorq", "fxrstor64", 0 }, .{ "xsaveq", "xsave64", 0 },
    .{ "xrstorq", "xrstor64", 0 }, .{ "lretl", "lret", 0 },
    .{ "pclmullqlqdq", "pclmulqdq", 0x00 }, .{ "pclmulhqlqdq", "pclmulqdq", 0x01 },
    .{ "pclmullqhqdq", "pclmulqdq", 0x10 }, .{ "pclmulhqhqdq", "pclmulqdq", 0x11 },
    .{ "vpclmullqlqdq", "vpclmulqdq", 0x00 }, .{ "vpclmulhqlqdq", "vpclmulqdq", 0x01 },
    .{ "vpclmullqhqdq", "vpclmulqdq", 0x10 }, .{ "vpclmulhqhqdq", "vpclmulqdq", 0x11 },
};

const compares = [_][]const u8{
    "eq",    "lt",    "le",    "unord",   "neq",    "nlt",    "nle",    "ord",
    "eq_uq", "nge",   "ngt",   "false",   "neq_oq", "ge",     "gt",     "true",
    "eq_os", "lt_oq", "le_oq", "unord_s", "neq_us", "nlt_uq", "nle_uq", "ord_s",
    "eq_us", "nge_uq", "ngt_uq", "false_os", "neq_os", "ge_oq", "gt_oq", "true_us",
};

/// The first ones with everything said.
const compares_long = [_][]const u8{
    "eq_oq", "lt_os",  "le_os",  "unord_q",  "neq_uq", "nlt_us", "nle_us", "ord_q",
    "eq_uq", "nge_us", "ngt_us", "false_oq", "neq_oq", "ge_os",  "gt_os",  "true_uq",
};

const strings = [_]struct { []const u8, u8 }{
    .{ "movs", 0xa4 }, .{ "cmps", 0xa6 }, .{ "stos", 0xaa }, .{ "lods", 0xac },
    .{ "scas", 0xae }, .{ "ins", 0x6c },  .{ "outs", 0x6e },
};

const State = struct {
    ops: [6]Operand = undefined,
    n: usize = 0,

    fn slice(s: *const State) []const Operand {
        return s.ops[0..s.n];
    }
    fn add(s: *State, o: Operand) void {
        s.ops[s.n] = o;
        s.n += 1;
    }
};

pub fn instruction(a: *Asm, w0: []const u8, l: *Lex) Error!void {
    var buf: [32]u8 = undefined;
    var word = w0;
    outer: while (true) {
        const w = lower(word, &buf);
        for (prefixes) |p| if (eql(u8, p[0], w)) {
            if (a.code32 and startsWith(u8, w, "rex")) break;
            try a.int(p[1], 1);
            if (l.done()) return;
            word = l.word();
            if (word.len == 0) return a.fail("an instruction is missing after '{s}'", .{p[0]});
            continue :outer;
        };
        break;
    }
    if (word.len > buf.len) return a.unsupported("unknown instruction '{s}'", .{word});
    const name = lower(word, &buf);

    if (try branch(a, name, l)) return;

    var s: State = .{};
    var round: Round = .none;
    while (!l.done()) {
        if (l.peek() == '{') {
            try decorate(a, l, null, &round);
        } else {
            if (s.n == 5) return a.fail("too many operands", .{});
            s.add(if (a.intel) try intelOperand(a, l) else try attOperand(a, l));
            try decorate(a, l, &s.ops[s.n - 1], &round);
        }
        if (!l.eat(',')) break;
    }
    if (!l.done()) return a.fail("unexpected '{s}' after the operands", .{l.rest()});
    if (!a.intel) {
        const numbers = for (s.slice()) |*o| {
            if (!o.isImm()) break false;
        } else true;
        if (!numbers) std.mem.reverse(Operand, s.ops[0..s.n]);
    }
    if (round != .none) {
        if (s.n == 0) return a.fail("'{s}' has no operands", .{name});
        s.ops[0].round = round;
    }
    if (try far(a, name, &s)) return;
    if (try string(a, name, s.slice())) return;
    var c = try choose(a, name, &s) orelse {
        if (known(name)) return a.fail("'{s}' has no form for these operands", .{name});
        return a.unsupported("unknown instruction '{s}'", .{name});
    };
    try c.emit(a);
}
fn known(name: []const u8) bool {
    if (find(name) != null or evex.known(name)) return true;
    if (name.len > 2 and (find(name[0 .. name.len - 1]) != null or evex.known(name[0 .. name.len - 1]))) return true;
    for (aliases) |x| if (eql(u8, x[0], name)) return true;
    return startsWith(u8, name, "movabs");
}

/// `name` with or without a suffix for the size.
fn is(name: []const u8, base: []const u8) bool {
    if (!startsWith(u8, name, base)) return false;
    if (name.len == base.len) return true;
    return name.len == base.len + 1 and std.mem.indexOfScalar(u8, "bwlq", name[base.len]) != null;
}

fn choose(a: *Asm, name: []const u8, s: *State) Error!?Code {
    try complete(a, name, s);
    var nm = name;
    var alt: [32]u8 = undefined;
    if (!a.intel) nm = floating(name, s, &alt);
    if (try try_(a, nm, s.slice(), .{})) |c| return c;
    if (startsWith(u8, nm, "movabs")) {
        const size: u8 = if (nm.len == 6) 0 else if (nm.len == 7) suffix(nm[6]) else return null;
        if (nm.len == 7 and size == 0) return null;
        return try_(a, "mov", s.slice(), .{ .size = size, .full = true });
    }
    for (aliases) |x| if (eql(u8, x[0], nm)) {
        if (std.mem.indexOf(u8, nm, "pclmul") != null) {
            s.add(.{ .v = .{ .imm = .{ .expr = none, .val = x[2] } } });
            return try_(a, x[1], s.slice(), .{});
        }
        if (x[2] != 0) {
            // movzbl: the first letter is the size of the source, the second that of the target.
            if (s.n != 2) return null;
            if (nm.len == 6) switch (s.ops[0].v) {
                .reg => |r| if (r.size != suffix(nm[5])) return null,
                else => return null,
            };
            switch (s.ops[1].v) {
                .reg => |r| if (r.size != x[2]) return null,
                .mem => |*m| {
                    if (m.size != 0 and m.size != x[2]) return null;
                    m.size = x[2];
                },
                .imm => return null,
            }
        }
        return try_(a, x[1], s.slice(), .{});
    };
    if (nm.len > 2) {
        const last = nm[nm.len - 1];
        var base = nm[0 .. nm.len - 1];
        if (nm[0] == 'f' and !startsWith(u8, nm, "fx")) {
            const whole = nm[1] == 'i';
            var size: u8 = switch (last) {
                's' => if (whole) 2 else 4,
                'l' => if (whole) 4 else 8,
                't' => if (whole) 0 else 10,
                'q' => 8,
                'w' => 2,
                else => 0,
            };
            if (last == 'l' and whole and nm[nm.len - 2] == 'l') {
                base = nm[0 .. nm.len - 2];
                size = 8;
            }
            if (size != 0) if (try try_(a, base, s.slice(), .{ .size = size })) |c| return c;
        } else if ((startsWith(u8, nm, "vcvt") or startsWith(u8, nm, "vfpclass")) and (last == 'x' or last == 'y' or last == 'z')) {
            const size: u8 = if (last == 'x') 16 else if (last == 'y') 32 else 64;
            for (s.ops[0..s.n]) |*o| switch (o.v) {
                .mem => |*m| m.size = size,
                else => {},
            };
            if (try try_(a, base, s.slice(), .{ .length = size })) |c| return c;
        } else {
            const size = suffix(last);
            if (size != 0) if (try try_(a, base, s.slice(), .{ .size = size })) |c| return c;
        }
    }
    // cmpltps, vcmpneq_oqsd: the comparison is in the name.
    const vex = nm.len > 0 and nm[0] == 'v';
    const t = if (vex) nm[1..] else nm;
    if (startsWith(u8, t, "cmp") and t.len > 5) {
        const kind = t[t.len - 2 ..];
        const p = for (compares[0..if (vex) 32 else 8], 0..) |x, i| {
            if (eql(u8, x, t[3 .. t.len - 2])) break i;
        } else for (compares_long, 0..) |x, i| {
            if (vex and eql(u8, x, t[3 .. t.len - 2])) break i;
        } else return null;
        var full: [6]u8 = "vcmp??".*;
        full[4] = kind[0];
        full[5] = kind[1];
        s.add(.{ .v = .{ .imm = .{ .expr = none, .val = @intCast(p) } } });
        return try_(a, full[@intFromBool(!vex)..], s.slice(), .{});
    }
    // vpcmpltud, vpcomgeb: the same for whole numbers
    const masks = startsWith(u8, nm, "vpcmp");
    if (masks or startsWith(u8, nm, "vpcom")) {
        const kinds: []const []const u8 = if (masks) &.{ "eq", "lt", "le", "false", "neq", "nlt", "nle", "true" } else &.{ "lt", "le", "gt", "ge", "eq", "neq", "false", "true" };
        for (kinds, 0..) |k, i| if (startsWith(u8, nm[5..], k)) {
            const rest = nm[5 + k.len ..];
            if (rest.len == 0 or rest.len > 2) continue;
            var full: [7]u8 = "vpcmp??".*;
            @memcpy(full[0..5], nm[0..5]);
            @memcpy(full[5..][0..rest.len], rest);
            if (!known(full[0 .. 5 + rest.len])) continue;
            s.add(.{ .v = .{ .imm = .{ .expr = none, .val = @intCast(i) } } });
            return try_(a, full[0 .. 5 + rest.len], s.slice(), .{});
        };
    }
    return null;
}
fn suffix(c: u8) u8 {
    return switch (c) {
        'b' => 1,
        'w' => 2,
        'l' => 4,
        'q' => 8,
        else => 0,
    };
}

/// Operands that may be left out.
fn complete(a: *Asm, name: []const u8, s: *State) Error!void {
    const one: Operand = .{ .v = .{ .imm = .{ .expr = none, .val = 1 } } };
    if (s.n == 1) for ([_][]const u8{ "shl", "shr", "sar", "sal", "rol", "ror", "rcl", "rcr" }) |x| if (is(name, x)) {
        s.add(one);
        return;
    };
    if (s.n == 2) {
        if (is(name, "imul") and s.ops[1].isImm() and s.ops[0].isReg(.gp)) {
            s.add(s.ops[1]);
            s.ops[1] = s.ops[0];
            return;
        }
        if ((is(name, "shld") or is(name, "shrd")) and !s.ops[1].isImm()) return s.add(regOperand(.{ .class = .gp, .num = 1, .size = 1 }));
        if (is(name, "test") and s.ops[1].isMem()) return std.mem.swap(Operand, &s.ops[0], &s.ops[1]);
    }
    if (s.n == 0 and (eql(u8, name, "fnstsw") or eql(u8, name, "fstsw"))) return s.add(regOperand(.{ .class = .gp, .num = 0, .size = 2 }));
    // These only name the registers they always use.
    for ([_][]const u8{ "monitor", "mwait", "monitorx", "mwaitx", "clzero", "vmrun", "vmload", "vmsave", "invlpga", "skinit", "rdpru" }) |x| if (eql(u8, x, name)) {
        for (s.slice()) |*o| if (o.v != .reg) return a.fail("'{s}' has only registers as operands", .{name});
        s.n = 0;
        return;
    };
    // fadd %st(1); faddp; faddp %st(1)
    const arithmetic = [_][]const u8{ "fadd", "fmul", "fsub", "fsubr", "fdiv", "fdivr" };
    const top = regOperand(.{ .class = .st, .num = 0, .size = 10 });
    for (arithmetic) |x| if (startsWith(u8, name, x)) {
        const pops = name.len == x.len + 1 and name[x.len] == 'p';
        if (name.len != x.len and !pops) continue;
        if (s.n == 0) {
            if (!pops) return;
            s.add(regOperand(.{ .class = .st, .num = 1, .size = 10 }));
        } else if (s.n != 1 or !s.ops[0].isReg(.st)) return;
        if (pops) return s.add(top);
        s.add(s.ops[0]);
        s.ops[0] = top;
        return;
    };
    // fcom %st(1), %st
    if (s.n == 2 and s.ops[0].isReg(.st) and s.ops[1].isReg(.st)) for ([_][]const u8{ "fcom", "fcomp", "fucom", "fucomp", "fxch" }) |x| if (eql(u8, x, name)) {
        if (s.ops[0].v.reg.num == 0) s.ops[0] = s.ops[1] else if (s.ops[1].v.reg.num != 0) return a.fail("one of the registers must be st(0)", .{});
        s.n = 1;
        return;
    };
}

/// AT&T exchanges fsub and fsubr, and fdiv and fdivr, when the result goes to st(i): a mistake of
/// the first assembler that all others keep.
fn floating(name: []const u8, s: *const State, buf: *[32]u8) []const u8 {
    if (s.n != 2 or !s.ops[0].isReg(.st) or !s.ops[1].isReg(.st)) return name;
    const pops = name.len > 4 and name[name.len - 1] == 'p';
    if (!pops and s.ops[0].v.reg.num == 0) return name;
    const t = if (pops) name[0 .. name.len - 1] else name;
    const pairs = [_][2][]const u8{ .{ "fsub", "fsubr" }, .{ "fsubr", "fsub" }, .{ "fdiv", "fdivr" }, .{ "fdivr", "fdiv" } };
    for (pairs) |p| if (eql(u8, p[0], t)) {
        const n = p[1].len;
        @memcpy(buf[0..n], p[1]);
        if (pops) buf[n] = 'p';
        return buf[0 .. n + @intFromBool(pops)];
    };
    return name;
}

/// Jumps and calls to a place, and what else has a distance in it.
fn branch(a: *Asm, name: []const u8, l: *Lex) Error!bool {
    if (name[0] == 'j') {
        if (condition(name[1..])) |cc| {
            const e = try target(a, l) orelse return a.fail("'{s}' needs a place to jump to", .{name});
            try a.jump(cc, e);
            return true;
        }
    }
    // The short ones: jcxz, loop
    const near = [_]struct { []const u8, u8, u8 }{
        .{ "jcxz", 0xe3, 2 },   .{ "jecxz", 0xe3, 4 },  .{ "jrcxz", 0xe3, 8 },
        .{ "loop", 0xe2, 0 },   .{ "loope", 0xe1, 0 },  .{ "loopz", 0xe1, 0 },
        .{ "loopne", 0xe0, 0 }, .{ "loopnz", 0xe0, 0 },
    };
    for (near) |x| if (eql(u8, x[0], name)) {
        const native: u8 = if (a.code32) 4 else 8;
        if (x[2] != 0 and x[2] != native) {
            if (x[2] * 2 != native) return a.fail("'{s}' does not exist here", .{name});
            try a.int(0x67, 1);
        }
        const e = try target(a, l) orelse return a.fail("'{s}' needs a place to jump to", .{name});
        try a.bytes(&.{ x[1], 0 });
        try a.fixup(.x_rel8, 1, e, -1, 0);
        return true;
    };
    if (eql(u8, name, "xbegin")) {
        const e = try target(a, l) orelse return a.fail("xbegin needs a place to jump to", .{});
        try a.bytes(&.{ 0xc7, 0xf8, 0, 0, 0, 0 });
        try a.fixup(.x_jmp32, 4, e, -4, 0);
        return true;
    }
    const call = eql(u8, name, "call") or eql(u8, name, "callq") or eql(u8, name, "calll");
    if (!call and !eql(u8, name, "jmp") and !eql(u8, name, "jmpq") and !eql(u8, name, "jmpl")) return false;
    if (name.len == 5 - @as(usize, @intFromBool(!call)) and (name[name.len - 1] == 'q') == a.code32) return a.fail("'{s}' does not exist here", .{name});
    const e = try target(a, l) orelse return false;
    if (!call) {
        try a.jump(0xff, e);
        return true;
    }
    try a.bytes(&.{ 0xe8, 0, 0, 0, 0 });
    try a.fixup(.x_call32, 4, e, -4, 0);
    return true;
}
/// The place a jump goes to; null, with nothing read, when it goes through a register or memory.
fn target(a: *Asm, l: *Lex) Error!?u32 {
    const save = l.i;
    if (!a.intel) {
        const c = l.peek();
        if (c == '*' or c == '%') return null;
        const e = try a.expr(l);
        if (l.peek() == ',') return a.unsupported("far jumps are not supported here", .{});
        if (l.peek() == '(') return a.fail("a jump through memory needs a '*'", .{});
        return e;
    }
    const o = try intelOperand(a, l);
    switch (o.v) {
        .mem => |*m| if (m.bare) return m.disp,
        .imm => |i| return i.expr,
        .reg => {},
    }
    l.i = save;
    return null;
}

/// ljmp $8, $x
fn far(a: *Asm, name: []const u8, s: *State) Error!bool {
    const jump = is(name, "ljmp");
    if (!jump and !is(name, "lcall")) return false;
    if (s.n != 2 or !s.ops[0].isImm() or !s.ops[1].isImm()) return false;
    if (!a.code32) return a.fail("64-bit code has no far jump to a fixed address", .{});
    var c: Code = .{};
    c.put(if (jump) 0xea else 0x9a, 1);
    for ([_]usize{ 1, 0 }, [_]u8{ 4, 2 }) |i, size| {
        const m = s.ops[i].v.imm;
        if (m.val == null) c.need(if (size == 4) .x_abs32 else .x_abs16, m.expr);
        c.put(@bitCast(m.val orelse 0), size);
    }
    try c.emit(a);
    return true;
}

/// movsb and its like, which may name the memory they always use.
fn string(a: *Asm, name: []const u8, ops: []const Operand) Error!bool {
    const x = for (strings) |x| {
        if (startsWith(u8, name, x[0]) and name.len <= x[0].len + 1) break x;
    } else return false;
    var size: u8 = 0;
    if (name.len > x[0].len) {
        size = if (name[name.len - 1] == 'd') 4 else suffix(name[name.len - 1]);
        if (size == 0) return false;
    } else if (ops.len == 0) return false;
    var seg: u8 = 0;
    var addr: u8 = 0;
    if (ops.len > 0) {
        var memory: usize = 0;
        for (ops) |*o| switch (o.v) {
            .mem => |*m| {
                memory += 1;
                if ((m.base != 6 and m.base != 7) or m.index != no_reg or (m.val orelse 1) != 0) return false;
                if (addr != 0 and addr != m.addr) return a.fail("the registers of '{s}' must have the same size", .{name});
                addr = m.addr;
                // Only the source can be in another segment.
                if (m.base == 6 and m.seg != 0x3e) seg = m.seg;
                if (m.base == 7 and m.seg != 0 and m.seg != 0x26) return a.fail("the target of '{s}' is always in es", .{name});
                if (size == 0) size = m.size;
            },
            .reg => |r| {
                if (r.class != .gp or (r.num != 0 and !(r.num == 2 and r.size == 2))) return false;
                if (r.num == 0) {
                    if (size == 0) size = r.size;
                    if (size != r.size) return false;
                }
            },
            .imm => return false,
        };
        const both = x[1] == 0xa4 or x[1] == 0xa6;
        if (memory != @as(usize, if (both) 2 else 1)) return false;
        if (size == 0) return a.fail("the size of the memory of '{s}' is not said", .{name});
    }
    if (size == 8 and (a.code32 or x[1] < 0x70)) return a.fail("'{s}' does not exist here", .{name});
    if (seg != 0) try a.int(seg, 1);
    if (addr != 0 and addr != @as(u8, if (a.code32) 4 else 8)) try a.int(0x67, 1);
    if (size == 2) try a.int(0x66, 1);
    if (size == 8) try a.int(0x48, 1);
    try a.int(x[1] | @intFromBool(size > 1), 1);
    return true;
}

// -------------------------------------------------------------------- for the core

const nop_table = [9][]const u8{
    &.{0x90},
    &.{ 0x66, 0x90 },
    &.{ 0x0f, 0x1f, 0x00 },
    &.{ 0x0f, 0x1f, 0x40, 0x00 },
    &.{ 0x0f, 0x1f, 0x44, 0x00, 0x00 },
    &.{ 0x66, 0x0f, 0x1f, 0x44, 0x00, 0x00 },
    &.{ 0x0f, 0x1f, 0x80, 0x00, 0x00, 0x00, 0x00 },
    &.{ 0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00 },
    &.{ 0x66, 0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00 },
};
/// Fills `b` with instructions that do nothing, as few as there can be.
pub fn nops(b: []u8) void {
    var i: usize = 0;
    while (i < b.len) {
        const n = @min(b.len - i, nop_table.len);
        @memcpy(b[i..][0..n], nop_table[n - 1]);
        i += n;
    }
}

pub fn longJump(a: *Asm, cc: u8) Error!u64 {
    _ = a;
    return if (cc == 0xff) 5 else 6;
}
/// The instruction without its distance.
pub fn putJump(b: []u8, cc: u8, long: bool) void {
    @memset(b, 0);
    if (!long) {
        b[0] = if (cc == 0xff) 0xeb else 0x70 | cc;
    } else if (cc == 0xff) {
        b[0] = 0xe9;
    } else {
        b[0] = 0x0f;
        b[1] = 0x80 | cc;
    }
}

fn unknown(a: *Asm, mod: Mod) Error {
    return a.unsupported("the operator @{s} cannot be used here", .{@tagName(mod)});
}

pub fn relocation(a: *Asm, fix: Fix, mod: Mod) Error!Asm.Relocation {
    const long = a.arch() == .x86_64;
    if (a.coff()) switch (mod) {
        .secrel32 => if (fix == .x_abs32 or fix == .x_abs32s) return .{ .kind = 0, .special = .secrel32 },
        .imgrel => if (fix == .x_abs32 or fix == .x_abs32s) return .{ .kind = 0, .special = .imgrel32 },
        else => {},
    };
    if (a.macho() and mod == .tlvp and fix == .x_rip32) return .{ .kind = 2, .special = .tlv, .by_symbol = true };
    if (fix == .x_tlscall) return .{ .kind = if (long) 35 else 40, .by_symbol = true };
    if (mod == .none) return .{ .kind = switch (fix) {
        .x_abs8 => if (long) 14 else 22,
        .x_abs16 => if (long) 12 else 20,
        .x_abs32 => if (long) 10 else 1,
        .x_abs32s => if (long) 11 else 1,
        .x_abs64 => 1,
        .x_rip32, .x_rip32_relax, .x_rip32_rex_relax => 2,
        .x_call32, .x_jmp32 => if (long) 4 else 2,
        .x_rel8 => if (long) 15 else 23,
        .x_rel16 => if (long) 13 else 21,
        else => return a.fail("no relocation for this", .{}),
    } };
    const kind: ?u32 = switch (fix) {
        .x_rip32, .x_rip32_relax, .x_rip32_rex_relax => if (!long) null else switch (mod) {
            .gotpcrel => if (fix == .x_rip32) 9 else if (fix == .x_rip32_relax) 41 else 42,
            .gotpcrel_norelax => 9,
            .gottpoff => 22,
            .tlsgd => 19,
            .tlsld, .tlsldm => 20,
            .tlsdesc => 34,
            .plt => 4,
            .gotpc => 26,
            else => null,
        },
        .x_call32, .x_jmp32 => if (mod == .plt) 4 else null,
        .x_abs32, .x_abs32s => if (long) switch (mod) {
            .got => 3,
            .tpoff => 23,
            .dtpoff => 21,
            .size => 32,
            else => null,
        } else switch (mod) {
            .got => 3,
            .plt => 4,
            .gotoff => 9,
            .gotpc => 10,
            .indntpoff => 15,
            .gotntpoff => 16,
            .ntpoff => 17,
            .tlsgd => 18,
            .tlsldm, .tlsld => 19,
            .dtpoff => 32,
            .gottpoff => 33,
            .tpoff => 34,
            .size => 38,
            .tlsdesc => 39,
            else => null,
        },
        .x_abs64 => dataNumber(.d64, mod),
        else => null,
    };
    return .{ .kind = kind orelse return unknown(a, mod), .by_symbol = true };
}

/// x86-64: 8 bytes with an operator.
fn dataNumber(fix: Fix, mod: Mod) ?u32 {
    return switch (fix) {
        .d64 => switch (mod) {
            .dtpmod => 16,
            .dtpoff => 17,
            .tpoff => 18,
            .gotoff => 25,
            .got => 27,
            .gotpcrel => 28,
            .gotplt => 30,
            .pltoff => 31,
            .size => 33,
            .gotpc => 29,
            else => null,
        },
        .d32 => switch (mod) {
            .got => 3,
            .plt => 4,
            .gotpcrel => 9,
            .dtpoff => 21,
            .tpoff => 23,
            .size => 32,
            else => null,
        },
        .p32 => switch (mod) {
            .plt => 4,
            .gotpcrel => 9,
            .gottpoff => 22,
            .tlsgd => 19,
            .tlsld => 20,
            else => null,
        },
        else => null,
    };
}

pub fn dataReloc(a: *Asm, fix: Fix, mod: Mod) Error!u32 {
    if (a.arch() == .x86) {
        const kind: ?u32 = if (mod == .none) switch (fix) {
            .d8 => 22,
            .d16 => 20,
            .d32 => 1,
            .p8 => 23,
            .p16 => 21,
            .p32 => 2,
            else => return a.fail("32-bit code has no relocation of 8 bytes", .{}),
        } else if (fix == .d32) switch (mod) {
            .got => 3,
            .plt => 4,
            .gotoff => 9,
            .ntpoff => 17,
            .dtpoff => 32,
            .tpoff => 34,
            .indntpoff => 15,
            .gotntpoff => 16,
            .size => 38,
            .tlsgd => 18,
            .tlsldm => 19,
            else => null,
        } else if (fix == .p32) switch (mod) {
            .plt => 4,
            .gotpc => 10,
            else => null,
        } else null;
        return kind orelse return unknown(a, mod);
    }
    if (mod == .none) return switch (fix) {
        .d8 => 14,
        .d16 => 12,
        .d32 => 10,
        .d64 => 1,
        .p8 => 15,
        .p16 => 13,
        .p32 => 2,
        .p64 => 24,
        else => a.fail("no relocation for this", .{}),
    };
    return dataNumber(fix, mod) orelse return unknown(a, mod);
}
