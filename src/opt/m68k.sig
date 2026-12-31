//! Motorola 68020 to 68060: instruction selection, what the register allocator has to know, and
//! the output as m68k_asm.sig's instructions. The order of the steps is that of 32-bit x86.
//!
//! Eight data registers calculate, eight address registers hold addresses (and add and subtract
//! 32 bits). Values live in either kind, those of 8 and 16 bits in data registers only; what a
//! register cannot do is done in d1, which is kept free for that, as a1 is for addresses and fp1
//! for floats. An address needs no address register: a data register can be its index.
//!
//! Integers of 64 bits are pairs (split64.sig), the upper half in the first register.
//!
//! Most instructions set the flags, copies too, so a comparison stands right in front of its jump
//! as one instruction with it: `brcc`, `setcc` and `selcc` keep the operands. X, the carry that
//! `addx` and `subx` take, is a flag of its own that copies and addresses leave alone. `addf` and
//! `subf` set it for the next adc, sbb or comparison of upper halves, as an `add` or `sub` with
//! `flags.mark` does.
//!
//! The 68881 calculates with 80 bits. `Config.round` says that the processor has the operations
//! that round to 32 or 64 (68040, 68060); else an f32's result goes through memory, and for an
//! f64 the processor is told to round to 53 bits first. Nobody else changes that: the function
//! leaves the control register at 0, as a program finds it.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
const split64 = @import("split64.sig");
const overalign = @import("overalign.sig");
pub const as = @import("m68k_asm.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const M = as.M;
const Ea = as.Ea;
const none = ir.none;
const Place = emit.Place;

const vec = as.vec;
const sp = as.sp;
const fp = as.fp;
/// No value lives in these.
const d1 = 1;
const a1 = as.a0 + 1;
const f1 = vec + 1;

pub const Config = struct {
    /// Registers a function must give back as it found them: here those of the compiler's own
    /// convention, d4-d7, a3-a5 and fp4-fp7.
    saved_gp: u32 = 0x38f0,
    saved_sse: u32 = 0xf0,
    /// The processor has registers for floats, and operations that round to their size.
    float: bool = true,
    round: bool = false,
    /// What the stack pointer is a multiple of where this function is called.
    in_align: u32 = 2,
    /// Bytes of its own arguments that this function takes off the stack when it returns.
    pop: u32 = 0,
    /// A frame record even where nothing needs it.
    frame: bool = false,
    /// Text in the function moves the stack pointer: variables are found from the frame pointer.
    /// overalign.sig sees to those that have to be at a multiple of more than `in_align`.
    dynamic: bool = false,
    /// Nothing but the body: no frame, no return, every register as it comes.
    naked: bool = false,
    /// A large frame touches every page of the stack in turn, so that a full one is noticed.
    probe: bool = false,
    /// How each symbol is reached; those past the end are absolute.
    how: []const as.How = &.{},
    /// Receives the operation there is no code for when the function is refused because of one.
    refused: ?*ir.Op = null,
    /// `generate` keeps here how much better each value is off in an address register.
    prefer: []f32 = &.{},

    fn refuse(c: *const Config, op: ir.Op, e: anyerror) void {
        if (e == error.Unsupported) if (c.refused) |p| {
            p.* = op;
        };
    }
    fn reach(c: *const Config, sym: u32) as.How {
        return if (sym < c.how.len) c.how[sym] else .absolute;
    }
};
const Conf = Config;

/// Everything after the machine-independent passes. `sink` has label(block), inst(as.M) and
/// frame(Unwind.Op).
pub fn generate(f: *Func, s: *Scratch, conf0: Config, sink: anytype) !void {
    var conf = conf0;
    if (conf.dynamic) try overalign.run(f, conf.in_align);
    try select(f, s, &conf);
    conf.prefer = try s.fill(f32, f.insts.len, 0);
    const r = try ra.For(Target).run(f, s, conf);
    try run(f, s, conf, &r, sink);
}

fn isConst(f: *const Func, x: V) bool {
    const d = &f.insts[x];
    return d.op == .iconst and d.ty.isInt();
}
/// An address that needs no register: a slot, a number, a symbol at a constant address.
fn isFixed(f: *const Func, x: V) bool {
    const d = &f.insts[x];
    return d.op == .slot or isConst(f, x) or (d.op == .sym and d.flags.mark);
}

/// What the allocator asks.
pub const Target = struct {
    pub const Config = Conf;
    pub const regs = as.vec + 8;
    pub const vec = as.vec;
    pub const fixed = [_]u8{ d1, a1, as.fp, as.sp, f1 };

    pub fn allowed(g: u32, ty: Ty) bool {
        if (ty.isSse()) return !ty.isVec() and g < as.vec + 8;
        return ty == .i32 or g < as.a0;
    }
    pub fn costly(_: usize) bool {
        return false;
    }
    pub fn bias(conf: Conf, v: V, g: usize) f32 {
        return if (g >= as.a0) conf.prefer[v] else 0;
    }
    /// Operands read after the result's register, or one of the fixed ones, has been written.
    pub fn isLate(f: *const Func, v: V, k: u32, _: Conf) bool {
        const i = &f.insts[v];
        return switch (i.op) {
            .sub, .sbb, .adc, .fsub, .fdiv => k >= 1,
            .add, .mul, .@"and", .@"or", .xor, .fadd, .fmul => i.flags.mem and k >= 1,
            .udiv, .sdiv, .urem, .srem => k == 1,
            .fmin, .fmax => k == 1,
            .shl, .shr, .sar => k == 1,
            .selcc => k != 1,
            .cas, .swap, .fetchadd => true,
            else => false,
        };
    }
    /// This operand is a constant, a stack address or a fixed symbol, not a register.
    pub fn isDirect(f: *const Func, v: V, k: u32) bool {
        const x = f.operand(v, k).?.*;
        if (f.insts[x].op == .slot) return true;
        const i = &f.insts[v];
        return switch (i.op) {
            .phi, .ret => isConst(f, x),
            .call => k > 0 and isConst(f, x),
            .load, .lea => k == 0 and isFixed(f, x),
            .store => (k == 0 and isFixed(f, x)) or (k == 2 and isConst(f, x)),
            .selcc => k > 0 and isConst(f, x),
            else => i.flags.mem and k == 1 and isFixed(f, x),
        };
    }

    /// Copies worth saving, and which kind of register suits.
    pub fn constraints(r: *ra.Ra, conf: Conf) Error!void {
        const f = r.f;
        const p = conf.prefer;
        if (p.len < f.n) return error.NoSpace;
        @memset(p, 0);
        for (f.rpo[0..f.nr]) |b| {
            const w = ra.freq(f, b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                switch (i.op) {
                    .memcpy, .memmove, .memset => return error.Unsupported,
                    .load, .store, .lea, .cas, .swap, .fetchadd => {
                        if (i.a != none) p[i.a] += w;
                        if (i.op != .load and i.op != .store and i.c != none) p[i.c] -= w;
                    },
                    .@"and", .@"or", .xor, .shl, .shr, .sar, .mul, .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem, .adc, .sbb => {
                        p[v] -= w;
                        if (i.a != none) p[i.a] -= 0.5 * w;
                        if (i.b != none and !i.flags.mem) p[i.b] -= w;
                    },
                    .neg, .not, .clz, .bswap, .extr => {
                        p[v] -= w;
                        p[i.a] -= 0.5 * w;
                    },
                    .zext, .sext, .sitofp, .fptosi => if (!i.ty.isSse()) {
                        p[v] -= 0.5 * w;
                    } else {
                        p[i.a] -= 0.5 * w;
                    },
                    .brcc, .setcc, .selcc => {
                        if (i.from == .i64 and i.b != none) p[i.b] -= w;
                        if (i.scale != 0 and !i.flags.mem) p[i.a] -= w;
                    },
                    else => {},
                }
                switch (i.op) {
                    .selcc => {
                        both(r, v, i.b, w);
                        both(r, v, i.c, 0.9 * w);
                    },
                    .shl, .shr, .sar, .add, .sub, .adc, .sbb, .mul, .@"and", .@"or", .xor, .neg, .not, .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax, .copy, .trunc, .zext, .sext, .bswap, .bitcast, .extr => {
                        both(r, v, i.a, w);
                        if (i.op.commutes() and i.b != none and !i.flags.mem) both(r, v, i.b, 0.9 * w);
                    },
                    .udiv, .sdiv => both(r, v, i.a, w),
                    .cas => both(r, v, i.c, 0.5 * w),
                    else => {},
                }
            }
        }
    }
    fn both(r: *ra.Ra, x: V, y: V, w: f32) void {
        if (r.f.insts[x].ty.isSse() != r.f.insts[y].ty.isSse()) return;
        r.addTie(x, y, 0, w);
        r.addTie(y, x, 0, w);
    }
};

// Selection.

pub fn select(f: *Func, s: *Scratch, conf: *const Config) Error!void {
    if (f.ptr != .i32 or !f.big) return error.Unsupported;
    const old = f.ns;
    try split64.run(f, s);
    // Nothing here has to lie at a multiple of more than 2.
    for (f.slots[old..f.ns]) |*x| x.log2_align = 1;
    const mark = s.pos;
    defer s.pos = mark;
    try sel.prepare(f);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            f.insts[v].flags.mark = false;
            f.insts[v].flags.mem = false;
        }
    }
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            const op = f.insts[v].op;
            legal(f, v, conf) catch |e| {
                conf.refuse(op, e);
                return e;
            };
            v = nx;
        }
    }
    const uses = try s.fill(u32, f.insts.len, 0);
    sel.count(f, uses);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].last;
        while (v != none) {
            const op = f.insts[v].op;
            lower(f, v, uses) catch |e| {
                conf.refuse(op, e);
                return e;
            };
            // Read now: folding may have removed the instruction in front.
            v = f.insts[v].prev;
        }
    }
    @memset(uses, 0);
    sel.count(f, uses);
    sweep(f, uses);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            try operands(f, v);
            v = nx;
        }
    }
    @memset(uses, 0);
    sel.count(f, uses);
    sweep(f, uses);
}

/// Takes the carry that an instruction in front of it has left.
fn wantsX(i: *const ir.Inst) bool {
    return switch (i.op) {
        .setcc, .brcc => i.from == .i64,
        .adc, .sbb => true,
        else => false,
    };
}
/// Whether the carry is still wanted at `v`: only what leaves it alone may stand between who sets
/// it and who takes it.
fn readsX(f: *const Func, v0: V) bool {
    var v = v0;
    while (v != none) : (v = f.insts[v].next) {
        const i = &f.insts[v];
        if (wantsX(i)) return true;
        switch (i.op) {
            .nop, .iconst, .copy, .reload, .spill, .sym, .slot, .lea => {},
            else => return false,
        }
    }
    return false;
}
/// Removes what nobody uses, value or carry.
fn sweep(f: *Func, uses: []u32) void {
    // Blocks backwards: a user is gone before what it used is looked at.
    var ri = f.nr;
    while (ri > 0) {
        ri -= 1;
        var v = f.blocks[f.rpo[ri]].last;
        while (v != none) {
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            const gone = switch (i.op) {
                .addf, .subf => !readsX(f, i.next),
                .add, .sub => uses[v] == 0 and !(i.flags.mark and readsX(f, i.next)),
                .setcc, .selcc, .copy => uses[v] == 0,
                .load => uses[v] == 0 and !i.flags.@"volatile",
                else => uses[v] == 0 and i.op.isPure(),
            };
            if (gone) sel.drop(f, v, uses);
            v = pv;
        }
    }
}

/// Operand `k` in a register that has 8 or 16 bits: a data register, by its type.
fn narrow(f: *Func, at: V, k: u32) Error!void {
    const x = f.operand(at, k).?.*;
    if (x == none or isConst(f, x)) return;
    const from = f.typeOf(x);
    if (!from.isInt()) return error.Unsupported;
    if (from.size() < 4) return;
    const y = try f.before(at, .{ .op = .trunc, .ty = .i16, .from = from, .a = x });
    f.operand(at, k).?.* = y;
}
fn immediate(f: *const Func, i: *ir.Inst) void {
    if (i.b == none or (!i.ty.isInt() and i.op != .icmpc)) return;
    if (!isConst(f, i.b)) return;
    i.imm = f.insts[i.b].imm;
    i.b = none;
}

/// Every operation becomes one the processor has, constants go where it takes them.
fn legal(f: *Func, v: V, conf: *const Config) Error!void {
    const i = &f.insts[v];
    if (i.ty == .i64 or i.from == .i64 or i.ty.isVec()) return error.Unsupported;
    if (i.ty.isSse() and !conf.float) return error.Unsupported;
    switch (i.op) {
        .sym => i.flags.mark = conf.reach(i.aux) == .absolute,
        .add, .@"and", .@"or", .xor, .mul, .adc => {
            if (i.ty.isInt() and i.b != none and isConst(f, i.a) and !isConst(f, i.b)) std.mem.swap(V, &i.a, &i.b);
            immediate(f, i);
            if (i.op == .xor and i.b == none and i.ty.isInt() and ir.signExtend(i.imm, i.ty.bits()) == -1) {
                i.op = .not;
                i.imm = 0;
            }
        },
        .sub, .sbb, .shl, .shr, .sar, .icmpc, .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem => immediate(f, i),
        .icmp => {
            if (!i.ty.isInt()) return error.Unsupported;
            if (i.ty != .i32) {
                try narrow(f, v, 0);
                try narrow(f, v, 1);
            }
            const j = &f.insts[v];
            if (j.b != none and isConst(f, j.a) and !isConst(f, j.b)) {
                std.mem.swap(V, &j.a, &j.b);
                j.cc = j.cc.swap();
            }
            immediate(f, j);
        },
        .load, .lea, .store => {
            if (i.op == .store and i.ty.isInt() and i.ty != .i32) try narrow(f, v, 2);
            const j = &f.insts[v];
            if (j.b != none and isConst(f, j.b)) {
                j.imm +%= f.insts[j.b].imm << @intCast(j.scale);
                j.b = none;
                j.scale = 0;
            }
            j.imm = ir.signExtend(j.imm, 32);
        },
        .zext, .sext => if (i.from != .i32) try narrow(f, v, 0),
        .swap, .fetchadd => if (i.ty != .i32) try narrow(f, v, 2),
        .cas => if (i.ty != .i32) {
            try narrow(f, v, 1);
            try narrow(f, v, 2);
        },
        .clz, .bswap => if (i.ty != .i32) return error.Unsupported,
        .ctz => {
            if (i.ty != .i32) return error.Unsupported;
            // The ones of ~x & (x - 1) are the zeros below the first one; above them is none.
            const x = i.a;
            const not = try f.before(v, .{ .op = .not, .ty = .i32, .a = x });
            const less = try f.before(v, .{ .op = .add, .ty = .i32, .a = x, .imm = -1 });
            const low = try f.before(v, .{ .op = .@"and", .ty = .i32, .a = less, .b = not });
            const n = try f.before(v, .{ .op = .clz, .ty = .i32, .a = low });
            const all = try f.iconst(v, .i32, 32);
            const j = &f.insts[v];
            j.op = .sub;
            j.a = all;
            j.b = n;
        },
        .popcnt => {
            if (i.ty != .i32) return error.Unsupported;
            // Sums of 2, 4 and 8 bits next to each other, then all bytes at once.
            const x = i.a;
            const T = struct {
                fn op(g: *Func, at: V, o: ir.Op, a: V, b: V, imm: i64) Error!V {
                    return g.before(at, .{ .op = o, .ty = .i32, .a = a, .b = b, .imm = imm });
                }
            };
            const a = try T.op(f, v, .@"and", try T.op(f, v, .shr, x, none, 1), none, 0x5555_5555);
            const b = try T.op(f, v, .sub, x, a, 0);
            const c = try T.op(f, v, .@"and", try T.op(f, v, .shr, b, none, 2), none, 0x3333_3333);
            const d = try T.op(f, v, .add, try T.op(f, v, .@"and", b, none, 0x3333_3333), c, 0);
            const e = try T.op(f, v, .add, d, try T.op(f, v, .shr, d, none, 4), 0);
            const g = try T.op(f, v, .mul, try T.op(f, v, .@"and", e, none, 0x0f0f_0f0f), none, 0x0101_0101);
            const j = &f.insts[v];
            j.op = .shr;
            j.a = g;
            j.imm = 24;
        },
        .fma, .fround => return error.Unsupported,
        else => {},
    }
}

/// What a jump, a choice or a value from a comparison asks. `from`: the type of the two numbers;
/// `.i64`: they are upper halves, and the carry has what the lower ones say. `mask`: whether the
/// bits `imm` of a are all zero (`.eq`) or not.
const Cond = struct { cc: ir.Cc, from: Ty, a: V, b: V = none, imm: i64 = 0, mask: bool = false };

/// Condition `c`, with the carry it needs computed in front of `at`. `at` is `c` itself when the
/// condition is wanted as a value.
fn condition(f: *Func, at: V, c: V, uses: []u32) Error!Cond {
    const d = f.insts[c];
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) sel.release(f, c, uses);
        if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne)) {
            const e = f.insts[d.a];
            if (e.op == .@"and" and e.ty == d.ty and e.b == none and !e.flags.mem) {
                sel.release(f, d.a, uses);
                return .{ .cc = d.cc, .from = d.ty, .a = e.a, .imm = ir.zeroExtend(e.imm, d.ty.bits()), .mask = true };
            }
        }
        return .{ .cc = d.cc, .from = d.ty, .a = d.a, .b = d.b, .imm = d.imm };
    }
    if (d.op == .icmpc) {
        if (at != c) sel.release(f, c, uses);
        try carry(f, at, d.c, uses);
        return .{ .cc = d.cc, .from = .i64, .a = d.a, .b = d.b, .imm = d.imm };
    }
    if (d.op == .fcmp and !d.ty.isVec() and d.ty.isFloat()) {
        if (at != c) sel.release(f, c, uses);
        return .{ .cc = d.cc, .from = d.ty, .a = d.a, .b = d.b };
    }
    if (f.typeOf(c).size() < 4) return .{ .cc = .ne, .from = .i8, .a = c };
    return .{ .cc = .ne, .from = .i32, .a = c, .imm = 0xff, .mask = true };
}
/// Sets X in front of `at` where `c` is 1; the use of `c` by who asks is over.
fn carry(f: *Func, at: V, c: V, uses: []u32) Error!void {
    const d = f.insts[c];
    if (d.op == .icmp and d.cc == .ult and d.ty == .i32) {
        sel.release(f, c, uses);
        _ = try f.before(at, .{ .op = .subf, .from = .i32, .a = d.a, .b = d.b, .imm = d.imm });
        return;
    }
    if (d.op == .icmp and d.cc == .ugt and d.ty == .i32 and d.b != none) {
        sel.release(f, c, uses);
        _ = try f.before(at, .{ .op = .subf, .from = .i32, .a = d.b, .b = d.a });
        return;
    }
    // x + 255 is more than 8 bits hold unless x is 0.
    _ = try f.before(at, .{ .op = .addf, .from = .i8, .a = c, .imm = -1 });
}

fn lower(f: *Func, v: V, uses: []u32) Error!void {
    const i = &f.insts[v];
    switch (i.op) {
        .cbr => {
            const c = try condition(f, v, i.a, uses);
            const j = &f.insts[v];
            j.op = .brcc;
            j.cc = c.cc;
            j.from = c.from;
            j.a = c.a;
            j.b = c.b;
            j.imm = c.imm;
            j.scale = @intFromBool(c.mask);
        },
        .select => {
            var c = try condition(f, v, i.a, uses);
            // Only one operand is left for the comparison.
            if (c.b != none or c.from == .i64 or c.from.isSse()) {
                const e = try f.before(v, .{ .op = .setcc, .ty = .i8, .cc = c.cc, .from = c.from, .a = c.a, .b = c.b, .imm = c.imm });
                uses[e] = 1;
                c = .{ .cc = .ne, .from = .i8, .a = e };
            }
            const j = &f.insts[v];
            j.op = .selcc;
            j.cc = c.cc;
            j.from = c.from;
            j.a = c.a;
            j.imm = c.imm;
            j.scale = @intFromBool(c.mask);
        },
        .icmp, .icmpc, .fcmp => {
            if (uses[v] == 0) return;
            const c = try condition(f, v, v, uses);
            const j = &f.insts[v];
            j.op = .setcc;
            j.ty = .i8;
            j.cc = c.cc;
            j.from = c.from;
            j.a = c.a;
            j.b = c.b;
            j.c = none;
            j.imm = c.imm;
            j.scale = @intFromBool(c.mask);
        },
        .adc, .sbb => if (i.c != none) {
            const c = i.c;
            const d = f.insts[c];
            const lo = d.prev;
            const near = i.prev == c and uses[c] == 1 and d.op == .icmp and d.cc == .ult and d.ty == .i32 and lo != none and f.insts[lo].ty == .i32;
            if (near) {
                // The carry is already where it is wanted.
                const x = &f.insts[lo];
                const same = if (i.op == .adc)
                    x.op == .add and d.a == lo and (if (d.b == none) x.b == none and x.imm == d.imm else d.b == x.a or d.b == x.b)
                else
                    x.op == .sub and d.a == x.a and d.b == x.b and (d.b != none or d.imm == x.imm);
                if (same) {
                    sel.drop(f, c, uses);
                    uses[c] = 0;
                    x.flags.mark = true;
                    i.c = none;
                    return;
                }
            }
            try carry(f, v, c, uses);
            f.insts[v].c = none;
            return;
        },
        .add => if (i.b != none and i.ty == .i32 and !i.flags.mark) {
            // x + (y << n)
            for ([_][2]V{ .{ i.a, i.b }, .{ i.b, i.a } }) |p| {
                const d = f.insts[p[0]];
                if (d.op != .shl or d.b != none or d.imm < 1 or d.imm > 3 or d.ty != .i32 or uses[p[0]] != 1 or p[0] == p[1]) continue;
                i.op = .lea;
                i.a = p[1];
                i.b = d.a;
                i.scale = @intCast(d.imm);
                i.imm = 0;
                f.remove(p[0]);
                return;
            }
        },
        .@"or" => if (turn(f, v, uses)) return,
        .zext, .sext => if (i.ty.isInt() and sel.foldableLoad(f, i.a, v, uses) and f.insts[i.a].from == .void and f.insts[i.a].ty == i.from) {
            const d = f.insts[i.a];
            const old = i.a;
            const signed = i.op == .sext;
            i.op = .load;
            i.from = d.ty;
            i.a = d.a;
            i.b = d.b;
            i.scale = d.scale;
            i.imm = d.imm;
            i.flags = d.flags;
            i.flags.nsw = signed;
            f.remove(old);
        },
        else => {},
    }
    // One operand from memory.
    const j = &f.insts[v];
    const fold = switch (j.op) {
        .add, .sub, .@"and", .@"or" => true,
        .mul => j.ty == .i32,
        .fadd, .fsub, .fmul, .fdiv => true,
        .brcc, .setcc => j.from == .i8 or j.from == .i16 or j.from == .i32,
        else => false,
    };
    if (!fold or j.b == none or j.c != none) return;
    if (j.op.commutes() and !j.flags.mark and !sel.foldableLoad(f, j.b, v, uses) and sel.foldableLoad(f, j.a, v, uses)) std.mem.swap(V, &j.a, &j.b);
    if (j.a == j.b or !sel.foldableLoad(f, j.b, v, uses)) return;
    const d = f.insts[j.b];
    const ty = if (j.op == .brcc or j.op == .setcc) j.from else j.ty;
    if (d.from != .void or d.ty != ty) return;
    const old = j.b;
    j.b = d.a;
    j.c = d.b;
    j.scale = d.scale;
    j.imm = d.imm;
    j.flags.mem = true;
    f.remove(old);
}
/// (x << n) | (x >> (32 - n)) turns the bits around.
fn turn(f: *Func, v: V, uses: []u32) bool {
    const i = &f.insts[v];
    if (i.b == none or i.ty != .i32) return false;
    for ([_][2]V{ .{ i.a, i.b }, .{ i.b, i.a } }) |p| {
        const l = f.insts[p[0]];
        const r = f.insts[p[1]];
        if (l.op != .shl or r.op != .shr or l.b != none or r.b != none or l.ty != .i32 or r.ty != .i32) continue;
        if (uses[p[0]] != 1 or uses[p[1]] != 1 or l.a != r.a or l.imm <= 0 or r.imm <= 0 or l.imm + r.imm != 32) continue;
        i.op = .extr;
        i.a = l.a;
        i.b = none;
        i.imm = r.imm;
        uses[l.a] -= 1;
        f.remove(p[0]);
        f.remove(p[1]);
        return true;
    }
    return false;
}

/// Constants and stack addresses that `v` cannot take as they are get a register.
fn operands(f: *Func, v: V) Error!void {
    var k: u32 = 0;
    while (f.operand(v, k)) |p| : (k += 1) {
        const x = p.*;
        if (x == none) continue;
        const slot = f.insts[x].op == .slot;
        if (!slot and !isConst(f, x)) continue;
        const it = &f.insts[v];
        const direct = if (!slot) Target.isDirect(f, v, k) else switch (it.op) {
            .call => k > 0,
            .load, .lea, .store => k == 0,
            else => it.flags.mem and k == 1,
        };
        if (direct) continue;
        var i = f.insts[x];
        // A stack address in a register is computed; a constant is simply repeated.
        if (slot) i = .{ .op = .lea, .ty = .i32, .a = x };
        i.loc = 0;
        i.prev = none;
        i.next = none;
        var at = v;
        if (f.insts[v].op == .phi) at = f.term(f.preds(f.insts[v].block)[k]);
        const c = try f.make(i);
        f.linkBefore(at, c);
        // The operand array may be the instruction's own fields: take the pointer again.
        f.operand(v, k).?.* = c;
    }
}

// Output.

fn sizeOf(ty: Ty) Error!as.Size {
    return switch (ty) {
        .i8 => .b,
        .i16 => .w,
        .i32 => .l,
        .f32 => .s,
        .f64 => .d,
        else => error.Unsupported,
    };
}
fn isData(g: u8) bool {
    return g < as.a0;
}
fn reg_(g: u8) Ea {
    return .{ .reg = g };
}
const push: Ea = .{ .mem = .{ .base = sp, .step = .before } };
const pop: Ea = .{ .mem = .{ .base = sp, .step = .after } };
const top: Ea = .{ .mem = .{ .base = sp } };

fn E(comptime Sink: type) type {
    return struct {
        const Self = @This();
        f: *Func,
        r: *const ra.Result,
        conf: Config,
        sink: Sink,
        moves: []emit.Move,
        nm: usize = 0,
        loc: u32 = 0,
        /// Slots and arguments of calls, below the saved registers.
        size: i64,
        saved_gp: u32,
        saved_sse: u32,
        record: bool,
        realign: u32,

        fn out(e: *Self, m0: M) !void {
            var m = m0;
            m.loc = e.loc;
            try e.sink.inst(m);
        }
        /// d <- d op s
        fn op2(e: *Self, op: as.Op, size: as.Size, s: Ea, d: Ea) !void {
            try e.out(.{ .op = op, .size = size, .s = s, .d = d });
        }
        fn reg(e: *Self, v: V) Error!u8 {
            if (v == none) return error.Unsupported;
            const g = e.r.reg[v];
            if (g == ra.no_reg) return error.Unsupported;
            return g;
        }
        fn slotMem(e: *Self, slot: u32, off: i64) emit.Mem {
            return .{ .base = e.variables(), .disp = @intCast(e.where(slot) + off) };
        }
        fn variables(e: *const Self) u8 {
            return if (e.conf.dynamic) fp else sp;
        }
        /// The slot's place from `variables`.
        fn where(e: *Self, slot: u32) i64 {
            const off: i64 = e.f.slots[slot].off;
            return if (e.conf.dynamic) off + e.savedPlaces()[1] - e.size else off;
        }
        fn mem(m: emit.Mem) Ea {
            return .{ .mem = .{ .base = m.base, .disp = m.disp } };
        }
        fn copy(e: *Self, ty: Ty, d: u8, s: u8) !void {
            if (d == s) return;
            if (d >= vec and s >= vec) return e.op2(.fmove, .x, reg_(s), reg_(d));
            if (d < vec and s < vec) return e.op2(.move, .l, reg_(s), reg_(d));
            if (ty != .f32 and ty != .i32) return error.Unsupported;
            if (d >= vec) {
                if (isData(s)) return e.op2(.fmove, .s, reg_(s), reg_(d));
                try e.op2(.move, .l, reg_(s), reg_(d1));
                return e.op2(.fmove, .s, reg_(d1), reg_(d));
            }
            if (isData(d)) return e.op2(.fmove, .s, reg_(s), reg_(d));
            try e.op2(.fmove, .s, reg_(s), reg_(d1));
            try e.op2(.move, .l, reg_(d1), reg_(d));
        }
        /// d <- a + x
        fn addImm(e: *Self, d: u8, a: u8, x: i64) !void {
            const y = ir.signExtend(x, 32);
            if (y == 0) return e.copy(.i32, d, a);
            const small = y >= -8 and y <= 8;
            if (!isData(d) and !isData(a) and (d != a or !small)) {
                return e.op2(.lea, .l, .{ .mem = .{ .base = a, .disp = @intCast(y) } }, reg_(d));
            }
            try e.copy(.i32, d, a);
            if (small) return e.op2(if (y < 0) .sub else .add, .l, .{ .imm = if (y < 0) -y else y }, reg_(d));
            if (isData(d) and as.fits8(y)) {
                try e.op2(.move, .l, .{ .imm = y }, reg_(d1));
                return e.op2(.add, .l, reg_(d1), reg_(d));
            }
            if (!isData(d)) return e.op2(.lea, .l, .{ .mem = .{ .base = d, .disp = @intCast(y) } }, reg_(d));
            try e.op2(.add, .l, .{ .imm = y }, reg_(d));
        }
        /// [a + (b << scale) + imm]. Two data registers need a1.
        fn address(e: *Self, a: V, b: V, scale: u8, imm: i64) !as.Mem {
            const d = &e.f.insts[a];
            var m: as.Mem = .{ .disp = @truncate(imm) };
            if (d.op == .slot) {
                m.base = e.variables();
                m.disp = @truncate(e.where(d.aux) + d.imm + imm);
            } else if (isConst(e.f, a)) {
                m.disp = @truncate(imm +% d.imm);
            } else if (isFixed(e.f, a)) {
                m.sym = d.aux;
                m.disp = @truncate(imm +% d.imm);
            } else m.base = try e.reg(a);
            if (b != none) {
                m.index = try e.reg(b);
                m.scale = scale;
                if (m.base < as.a0 and (m.index < as.a0 or m.scale != 0)) {
                    try e.op2(.move, .l, reg_(m.base), reg_(a1));
                    m.base = a1;
                }
            }
            return m;
        }
        fn uses(x: Ea, g: u8) bool {
            return switch (x) {
                .reg => |r| r == g,
                .mem => |m| m.base == g or m.index == g,
                else => false,
            };
        }
        /// Operand b of an operation on `size` bytes.
        fn right(e: *Self, i: *const ir.Inst) !Ea {
            if (i.flags.mem) return .{ .mem = try e.address(i.b, i.c, i.scale, i.imm) };
            if (i.b == none) return .{ .imm = i.imm };
            return reg_(try e.reg(i.b));
        }
        /// `x` as an operand that is no address register: in d1 unless `acc` is that, else on the
        /// stack, from where the instruction takes it.
        fn data(e: *Self, x: Ea, acc: u8) !Ea {
            if (x != .reg or isData(x.reg)) return x;
            if (acc != d1) {
                try e.op2(.move, .l, x, reg_(d1));
                return reg_(d1);
            }
            try e.op2(.move, .l, x, push);
            return pop;
        }
        /// d <- a op b, for the machine's d <- d op b between data registers.
        fn binary(e: *Self, op: as.Op, i: *const ir.Inst, d: u8) !void {
            var a = try e.reg(i.a);
            var b = try e.right(i);
            const commutes = i.op.commutes();
            if (commutes and b == .reg and b.reg == d and a != d) {
                b = reg_(a);
                a = d;
            }
            const acc = if (isData(d) and (a == d or !uses(b, d))) d else d1;
            const size: as.Size = if (b == .mem) try sizeOf(i.ty) else .l;
            if (op != .add and op != .sub) b = try e.data(b, acc);
            if (b == .imm) {
                b.imm = ir.signExtend(b.imm, i.ty.bits());
                // The shortest way to a small number.
                if (acc != d1 and as.fits8(b.imm) and !(b.imm >= 1 and b.imm <= 8 and (op == .add or op == .sub))) {
                    try e.op2(.move, .l, b, reg_(d1));
                    b = reg_(d1);
                }
            }
            try e.copy(.i32, acc, a);
            try e.op2(op, size, b, reg_(acc));
            try e.copy(.i32, d, acc);
        }
        /// The same for `eor`, whose source is a register.
        fn exclusiveOr(e: *Self, i: *const ir.Inst, d: u8) !void {
            if (i.b == none) return e.binary(.eor, i, d);
            const a = try e.reg(i.a);
            const b = try e.reg(i.b);
            if (isData(d)) {
                const x = if (b == d) b else a;
                var y = if (b == d) a else b;
                if (!isData(y)) {
                    try e.op2(.move, .l, reg_(y), reg_(d1));
                    y = d1;
                }
                try e.copy(.i32, d, x);
                return e.op2(.eor, .l, reg_(y), reg_(d));
            }
            const x = if (isData(b)) a else b;
            const y = if (isData(b)) b else a;
            try e.op2(.move, .l, reg_(x), reg_(d1));
            if (isData(y)) {
                try e.op2(.eor, .l, reg_(y), reg_(d1));
                return e.op2(.move, .l, reg_(d1), reg_(d));
            }
            try e.op2(.move, .l, reg_(y), push);
            try e.op2(.eor, .l, reg_(d1), top);
            try e.op2(.move, .l, pop, reg_(d));
        }
        /// adc and sbb with X as it is: copies do not change it.
        fn extended(e: *Self, op: as.Op, i: *const ir.Inst, d: u8) !void {
            const a = try e.reg(i.a);
            const b: Ea = if (i.b == none) .{ .imm = i.imm } else reg_(try e.reg(i.b));
            const acc = if (isData(d) and (a == d or !uses(b, d))) d else d1;
            try e.withX(op, a, b, acc);
            try e.copy(.i32, d, acc);
        }
        /// acc <- a op b with X. b is not `acc` unless a is too.
        fn withX(e: *Self, op: as.Op, a: u8, b: Ea, acc: u8) !void {
            if (b == .reg and isData(b.reg)) {
                try e.copy(.i32, acc, a);
                return e.op2(op, .l, b, reg_(acc));
            }
            if (acc != d1) {
                try e.op2(.move, .l, b, reg_(d1));
                try e.copy(.i32, acc, a);
                return e.op2(op, .l, reg_(d1), reg_(acc));
            }
            // One more data register for a moment.
            try e.copy(.i32, d1, a);
            const t: u8 = 0;
            try e.op2(.exg, .l, reg_(t), reg_(a1));
            try e.op2(.move, .l, b, reg_(t));
            try e.op2(op, .l, reg_(t), reg_(d1));
            try e.op2(.exg, .l, reg_(t), reg_(a1));
        }

        fn shiftOp(op: ir.Op) as.Op {
            return switch (op) {
                .shl => .lsl,
                .shr => .lsr,
                .sar => .asr,
                else => .ror,
            };
        }
        /// d <- d by n bits, with nothing but immediate counts.
        fn steps(e: *Self, op: ir.Op, d: u8, count: i64) !void {
            var n = count;
            if (n >= 16) {
                if (op == .shr) try e.out(.{ .op = .clr, .size = .w, .d = reg_(d) });
                try e.out(.{ .op = .swap, .d = reg_(d) });
                if (op == .shl) try e.out(.{ .op = .clr, .size = .w, .d = reg_(d) });
                if (op == .sar) try e.out(.{ .op = .extl, .d = reg_(d) });
                n -= 16;
            }
            while (n > 0) {
                const k = @min(n, 8);
                try e.op2(shiftOp(op), .l, .{ .imm = k }, reg_(d));
                n -= k;
            }
        }
        fn shift(e: *Self, i: *const ir.Inst, d: u8) !void {
            const a = try e.reg(i.a);
            if (i.b == none) {
                const n = i.imm & 31;
                if (n == 0) return e.copy(.i32, d, a);
                const acc = if (isData(d)) d else d1;
                try e.copy(.i32, acc, a);
                if (acc != d1 and n > 8 and n != 16) {
                    if (i.op == .extr and n >= 24) {
                        try e.op2(.rol, .l, .{ .imm = 32 - n }, reg_(d));
                        return;
                    }
                    try e.op2(.move, .l, .{ .imm = n }, reg_(d1));
                    try e.op2(shiftOp(i.op), .l, reg_(d1), reg_(acc));
                } else try e.steps(i.op, acc, n);
                return e.copy(.i32, d, acc);
            }
            const b = try e.reg(i.b);
            const acc = if (isData(d) and (a == d or b != d)) d else d1;
            if (isData(b) and (b != acc or a == b)) {
                try e.copy(.i32, acc, a);
                try e.op2(shiftOp(i.op), .l, reg_(b), reg_(acc));
            } else if (acc != d1) {
                try e.op2(.move, .l, reg_(b), reg_(d1));
                try e.copy(.i32, acc, a);
                try e.op2(shiftOp(i.op), .l, reg_(d1), reg_(acc));
            } else {
                try e.copy(.i32, d1, a);
                try e.op2(.exg, .l, reg_(0), reg_(a1));
                try e.op2(.move, .l, reg_(b), reg_(0));
                try e.op2(shiftOp(i.op), .l, reg_(0), reg_(d1));
                try e.op2(.exg, .l, reg_(0), reg_(a1));
            }
            try e.copy(.i32, d, acc);
        }
        /// A data register that is none of these.
        fn other(list: []const Ea) u8 {
            next: for ([_]u8{ 0, 2, 3, 4 }) |g| {
                for (list) |x| if (uses(x, g)) continue :next;
                return g;
            }
            unreachable; // no more than three
        }
        /// The upper half of a product.
        fn high(e: *Self, i: *const ir.Inst, d: u8) !void {
            const a = try e.reg(i.a);
            var b = try e.right(i);
            // d1 takes the lower half.
            b = try e.data(b, d1);
            const h = if (isData(d)) d else other(&.{b});
            if (h != d) try e.op2(.exg, .l, reg_(h), reg_(a1));
            // `a` may be the register that has just been put aside.
            try e.op2(.move, .l, reg_(if (h != d and a == h) a1 else a), reg_(d1));
            try e.out(.{ .op = if (i.op == .mulhu) .mulu else .muls, .s = b, .d = reg_(d1), .r = h });
            if (h == d) return;
            try e.op2(.move, .l, reg_(h), reg_(d));
            try e.op2(.exg, .l, reg_(h), reg_(a1));
        }
        fn divide(e: *Self, i: *const ir.Inst, d: u8) !void {
            const a = try e.reg(i.a);
            const signed = i.op == .sdiv or i.op == .srem;
            const op: as.Op = if (signed) .divs else .divu;
            var b = try e.right(i);
            if (i.op == .udiv or i.op == .sdiv) {
                const acc = if (isData(d) and (a == d or !uses(b, d))) d else d1;
                b = try e.data(b, acc);
                try e.copy(.i32, acc, a);
                try e.op2(op, .l, b, reg_(acc));
                return e.copy(.i32, d, acc);
            }
            // d1 takes the quotient.
            b = try e.data(b, d1);
            const h = if (isData(d)) d else other(&.{b});
            if (h != d) try e.op2(.exg, .l, reg_(h), reg_(a1));
            try e.op2(.move, .l, reg_(if (h != d and a == h) a1 else a), reg_(d1));
            try e.out(.{ .op = op, .s = b, .d = reg_(d1), .r = h });
            if (h == d) return;
            try e.op2(.move, .l, reg_(h), reg_(d));
            try e.op2(.exg, .l, reg_(h), reg_(a1));
        }

        /// The address of a symbol in `d`.
        fn symbol(e: *Self, i: *const ir.Inst, d: u8) !void {
            const how = e.conf.reach(i.aux);
            const m: as.Mem = .{ .sym = i.aux, .how = how };
            switch (how) {
                .absolute, .thread => try e.op2(.move, .l, .{ .name = .{ .how = how, .sym = i.aux, .off = i.imm } }, reg_(d)),
                .relative => {
                    var x = m;
                    x.disp = @truncate(i.imm);
                    const t = if (isData(d)) a1 else d;
                    try e.op2(.lea, .l, .{ .mem = x }, reg_(t));
                    try e.copy(.i32, d, t);
                },
                .got => {
                    try e.op2(.move, .l, .{ .mem = m }, reg_(d));
                    try e.addImm(d, d, i.imm);
                },
                .thread_table, .thread_pair => {
                    try e.op2(.lea, .l, .{ .mem = .{ .how = .table } }, reg_(a1));
                    var x = m;
                    x.base = a1;
                    if (how == .thread_table) {
                        try e.op2(.move, .l, .{ .mem = x }, reg_(d));
                        return e.addImm(d, d, i.imm);
                    }
                    if (i.imm != 0) return error.Unsupported;
                    const t = if (isData(d)) a1 else d;
                    try e.op2(.lea, .l, .{ .mem = x }, reg_(t));
                    try e.copy(.i32, d, t);
                },
                else => return error.Unsupported,
            }
        }

        // Parallel copies.
        fn move(e: *Self, d: Place, v: V, ty: Ty) Error!void {
            return e.moveAs(d, v, emit.spillTy(ty));
        }
        /// `ty` as it is: an argument on the stack has only its own bytes where a struct goes there
        /// in parts.
        fn moveAs(e: *Self, d: Place, v: V, ty: Ty) Error!void {
            const i = &e.f.insts[v];
            var s: Place = undefined;
            if (i.op == .slot) {
                s = .{ .addr = e.slotMem(i.aux, i.imm) };
            } else if (i.op == .iconst and i.ty.isInt()) {
                s = .{ .imm = i.imm };
            } else if (e.r.reg[v] != ra.no_reg) {
                s = .{ .reg = e.r.reg[v] };
            } else if (e.r.slot[v] != none) {
                s = .{ .mem = e.slotMem(e.r.slot[v], 0) };
            } else return error.Unsupported;
            try e.push_(d, s, ty);
        }
        fn push_(e: *Self, d: Place, s: Place, ty: Ty) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = ty };
            e.nm += 1;
        }
        pub fn one(e: *Self, m: emit.Move) !void {
            const size = try sizeOf(m.ty);
            if (m.ty == .i8 or m.ty == .i16) if (m.d == .mem) {
                const d = m.d.mem;
                switch (m.s) {
                    .reg => |s| {
                        // No byte of an address register can be stored.
                        const low_ = m.ty == .i8 and !isData(s);
                        if (low_) try e.op2(.exg, .l, reg_(0), reg_(s));
                        try e.op2(.move, size, reg_(if (low_) 0 else s), mem(d));
                        if (low_) try e.op2(.exg, .l, reg_(0), reg_(s));
                    },
                    .imm => |x| try e.op2(.move, size, .{ .imm = ir.signExtend(x, m.ty.bits()) }, mem(d)),
                    // A value in memory has a word, and it is at the end of it.
                    .mem => |x| try e.op2(.move, size, .{ .mem = .{ .base = x.base, .disp = x.disp + 4 - @as(i32, @intCast(m.ty.size())) } }, mem(d)),
                    else => return error.Unsupported,
                }
                return;
            };
            switch (m.d) {
                .reg => |d| switch (m.s) {
                    .reg => |s| try e.copy(m.ty, d, s),
                    .imm => |x| {
                        if (d >= vec) return error.Unsupported;
                        try e.op2(.move, .l, .{ .imm = x }, reg_(d));
                    },
                    .mem => |x| if (d >= vec) try e.op2(.fmove, size, mem(x), reg_(d)) else try e.op2(.move, .l, mem(x), reg_(d)),
                    .addr => |x| {
                        // Not by `addImm`: d1 may hold something now.
                        if (!isData(d)) return e.op2(.lea, .l, mem(x), reg_(d));
                        try e.op2(.move, .l, reg_(x.base), reg_(d));
                        if (x.disp != 0) try e.op2(.add, .l, .{ .imm = x.disp }, reg_(d));
                    },
                },
                .mem => |d| switch (m.s) {
                    .reg => |s| if (s >= vec) try e.op2(.fmove, size, reg_(s), mem(d)) else try e.op2(.move, .l, reg_(s), mem(d)),
                    .imm => |x| if (ir.signExtend(x, 32) == 0) try e.out(.{ .op = .clr, .d = mem(d) }) else try e.op2(.move, .l, .{ .imm = x }, mem(d)),
                    .mem => |x| {
                        try e.op2(.move, .l, mem(x), mem(d));
                        if (m.ty.size() == 4) return;
                        var from = x;
                        var to = d;
                        from.disp += 4;
                        to.disp += 4;
                        try e.op2(.move, .l, mem(from), mem(to));
                    },
                    .addr => |x| {
                        try e.op2(.move, .l, reg_(x.base), mem(d));
                        if (x.disp != 0) try e.op2(.add, .l, .{ .imm = x.disp }, mem(d));
                    },
                },
                else => return error.Unsupported,
            }
        }
        fn flush(e: *Self) !void {
            return emit.parallel(e, vec);
        }
        pub fn temp(_: *Self, sse: bool) u8 {
            return if (sse) f1 else d1;
        }
        pub fn exchange(e: *Self, x: u8, y: u8) !bool {
            if (x >= vec or y >= vec) return false;
            try e.op2(.exg, .l, reg_(x), reg_(y));
            return true;
        }
        fn place(e: *Self, v: V) ?Place {
            if (e.r.reg[v] != ra.no_reg) return .{ .reg = e.r.reg[v] };
            if (e.r.slot[v] != none) return .{ .mem = e.slotMem(e.r.slot[v], 0) };
            return null;
        }
        /// The copies that phis of `t` want on the edge from `b`.
        pub fn edge(e: *Self, b: B, t: B) Error!void {
            const f = e.f;
            var k: usize = 0;
            for (f.preds(t), 0..) |q, j| if (q == b) {
                k = j;
            };
            var v = f.blocks[t].first;
            while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                try e.move(p, f.inputs(v)[k], f.insts[v].ty);
            }
        }

        // The frame: the return address, the caller's a6, which a6 points to, the saved general
        // registers, those for floats with 12 bytes each, then slots and arguments of calls.

        /// For whoever finds the way back up the stack: `Code.unwind`.
        fn frame(e: *Self, op: Unwind.Op) !void {
            if (!e.conf.naked) try e.sink.frame(op);
        }
        fn savedPlaces(e: *Self) [2]i32 {
            const n = 4 * @as(i32, @popCount(e.saved_gp));
            return .{ -n, -n - 12 * @as(i32, @popCount(e.saved_sse)) };
        }
        fn enter(e: *Self) !void {
            if (!e.record) return;
            const at = e.savedPlaces();
            const whole: i64 = if (e.conf.probe) e.size & ~@as(i64, 4095) else 0;
            try e.out(.{ .op = .link, .d = reg_(fp), .imm = @as(i64, at[1]) - (if (whole != 0) 0 else e.size) });
            if (whole != 0) {
                try e.op2(.move, .l, reg_(sp), reg_(d1));
                try e.op2(.sub, .l, .{ .imm = whole }, reg_(d1));
                try e.addImm(sp, sp, -4096);
                try e.out(.{ .op = .tst, .size = .b, .d = top });
                try e.op2(.cmp, .l, reg_(sp), reg_(d1));
                try e.out(.{ .op = .bcc, .size = .b, .cc = as.cond(.ne), .imm = -3 });
                if (whole != e.size) try e.addImm(sp, sp, -(e.size - whole));
            }
            try e.frame(.{ .cfa = .{ .reg = fp, .off = 8 } });
            try e.frame(.{ .saved = .{ .reg = fp, .off = -8 } });
            if (e.saved_gp != 0) try e.out(.{ .op = .movem_out, .d = .{ .mem = .{ .base = fp, .disp = at[0] } }, .imm = e.saved_gp });
            if (e.saved_sse != 0) try e.out(.{ .op = .fmovem_out, .size = .x, .d = .{ .mem = .{ .base = fp, .disp = at[1] } }, .imm = e.saved_sse });
            try e.savedAt(true);
            if (e.realign != 0) {
                try e.op2(.move, .l, reg_(sp), reg_(d1));
                try e.op2(.@"and", .l, .{ .imm = -@as(i64, e.realign) }, reg_(d1));
                try e.op2(.move, .l, reg_(d1), reg_(sp));
            }
        }
        fn savedAt(e: *Self, save: bool) !void {
            const at = e.savedPlaces();
            var off: i64 = @as(i64, at[0]) - 8;
            for (0..16) |g| if ((e.saved_gp >> @intCast(g)) & 1 != 0) {
                try e.frame(if (save) .{ .saved = .{ .reg = @intCast(g), .off = off } } else .{ .restored = @intCast(g) });
                off += 4;
            };
            off = @as(i64, at[1]) - 8;
            for (0..8) |g| if ((e.saved_sse >> @intCast(g)) & 1 != 0) {
                try e.frame(if (save) .{ .saved = .{ .reg = @intCast(vec + g), .off = off } } else .{ .restored = @intCast(vec + g) });
                off += 12;
            };
        }
        /// `last`: what leaves the function.
        fn leave(e: *Self, last: M) !void {
            if (!e.record) return e.out(last);
            const at = e.savedPlaces();
            if (e.saved_gp != 0) try e.out(.{ .op = .movem_in, .s = .{ .mem = .{ .base = fp, .disp = at[0] } }, .imm = e.saved_gp });
            if (e.saved_sse != 0) try e.out(.{ .op = .fmovem_in, .size = .x, .s = .{ .mem = .{ .base = fp, .disp = at[1] } }, .imm = e.saved_sse });
            try e.frame(.remember);
            try e.out(.{ .op = .unlk, .d = reg_(fp) });
            try e.savedAt(false);
            try e.frame(.{ .restored = fp });
            try e.frame(.{ .cfa = .{ .reg = sp, .off = 4 } });
            try e.out(last);
            try e.frame(.recall);
        }

        // Comparisons.

        /// Compares as `i` says; what then holds in the flags. Not for floats.
        fn compare(e: *Self, i: *const ir.Inst) !u8 {
            const a = try e.reg(i.a);
            if (i.from == .i64) {
                try e.withX(.subx, a, if (i.b == none) .{ .imm = i.imm } else reg_(try e.reg(i.b)), d1);
                return as.cond(i.cc);
            }
            const size = try sizeOf(i.from);
            if (size != .l and !isData(a) and (i.scale == 0 or i.flags.mem)) return error.Unsupported;
            if (i.flags.mem) {
                try e.op2(.cmp, size, try e.right(i), reg_(a));
                return as.cond(i.cc);
            }
            if (i.scale != 0) {
                // Bits that are asked for.
                const one_bit = @popCount(@as(u64, @bitCast(i.imm))) == 1;
                if (one_bit or as.fits8(i.imm)) {
                    var x = a;
                    if (one_bit) {
                        if (!isData(a)) {
                            try e.op2(.move, .l, reg_(a), reg_(d1));
                            x = d1;
                        }
                        try e.op2(.btst, .l, .{ .imm = @ctz(i.imm) }, reg_(x));
                        return as.cond(i.cc);
                    }
                    if (isData(a)) {
                        try e.op2(.move, .l, .{ .imm = i.imm }, reg_(d1));
                        try e.op2(.@"and", .l, reg_(a), reg_(d1));
                        return as.cond(i.cc);
                    }
                }
                try e.op2(.move, .l, reg_(a), reg_(d1));
                try e.op2(.@"and", .l, .{ .imm = i.imm }, reg_(d1));
                return as.cond(i.cc);
            }
            // `b` of a choice is a value to choose, not one to compare with.
            if (i.b != none and i.op != .selcc) {
                const b = try e.reg(i.b);
                if (size == .b and !isData(b)) return error.Unsupported;
                try e.op2(.cmp, size, reg_(b), reg_(a));
                return as.cond(i.cc);
            }
            const x = ir.signExtend(i.imm, i.from.bits());
            if (x == 0) {
                // The carry is 0 then, as after a comparison with 0.
                try e.out(.{ .op = .tst, .size = size, .d = reg_(a) });
            } else if (size == .l and as.fits8(x)) {
                try e.op2(.move, .l, .{ .imm = x }, reg_(d1));
                try e.op2(.cmp, .l, reg_(d1), reg_(a));
            } else try e.op2(.cmp, size, .{ .imm = x }, reg_(a));
            return as.cond(i.cc);
        }
        fn floats(e: *Self, i: *const ir.Inst) !u8 {
            try e.op2(.fcmp, .x, reg_(try e.reg(i.b)), reg_(try e.reg(i.a)));
            return as.predicate(i.cc);
        }
        fn branch(e: *Self, t: *const ir.Inst, not: bool, to: B) !void {
            if (t.from.isSse()) {
                const p = try e.floats(t);
                return e.out(.{ .op = .fbcc, .size = .w, .cc = if (not) p ^ 15 else p, .aux = to });
            }
            const c = try e.compare(t);
            try e.out(.{ .op = .bcc, .size = .b, .cc = if (not) c ^ 1 else c, .aux = to });
        }
        /// The instruction behind the next one, if `c` holds.
        fn skip(e: *Self, c: u8) !void {
            try e.out(.{ .op = .bcc, .size = .b, .cc = c, .imm = 2 });
        }
        /// d <- operand b if the comparison holds, else operand c.
        fn choose(e: *Self, v: V) !void {
            const i = &e.f.insts[v];
            const d = e.r.reg[v];
            const b = try e.choice(i.b);
            const c = try e.choice(i.c);
            if (c == .reg and c.reg == d) {
                if (b == .reg and b.reg == d) return;
                const k = try e.compare(i);
                try e.skip(k ^ 1);
                return e.put(d, b, i.ty);
            }
            // Before the comparison, whose flags a copy would change.
            if (!(b == .reg and b.reg == d)) try e.put(d, b, i.ty);
            const k = try e.compare(i);
            try e.skip(k);
            try e.put(d, c, i.ty);
        }
        fn choice(e: *Self, x: V) !Ea {
            if (isConst(e.f, x)) return .{ .imm = ir.signExtend(e.f.insts[x].imm, 32) };
            return reg_(try e.reg(x));
        }
        fn put(e: *Self, d: u8, x: Ea, ty: Ty) !void {
            if (x == .reg) {
                // One instruction, always.
                if (d >= vec) return e.op2(.fmove, .x, x, reg_(d));
                return e.op2(.move, .l, x, reg_(d));
            }
            if (ty.isSse()) return error.Unsupported;
            try e.op2(.move, .l, x, reg_(d));
        }

        // Floats.

        /// The value in `d` as a number of its type: through memory.
        fn rounded(e: *Self, ty: Ty, d: u8) !void {
            const size = try sizeOf(ty);
            try e.op2(.fmove, size, reg_(d), push);
            try e.op2(.fmove, size, pop, reg_(d));
        }
        /// How to round from now on: 0 to 80 bits and to the nearest, 0x80 to 64, 0x10 to 0.
        fn mode(e: *Self, x: i64) !void {
            try e.out(.{ .op = .fpcr_in, .s = .{ .imm = x } });
        }
        fn arithmetic(e: *Self, i: *const ir.Inst, d: u8) !void {
            const dbl = i.ty == .f64;
            const own = e.conf.round;
            const op: as.Op = switch (i.op) {
                .fadd => if (!own) .fadd else if (dbl) .fdadd else .fsadd,
                .fsub => if (!own) .fsub else if (dbl) .fdsub else .fssub,
                .fmul => if (!own) .fmul else if (dbl) .fdmul else .fsmul,
                .fdiv => if (!own) .fdiv else if (dbl) .fddiv else .fsdiv,
                else => if (!own) .fsqrt else if (dbl) .fdsqrt else .fssqrt,
            };
            if (!own and dbl) try e.mode(0x80);
            var acc = d;
            if (i.op == .fsqrt) {
                try e.op2(op, .x, reg_(try e.reg(i.a)), reg_(d));
            } else {
                var a = try e.reg(i.a);
                var b = try e.right(i);
                if (b == .imm) return error.Unsupported;
                if (b == .reg and b.reg == d and a != d) {
                    if (i.op.commutes()) {
                        b = reg_(a);
                        a = d;
                    } else acc = f1;
                }
                try e.copy(i.ty, acc, a);
                try e.op2(op, if (b == .mem) try sizeOf(i.ty) else .x, b, reg_(acc));
            }
            if (!own) try e.rounded(i.ty, acc);
            if (!own and dbl) try e.mode(0);
            try e.copy(i.ty, d, acc);
        }

        /// swap, fetchadd and cas.
        fn exclusive(e: *Self, v: V) !void {
            const i = &e.f.insts[v];
            const d = e.r.reg[v];
            const size = try sizeOf(i.ty);
            const m: Ea = .{ .mem = try e.address(i.a, none, 0, 0) };
            const c = reg_(try e.reg(i.c));
            const b = if (i.op == .cas) reg_(try e.reg(i.b)) else c;
            const mine = d != ra.no_reg and isData(d);
            const t = if (mine) d else other(&.{ m, c, b });
            if (!mine) try e.op2(.exg, .l, reg_(t), reg_(a1));
            // What is written: a data register too.
            var new: u8 = b.reg;
            if (i.op == .fetchadd) new = d1;
            if (!isData(new)) {
                try e.op2(.move, .l, b, reg_(d1));
                new = d1;
            }
            const step: M = .{ .op = .cas, .size = size, .s = reg_(t), .r = new, .d = m };
            if (i.op == .cas) {
                try e.op2(.move, .l, c, reg_(t));
                try e.out(step);
            } else {
                try e.op2(.move, size, m, reg_(t));
                if (i.op == .fetchadd) {
                    try e.op2(.move, .l, reg_(t), reg_(d1));
                    try e.op2(.add, .l, c, reg_(d1));
                }
                try e.out(step);
                // `cas` has read what is there now.
                try e.out(.{ .op = .bcc, .size = .b, .cc = as.ne, .imm = if (i.op == .fetchadd) -3 else -1 });
            }
            if (mine) return;
            if (d != ra.no_reg) try e.op2(.move, .l, reg_(t), reg_(d));
            try e.op2(.exg, .l, reg_(t), reg_(a1));
        }

        fn load(e: *Self, i: *const ir.Inst, d: u8) !void {
            const m: Ea = .{ .mem = try e.address(i.a, i.b, i.scale, i.imm) };
            if (i.ty.isSse()) return e.op2(.fmove, try sizeOf(i.ty), m, reg_(d));
            const from = if (i.from == .void) i.ty else i.from;
            const size = try sizeOf(from);
            if (from == .i32) return e.op2(.move, .l, m, reg_(d));
            const signed = i.flags.nsw;
            if (from == .i16 and !isData(d) and i.from != .void and signed) return e.op2(.move, .w, m, reg_(d));
            const plain = i.from == .void or i.ty == from;
            const acc = if (isData(d) and (plain or signed or !uses(m, d))) d else d1;
            if (!plain and !signed) try e.op2(.move, .l, .{ .imm = 0 }, reg_(acc));
            try e.op2(.move, size, m, reg_(acc));
            if (!plain and signed) try e.out(.{ .op = if (from == .i8) .extbl else .extl, .d = reg_(acc) });
            try e.copy(.i32, d, acc);
        }
        fn store(e: *Self, i: *const ir.Inst) !void {
            const m: Ea = .{ .mem = try e.address(i.a, i.b, i.scale, i.imm) };
            const size = try sizeOf(i.ty);
            if (isConst(e.f, i.c)) {
                const x = ir.signExtend(e.f.insts[i.c].imm, i.ty.bits());
                if (x == 0) return e.out(.{ .op = .clr, .size = size, .d = m });
                return e.op2(.move, size, .{ .imm = x }, m);
            }
            const c = try e.reg(i.c);
            if (c >= vec) return e.op2(.fmove, size, reg_(c), m);
            if (size == .b and !isData(c)) return error.Unsupported;
            try e.op2(.move, size, reg_(c), m);
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot, .br, .brcc, .invoke, .unreach, .fence => {},
                .iconst => {
                    if (d == ra.no_reg) return;
                    if (i.ty.isSse()) return e.op2(.fmove, try sizeOf(i.ty), .{ .imm = i.imm }, reg_(d));
                    try e.op2(.move, .l, .{ .imm = ir.signExtend(i.imm, i.ty.bits()) }, reg_(d));
                },
                .sym => if (d != ra.no_reg) try e.symbol(i, d),
                .add => {
                    if (i.flags.mark) return e.binary(.add, i, d);
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(d, a, i.imm);
                    if (isData(d)) return e.binary(.add, i, d);
                    var b = try e.right(i);
                    var x = a;
                    if (b == .reg and b.reg == d and x != d) {
                        b = reg_(x);
                        x = d;
                    }
                    // An address register takes any operand of 32 bits.
                    if (x != d and uses(b, d)) return e.binary(.add, i, d);
                    try e.copy(.i32, d, x);
                    try e.op2(.add, .l, b, reg_(d));
                },
                .sub => {
                    if (i.flags.mark) return e.binary(.sub, i, d);
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(d, a, -%i.imm);
                    if (isData(d)) return e.binary(.sub, i, d);
                    const b = try e.right(i);
                    if (a != d and uses(b, d)) return e.binary(.sub, i, d);
                    try e.copy(.i32, d, a);
                    try e.op2(.sub, .l, b, reg_(d));
                },
                .@"and" => try e.binary(.@"and", i, d),
                .@"or" => try e.binary(.@"or", i, d),
                .xor => try e.exclusiveOr(i, d),
                .mul => try e.binary(.muls, i, d),
                .adc => try e.extended(.addx, i, d),
                .sbb => try e.extended(.subx, i, d),
                .addf, .subf => {
                    const a = try e.reg(i.a);
                    const size = try sizeOf(i.from);
                    try e.op2(.move, .l, reg_(a), reg_(d1));
                    const b: Ea = if (i.b == none) .{ .imm = ir.signExtend(i.imm, i.from.bits()) } else reg_(try e.reg(i.b));
                    try e.op2(if (i.op == .addf) .add else .sub, size, b, reg_(d1));
                },
                .neg, .not => {
                    const acc = if (isData(d)) d else d1;
                    try e.copy(.i32, acc, try e.reg(i.a));
                    try e.out(.{ .op = if (i.op == .neg) .neg else .not, .d = reg_(acc) });
                    try e.copy(.i32, d, acc);
                },
                .shl, .shr, .sar, .extr => try e.shift(i, d),
                .mulhu, .mulhs => {
                    if (i.ty != .i32) return error.Unsupported;
                    try e.high(i, d);
                },
                .udiv, .sdiv, .urem, .srem => {
                    if (i.ty != .i32) return error.Unsupported;
                    try e.divide(i, d);
                },
                .bswap => {
                    const acc = if (isData(d)) d else d1;
                    try e.copy(.i32, acc, try e.reg(i.a));
                    try e.op2(.ror, .w, .{ .imm = 8 }, reg_(acc));
                    try e.out(.{ .op = .swap, .d = reg_(acc) });
                    try e.op2(.ror, .w, .{ .imm = 8 }, reg_(acc));
                    try e.copy(.i32, d, acc);
                },
                .clz => {
                    const a = try e.data(reg_(try e.reg(i.a)), ra.no_reg);
                    const acc = if (isData(d)) d else d1;
                    // 32 where there is no bit.
                    try e.out(.{ .op = .bfffo, .s = a, .d = reg_(acc), .imm = 32 });
                    try e.copy(.i32, d, acc);
                },
                .fadd, .fsub, .fmul, .fdiv, .fsqrt => try e.arithmetic(i, d),
                .fmin, .fmax => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    // The second operand when either is not a number, as the IR says.
                    const p = try as.predicate(if (i.op == .fmin) .ult else .ugt);
                    if (b == d and a != d) {
                        try e.op2(.fcmp, .x, reg_(b), reg_(a));
                        try e.out(.{ .op = .fbcc, .size = .w, .cc = p ^ 15, .imm = 2 });
                        return e.op2(.fmove, .x, reg_(a), reg_(d));
                    }
                    try e.copy(i.ty, d, a);
                    try e.op2(.fcmp, .x, reg_(b), reg_(d));
                    try e.out(.{ .op = .fbcc, .size = .w, .cc = p, .imm = 2 });
                    try e.op2(.fmove, .x, reg_(b), reg_(d));
                },
                .fneg, .fabs => {
                    // Not by `fneg` and `fabs`: those are arithmetic, this is one bit.
                    const size = try sizeOf(i.ty);
                    try e.op2(.fmove, size, reg_(try e.reg(i.a)), push);
                    try e.op2(if (i.op == .fneg) .bchg else .bclr, .b, .{ .imm = 7 }, top);
                    try e.op2(.fmove, size, pop, reg_(d));
                },
                .setcc => {
                    if (!isData(d)) return error.Unsupported;
                    if (i.from.isSse()) {
                        const p = try e.floats(i);
                        try e.out(.{ .op = .fscc, .size = .b, .cc = p, .d = reg_(d) });
                    } else {
                        const k = try e.compare(i);
                        try e.out(.{ .op = .scc, .size = .b, .cc = k, .d = reg_(d) });
                    }
                    try e.out(.{ .op = .neg, .size = .b, .d = reg_(d) });
                },
                .selcc => try e.choose(v),
                .copy, .trunc => try e.copy(emit.spillTy(i.ty), d, try e.reg(i.a)),
                .zext => {
                    const a = try e.reg(i.a);
                    if (i.from == .i32) return e.copy(.i32, d, a);
                    if (!isData(a)) return error.Unsupported;
                    const size = try sizeOf(i.from);
                    if (d == a) return e.op2(.@"and", .l, .{ .imm = if (size == .b) 0xff else 0xffff }, reg_(d));
                    const acc = if (isData(d)) d else d1;
                    try e.op2(.move, .l, .{ .imm = 0 }, reg_(acc));
                    try e.op2(.move, size, reg_(a), reg_(acc));
                    try e.copy(.i32, d, acc);
                },
                .sext => {
                    const a = try e.reg(i.a);
                    if (i.from == .i32) return e.copy(.i32, d, a);
                    if (i.from == .i16 and !isData(d)) return e.op2(.move, .w, reg_(a), reg_(d));
                    const acc = if (isData(d)) d else d1;
                    try e.copy(.i32, acc, a);
                    try e.out(.{ .op = if (i.from == .i8) .extbl else .extl, .d = reg_(acc) });
                    try e.copy(.i32, d, acc);
                },
                .bitcast => {
                    if (i.ty.size() != i.from.size()) return error.Unsupported;
                    if (i.ty.size() < 4 and i.ty.isSse() != i.from.isSse()) return error.Unsupported;
                    try e.copy(emit.spillTy(i.ty), d, try e.reg(i.a));
                },
                .sitofp => {
                    if (i.from != .i32) return error.Unsupported;
                    const a = try e.data(reg_(try e.reg(i.a)), ra.no_reg);
                    // Every i32 is an f64.
                    if (i.ty == .f32 and e.conf.round) return e.op2(.fsmove, .l, a, reg_(d));
                    try e.op2(.fmove, .l, a, reg_(d));
                    if (i.ty == .f32) try e.rounded(.f32, d);
                },
                .fptosi => {
                    const acc = if (isData(d)) d else d1;
                    try e.mode(0x10);
                    try e.op2(.fmove, .l, reg_(try e.reg(i.a)), reg_(acc));
                    try e.mode(0);
                    try e.copy(.i32, d, acc);
                },
                .fpext => try e.copy(i.ty, d, try e.reg(i.a)),
                .fptrunc => {
                    const a = try e.reg(i.a);
                    if (i.from == i.ty) return e.copy(i.ty, d, a);
                    if (e.conf.round) return e.op2(.fsmove, .x, reg_(a), reg_(d));
                    try e.op2(.fmove, .s, reg_(a), push);
                    try e.op2(.fmove, .s, pop, reg_(d));
                },
                .load => try e.load(i, d),
                .store => try e.store(i),
                .lea => {
                    const s = &f.insts[i.a];
                    if (i.b == none and s.op != .slot and !isFixed(f, i.a)) return e.addImm(d, try e.reg(i.a), i.imm);
                    const m = try e.address(i.a, i.b, i.scale, i.imm);
                    if (m.base == as.no_reg and m.index == as.no_reg) {
                        return e.op2(.move, .l, if (m.sym == none) .{ .imm = m.disp } else .{ .name = .{ .how = .absolute, .sym = m.sym, .off = m.disp } }, reg_(d));
                    }
                    const t = if (isData(d)) a1 else d;
                    try e.op2(.lea, .l, .{ .mem = m }, reg_(t));
                    try e.copy(.i32, d, t);
                },
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = emit.spillTy(i.ty) }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = emit.spillTy(i.ty) }),
                .call => try e.call(v),
                .swap, .fetchadd, .cas => try e.exclusive(v),
                .frame => switch (i.imm) {
                    0 => try e.op2(.move, .l, .{ .mem = .{ .base = fp, .disp = 4 } }, reg_(d)),
                    // The arguments on the stack begin 8 bytes behind it.
                    1 => try e.copy(.i32, d, fp),
                    else => return error.Unsupported,
                },
                .ret => {
                    const ar = f.rets(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        const ty = f.typeOf(ar[k]);
                        if (loc.kind == .stack) {
                            // The next function's arguments, in the place of this one's.
                            if (i.imm == 0) return error.Unsupported;
                            try e.moveAs(.{ .mem = .{ .base = fp, .disp = 8 + @as(i32, @intCast(loc.n)) } }, ar[k], ty);
                        } else try e.move(.{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k], ty);
                    }
                    try e.flush();
                    if (i.imm == 1) return e.leave(.{ .op = .jmp_sym, .aux = i.info, .how = try e.jumps(i.info) });
                    if (i.imm == 2) {
                        const g = ra.regOf(Target, ar[ar.len - 1]);
                        return e.leave(.{ .op = .jmp, .d = .{ .mem = .{ .base = g } } });
                    }
                    try e.leave(if (e.conf.pop == 0) .{ .op = .rts } else .{ .op = .rtd, .imm = e.conf.pop });
                },
                .trap => try e.out(.{ .op = .illegal }),
                else => return error.Unsupported,
            }
        }
        /// How a call gets to the symbol.
        fn jumps(e: *Self, sym: u32) Error!as.How {
            return switch (e.conf.reach(sym)) {
                .absolute => .absolute,
                .relative => .relative,
                .plt, .got => .plt,
                else => error.Unsupported,
            };
        }
        fn call(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const c = f.call(v);
            const ar = f.args(v);
            var t: u8 = a1;
            var k: usize = 0;
            while (k < ar.len) : (k += 2) {
                const loc: ir.Loc = @bitCast(ar[k + 1]);
                const to: Place = if (loc.kind == .stack) .{ .mem = .{ .base = sp, .disp = @intCast(loc.n) } } else .{ .reg = ra.regOf(Target, ar[k + 1]) };
                if (to == .reg and to.reg == a1) t = d1;
                if (loc.kind == .stack) try e.moveAs(to, ar[k], f.typeOf(ar[k])) else try e.move(to, ar[k], f.typeOf(ar[k]));
            }
            if (i.a != none) try e.push_(.{ .reg = t }, .{ .reg = try e.reg(i.a) }, .i32);
            try e.flush();
            if (i.a != none) {
                try e.out(.{ .op = .jsr, .d = .{ .mem = .{ .base = t } } });
            } else try e.out(.{ .op = .call_sym, .aux = i.aux, .how = try e.jumps(i.aux) });
            // The callee took its arguments off; this frame keeps the room.
            if (c.pop != 0) try e.addImm(sp, sp, -@as(i64, c.pop));
            if (e.place(v)) |p| try e.push_(p, .{ .reg = ra.regOf(Target, c.ret[0]) }, emit.spillTy(i.ty));
            var other = i.next;
            while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                if (e.place(other)) |p| try e.push_(p, .{ .reg = ra.regOf(Target, c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) }, emit.spillTy(f.insts[other].ty));
            }
            try e.flush();
        }
    };
}

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !void {
    const mark = s.pos;
    defer s.pos = mark;
    for (r.slot[0..f.n]) |x| if (x != none) {
        f.slots[x].log2_align = 1;
    };
    const lay = try emit.layout(f, r);
    if (lay.size > 1 << 30) return error.Unsupported;
    const saved_gp = if (conf.naked) 0 else r.used_gp & conf.saved_gp;
    const saved_sse = if (conf.naked) 0 else r.used_sse & conf.saved_sse;
    var record = conf.frame or conf.dynamic or lay.has_call or lay.size != 0 or saved_gp != 0 or saved_sse != 0;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .frame or (i.op == .param and @as(ir.Loc, @bitCast(i.aux)).kind == .stack)) record = true;
            if (i.op == .ret and i.imm != 0) record = true;
            if (conf.naked and (i.op == .frame or i.op == .param or i.op == .ret)) return error.Unsupported;
        }
    }
    if (conf.naked) {
        if (lay.size != 0 or conf.dynamic) return error.Unsupported;
        record = false;
    }
    const above = 4 * @as(u32, @popCount(saved_gp)) + 12 * @as(u32, @popCount(saved_sse));
    const realign = lay.need > conf.in_align;
    if (realign and conf.dynamic) return error.Unsupported;
    // As many bytes as keep the stack pointer at a multiple of 4 where it is one already.
    const size = if (realign) std.mem.alignForward(u32, lay.size, lay.need) else std.mem.alignForward(u32, above + lay.size, 4) - above;
    var e: E(@TypeOf(sink)) = .{
        .f = f,
        .r = r,
        .conf = conf,
        .sink = sink,
        .moves = try s.take(emit.Move, lay.max_moves + 1),
        .size = size,
        .saved_gp = saved_gp,
        .saved_sse = saved_sse,
        .record = record,
        .realign = if (realign and lay.size != 0) lay.need else 0,
    };
    const fwd = try emit.forward(f, s, &e);
    // In DWARF the address registers follow the eight of data.
    f.slots_at = if (conf.dynamic) .{ .reg = 14, .off = @as(i64, e.savedPlaces()[1]) - size } else .{ .reg = 15 };
    f.frame_at = if (record) .{ .reg = 14 } else .{};
    if (!conf.naked) try e.enter();
    for (f.rpo[0..f.nr], 0..) |b, n| {
        if (fwd[b] != b) continue;
        try sink.label(b);
        if (b == 0) {
            var v = f.blocks[0].first;
            while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                const ty = emit.spillTy(f.insts[v].ty);
                const loc: ir.Loc = @bitCast(f.insts[v].aux);
                // Of what is smaller than a word: the word that ends with it.
                const before = 4 - @as(i32, @intCast(f.insts[v].ty.size()));
                try e.push_(p, if (loc.kind == .stack)
                    .{ .mem = .{ .base = fp, .disp = 8 + @as(i32, @intCast(loc.n)) - @max(before, 0) } }
                else
                    .{ .reg = ra.regOf(Target, f.insts[v].aux) }, ty);
            }
            try e.flush();
        }
        const guarded = f.guarded(b);
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (f.insts[v].loc != 0) e.loc = f.insts[v].loc;
            if (v == guarded) try emit.guardBegin(sink);
            e.inst(v) catch |x| {
                conf.refuse(f.insts[v].op, x);
                return x;
            };
            if (v == guarded) try emit.guardEnd(sink, f.insts[f.term(b)].aux, f.blocks[b].succ[1]);
        }
        const t = &f.insts[f.term(b)];
        if (t.op == .invoke) {
            const p = f.blocks[f.blocks[b].succ[1]].first;
            if (guarded == none or (p != none and f.insts[p].op == .phi)) return error.Unsupported; // no place for its move
        } else if (t.op != .br and t.op != .brcc) continue;
        var next: B = none;
        for (f.rpo[n + 1 .. f.nr]) |q| if (fwd[q] == q) {
            next = q;
            break;
        };
        const s0 = fwd[f.blocks[b].succ[0]];
        if (t.op == .br or t.op == .invoke) {
            try e.edge(b, f.blocks[b].succ[0]);
            try e.flush();
            if (s0 != next) try e.out(.{ .op = .bra, .size = .b, .aux = s0 });
            continue;
        }
        const s1 = fwd[f.blocks[b].succ[1]];
        for (f.blocks[b].succ) |q| {
            const p = f.blocks[q].first;
            if (p != none and f.insts[p].op == .phi) return error.Unsupported; // no place for its move
        }
        if (s0 == next) {
            try e.branch(t, true, s1);
        } else {
            try e.branch(t, false, s0);
            if (s1 != next) try e.out(.{ .op = .bra, .size = .b, .aux = s1 });
        }
    }
}

/// How to undo the frame, from an instruction on.
pub const Unwind = struct {
    /// The index of the instruction; `Code.at` has its place.
    at: u32,
    op: Op,

    pub const Op = union(enum) {
        /// The stack pointer the caller had is this register plus `off`.
        cfa: struct { reg: u8, off: i64 },
        /// The caller's `reg` is in memory, `off` behind that stack pointer.
        saved: struct { reg: u8, off: i64 },
        restored: u8,
        /// Keep all this, and go back to it: behind a return that is not the end.
        remember,
        recall,
    };
};

/// A sink that makes machine code, with jumps as long as they have to be. `refs` says where the
/// linker has to fill in what.
pub const Code = struct {
    m: []M,
    n: u32 = 0,
    /// Where each instruction begins, and the end; as long as `m` and one more.
    at: []u32,
    /// Bytes of each instruction.
    size: []u16,
    labels: []u32, // per block, `none` at first; indexes `m`
    bytes: []u8,
    len: u32 = 0,
    refs: []Ref,
    nr: usize = 0,
    /// Calls of these symbols are no jumps: their bytes stand for something else, as many as
    /// `each_call` says.
    inlined: []const bool = &.{},
    each_call: []const u16 = &.{},

    /// Room for what `Unwind` says; empty: nobody asks.
    unwind: []Unwind = &.{},
    nu: usize = 0,

    /// `off` behind what `how` says of `sym` goes to the four bytes at `at`. `whole`: all `size`
    /// bytes there are the caller's.
    pub const Ref = struct { at: u32, how: as.How, sym: u32, off: i64, whole: bool = false, size: u16 = 4 };

    pub fn frame(p: *Code, op: Unwind.Op) Error!void {
        if (p.unwind.len == 0) return;
        if (p.nu == p.unwind.len) return error.NoSpace;
        p.unwind[p.nu] = .{ .at = p.n, .op = op };
        p.nu += 1;
    }
    pub fn label(p: *Code, b: B) Error!void {
        p.labels[b] = p.n;
    }
    pub fn inst(p: *Code, m: M) Error!void {
        if (p.n == p.m.len) return error.NoSpace;
        p.m[p.n] = m;
        p.n += 1;
    }

    fn isInlined(p: *const Code, m: *const M) bool {
        return m.op == .call_sym and m.aux < p.inlined.len and p.inlined[m.aux];
    }
    fn isBranch(m: *const M) bool {
        return switch (m.op) {
            .bcc, .bra, .bsr, .fbcc => true,
            else => false,
        };
    }
    /// Which instruction the jump `k` goes to.
    pub fn target(p: *const Code, k: usize) Error!u32 {
        const m = &p.m[k];
        const to = if (m.aux != none) p.labels[m.aux] else std.math.cast(u32, @as(i64, @intCast(k)) + m.imm) orelse return error.Unsupported;
        if (to > p.n) return error.Unsupported; // a block that was never printed
        return to;
    }
    /// From where the processor counts.
    fn distance(p: *const Code, k: usize) Error!i64 {
        return @as(i64, p.at[try p.target(k)]) - (@as(i64, p.at[k]) + 2);
    }
    /// A call or a jump to a symbol as an instruction.
    fn far(m: *const M) Error!as.Out {
        const jump = m.op == .jmp_sym;
        if (m.how == .absolute) return as.encode(.{ .op = if (jump) .jmp else .jsr, .d = .{ .mem = .{ .sym = m.aux } } });
        var o = try as.encode(.{ .op = if (jump) .bra else .bsr, .size = .l });
        o.fix[0] = .{ .at = 2, .how = m.how, .sym = m.aux, .off = 0 };
        o.nf = 1;
        return o;
    }
    fn words(m: *const M) Error!as.Out {
        return if (m.op == .call_sym or m.op == .jmp_sym) far(m) else as.encode(m.*);
    }

    pub fn finish(p: *Code) Error!void {
        const list = p.m[0..p.n];
        if (p.at.len <= list.len or p.size.len < list.len) return error.NoSpace;
        for (list, p.size[0..p.n]) |*m, *size| {
            if (isBranch(m)) {
                m.size = if (m.op == .fbcc) .w else .b;
                size.* = if (m.op == .fbcc) 4 else 2;
            } else if (p.isInlined(m)) {
                size.* = if (m.aux < p.each_call.len) p.each_call[m.aux] else return error.Unsupported;
                if (size.* % 2 != 0) return error.Unsupported;
            } else size.* = @intCast((try words(m)).len());
        }
        // Jumps only grow, so this ends.
        var again = true;
        while (again) {
            again = false;
            var at: u32 = 0;
            for (p.size[0..p.n], p.at[0..p.n]) |size, *a| {
                a.* = at;
                at += size;
            }
            p.at[p.n] = at;
            for (list, 0..) |*m, k| if (isBranch(m) and m.size != .l) {
                const x = try p.distance(k);
                // In a byte 0 means something else.
                if (m.size == .b and x != 0 and as.fits8(x)) continue;
                if (m.size == .w and as.fits16(x)) continue;
                m.size = if (m.size == .b) .w else .l;
                p.size[k] += 2;
                again = true;
            };
        }
        if (p.at[p.n] > p.bytes.len) return error.NoSpace;
        p.len = 0;
        for (list, 0..) |*m, k| {
            if (p.isInlined(m)) {
                try p.ref(.{ .at = p.len, .how = .absolute, .sym = m.aux, .off = 0, .whole = true, .size = p.size[k] });
                @memset(p.bytes[p.len..][0..p.size[k]], 0);
                p.len += p.size[k];
                continue;
            }
            var o = try words(m);
            if (isBranch(m)) {
                const x: u32 = @bitCast(@as(i32, @intCast(try p.distance(k))));
                switch (m.size) {
                    .b => o.w[0] |= @as(u8, @truncate(x)),
                    .w => o.w[1] = @truncate(x),
                    else => {
                        o.w[1] = @truncate(x >> 16);
                        o.w[2] = @truncate(x);
                    },
                }
            }
            for (o.fix[0..o.nf]) |x| try p.ref(.{ .at = p.len + x.at, .how = x.how, .sym = x.sym, .off = x.off });
            for (o.w[0..o.n]) |w| {
                std.mem.writeInt(u16, p.bytes[p.len..][0..2], w, .big);
                p.len += 2;
            }
        }
        if (p.len != p.at[p.n]) return error.Unsupported;
    }
    fn ref(p: *Code, x: Ref) Error!void {
        if (p.nr == p.refs.len) return error.NoSpace;
        p.refs[p.nr] = x;
        p.nr += 1;
    }
};

test "jumps are as long as they have to be" {
    var m: [40000]M = undefined;
    var at: [40001]u32 = undefined;
    var size: [40000]u16 = undefined;
    var bytes: [80100]u8 = undefined;
    var refs: [1]Code.Ref = undefined;
    for ([_]u32{ 0, 1, 62, 63, 64, 16380, 16383, 16384, 30000 }) |n| {
        var labels = @as([2]u32, @splat(none));
        var p: Code = .{ .m = &m, .at = &at, .size = &size, .labels = &labels, .bytes = &bytes, .refs = &refs };
        try p.label(0);
        try p.inst(.{ .op = .bcc, .cc = as.eq, .aux = 1 });
        for (0..n) |_| try p.inst(.{ .op = .nop });
        try p.label(1);
        try p.inst(.{ .op = .rts });
        try p.finish();
        // Counted from behind the first word, wherever the numbers end.
        const long: u16 = if (n != 0 and 2 * n <= 0x7f) 2 else if (2 * n + 2 <= 0x7fff) 4 else 6;
        try std.testing.expectEqual(long, p.size[0]);
        try std.testing.expectEqual(2 * n + 2 + long, p.len);
        const word = struct {
            fn of(b: []const u8, k: usize) u16 {
                return std.mem.readInt(u16, b[k..][0..2], .big);
            }
        }.of;
        const first = word(&bytes, 0);
        const off: u32 = switch (long) {
            2 => first & 0xff,
            4 => word(&bytes, 2),
            else => (@as(u32, word(&bytes, 2)) << 16) | word(&bytes, 4),
        };
        try std.testing.expectEqual(0x67, first >> 8);
        try std.testing.expectEqual(0x4e75, word(&bytes, 2 + off));
    }
}
