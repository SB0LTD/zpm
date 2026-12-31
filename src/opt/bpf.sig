//! BPF: eBPF for the Linux kernel, and Solana's sBPF, all versions. Instruction selection, what the
//! register allocator has to know, and the output as bpf_asm.sig's instructions. The order of
//! the steps is that of ARM64.
//!
//! A processor with ten registers, two operands to an instruction and no flags: a branch
//! compares by itself, and a choice between two values is a branch over a move. Every
//! instruction costs the same, a division too.
//!
//! r0: results; here also the scratch register. r1-r5: arguments. r6-r9 and r10, the end of the
//! frame, are saved by the call itself, so a function neither saves nor moves anything. (In sBPF
//! 1 and 2 it moves r10: there it is the lower end of a frame as large as it has to be.)
//!
//! Before the kernel runs a program it follows every pointer through it, so nothing is done to
//! one that would lose it: no exchange of registers by xor.
//!
//! No floating point: softfloat.sig makes calls of it first.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const loops = @import("loops.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
pub const as = @import("bpf_asm.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const M = as.M;
const none = ir.none;
const Place = emit.Place;

const fp = as.fp;
/// No value lives there.
const t0 = 0;
/// What a call destroys.
pub const clobbers: u32 = 0x3f;

pub const Config = struct {
    isa: as.Isa = .{},
    /// Bytes from the frame's lower end to r10; with `isa.bump` the greatest size of a frame.
    frame: u32 = 512,
    /// Greatest alignment r10 is known to have.
    @"align": u32 = 8,
    /// Where arguments without a register lie, 8 bytes each. `frame`: at the lower end of the
    /// callee's frame, or with `isa.bump` of the caller's. `area`: somewhere in the caller's, and r5
    /// has the address: only four arguments are in registers then.
    stack_args: enum { none, frame, area } = .area,
    /// Somebody checks what becomes of every pointer, and that r0 has a value at the end.
    checked: bool = true,
    /// What ends the program.
    trap: Trap = .none,
    /// Where to say what is not supported.
    why: ?*[]const u8 = null,
    // Asked by regalloc.sig: nothing has to be given back.
    saved_gp: u32 = 0,
    saved_sse: u32 = 0,

    pub const Trap = union(enum) {
        none,
        /// The system's function of this number.
        number: u32,
        /// A function by the caller's number for its name; it gets a 0.
        symbol: u32,
        /// The function's own end, with a 0: it is the program.
        exit,
    };

    pub const solana: Config = .{
        .isa = .sbpf3,
        .frame = 4096,
        .@"align" = 4096,
        .stack_args = .frame,
        .checked = false,
        .trap = .{ .number = as.syscallNumber("abort") },
    };
    /// Solana's version 0 to 3. Before version 3 the caller has to set `trap`, a name.
    pub fn sbpf(version: u2) Config {
        var c: Config = .solana;
        if (version == 3) return c;
        c.isa = switch (version) {
            0 => .sbpf0,
            1 => .sbpf1,
            else => .sbpf2,
        };
        c.trap = .none;
        // In version 0 nothing may lie between two frames.
        if (version == 0) c.stack_args = .area else {
            c.frame = 64 * 4096;
            c.@"align" = 64;
        }
        return c;
    }
    /// The kernel's version 1 to 4.
    pub fn ebpf(version: u3) Config {
        return .{ .isa = switch (version) {
            0, 1 => .ebpf1,
            2 => .ebpf2,
            3 => .ebpf3,
            else => .ebpf4,
        } };
    }

    fn refuse(c: Config, what: []const u8) Error {
        if (c.why) |w| w.* = what;
        return error.Unsupported;
    }
};
const Conf = Config;

/// Everything after the machine-independent passes. `sink` has label(block) and inst(M).
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    try select(f, s, conf);
    const r = try ra.For(Target).run(f, s, conf);
    try run(f, s, conf, &r, sink);
}

/// What the allocator asks.
pub const Target = struct {
    pub const Config = Conf;
    pub const regs = 32;
    pub const vec = 16;
    pub const fixed = [_]u8{ t0, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31 };

    pub fn allowed(_: u32, _: Ty) bool {
        return true;
    }
    pub fn costly(_: usize) bool {
        return false;
    }
    /// Operands read after the result's register has been written.
    pub fn isLate(f: *const Func, v: V, k: u32, _: Conf) bool {
        return switch (f.insts[v].op) {
            // d <- a, d <- d op b
            .sub, .udiv, .urem, .sdiv, .srem, .shl, .shr, .sar => k == 1,
            .selcc => k != 1,
            .setcc, .swap, .fetchadd, .cas => true,
            else => false,
        };
    }
    /// This operand is a constant or a stack address, not a register.
    pub fn isDirect(f: *const Func, v: V, k: u32) bool {
        const d = &f.insts[f.operand(v, k).?.*];
        if (d.op == .slot) return true;
        if (d.op != .iconst or !d.ty.isInt()) return false;
        return switch (f.insts[v].op) {
            .phi, .ret => true,
            // Also the number of one of the system's functions.
            .call => k > 0 or as.fits(d.imm),
            .store => k == 2 and as.fits(d.imm),
            // Where it is compared too it needs a register.
            .selcc => k > 0 and f.insts[v].scale != both and as.fits(d.imm),
            else => false,
        };
    }
    pub fn constraints(r: *ra.Ra, _: Conf) Error!void {
        const f = r.f;
        for (f.rpo[0..f.nr]) |b| {
            const w = ra.freq(f, b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                switch (i.op) {
                    .add, .sub, .mul, .@"and", .@"or", .xor, .shl, .shr, .sar, .udiv, .urem, .sdiv, .srem, .mulhu, .mulhs, .neg, .not, .bswap, .copy, .trunc, .bitcast, .zext, .sext => {
                        r.addTie(v, i.a, 0, w);
                        r.addTie(i.a, v, 0, w);
                        if (i.op.commutes() and i.b != none) {
                            r.addTie(v, i.b, 0, w * 0.9);
                            r.addTie(i.b, v, 0, w * 0.9);
                        }
                    },
                    .selcc => {
                        r.addTie(v, i.b, 0, w);
                        r.addTie(i.b, v, 0, w);
                    },
                    else => {},
                }
            }
        }
    }
};

// Selection.

// A comparison stays in the operation that needs it. brcc and setcc: a <cc> b or imm; selcc:
// a <cc> imm ? b : c. `from` is what is compared, i32 or i64, and `scale` one of these:
/// The bits that a and the other operand share are compared with 0 (eq, ne).
const bits_shared = 1;
/// selcc: b <cc> c ? b : c.
const both = 2;

pub fn select(f: *Func, s: *Scratch, conf: Config) Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    try sel.prepare(f);
    if (conf.stack_args == .area) try area(f, conf);
    try legal(f, conf);
    // Addresses and constants that `legal` made need not be made again in every round.
    if (try loops.hoist(f, s)) {
        s.pos = mark;
        try cfg.analyze(f, s);
    }
    const uses = try s.fill(u32, f.insts.len, 0);
    sel.count(f, uses);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].last;
        while (v != none) {
            try lower(f, v, uses, conf);
            v = f.insts[v].prev;
        }
    }
    @memset(uses, 0);
    sel.count(f, uses);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].last;
        while (v != none) {
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            if (uses[v] == 0 and (i.op.isPure() or i.op == .setcc or i.op == .selcc or i.op == .copy or (i.op == .load and !i.flags.@"volatile"))) {
                sel.drop(f, v, uses);
            }
            v = pv;
        }
    }
    // Stack addresses wanted in a register.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none or f.insts[p.*].op != .slot) continue;
                const ok = switch (f.insts[v].op) {
                    .load, .store, .lea => k == 0,
                    .call => k > 0,
                    else => false,
                };
                if (ok) continue;
                var at = v;
                if (f.insts[v].op == .phi) at = f.term(f.preds(f.insts[v].block)[k]);
                const x = p.*;
                const c = try f.make(.{ .op = .lea, .ty = .i64, .a = x });
                f.linkBefore(at, c);
                f.operand(v, k).?.* = c;
            }
        }
    }
}

/// What this block has computed already, for `legal`.
const Known = struct {
    f: *Func,
    v: [16]V = @splat(none),
    n: usize = 0,

    fn get(k: *Known, at: V, i: ir.Inst) Error!V {
        const f = k.f;
        for (k.v) |v| if (v != none) {
            const x = &f.insts[v];
            if (x.op == i.op and x.ty == i.ty and x.from == i.from and x.a == i.a and x.b == i.b and x.imm == i.imm) return v;
        };
        const v = try f.before(at, i);
        k.v[k.n % k.v.len] = v;
        k.n += 1;
        return v;
    }
    /// A constant that no instruction can hold.
    fn far(k: *Known, at: V, x: i64) Error!V {
        return k.get(at, .{ .op = .iconst, .ty = .i64, .imm = x, .flags = .{ .mark = true } });
    }
    /// a op x
    fn with(k: *Known, at: V, op: ir.Op, ty: Ty, a: V, x: i64) Error!V {
        if (ty == .i64 and !as.fits(x)) return k.two(at, op, ty, a, try k.far(at, x));
        // No instruction divides by 0, unless a register says so.
        if (x == 0 and (op == .udiv or op == .urem)) return k.two(at, op, ty, a, try k.get(at, .{ .op = .iconst, .ty = ty }));
        return k.get(at, .{ .op = op, .ty = ty, .a = a, .imm = x });
    }
    fn two(k: *Known, at: V, op: ir.Op, ty: Ty, a: V, b: V) Error!V {
        return k.get(at, .{ .op = op, .ty = ty, .a = a, .b = b });
    }
    fn wider(k: *Known, at: V, op: ir.Op, from: Ty, a: V) Error!V {
        return k.get(at, .{ .op = op, .ty = .i64, .from = from, .a = a });
    }
    /// The second operand of `v`, in a register.
    fn second(k: *Known, v: V) Error!V {
        const i = k.f.insts[v];
        if (i.b != none) return i.b;
        return k.get(v, .{ .op = .iconst, .ty = i.ty, .imm = i.imm });
    }
};

/// Arguments on the stack become memory that r5 points to.
fn area(f: *Func, conf: Config) Error!void {
    const pointer = ir.Loc.gp(5);
    for (f.rpo[0..f.nr]) |b| {
        var incoming: V = none;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => {
                const loc: ir.Loc = @bitCast(f.insts[v].aux);
                if (loc.kind != .stack) {
                    // It would have to stand in front of the loads.
                    if (incoming != none or (f.insts[v].aux == pointer and argued(f, v))) return conf.refuse("arguments in this order");
                    continue;
                }
                if (incoming == none) incoming = try f.before(v, .{ .op = .param, .ty = .i64, .aux = pointer });
                const i = &f.insts[v];
                i.op = .load;
                i.a = incoming;
                i.aux = 0;
                i.imm = loc.n + if (conf.isa.big) 8 - @as(i64, i.ty.size()) else 0;
            },
            .call => {
                const c = f.call(v);
                if (c.stack_size == 0) continue;
                const place = try f.before(v, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(c.stack_size, 3) });
                const ar = f.args(v);
                var n: usize = 0;
                var k: usize = 0;
                while (k < ar.len) : (k += 2) {
                    const loc: ir.Loc = @bitCast(ar[k + 1]);
                    if (loc.kind == .stack) {
                        _ = try f.before(v, .{ .op = .store, .ty = .i64, .a = place, .imm = loc.n, .c = ar[k] });
                        continue;
                    }
                    if (ar[k + 1] == pointer) return conf.refuse("arguments in this order");
                    ar[n] = ar[k];
                    ar[n + 1] = ar[k + 1];
                    n += 2;
                }
                // One of them at least has gone.
                ar[n] = place;
                ar[n + 1] = pointer;
                c.nargs = @intCast(n / 2 + 1);
                c.stack_size = 0;
            },
            else => {},
        };
    }
}
/// Whether an argument behind this one is on the stack.
fn argued(f: *const Func, v0: V) bool {
    var v = v0;
    while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
        if (@as(ir.Loc, @bitCast(f.insts[v].aux)).kind == .stack) return true;
    }
    return false;
}

/// Every address and constant becomes one an instruction can hold, every operation one there is.
fn legal(f: *Func, conf: Config) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var k: Known = .{ .f = f };
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.ty.isSse() or i.from.isSse()) return conf.refuse("floating point or a vector in a register");
            switch (i.op) {
                .iconst => if (!as.fits(i.imm)) {
                    i.flags.mark = true;
                },
                .load, .store => {
                    if (i.b != none) {
                        const a = try index(&k, v);
                        const j = &f.insts[v];
                        j.a = a;
                        j.b = none;
                        j.scale = 0;
                    }
                    const j = f.insts[v];
                    if (f.insts[j.a].op == .slot or nearby(j.imm)) continue;
                    const a = try k.with(v, .add, .i64, j.a, j.imm);
                    f.insts[v].a = a;
                    f.insts[v].imm = 0;
                },
                .lea => {
                    if (i.b == none and f.insts[i.a].op == .slot) continue;
                    const a = if (i.b != none) try index(&k, v) else i.a;
                    const j = &f.insts[v];
                    j.op = .add;
                    j.a = a;
                    j.b = none;
                    j.scale = 0;
                    if (j.ty != .i64) j.imm = ir.signExtend(j.imm, 32);
                    if (!as.fits(j.imm)) {
                        const c = try k.far(v, j.imm);
                        f.insts[v].b = c;
                        f.insts[v].imm = 0;
                    }
                },
                .sdiv, .srem, .mulhu, .mulhs, .add, .sub, .mul, .@"and", .@"or", .xor, .udiv, .urem, .icmp => {
                    switch (i.op) {
                        .sdiv, .srem => if (!(conf.isa.v4 or conf.isa.pqr) or (i.ty != .i32 and i.ty != .i64)) {
                            try signed(&k, v);
                            continue;
                        },
                        .mulhu, .mulhs => {
                            if (!conf.isa.pqr or i.ty != .i64) {
                                try high(&k, v, conf);
                                continue;
                            }
                            // Solana's own programs do not agree on the sign of an immediate.
                            const c = try k.second(v);
                            f.insts[v].b = c;
                            f.insts[v].imm = 0;
                            continue;
                        },
                        // There an immediate is what is subtracted from.
                        .sub => if (conf.isa.pqr and i.b == none) {
                            i.op = .add;
                            i.imm = -%i.imm;
                        },
                        else => {},
                    }
                    if (i.b != none) {
                        i.imm = 0;
                        continue;
                    }
                    if (i.imm == 0 and (i.op == .udiv or i.op == .urem or i.op == .sdiv or i.op == .srem)) {
                        const c = try k.get(v, .{ .op = .iconst, .ty = i.ty });
                        f.insts[v].b = c;
                        continue;
                    }
                    if (i.ty != .i64) {
                        i.imm = ir.signExtend(i.imm, 32);
                        continue;
                    }
                    if (as.fits(i.imm)) continue;
                    // The lower half: a move does it.
                    if (i.op == .@"and" and i.imm == 0xffff_ffff) {
                        i.op = .zext;
                        i.from = .i32;
                        i.imm = 0;
                        continue;
                    }
                    const c = try k.far(v, i.imm);
                    f.insts[v].b = c;
                    f.insts[v].imm = 0;
                },
                .popcnt, .clz, .ctz => {
                    if (i.ty != .i32 and i.ty != .i64) return conf.refuse("counting the bits of a small integer");
                    try countBits(&k, v);
                },
                .bswap => if (i.ty == .i8) {
                    i.op = .copy;
                },
                .memcpy, .memmove, .memset => return conf.refuse("a block copy"),
                .swap, .fetchadd, .cas => if (conf.isa.atomics != .none and i.ty.size() < 4) return conf.refuse("an atomic operation on less than 4 bytes"),
                .fence => if (conf.isa.atomics != .none and i.imm != 0) return conf.refuse("a fence"),
                .trap => if (conf.trap == .none) return conf.refuse("ending the program (a trap, or a panic without a handler)"),
                .param => if (@as(ir.Loc, @bitCast(i.aux)).kind == .stack and conf.stack_args == .none) return conf.refuse("more than 5 arguments"),
                .call => if (f.call(v).stack_size != 0 and conf.stack_args == .none) return conf.refuse("a call with more than 5 arguments"),
                else => {},
            }
        }
    }
}
fn nearby(off: i64) bool {
    return off >= std.math.minInt(i16) and off <= std.math.maxInt(i16);
}
/// base + (index << scale) of `v`.
fn index(k: *Known, v: V) Error!V {
    const f = k.f;
    const i = f.insts[v];
    const ty: Ty = if (i.op == .lea) i.ty else .i64;
    const x = if (i.scale == 0) i.b else try k.with(v, .shl, ty, i.b, i.scale);
    const base = if (f.insts[i.a].op == .slot) try k.get(v, .{ .op = .lea, .ty = .i64, .a = i.a }) else i.a;
    return k.two(v, .add, ty, base, x);
}
/// Signed division by the unsigned one: of the magnitudes, then the sign.
fn signed(k: *Known, v: V) Error!void {
    const f = k.f;
    const i = f.insts[v];
    const div = i.op == .sdiv;
    const a = if (i.ty == .i64) i.a else try k.wider(v, .sext, i.ty, i.a);
    // Of a negative number, all ones.
    const sa = try k.with(v, .sar, .i64, a, 63);
    const ua = try k.two(v, .sub, .i64, try k.two(v, .xor, .i64, a, sa), sa);
    const uop: ir.Op = if (div) .udiv else .urem;
    var sign = sa;
    var q: V = undefined;
    if (i.b == none) {
        const y = ir.signExtend(i.imm, i.ty.bits());
        q = try k.with(v, uop, .i64, ua, @bitCast(@abs(y)));
        if (div and y < 0) sign = try k.with(v, .xor, .i64, sa, -1);
    } else {
        const b = if (i.ty == .i64) i.b else try k.wider(v, .sext, i.ty, i.b);
        const sb = try k.with(v, .sar, .i64, b, 63);
        const ub = try k.two(v, .sub, .i64, try k.two(v, .xor, .i64, b, sb), sb);
        q = try k.two(v, uop, .i64, ua, ub);
        if (div) sign = try k.two(v, .xor, .i64, sa, sb);
    }
    const x = try k.two(v, .xor, .i64, q, sign);
    const j = &f.insts[v];
    j.op = .sub;
    j.a = x;
    j.b = sign;
    j.imm = 0;
}
/// The upper half of a product.
fn high(k: *Known, v: V, conf: Config) Error!void {
    const f = k.f;
    const i = f.insts[v];
    const u = i.op == .mulhu;
    if (i.ty == .i32) {
        const ext: ir.Op = if (u) .zext else .sext;
        const a = try k.wider(v, ext, .i32, i.a);
        const b = if (i.b != none) try k.wider(v, ext, .i32, i.b) else none;
        const imm = if (u) ir.zeroExtend(i.imm, 32) else ir.signExtend(i.imm, 32);
        const p = if (b != none) try k.two(v, .mul, .i64, a, b) else try k.with(v, .mul, .i64, a, imm);
        const h = try k.with(v, .shr, .i64, p, 32);
        const j = &f.insts[v];
        j.op = .trunc;
        j.from = .i64;
        j.a = h;
        j.b = none;
        j.imm = 0;
        return;
    }
    if (i.ty != .i64) return conf.refuse("the upper half of a small product");
    const b = try k.second(v);
    const a0 = try k.wider(v, .zext, .i32, i.a);
    const a1 = try k.with(v, .shr, .i64, i.a, 32);
    const b0 = try k.wider(v, .zext, .i32, b);
    const b1 = try k.with(v, .shr, .i64, b, 32);
    const p00 = try k.two(v, .mul, .i64, a0, b0);
    const p10 = try k.two(v, .mul, .i64, a1, b0);
    const p01 = try k.two(v, .mul, .i64, a0, b1);
    const p11 = try k.two(v, .mul, .i64, a1, b1);
    // Neither sum can wrap: (2^32 - 1)^2 + 2 * (2^32 - 1) is the most 64 bits hold.
    const m = try k.two(v, .add, .i64, p10, try k.with(v, .shr, .i64, p00, 32));
    const n = try k.two(v, .add, .i64, p01, try k.wider(v, .zext, .i32, m));
    const h = try k.two(v, .add, .i64, p11, try k.with(v, .shr, .i64, m, 32));
    const c = try k.with(v, .shr, .i64, n, 32);
    if (u) {
        const j = &f.insts[v];
        j.op = .add;
        j.a = h;
        j.b = c;
        j.imm = 0;
        return;
    }
    // A negative factor was taken as 2^64 more than it is.
    const w = try k.two(v, .add, .i64, h, c);
    const x = try k.two(v, .@"and", .i64, try k.with(v, .sar, .i64, i.a, 63), b);
    const y = try k.two(v, .@"and", .i64, try k.with(v, .sar, .i64, b, 63), i.a);
    const z = try k.two(v, .sub, .i64, w, x);
    const j = &f.insts[v];
    j.op = .sub;
    j.a = z;
    j.b = y;
    j.imm = 0;
}
fn countBits(k: *Known, v: V) Error!void {
    const f = k.f;
    const i = f.insts[v];
    const ty = i.ty;
    const wide = ty == .i64;
    var x = i.a;
    switch (i.op) {
        // The zeros below the lowest one.
        .ctz => x = try k.two(v, .@"and", ty, try k.with(v, .xor, ty, x, -1), try k.with(v, .add, ty, x, -1)),
        // Ones from the highest one down; the others are what counts.
        .clz => {
            for ([_]u8{ 1, 2, 4, 8, 16, 32 }) |n| {
                if (n == 32 and !wide) continue;
                x = try k.two(v, .@"or", ty, x, try k.with(v, .shr, ty, x, n));
            }
            x = try k.with(v, .xor, ty, x, -1);
        },
        else => {},
    }
    const rep: u64 = if (wide) 0x0101_0101_0101_0101 else 0x0101_0101;
    const bits = ty.bits();
    const m1 = ir.signExtend(@bitCast(rep * 0x55), bits);
    const m2 = ir.signExtend(@bitCast(rep * 0x33), bits);
    const m4 = ir.signExtend(@bitCast(rep * 0x0f), bits);
    x = try k.two(v, .sub, ty, x, try k.with(v, .@"and", ty, try k.with(v, .shr, ty, x, 1), m1));
    x = try k.two(v, .add, ty, try k.with(v, .@"and", ty, x, m2), try k.with(v, .@"and", ty, try k.with(v, .shr, ty, x, 2), m2));
    x = try k.with(v, .@"and", ty, try k.two(v, .add, ty, x, try k.with(v, .shr, ty, x, 4)), m4);
    x = try k.with(v, .mul, ty, x, @bitCast(rep));
    const j = &f.insts[v];
    j.op = .shr;
    j.a = x;
    j.b = none;
    j.imm = bits - 8;
}

/// Nothing but zeros in the register above the bits of this value.
fn clean(f: *const Func, v: V, depth: u32, conf: Config) bool {
    const i = &f.insts[v];
    if (depth == 0) return false;
    const word = i.ty == .i32;
    return switch (i.op) {
        .load, .icmp, .setcc, .swap, .fetchadd, .cas, .zext, .bswap => true,
        .iconst => word or i.imm >= 0,
        .@"and" => word or (if (i.b == none) i.imm >= 0 else clean(f, i.b, depth - 1, conf)) or clean(f, i.a, depth - 1, conf),
        .@"or", .xor => word or ((if (i.b == none) i.imm >= 0 else clean(f, i.b, depth - 1, conf)) and clean(f, i.a, depth - 1, conf)),
        .add, .sub, .mul => word and !conf.isa.signed32,
        .shl, .shr, .sar, .udiv, .urem, .neg, .not => word,
        .select, .selcc => clean(f, i.b, depth - 1, conf) and clean(f, i.c, depth - 1, conf),
        .copy => clean(f, i.a, depth - 1, conf),
        else => false,
    };
}

const Cmp = struct { cc: ir.Cc, ty: Ty, a: V, b: V = none, imm: i64 = 0, scale: u8 = 0 };

/// `x` with the bits above its type made right for a comparison in `ty`.
fn extend(f: *Func, at: V, x: V, from: Ty, ty: Ty, sign: bool, uses: []u32, conf: Config) Error!V {
    if (!sign and clean(f, x, 4, conf)) return x;
    const e = try f.before(at, .{ .op = if (sign) .sext else .zext, .ty = ty, .from = from, .a = x });
    uses[e] = 1;
    return e;
}
/// The condition `c` as a comparison just in front of `at`, which is `c` itself when it is
/// wanted as a value. Its operands count as used by `at`.
fn compare(f: *Func, at: V, c: V, uses: []u32, conf: Config) Error!Cmp {
    const d = f.insts[c];
    if (d.op != .icmp) {
        const ty: Ty = if (conf.isa.jmp32) .i32 else .i64;
        if (clean(f, c, 4, conf)) return .{ .cc = .ne, .ty = ty, .a = c };
        return .{ .cc = .ne, .ty = ty, .a = c, .imm = 0xff, .scale = bits_shared };
    }
    if (at != c) sel.release(f, c, uses);
    const bits = d.ty.bits();
    const ty: Ty = if (d.ty == .i64 or !conf.isa.jmp32) .i64 else .i32;
    const equal = d.cc == .eq or d.cc == .ne;
    if (d.b == none and equal and ir.zeroExtend(d.imm, bits) == 0) {
        const e = f.insts[d.a];
        if (e.op == .@"and" and e.ty == d.ty) {
            const m = if (ty == .i32) ir.signExtend(ir.zeroExtend(e.imm, bits), 32) else ir.zeroExtend(e.imm, bits);
            if (e.b == none and as.fits(m)) {
                sel.release(f, d.a, uses);
                return .{ .cc = d.cc, .ty = ty, .a = e.a, .imm = m, .scale = bits_shared };
            }
            if (e.b != none and d.ty == ty) {
                sel.release(f, d.a, uses);
                return .{ .cc = d.cc, .ty = ty, .a = e.a, .b = e.b, .scale = bits_shared };
            }
        }
    }
    if (d.ty == ty) return .{ .cc = d.cc, .ty = ty, .a = d.a, .b = d.b, .imm = d.imm };
    const sign = d.cc.isSigned();
    const a = try extend(f, at, d.a, d.ty, ty, sign, uses, conf);
    var b = d.b;
    if (b == d.a) {
        if (a != d.a) {
            // One extension for both.
            uses[d.a] -= 1;
            uses[a] += 1;
        }
        b = a;
    } else if (b != none) b = try extend(f, at, b, d.ty, ty, sign, uses, conf);
    const imm = if (sign) ir.signExtend(d.imm, bits) else ir.zeroExtend(d.imm, bits);
    if (b == none and !as.fits(imm)) {
        b = try f.before(at, .{ .op = .iconst, .ty = .i64, .imm = imm });
        uses[b] = 1;
    }
    return .{ .cc = d.cc, .ty = ty, .a = a, .b = b, .imm = imm };
}

fn lower(f: *Func, v: V, uses: []u32, conf: Config) Error!void {
    const i = &f.insts[v];
    switch (i.op) {
        .cbr, .icmp => {
            if (i.op == .icmp and uses[v] == 0) return;
            const branch = i.op == .cbr;
            const c = try compare(f, v, if (branch) i.a else v, uses, conf);
            i.op = if (branch) .brcc else .setcc;
            i.ty = if (branch) .void else .i8;
            i.cc = c.cc;
            i.from = c.ty;
            i.scale = c.scale;
            i.a = c.a;
            i.b = c.b;
            i.imm = c.imm;
        },
        .select => {
            var c = try compare(f, v, i.a, uses, conf);
            i.op = .selcc;
            if (c.b != none) {
                const same = c.a == i.b and c.b == i.c;
                if (c.scale == 0 and i.b != i.c and (same or (c.a == i.c and c.b == i.b))) {
                    // The smaller or the greater one.
                    uses[c.a] -= 1;
                    uses[c.b] -= 1;
                    i.cc = if (same) c.cc else c.cc.swap();
                    i.from = c.ty;
                    i.scale = both;
                    i.a = none;
                    i.imm = 0;
                    return;
                }
                const equal = c.cc == .eq or c.cc == .ne;
                const x = try f.before(v, if (equal and (c.scale == bits_shared or !conf.checked))
                    // Something is left where they differ, or where they share a bit. (Of a
                    // pointer nothing may be left.)
                    .{ .op = if (c.scale == bits_shared) .@"and" else .xor, .ty = c.ty, .a = c.a, .b = c.b }
                else
                    .{ .op = .setcc, .ty = .i8, .from = c.ty, .cc = c.cc, .a = c.a, .b = c.b });
                uses[x] = 1;
                const made = f.insts[x].op == .setcc;
                c = .{ .cc = if (equal and !made) c.cc else .ne, .ty = if (made and conf.isa.jmp32) .i32 else c.ty, .a = x };
            }
            i.cc = c.cc;
            i.from = c.ty;
            i.scale = c.scale;
            i.a = c.a;
            i.imm = c.imm;
        },
        .sub => if (i.b != none and f.insts[i.a].op == .iconst and f.insts[i.a].imm == 0) {
            uses[i.a] -= 1;
            i.op = .neg;
            i.a = i.b;
            i.b = none;
        },
        .fetchadd, .swap, .cas => switch (conf.isa.atomics) {
            .none => {},
            else => |have| {
                // Nobody asks what was there.
                if (i.op == .fetchadd and uses[v] == 0) i.flags.mark = true else if (have == .add)
                    return conf.refuse("an atomic operation whose result is used, before version 3 of eBPF");
            },
        },
        .zext => if (f.typeOf(i.a).size() <= i.from.size() and clean(f, i.a, 4, conf)) {
            i.op = .copy;
        },
        else => {},
    }
}

// Output.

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
        /// From r10 down to where the offsets of slots start.
        size: i64,
        /// Bytes that this function moves r10 down.
        bump: u32,
        /// 8 bytes of the frame for when r0 is taken.
        spare: u32,
        /// A cycle of moves keeps a value in r0.
        busy: bool = false,
        /// r0 has the address of the function that is called next.
        held: bool = false,
        last: as.Op = .add,

        fn out(e: *Self, m0: M) !void {
            var m = m0;
            m.loc = e.loc;
            e.last = m.op;
            try e.sink.inst(m);
        }
        fn reg(e: *Self, v: V) Error!u8 {
            const g = e.r.reg[v];
            if (g == ra.no_reg) return e.conf.refuse("a value that found no register");
            return g;
        }
        fn width(ty: Ty) Ty {
            return if (ty == .i64) .i64 else .i32;
        }
        fn slotMem(e: *Self, slot: u32, off: i64) Error!emit.Mem {
            const x = @as(i64, e.f.slots[slot].off) - e.size + off;
            if (!as.fits(x)) return e.conf.refuse("an address far outside of its variable");
            return .{ .base = fp, .disp = @intCast(x) };
        }
        fn copy(e: *Self, d: u8, s: u8) !void {
            if (d != s) try e.out(.{ .op = .mov, .d = d, .b = s });
        }
        fn movImm(e: *Self, d: u8, ty: Ty, x: i64) !void {
            if (ty != .i64) return e.out(.{ .op = .mov, .ty = .i32, .d = d, .imm = ir.signExtend(x, 32) });
            try e.out(.{ .op = if (as.fits(x)) .mov else .lddw, .d = d, .imm = x });
        }
        fn address(e: *Self, d: u8, base: u8, x: i64) !void {
            try e.copy(d, base);
            if (x != 0) try e.out(.{ .op = .add, .d = d, .imm = x });
        }
        /// A load or store at [base + off].
        fn access(e: *Self, m0: M, base0: u8, off: i64) !void {
            var m = m0;
            var base = base0;
            m.off = if (nearby(off)) @intCast(off) else blk: {
                if ((m.op == .store and m.b == t0) or e.busy or e.held) return e.conf.refuse("an address far outside of its variable");
                try e.address(t0, base, off);
                base = t0;
                break :blk 0;
            };
            if (m.op == .load) m.b = base else m.d = base;
            try e.out(m);
        }
        fn memory(e: *Self, m: M, i: *const ir.Inst) !void {
            const d = &e.f.insts[i.a];
            if (d.op == .slot) return e.access(m, fp, (try e.slotMem(d.aux, d.imm + i.imm)).disp);
            try e.access(m, try e.reg(i.a), i.imm);
        }

        // Parallel copies. Always whole registers: what is above a small value goes along.
        pub fn temp(e: *Self, _: bool) u8 {
            e.busy = true;
            return t0;
        }
        pub fn exchange(e: *Self, a: u8, b: u8) !bool {
            if (e.conf.checked) {
                if (!e.held) return false;
                const m = try e.slotMem(e.spare, 0);
                try e.access(.{ .op = .store, .b = a }, m.base, m.disp);
                try e.copy(a, b);
                try e.access(.{ .op = .load, .d = b }, m.base, m.disp);
                return true;
            }
            try e.out(.{ .op = .xor, .d = a, .b = b });
            try e.out(.{ .op = .xor, .d = b, .b = a });
            try e.out(.{ .op = .xor, .d = a, .b = b });
            return true;
        }
        fn move(e: *Self, d: Place, v: V) Error!void {
            const i = &e.f.insts[v];
            var ty: Ty = .i64;
            const s: Place = if (i.op == .slot)
                .{ .addr = try e.slotMem(i.aux, i.imm) }
            else if (i.op == .iconst) blk: {
                // Its register, if it has one, is held for other users only.
                ty = i.ty;
                break :blk .{ .imm = i.imm };
            } else e.place(v) orelse return e.conf.refuse("a value that found no place");
            try e.push(d, s, ty);
        }
        fn push(e: *Self, d: Place, s: Place, ty: Ty) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = ty };
            e.nm += 1;
        }
        fn fetch(e: *Self, d: u8, s: Place, ty: Ty) !void {
            switch (s) {
                .reg => |x| try e.copy(d, x),
                .imm => |x| try e.movImm(d, ty, x),
                .mem => |x| try e.access(.{ .op = .load, .d = d }, x.base, x.disp),
                .addr => |x| try e.address(d, x.base, x.disp),
            }
        }
        pub fn one(e: *Self, m: emit.Move) !void {
            switch (m.d) {
                .reg => |d| try e.fetch(d, m.s, m.ty),
                .mem => |d| {
                    switch (m.s) {
                        .reg => |s| return e.access(.{ .op = .store, .b = s }, d.base, d.disp),
                        .imm => |x| if (as.fits(x)) return e.access(.{ .op = .store, .imm = x }, d.base, d.disp),
                        else => {},
                    }
                    // By way of a register: r0, or one that is put aside.
                    const t: u8 = if (e.busy) 1 else t0;
                    if (e.busy) try e.aside(.store);
                    try e.fetch(t, m.s, m.ty);
                    try e.access(.{ .op = .store, .b = t }, d.base, d.disp);
                    if (e.busy) try e.aside(.load);
                },
                else => return error.Unsupported,
            }
        }
        fn aside(e: *Self, op: as.Op) !void {
            const m = try e.slotMem(e.spare, 0);
            const x: M = if (op == .store) .{ .op = .store, .d = fp, .b = 1, .off = @intCast(m.disp) } else .{ .op = .load, .d = 1, .b = fp, .off = @intCast(m.disp) };
            try e.out(x);
        }
        fn flush(e: *Self) !void {
            e.busy = false;
            try emit.parallel(e, Target.vec);
            e.busy = false;
        }
        fn place(e: *Self, v: V) ?Place {
            if (e.r.reg[v] != ra.no_reg) return .{ .reg = e.r.reg[v] };
            if (e.r.slot[v] != none) return .{ .mem = e.slotMem(e.r.slot[v], 0) catch return null };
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
                try e.move(p, f.inputs(v)[k]);
            }
        }

        /// d <- a op (b or imm)
        fn arith(e: *Self, op: as.Op, i: *const ir.Inst, d: u8) !void {
            const ty = width(i.ty);
            const a = try e.reg(i.a);
            if (i.b == none) {
                try e.copy(d, a);
                const imm = switch (i.op) {
                    .shl, .shr, .sar => i.imm & (ty.bits() - 1),
                    else => i.imm,
                };
                return e.out(.{ .op = op, .ty = ty, .d = d, .imm = imm });
            }
            const b = try e.reg(i.b);
            if (d == b and d != a) {
                if (!i.op.commutes()) return error.Unsupported;
                return e.out(.{ .op = op, .ty = ty, .d = d, .b = a });
            }
            try e.copy(d, a);
            try e.out(.{ .op = op, .ty = ty, .d = d, .b = b });
        }
        /// There is no branch on this, only on its opposite.
        fn lacks(e: *Self, i: *const ir.Inst, cc: ir.Cc) bool {
            if (i.scale == bits_shared) return cc == .eq;
            const less = switch (cc) {
                .slt, .sle, .ult, .ule => true,
                else => false,
            };
            // Between two registers it is the other way around.
            const imm = if (i.op == .selcc) i.scale != both else i.b == none;
            return less and imm and !e.conf.isa.less;
        }
        /// Skips the next instruction, or jumps to `to`, if what `i` compares is so.
        fn jump(e: *Self, i: *const ir.Inst, cc0: ir.Cc, to: B) !void {
            const shared = i.scale == bits_shared;
            var cc = cc0;
            if (e.lacks(i, cc)) return error.Unsupported;
            const values = i.op == .selcc and i.scale == both;
            const second = if (values) i.c else if (i.op == .selcc) none else i.b;
            var x = try e.reg(if (values) i.b else i.a);
            var y = if (second != none) try e.reg(second) else as.no_reg;
            if (!e.conf.isa.less) switch (cc) {
                .slt, .sle, .ult, .ule => {
                    std.mem.swap(u8, &x, &y);
                    cc = cc.swap();
                },
                else => {},
            };
            try e.out(.{
                .op = if (shared) .jset else as.jump(cc),
                .ty = i.from,
                .d = x,
                .b = y,
                .imm = if (second != none) 0 else i.imm,
                .off = 1,
                .aux = to,
            });
        }
        fn branch(e: *Self, t: *const ir.Inst, not: bool, to: B) !void {
            const cc = if (not) t.cc.invert() else t.cc;
            if (!e.lacks(t, cc)) return e.jump(t, cc, to);
            try e.jump(t, cc.invert(), none);
            try e.out(.{ .op = .ja, .aux = to });
        }
        fn setImm(e: *Self, d: u8, v: V) !void {
            const i = &e.f.insts[v];
            if (i.op == .iconst and as.fits(i.imm)) return e.movImm(d, i.ty, i.imm);
            try e.copy(d, try e.reg(v));
        }
        fn step(e: *Self, i: *const ir.Inst, d: u8) !void {
            const a = try e.reg(i.a);
            if (e.conf.isa.atomics != .none) {
                const c = try e.reg(i.c);
                if (i.flags.mark) return e.out(.{ .op = .addmem, .ty = i.ty, .d = a, .b = c });
                switch (i.op) {
                    .cas => {
                        try e.copy(t0, c);
                        try e.out(.{ .op = .cmpxchg, .ty = i.ty, .d = a, .b = try e.reg(i.b) });
                        try e.copy(d, t0);
                    },
                    else => {
                        try e.copy(d, c);
                        try e.out(.{ .op = if (i.op == .swap) .xchg else .fetchadd, .ty = i.ty, .d = a, .b = d });
                    },
                }
                return;
            }
            try e.out(.{ .op = .load, .ty = i.ty, .d = d, .b = a });
            const c = try e.reg(i.c);
            switch (i.op) {
                .swap => try e.out(.{ .op = .store, .ty = i.ty, .d = a, .b = c }),
                .fetchadd => {
                    try e.copy(t0, d);
                    try e.out(.{ .op = .add, .d = t0, .b = c });
                    try e.out(.{ .op = .store, .ty = i.ty, .d = a, .b = t0 });
                },
                else => {
                    var x = c;
                    var ty = width(i.ty);
                    if (i.ty != .i64 and (i.ty != .i32 or !e.conf.isa.jmp32)) {
                        x = t0;
                        try e.zeros(t0, c, i.ty);
                        ty = .i64;
                    }
                    try e.out(.{ .op = .jne, .ty = ty, .d = d, .b = x, .off = 1 });
                    try e.out(.{ .op = .store, .ty = i.ty, .d = a, .b = try e.reg(i.b) });
                },
            }
        }
        /// d <- the low `from` of a, zeros above.
        fn zeros(e: *Self, d: u8, a: u8, from: Ty) !void {
            if (from == .i32) {
                if (!e.conf.isa.pqr) return e.out(.{ .op = .mov, .ty = .i32, .d = d, .b = a });
                // Its move extends by the sign.
                try e.copy(d, a);
                return e.out(.{ .op = .@"and", .ty = .i32, .d = d, .imm = -1 });
            }
            try e.copy(d, a);
            try e.out(.{ .op = .@"and", .d = d, .imm = if (from == .i8) 0xff else 0xffff });
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            const ty = i.ty;
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot, .br, .brcc, .unreach, .fence => {},
                .iconst => if (d != ra.no_reg) try e.movImm(d, ty, i.imm),
                .sym => try e.out(.{ .op = .lddw, .d = d, .aux = i.aux, .imm = i.imm }),
                .add => if (i.b == none and i.imm == 0 and ty == .i64) try e.copy(d, try e.reg(i.a)) else try e.arith(.add, i, d),
                .sub => try e.arith(.sub, i, d),
                .mul => try e.arith(.mul, i, d),
                .@"and" => try e.arith(.@"and", i, d),
                .@"or" => try e.arith(.@"or", i, d),
                .xor => try e.arith(.xor, i, d),
                .shl => try e.arith(.shl, i, d),
                .shr => try e.arith(.shr, i, d),
                .sar => try e.arith(.sar, i, d),
                .udiv => try e.arith(.div, i, d),
                .urem => try e.arith(.mod, i, d),
                .sdiv => try e.arith(.sdiv, i, d),
                .srem => try e.arith(.smod, i, d),
                .mulhu => try e.arith(.mulhu, i, d),
                .mulhs => try e.arith(.mulhs, i, d),
                .neg, .not => {
                    try e.copy(d, try e.reg(i.a));
                    try e.out(if (i.op == .neg) .{ .op = .neg, .ty = width(ty), .d = d } else .{ .op = .xor, .ty = width(ty), .d = d, .imm = -1 });
                },
                .bswap => {
                    try e.copy(d, try e.reg(i.a));
                    try e.out(.{ .op = .swap, .ty = ty, .d = d });
                },
                .copy, .trunc, .bitcast => try e.copy(d, try e.reg(i.a)),
                .zext => try e.zeros(d, try e.reg(i.a), i.from),
                .sext => {
                    const a = try e.reg(i.a);
                    if (e.conf.isa.v4) return e.out(.{ .op = .movsx, .ty = width(ty), .d = d, .b = a, .off = @intCast(i.from.bits()) });
                    if (i.from == .i32 and e.conf.isa.pqr) return e.out(.{ .op = .mov, .ty = .i32, .d = d, .b = a });
                    try e.copy(d, a);
                    if (i.from == .i32 and e.conf.isa.signed32) return e.out(.{ .op = .add, .ty = .i32, .d = d, .imm = 0 });
                    const n = width(ty).bits() - i.from.bits();
                    try e.out(.{ .op = .shl, .ty = width(ty), .d = d, .imm = n });
                    try e.out(.{ .op = .sar, .ty = width(ty), .d = d, .imm = n });
                },
                .setcc => {
                    const not = e.lacks(i, i.cc);
                    try e.movImm(d, .i32, @intFromBool(!not));
                    try e.jump(i, if (not) i.cc.invert() else i.cc, none);
                    try e.movImm(d, .i32, @intFromBool(not));
                },
                .selcc => {
                    if (e.lacks(i, i.cc)) {
                        // c first, for which b may have to make room.
                        const t: u8 = if (e.r.reg[i.b] == d) t0 else d;
                        try e.setImm(t, i.c);
                        try e.jump(i, i.cc.invert(), none);
                        try e.setImm(t, i.b);
                        return e.copy(d, t);
                    }
                    try e.setImm(d, i.b);
                    try e.jump(i, i.cc, none);
                    try e.setImm(d, i.c);
                },
                .load => try e.memory(.{ .op = .load, .ty = ty, .d = d }, i),
                .store => {
                    const x = &f.insts[i.c];
                    if (x.op == .slot) return e.conf.refuse("storing the address of a variable");
                    const m: M = if (Target.isDirect(f, v, 2)) .{ .op = .store, .ty = ty, .imm = ir.signExtend(x.imm, 32) } else .{ .op = .store, .ty = ty, .b = try e.reg(i.c) };
                    try e.memory(m, i);
                },
                .lea => {
                    const s = &f.insts[i.a];
                    if (s.op != .slot or i.b != none) return error.Unsupported;
                    const m = try e.slotMem(s.aux, s.imm + i.imm);
                    try e.address(d, m.base, m.disp);
                },
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = try e.slotMem(e.r.slot[i.aux], 0) }, .ty = .i64 }),
                .spill => try e.one(.{ .d = .{ .mem = try e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = .i64 }),
                .call => {
                    const c = f.call(v);
                    const ar = f.args(v);
                    // A number instead of an address: the system's function of that number.
                    const number: ?i64 = if (i.a == none or f.insts[i.a].op != .iconst or !as.fits(f.insts[i.a].imm)) null else f.insts[i.a].imm;
                    if (number != null and !e.conf.isa.numbers) return e.conf.refuse("a call of a constant address");
                    // Those on the stack first: they may need r0 on the way, where the address
                    // of the function goes in the end.
                    for ([_]bool{ true, false }) |stack| {
                        var k: usize = 0;
                        while (k < ar.len) : (k += 2) {
                            const loc: ir.Loc = @bitCast(ar[k + 1]);
                            if ((loc.kind == .stack) != stack) continue;
                            try e.move(if (stack) .{ .mem = .{ .base = fp, .disp = @intCast(loc.n) } } else .{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k]);
                        }
                        // Inline assembly may want something in r0.
                        if (!stack) for (0..ar.len / 2) |q| if (ar[2 * q + 1] == ir.Loc.gp(t0)) {
                            e.held = true;
                        };
                        if (!stack and i.a != none and number == null) {
                            try e.move(.{ .reg = t0 }, i.a);
                            e.held = true;
                        }
                        try e.flush();
                        e.held = false;
                    }
                    try e.out(if (number) |x| .{ .op = .syscall, .imm = x } else if (i.a != none) .{ .op = .call_reg, .d = t0 } else .{ .op = .call, .aux = i.aux });
                    if (e.place(v)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.ret[0]) }, .i64);
                    if (i.next != none and f.insts[i.next].op == .callres) {
                        if (e.place(i.next)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.ret[1]) }, .i64);
                    }
                    try e.flush();
                },
                .swap, .fetchadd, .cas => try e.step(i, d),
                // Nobody keeps the way back where a program could see it.
                .frame => if (i.imm == 0) try e.movImm(d, .i64, 0) else try e.copy(d, fp),
                .ret => {
                    const ar = f.rets(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) try e.move(.{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k]);
                    try e.flush();
                    try e.out(.{ .op = .exit });
                },
                .trap => switch (e.conf.trap) {
                    .none => return error.Unsupported,
                    .number => |x| try e.out(.{ .op = .syscall, .imm = x }),
                    .symbol => |x| {
                        if (e.conf.checked) try e.movImm(1, .i64, 0);
                        try e.out(.{ .op = .call, .aux = x });
                    },
                    .exit => {
                        try e.movImm(0, .i64, 0);
                        try e.out(.{ .op = .exit });
                    },
                },
                else => return e.conf.refuse(@tagName(i.op)),
            }
        }
    };
}

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !void {
    const mark = s.pos;
    defer s.pos = mark;
    // Values that live on the stack may have to change places there; or arguments, by way of it.
    var spare: u32 = 0;
    const wanted = for (r.slot[0..f.n]) |x| {
        if (x != none) break true;
    } else conf.checked and for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (f.insts[v].op != .call) continue;
            if (f.insts[v].a != none) break;
            const ar = f.args(v);
            const taken = for (0..ar.len / 2) |q| {
                if (ar[2 * q + 1] == ir.Loc.gp(t0)) break true;
            } else false;
            if (taken) break;
        }
        if (v != none) break true;
    } else false;
    if (wanted) {
        spare = try f.newSlot(8, 3);
        f.slots[spare].used = true;
    }
    var incoming: u32 = 0;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) if (f.insts[v].op == .param) {
            const loc: ir.Loc = @bitCast(f.insts[v].aux);
            if (loc.kind == .stack) incoming = @max(incoming, loc.n + 8);
        };
    }
    // Outgoing arguments go to the callee's frame, not to this one's; or they are the lower end
    // of this one.
    var outgoing: u32 = 0;
    if (conf.isa.bump) for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) if (f.insts[v].op == .call) {
            outgoing = @max(outgoing, f.call(v).stack_size);
        };
    };
    f.out_args = 0;
    const lay = try emit.layout(f, r);
    if (lay.need > conf.@"align") return conf.refuse("a variable with a greater alignment than the stack's");
    const size = std.mem.alignForward(u32, lay.size, @max(8, lay.need));
    const below = std.mem.alignBackward(u32, f.out_args, @max(8, lay.need));
    const bump = if (conf.isa.bump) std.mem.alignForward(u32, size - below + outgoing, 64) else 0;
    if ((if (conf.isa.bump) bump else size - below + incoming) > conf.frame) return conf.refuse(if (conf.frame == 4096) "more than 4096 bytes of variables on the stack" else "more variables on the stack than a frame has room for");

    var e: E(@TypeOf(sink)) = .{
        .f = f,
        .r = r,
        .conf = conf,
        .sink = sink,
        .moves = try s.take(emit.Move, lay.max_moves),
        .size = @as(i64, size) - bump,
        .bump = bump,
        .spare = spare,
    };
    f.slots_at = .{ .reg = fp, .off = -e.size };
    f.frame_at = .{ .reg = fp };
    const fwd = try emit.forward(f, s, &e);
    for (f.rpo[0..f.nr], 0..) |b, k| {
        if (fwd[b] != b) continue;
        try sink.label(b);
        if (b == 0) {
            if (bump != 0) try e.out(.{ .op = .add, .d = fp, .imm = -@as(i64, bump) });
            var v = f.blocks[0].first;
            while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                const loc: ir.Loc = @bitCast(f.insts[v].aux);
                try e.push(p, if (loc.kind == .stack)
                    .{ .mem = .{ .base = fp, .disp = @as(i32, @intCast(loc.n)) + if (conf.isa.bump) @as(i32, @intCast(bump)) else -@as(i32, @intCast(conf.frame)) } }
                else
                    .{ .reg = ra.regOf(Target, f.insts[v].aux) }, .i64);
            }
            try e.flush();
        }
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (f.insts[v].loc != 0) e.loc = f.insts[v].loc;
            try e.inst(v);
        }
        const t = &f.insts[f.term(b)];
        if (t.op != .br and t.op != .brcc) continue;
        var next: B = none;
        for (f.rpo[k + 1 .. f.nr]) |q| if (fwd[q] == q) {
            next = q;
            break;
        };
        const s0 = fwd[f.blocks[b].succ[0]];
        if (t.op == .br) {
            try e.edge(b, f.blocks[b].succ[0]);
            try e.flush();
            if (s0 != next) try e.out(.{ .op = .ja, .aux = s0 });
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
            if (s1 != next) try e.out(.{ .op = .ja, .aux = s1 });
        }
    }
    // A function ends in a way out, even behind a call that never comes back.
    if (e.last != .exit and e.last != .ja) {
        if (conf.checked) try e.movImm(0, .i64, 0);
        try e.out(.{ .op = .exit });
    }
}

/// A sink that makes the bytes, 8 to a word. Symbols are left to the caller: `refs` says where.
pub const Words = struct {
    isa: as.Isa = .{},
    /// By symbol: how many places its call takes instead of one, where that is not 0xffff: inline
    /// assembly. The caller fills them.
    sizes: []const u16 = &.{},
    w: []u64,
    n: u32 = 0,
    labels: []u32, // per block, `none` at first
    jumps: []Jump,
    nj: usize = 0,
    refs: []Ref,
    nr: usize = 0,
    /// By `at`; a place may follow itself. Empty: not wanted.
    lines: []Line = &.{},
    nl: usize = 0,

    /// The instructions from here on come from there: see `ir.Inst.loc`.
    pub const Line = struct { at: u32, loc: u32 };
    pub const Jump = struct { at: u32, m: M };
    /// `m.op` is lddw (the address of the symbol + imm) or call.
    pub const Ref = struct { at: u32, m: M };

    fn word(p: *Words, x: u64) Error!void {
        if (p.n == p.w.len) return error.NoSpace;
        p.w[p.n] = x;
        p.n += 1;
    }
    pub fn label(p: *Words, b: B) Error!void {
        p.labels[b] = p.n;
    }
    pub fn inst(p: *Words, m0: M) Error!void {
        var m = m0;
        if (p.lines.len != 0 and m.loc != 0 and (p.nl == 0 or p.lines[p.nl - 1].loc != m.loc)) {
            if (p.nl == p.lines.len) return error.NoSpace;
            p.lines[p.nl] = .{ .at = p.n, .loc = m.loc };
            p.nl += 1;
        }
        if (m.aux != none) {
            if (m.op.isJump()) {
                if (p.nj == p.jumps.len) return error.NoSpace;
                p.jumps[p.nj] = .{ .at = p.n, .m = m };
                p.nj += 1;
                return p.word(0);
            }
            if (p.nr == p.refs.len) return error.NoSpace;
            p.refs[p.nr] = .{ .at = p.n, .m = m };
            p.nr += 1;
            if (m.op == .call and m.aux < p.sizes.len and p.sizes[m.aux] != 0xffff) {
                for (0..p.sizes[m.aux]) |_| try p.word(0);
                return;
            }
            m.imm = 0;
        }
        try p.word(try as.encode(m, p.isa));
        if (m.op == .lddw) try p.word(as.rest(m, p.isa));
    }
    pub fn finish(p: *Words) Error!void {
        for (p.jumps[0..p.nj]) |j| {
            var m = j.m;
            const far = @as(i64, p.labels[m.aux]) - j.at - 1;
            if (m.op == .ja and p.isa.v4 and !nearby(far)) {
                m.op = .jal;
                m.imm = far;
            } else m.off = std.math.cast(i32, far) orelse return error.Unsupported;
            p.w[j.at] = try as.encode(m, p.isa);
        }
    }
};
