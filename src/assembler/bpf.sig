//! Instructions of BPF. The words themselves come from ../opt/bpf_asm.sig.
//!
//! Two spellings, which may be mixed: the one of clang and the kernel (`r1 += r2`,
//! `*(u64 *)(r10 - 8) = r1`, `if r1 > 5 goto 1f`), and the one with names that Solana's tools
//! print (`add64 r1, r2`, `stxdw [r10-8], r1`, `jgt r1, 5, 1f`).

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const words = @import("opt").bpf_asm;

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Mod = core.Mod;
const M = words.M;
const Op = words.Op;
const Ty = @FieldType(M, "ty");
const none = types.none;
const eql = std.mem.eql;

/// Every instruction of the kernel's processor, or those of one version of Solana's.
pub fn isa(t: types.Target) words.Isa {
    var x: words.Isa = switch (t.bpf) {
        .kernel => .ebpf4,
        .sbpf0 => .sbpf0,
        .sbpf1 => .sbpf1,
        .sbpf2 => .sbpf2,
        .sbpf3 => .sbpf3,
    };
    x.big = t.arch.isBig();
    return x;
}

const Reg = struct { n: u8, wide: bool };
/// r0 to r10, and w0 to w10 for their lower halves.
fn named(w: []const u8) ?Reg {
    if (w.len < 2 or w.len > 3 or (w[0] != 'r' and w[0] != 'w')) return null;
    if (w.len == 3 and w[1] == '0') return null;
    const n = std.fmt.parseInt(u8, w[1..], 10) catch return null;
    return if (n <= words.fp) .{ .n = n, .wide = w[0] == 'r' } else null;
}
pub fn register(w: []const u8) ?u8 {
    return if (named(w)) |r| r.n else null;
}
/// The number DWARF has for it.
pub fn dwarf(w: []const u8) ?u32 {
    return if (register(w)) |n| n else null;
}

/// Whether a statement begins as no name of an instruction does: with a register or a `*`.
/// Otherwise `r1 = 5` would give a value to a symbol.
pub fn begins(l: *const Lex) bool {
    var k = l.*;
    if (k.peek() == '*') return true;
    return register(k.word()) != null and k.peek() != ':';
}

/// What stands for an operation in front of a `=`, longer ones first.
const signs = [_]struct { []const u8, Op }{
    .{ "s>>=", .sar }, .{ "<<=", .shl }, .{ ">>=", .shr },   .{ "s/=", .sdiv }, .{ "s%=", .smod },
    .{ "+=", .add },   .{ "-=", .sub },  .{ "*=", .mul },    .{ "/=", .div },   .{ "%=", .mod },
    .{ "|=", .@"or" }, .{ "&=", .@"and" }, .{ "^=", .xor },
};
const relations = [_]struct { []const u8, Op }{
    .{ "s>=", .jsge }, .{ "s<=", .jsle }, .{ "==", .jeq }, .{ "!=", .jne }, .{ ">=", .jge }, .{ "<=", .jle },
    .{ "s>", .jsgt },  .{ "s<", .jslt },  .{ ">", .jgt },  .{ "<", .jlt },  .{ "&", .jset },
};

const Inst = struct {
    a: *Asm,
    l: *Lex,
    isa: words.Isa,

    fn put(i: *Inst, m: M) Error!void {
        const w = words.encode(m, i.isa) catch return i.a.fail("'{s}' cannot have these operands on this processor", .{@tagName(m.op)});
        const first = words.bytes(w, i.isa.big);
        // Both halves at once: they are completed together.
        if (m.op == .lddw) return i.a.bytes(&(first ++ words.bytes(words.rest(m, i.isa), i.isa.big)));
        try i.a.bytes(&first);
    }
    fn missing(i: *Inst, c: u8) Error!void {
        if (!i.l.eat(c)) return i.a.fail("missing '{c}'", .{c});
    }
    fn text(i: *Inst, s: []const u8) bool {
        i.l.skip();
        if (!std.mem.startsWith(u8, i.l.s[i.l.i..], s)) return false;
        i.l.i += s.len;
        return true;
    }
    /// A register, if one stands here.
    fn maybe(i: *Inst) ?Reg {
        const save = i.l.i;
        if (named(i.l.word())) |r| return r;
        i.l.i = save;
        return null;
    }
    fn reg(i: *Inst) Error!Reg {
        return i.maybe() orelse {
            const w = i.l.word();
            return i.a.fail("'{s}' is not a register", .{w});
        };
    }
    fn wideReg(i: *Inst) Error!u8 {
        const r = try i.reg();
        if (!r.wide) return i.a.fail("w{d} cannot stand here", .{r.n});
        return r.n;
    }
    fn like(i: *Inst, wide: bool) Error!u8 {
        const r = try i.reg();
        if (r.wide != wide) return i.a.fail("one register has 32 bits and the other one 64", .{});
        return r.n;
    }
    /// The number of `m`, which may be known only later.
    fn number(i: *Inst, m0: M) Error!void {
        var m = m0;
        const e = try i.a.expr(i.l);
        const v = try i.a.eval(e);
        if (v.isConst()) {
            m.imm = v.off;
            // 0xffffffff is -1 in 32 bits.
            if (m.ty != .i64) {
                if (v.off < -0x8000_0000 or v.off > 0xffff_ffff) return i.a.fail("{d} does not fit in 32 bits", .{v.off});
                m.imm = @as(i32, @truncate(v.off));
            } else if (m.op != .lddw and !words.fits(v.off)) return i.a.fail("{d} does not fit in 32 bits with a sign", .{v.off});
            return i.put(m);
        }
        m.imm = if (m.op == .div or m.op == .mod or m.op == .sdiv or m.op == .smod) 1 else 0;
        try i.put(m);
        if (m.op == .lddw) return i.a.fixup(.f_lddw, 16, e, 0, 0);
        try i.a.fixup(.d32, 4, e, 0, 0);
    }
    fn operand(i: *Inst, m0: M, wide: bool) Error!void {
        var m = m0;
        if (i.l.peek() != '-') if (i.maybe()) |r| {
            if (r.wide != wide) return i.a.fail("one register has 32 bits and the other one 64", .{});
            m.b = r.n;
            return i.put(m);
        };
        return i.number(m);
    }
    fn target(i: *Inst, m0: M) Error!void {
        var m = m0;
        const e = try i.a.expr(i.l);
        const v = try i.a.eval(e);
        // A number says how many places are left out.
        if (v.isConst()) {
            if (m.op == .jal or m.op == .call) m.imm = v.off else {
                m.off = std.math.cast(i16, v.off) orelse return i.a.fail("the target is too far away", .{});
            }
            return i.put(m);
        }
        try i.put(m);
        try i.a.fixup(switch (m.op) {
            .call => .f_call,
            .jal => .f_jal,
            else => .f_jump,
        }, 8, e, 0, 0);
    }
    fn call(i: *Inst) Error!void {
        if (i.maybe()) |r| return i.put(.{ .op = .call_reg, .d = r.n });
        const save = i.l.i;
        const e = try i.a.expr(i.l);
        const v = try i.a.eval(e);
        if (v.isConst()) {
            const n = std.math.cast(i32, v.off) orelse @as(i32, @bitCast(std.math.cast(u32, v.off) orelse return i.a.fail("{d} is no number of a function", .{v.off})));
            return i.put(.{ .op = .syscall, .imm = n });
        }
        i.l.i = save;
        return i.target(.{ .op = .call });
    }

    const Where = struct { base: u8, off: i32 };
    /// r1 + 8, up to the bracket that ends it.
    fn where(i: *Inst) Error!Where {
        const base = try i.wideReg();
        var off: i64 = 0;
        const c = i.l.peek();
        if (c == '+' or c == '-') {
            if (c == '+') i.l.i += 1;
            off = try i.a.absolute(i.l);
        }
        return .{ .base = base, .off = std.math.cast(i16, off) orelse return i.a.fail("the distance {d} does not fit in 16 bits", .{off}) };
    }
    const Memory = struct { ty: Ty, signed: bool };
    /// u8 to u64, s8 to s32
    fn kind(i: *Inst) Error!Memory {
        const w = i.l.word();
        const all = [_]struct { []const u8, Ty }{ .{ "8", .i8 }, .{ "16", .i16 }, .{ "32", .i32 }, .{ "64", .i64 } };
        if (w.len > 1 and (w[0] == 'u' or w[0] == 's')) for (&all) |*x| {
            if (eql(u8, x[0], w[1..])) return .{ .ty = x[1], .signed = w[0] == 's' };
        };
        return i.a.fail("'{s}' is no type of a place in memory", .{w});
    }
    /// (u64 *)(r1 + 8), and the `*` in front has been read.
    fn memory(i: *Inst) Error!struct { m: Memory, w: Where } {
        try i.missing('(');
        const m = try i.kind();
        try i.missing('*');
        try i.missing(')');
        try i.missing('(');
        const w = try i.where();
        try i.missing(')');
        return .{ .m = m, .w = w };
    }

    /// r1 = ..., r1 += ..., with the register read.
    fn assign(i: *Inst, d: Reg) Error!void {
        const l = i.l;
        const ty: Ty = if (d.wide) .i64 else .i32;
        for (&signs) |*s| if (i.text(s[0])) return i.operand(.{ .op = s[1], .ty = ty, .d = d.n }, d.wide);
        if (!i.text("=")) return i.a.fail("not an instruction: '{s}'", .{l.rest()});
        const c = l.peek();
        if (c == '*') {
            l.i += 1;
            const x = try i.memory();
            // A load fills the whole register, whatever its name says.
            return i.put(.{ .op = if (x.m.signed) .loadsx else .load, .ty = x.m.ty, .d = d.n, .b = x.w.base, .off = x.w.off });
        }
        if (c == '-') {
            const save = l.i;
            l.i += 1;
            if (i.maybe()) |r| {
                if (r.n != d.n or r.wide != d.wide) return i.a.fail("the result has to be the same register", .{});
                return i.put(.{ .op = .neg, .ty = ty, .d = d.n });
            }
            l.i = save;
        }
        if (c == '(') {
            const save = l.i;
            l.i += 1;
            const w = l.word();
            const bits: i32 = if (eql(u8, w, "s8")) 8 else if (eql(u8, w, "s16")) 16 else if (eql(u8, w, "s32")) 32 else 0;
            if (bits != 0 and l.eat(')')) return i.put(.{ .op = .movsx, .ty = ty, .d = d.n, .b = try i.like(d.wide), .off = bits });
            l.i = save;
        }
        const save = l.i;
        const w = l.word();
        if (order(w)) |o| {
            if (i.maybe()) |r| {
                if (r.n != d.n) return i.a.fail("the result has to be the same register", .{});
                return i.endian(o, d.n);
            }
        }
        if (l.peek() == '(') {
            const fetch = [_]struct { []const u8, Op }{
                .{ "atomic_fetch_add", .fetchadd }, .{ "atomic_fetch_or", .fetchor }, .{ "atomic_fetch_and", .fetchand }, .{ "atomic_fetch_xor", .fetchxor },
            };
            for (&fetch) |*f| if (eql(u8, f[0], w)) {
                l.i += 1;
                const x = try i.memory();
                try i.missing(',');
                return i.atomic(f[1], x.m.ty, x.w, d, null);
            };
            const others = [_]struct { []const u8, Op, Ty }{
                .{ "xchg_64", .xchg, .i64 },       .{ "xchg32_32", .xchg, .i32 },       .{ "xchg_32", .xchg, .i32 },
                .{ "cmpxchg_64", .cmpxchg, .i64 }, .{ "cmpxchg32_32", .cmpxchg, .i32 }, .{ "cmpxchg_32", .cmpxchg, .i32 },
            };
            for (&others) |*f| if (eql(u8, f[0], w)) {
                l.i += 1;
                const x = try i.where();
                try i.missing(',');
                var old: ?u8 = null;
                if (f[1] == .cmpxchg) {
                    old = try i.like(d.wide);
                    try i.missing(',');
                }
                return i.atomic(f[1], f[2], x, d, old);
            };
        }
        l.i = save;
        if (i.maybe()) |r| {
            if (r.wide != d.wide) return i.a.fail("one register has 32 bits and the other one 64", .{});
            return i.put(.{ .op = .mov, .ty = ty, .d = d.n, .b = r.n });
        }
        // `ll` behind the number: one of 64 bits, or an address.
        const start = l.i;
        _ = try i.a.expr(l);
        const long = l.eatWord("ll");
        const end = l.i;
        l.i = start;
        try i.number(.{ .op = if (long) .lddw else .mov, .ty = if (long) .i64 else ty, .d = d.n });
        l.i = end;
    }
    fn atomic(i: *Inst, op: Op, ty: Ty, w: Where, d: Reg, old: ?u8) Error!void {
        const r = try i.like(d.wide);
        try i.missing(')');
        if (old) |o| {
            if (d.n != 0 or o != 0) return i.a.fail("what is compared, and the result, have to be in r0", .{});
        } else if (r != d.n) return i.a.fail("the result has to be the same register", .{});
        if (d.wide != (ty == .i64)) return i.a.fail("the register does not have the size of the place in memory", .{});
        try i.put(.{ .op = op, .ty = ty, .d = w.base, .b = r, .off = w.off });
    }
    const Order = struct { what: enum { be, le, swap }, ty: Ty };
    /// be16, le64, bswap32
    fn order(w: []const u8) ?Order {
        const digits = std.mem.indexOfAny(u8, w, "136") orelse return null;
        const ty: Ty = if (eql(u8, w[digits..], "16")) .i16 else if (eql(u8, w[digits..], "32")) .i32 else if (eql(u8, w[digits..], "64")) .i64 else return null;
        const n = w[0..digits];
        return .{ .ty = ty, .what = if (eql(u8, n, "be")) .be else if (eql(u8, n, "le")) .le else if (eql(u8, n, "bswap") or eql(u8, n, "swap")) .swap else return null };
    }
    fn endian(i: *Inst, o: Order, d: u8) Error!void {
        if (o.what == .swap) {
            // Another opcode for the same thing.
            if (!i.isa.v4) return i.a.fail("this processor has no 'bswap'", .{});
            const w = words.pack(0xd7, d, 0, 0, @intCast(o.ty.bits())) catch return i.a.fail("there is no register {d}", .{d});
            return i.a.bytes(&words.bytes(w, i.isa.big));
        }
        try i.put(.{ .op = if ((o.what == .be) != i.isa.big) .swap else .keep, .ty = o.ty, .d = d });
    }

    fn store(i: *Inst, locked: bool) Error!void {
        const x = try i.memory();
        if (x.m.signed) return i.a.fail("a store has no sign", .{});
        const wide = x.m.ty == .i64;
        if (locked) {
            const all = [_]struct { []const u8, Op }{ .{ "+=", .addmem }, .{ "|=", .ormem }, .{ "&=", .andmem }, .{ "^=", .xormem } };
            for (&all) |*s| if (i.text(s[0])) {
                // 32 bits: either name of the register.
                const r = try i.reg();
                if (wide and !r.wide) return i.a.fail("w{d} cannot stand here", .{r.n});
                return i.put(.{ .op = s[1], .ty = x.m.ty, .d = x.w.base, .b = r.n, .off = x.w.off });
            };
            return i.a.fail("not an instruction: '{s}'", .{i.l.rest()});
        }
        try i.missing('=');
        if (i.l.peek() != '-') if (i.maybe()) |r| {
            if (wide and !r.wide) return i.a.fail("w{d} cannot stand here", .{r.n});
            return i.put(.{ .op = .store, .ty = x.m.ty, .d = x.w.base, .b = r.n, .off = x.w.off });
        };
        try i.number(.{ .op = .store, .ty = x.m.ty, .d = x.w.base, .off = x.w.off });
    }
    fn branch(i: *Inst) Error!void {
        const d = try i.reg();
        var m: M = .{ .op = undefined, .ty = if (d.wide) .i64 else .i32, .d = d.n };
        m.op = for (&relations) |*r| {
            if (i.text(r[0])) break r[1];
        } else return i.a.fail("not a comparison: '{s}'", .{i.l.rest()});
        try i.second(&m, d.wide);
        const w = i.l.word();
        if (!eql(u8, w, "goto")) return i.a.fail("'goto' is missing", .{});
        try i.target(m);
    }
    /// What is compared with: a register, or a number that is known.
    fn second(i: *Inst, m: *M, wide: bool) Error!void {
        if (i.l.peek() != '-') if (i.maybe()) |r| {
            if (r.wide != wide) return i.a.fail("one register has 32 bits and the other one 64", .{});
            m.b = r.n;
            return;
        };
        const v = try i.a.absolute(i.l);
        if (!wide and v >= 0 and v <= 0xffff_ffff) m.imm = @as(i32, @bitCast(@as(u32, @intCast(v)))) else m.imm = v;
    }

    // The spelling with names.

    /// [r1+8]
    fn bracket(i: *Inst) Error!Where {
        try i.missing('[');
        const w = try i.where();
        try i.missing(']');
        return w;
    }
    fn byName(i: *Inst, name: []const u8) Error!bool {
        const stores = [_]struct { []const u8, Ty }{ .{ "b", .i8 }, .{ "h", .i16 }, .{ "w", .i32 }, .{ "dw", .i64 } };
        for (&stores) |*s| {
            if (std.mem.startsWith(u8, name, "ldx") and eql(u8, name[3..], s[0])) {
                const d = try i.wideReg();
                try i.missing(',');
                const w = try i.bracket();
                try i.put(.{ .op = .load, .ty = s[1], .d = d, .b = w.base, .off = w.off });
                return true;
            }
            const from_reg = std.mem.startsWith(u8, name, "stx") and eql(u8, name[3..], s[0]);
            if (from_reg or (std.mem.startsWith(u8, name, "st") and eql(u8, name[2..], s[0]))) {
                const w = try i.bracket();
                try i.missing(',');
                const m: M = .{ .op = .store, .ty = s[1], .d = w.base, .off = w.off };
                if (from_reg) {
                    var n = m;
                    n.b = try i.wideReg();
                    try i.put(n);
                } else try i.number(m);
                return true;
            }
        }
        if (order(name)) |o| if (o.what != .swap) {
            try i.endian(o, try i.wideReg());
            return true;
        };
        if (eql(u8, name, "lddw")) {
            const d = try i.wideReg();
            try i.missing(',');
            try i.number(.{ .op = .lddw, .d = d });
            return true;
        }
        if (eql(u8, name, "ja")) {
            try i.target(.{ .op = .ja });
            return true;
        }
        const half = std.mem.endsWith(u8, name, "32");
        const plain = if (half or std.mem.endsWith(u8, name, "64")) name[0 .. name.len - 2] else name;
        const ty: Ty = if (half) .i32 else .i64;
        const jumps = [_]Op{ .jeq, .jgt, .jge, .jset, .jne, .jsgt, .jsge, .jlt, .jle, .jslt, .jsle };
        for (jumps) |op| if (eql(u8, @tagName(op), plain)) {
            var m: M = .{ .op = op, .ty = ty, .d = try i.wideReg() };
            try i.missing(',');
            try i.second(&m, true);
            try i.missing(',');
            try i.target(m);
            return true;
        };
        const alu = [_]struct { []const u8, Op, enum { all, old, new } }{
            .{ "add", .add, .all },  .{ "sub", .sub, .all },     .{ "or", .@"or", .all },   .{ "and", .@"and", .all },
            .{ "lsh", .shl, .all },  .{ "rsh", .shr, .all },     .{ "xor", .xor, .all },    .{ "mov", .mov, .all },
            .{ "arsh", .sar, .all }, .{ "mul", .mul, .old },     .{ "div", .div, .old },    .{ "mod", .mod, .old },
            .{ "neg", .neg, .old },  .{ "lmul", .mul, .new },    .{ "udiv", .div, .new },   .{ "urem", .mod, .new },
            .{ "sdiv", .sdiv, .new }, .{ "srem", .smod, .new },  .{ "uhmul", .mulhu, .new }, .{ "shmul", .mulhs, .new },
            .{ "hor", .hor, .new },
        };
        for (&alu) |*x| if (eql(u8, x[0], plain)) {
            // sBPF 2 has other names for its products, and no other processor has those.
            if (x[2] != .all and (x[2] == .new) != i.isa.pqr) return false;
            var m: M = .{ .op = x[1], .ty = ty, .d = try i.wideReg() };
            if (m.op == .neg) {
                try i.put(m);
                return true;
            }
            try i.missing(',');
            // There the number comes first in the subtraction.
            if (m.op == .sub and i.isa.pqr) {
                var k = i.l.*;
                if (register(k.word()) == null) m.op = .rsub;
            }
            try i.operand(m, true);
            return true;
        };
        return false;
    }
};

pub fn instruction(a: *Asm, w: []const u8, l: *Lex) Error!void {
    var i: Inst = .{ .a = a, .l = l, .isa = isa(a.target) };
    if (w.len == 0) {
        if (l.eat('*')) return i.store(false);
        return i.assign(try i.reg());
    }
    if (eql(u8, w, "exit")) return i.put(.{ .op = .exit });
    if (eql(u8, w, "call")) return i.call();
    if (eql(u8, w, "callx")) return i.put(.{ .op = .call_reg, .d = try i.wideReg() });
    if (eql(u8, w, "goto")) return i.target(.{ .op = .ja });
    if (eql(u8, w, "gotol")) return i.target(.{ .op = .jal });
    if (eql(u8, w, "if")) return i.branch();
    if (eql(u8, w, "lock")) {
        if (!l.eat('*')) return a.fail("a place in memory is missing", .{});
        return i.store(true);
    }
    if (try i.byName(w)) return;
    return a.unsupported("unknown instruction '{s}'", .{w});
}

pub fn relocation(a: *Asm, kind: Fix, mod: Mod) Error!Asm.Relocation {
    if (mod == .none) switch (kind) {
        .f_lddw => return .{ .kind = 1 },
        // Of the function itself: whoever loads a program knows them by name.
        .f_call => return .{ .kind = 10 },
        .f_jump, .f_jal => return a.fail("a jump cannot leave its section, or go to a name that others see", .{}),
        else => {},
    };
    return a.unsupported("there is no relocation for this value here", .{});
}
pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    const k: ?u32 = if (mod != .none) null else switch (kind) {
        .d64 => 2,
        .d32 => 3,
        else => null,
    };
    return k orelse a.unsupported("there is no relocation for this value", .{});
}

/// A number that turned out to be known.
pub fn patch(a: *Asm, f: *const Fixup, b: []u8, x: i64, _: Mod) Error!void {
    const big = a.arch().isBig();
    var w = words.word(b[0..8].*, big);
    switch (f.kind) {
        .f_jump, .f_jal, .f_call => {
            // From the next instruction on, in places.
            if (@mod(x, 8) != 0) return a.fail("the target is no instruction", .{});
            const d = @divExact(x, 8) - 1;
            if (f.kind == .f_jump) {
                const n = std.math.cast(i16, d) orelse return a.fail("the target of this jump is too far away", .{});
                w = (w & ~@as(u64, 0xffff_0000)) | (@as(u64, @as(u16, @bitCast(n))) << 16);
            } else {
                const n = std.math.cast(i32, d) orelse return a.fail("the target is too far away", .{});
                w = (w & 0xffff_ffff) | (@as(u64, @as(u32, @bitCast(n))) << 32);
            }
            b[0..8].* = words.bytes(w, big);
        },
        .f_lddw => putAddress(b[0..16], x, big),
        else => return a.fail("the value cannot be put here", .{}),
    }
}
/// Into both halves of a `lddw`.
fn putAddress(b: *[16]u8, x: i64, big: bool) void {
    const order: std.lang.Endian = if (big) .big else .little;
    const u: u64 = @bitCast(x);
    std.mem.writeInt(u32, b[4..8], @truncate(u), order);
    std.mem.writeInt(u32, b[12..16], @truncate(u >> 32), order);
}
/// The addend of a relocation, which stands where the address will be.
pub fn putAddend(kind: u32, b: []u8, x: i64, big: bool) Error!void {
    const order: std.lang.Endian = if (big) .big else .little;
    const size: usize = switch (kind) {
        1 => 16,
        2, 10 => 8,
        3, 4 => 4,
        else => return error.Unsupported,
    };
    if (b.len < size) return error.Invalid;
    switch (kind) {
        1 => putAddress(b[0..16], x, big),
        2 => std.mem.writeInt(u64, b[0..8], @bitCast(x), order),
        // Of the instruction it goes to, from the one behind it.
        10 => {
            if (@mod(x, 8) != 0) return error.Invalid;
            const n = std.math.cast(i32, @divExact(x, 8) - 1) orelse return error.Unsupported;
            std.mem.writeInt(i32, b[4..8], n, order);
        },
        else => {
            if (x < -0x8000_0000 or x > 0xffff_ffff) return error.Unsupported;
            std.mem.writeInt(u32, b[0..4], @truncate(@as(u64, @bitCast(x))), order);
        },
    }
}
/// Room between functions: jumps to the next instruction.
pub fn nops(b: []u8) void {
    @memset(b, 0);
    if (b.len % 8 == 0) {
        var k: usize = 0;
        while (k < b.len) : (k += 8) b[k] = 0x05;
    }
}

test "registers" {
    try std.testing.expectEqual(@as(?u8, 10), register("r10"));
    try std.testing.expectEqual(@as(?u8, 3), register("w3"));
    try std.testing.expectEqual(@as(?u8, null), register("r11"));
    try std.testing.expectEqual(@as(?u8, null), register("r01"));
}
