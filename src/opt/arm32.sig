//! ARM with registers of 32 bits, as A32 and as Thumb-2: what comes before instruction
//! selection (floats and 64-bit integers for a processor that lacks them), the selection, what
//! the register allocator has to know, and the output as arm32_asm.sig's instructions.
//! The order of the steps is that of arm64.sig.
//!
//! From ARMv6 on, and Thumb-2 (ARMv7, ARMv8-M mainline). Loads and stores of integers may be
//! unaligned. With the highest byte first (`Func.big`) there is no NEON. The small processors that have no Thumb-2 (`Config.thumb1`) are in
//! arm32_thumb1.sig from the selection on.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const loops = @import("loops.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
const split64 = @import("split64.sig");
pub const softfloat = @import("softfloat32.sig");
pub const as = @import("arm32_asm.sig");
pub const thumb1 = @import("arm32_thumb1.sig");
pub const vector = @import("arm32_vector.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const Loc = ir.Loc;
const V = ir.V;
const B = ir.B;
const M = as.M;
const none = ir.none;
const Place = emit.Place;

const sp = as.sp;
const lr = as.lr;
const pc = as.pc;
const vec = as.vec;
/// For far addresses, large constants, quotients; no value lives there.
const t0 = 12;
/// A second one. The return address is there, so a function that uses it saves that first.
const t1 = lr;
const quad = as.quad;
/// No register: 8 bytes of the frame, or 16 with NEON, for copies in a circle.
const circle = 63;

pub const Fpu = enum { none, single, double };

pub const Config = struct {
    /// Registers a function must give back as it found them.
    saved_gp: u32 = 0x0ff0,
    saved_sse: u32 = 0xff00,
    thumb: bool = false,
    /// Thumb without Thumb-2: ARMv6-M, or ARMv8-M baseline with `base8`. Wants `thumb` and no
    /// `fpu`; `v7` and `narrow_atomics` mean nothing then. What a load or store reads has to be
    /// at a multiple of its size.
    thumb1: bool = false,
    base8: bool = false,
    /// movw, movt, mls, rbit (ARMv6T2, ARMv7).
    v7: bool = true,
    /// Exclusive loads and stores of 8 and 16 bits (ARMv6K, ARMv7). Else `sync` has to know them.
    narrow_atomics: bool = true,
    /// Functions for atomic operations that the processor has no instructions for.
    sync: ?*const Sync = null,
    /// udiv and sdiv.
    hdiv: bool = false,
    /// Constants in vmov (VFPv3).
    vfp3: bool = true,
    /// vfma (VFPv4).
    fma: bool = false,
    /// Rounding to whole numbers (ARMv8).
    round: bool = false,
    fpu: Fpu = .double,
    /// Vectors of 16 bytes, in q8 to q15, which every call destroys. Wants `fpu` double.
    neon: bool = false,
    /// A frame record even where nothing needs it.
    frame: bool = false,
    /// The function has variable arguments: the prologue stores r0 to r3 right below the arguments
    /// on the stack, and `frame` with imm 2 is where they begin.
    varargs: bool = false,
    /// Nothing but inline assembly: no frame, and no return either.
    naked: bool = false,
    /// A large frame touches each of its pages in turn, so that a full stack is noticed.
    probe: bool = false,
    /// Without udiv and sdiv: the library's functions. The remainder comes in r1.
    udiv: u32 = none, // __aeabi_uidiv
    sdiv: u32 = none, // __aeabi_idiv
    udivmod: u32 = none, // __aeabi_uidivmod
    sdivmod: u32 = none, // __aeabi_idivmod
    /// Registers a library function may change.
    lib_gp: u32 = 0x500f,
    lib_sse: u32 = 0x00ff00ff,
    /// Needed unless `fpu` is double.
    soft: ?*const softfloat.Lib = null,

    fn fp(c: *const Config) u8 {
        return if (c.thumb) 7 else 11;
    }
};
const Conf = Config;

/// Symbols of functions for 1, 2 and 4 bytes; each gives back what was there before, and nobody
/// gets in between. The address is in r0 and the value in r1; for `cas` what is expected is in r1
/// and the new value in r2.
pub const Sync = struct {
    swap: [3]u32 = @splat(none), // __sync_lock_test_and_set_N
    fetchadd: [3]u32 = @splat(none), // __sync_fetch_and_add_N
    cas: [3]u32 = @splat(none), // __sync_val_compare_and_swap_N
};
/// Where a `ret` that jumps to another function has its target's address (`imm` 2).
pub const tail: u32 = Loc.gp(t0);

/// Everything after the machine-independent passes. `sink` has label(block) and inst(M).
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    try narrow(f, s, conf);
    if (conf.thumb1) return thumb1.generate(f, s, conf, sink);
    try select(f, s, conf);
    if (conf.neon) try unaligned(f, s);
    const ns = f.ns;
    const r = try ra.For(Target).run(f, s, conf);
    spilled(f, ns);
    try run(f, s, conf, &r, sink);
}

/// Vectors on the stack, in the slots from `ns` on that the register allocator made: aligned as the
/// stack is, or every function that spills one had to align it further.
pub fn spilled(f: *Func, ns: u32) void {
    for (f.slots[ns..f.ns]) |*x| x.log2_align = @min(x.log2_align, 3);
}

/// Slots that nothing names any more (the vectorizer's) ask for nothing.
fn unaligned(f: *Func, s: *Scratch) Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    const named = try s.fill(bool, f.ns, false);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) if (p.* != none and f.insts[p.*].op == .slot) {
                named[f.insts[p.*].aux] = true;
            };
        }
    }
    for (named, f.slots[0..f.ns]) |x, *slot| if (!x) {
        slot.log2_align = @min(slot.log2_align, 3);
    };
}

/// Only types the processor has. Needs cfg.analyze.
pub fn narrow(f: *Func, s: *Scratch, conf: Config) Error!void {
    if (f.ptr != .i32) return error.Unsupported;
    if (conf.thumb1) {
        if (!conf.thumb or conf.fpu != .none) return error.Unsupported;
    } else if (conf.thumb and !conf.v7) return error.Unsupported;
    if (conf.neon and (conf.fpu != .double or f.big)) return error.Unsupported;
    if (conf.fpu != .double) try softfloat.run(f, conf.soft orelse return error.Unsupported);
    try places(f);
    try split64.run(f, s);
    // Library functions for halves take floats in general registers too.
    try places(f);
}

// Floats at the places a convention gives them.

/// The register s`k`, or null.
fn single(loc: u32) ?u32 {
    const l: Loc = @bitCast(loc);
    return if (l.kind == .sse and l.n >= 32 and l.n < 64) l.n - 32 else null;
}
fn inGeneral(loc: u32) bool {
    return @as(Loc, @bitCast(loc)).kind == .gp;
}

/// Where the lower and the upper half of a double are whose first register is `loc`: as in memory.
fn halvesAt(f: *const Func, loc: u32) Error![2]u32 {
    const next = try split64.upper(loc);
    return if (f.big) .{ next, loc } else .{ loc, next };
}

/// `Loc.sse(32 + k)` is the register s`k`. Values have whole d registers here, so what shares
/// one is packed into it; and floats in general registers become integers.
fn places(f: *Func) Error!void {
    var at: [32]V = @splat(none);
    var v = f.blocks[0].first;
    while (v != none) {
        const nx = f.insts[v].next;
        const i = f.insts[v];
        if (i.op == .param and i.ty.isSse()) {
            if (single(i.aux)) |k| {
                if (i.ty != .f32) return error.Unsupported;
                at[k] = v;
            } else if (inGeneral(i.aux)) {
                const two: [2]u32 = if (i.ty == .f32) .{ i.aux, none } else try halvesAt(f, i.aux);
                const lo = try f.make(.{ .op = .param, .ty = .i32, .aux = two[0] });
                f.linkFirst(0, lo);
                if (i.ty == .f32) {
                    turn(f, v, .{ .op = .bitcast, .ty = .f32, .from = .i32, .a = lo });
                } else {
                    const hi = try f.make(.{ .op = .param, .ty = .i32, .aux = two[1] });
                    f.linkFirst(0, hi);
                    turn(f, v, .{ .op = .pack, .ty = .f64, .from = .i32, .a = lo, .b = hi });
                }
            }
        }
        v = nx;
    }
    for (0..16) |k| {
        const lo = at[2 * k];
        const hi = at[2 * k + 1];
        if (hi == none) {
            if (lo != none) f.insts[lo].aux = Loc.sse(@intCast(k));
            continue;
        }
        const d = try f.make(.{ .op = .param, .ty = .f64, .aux = Loc.sse(@intCast(k)) });
        f.linkFirst(0, d);
        if (lo != none) turn(f, lo, .{ .op = .unpack, .ty = .f32, .from = .f64, .a = d, .imm = 0 });
        turn(f, hi, .{ .op = .unpack, .ty = .f32, .from = .f64, .a = d, .imm = 1 });
    }

    for (f.rpo[0..f.nr]) |b| {
        v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            defer v = nx;
            const op = f.insts[v].op;
            if (op != .call and op != .ret) continue;
            const old = if (op == .call) f.args(v) else f.rets(v);
            var special = false;
            for (0..old.len / 2) |k| {
                const loc = old[2 * k + 1];
                if (single(loc) != null or (inGeneral(loc) and f.typeOf(old[2 * k]).isSse())) special = true;
            }
            if (special) {
                const head: u32 = if (op == .call) ir.Call.words else 1;
                const new = try f.newExtra(head + 2 * @as(u32, @intCast(old.len)));
                const n = try sent(f, v, old, f.extra[new + head ..][0 .. 2 * old.len]);
                if (op == .call) {
                    @memcpy(f.extra[new..][0..head], f.extra[f.insts[v].info..][0..head]);
                    f.insts[v].info = new;
                    f.call(v).nargs = n;
                } else {
                    f.extra[new] = n;
                    f.insts[v].aux = new;
                }
            }
            if (op == .call) try got(f, v);
        }
    }
}
fn sent(f: *Func, v: V, old: []const u32, new: []u32) Error!u32 {
    var n: u32 = 0;
    for (0..old.len / 2) |k| {
        const x = old[2 * k];
        const loc = old[2 * k + 1];
        const ty = f.typeOf(x);
        var y = x;
        var to = loc;
        if (single(loc)) |r| {
            if (ty != .f32) return error.Unsupported;
            var other: V = none;
            for (0..old.len / 2) |j| if (single(old[2 * j + 1])) |q| {
                if (q == r ^ 1) other = old[2 * j];
            };
            if (r & 1 != 0 and other != none) continue; // goes with the other
            to = Loc.sse(r >> 1);
            if (r & 1 != 0) other = x;
            if (other != none) y = try f.before(v, .{ .op = .pack, .ty = .f64, .from = .f32, .a = x, .b = other });
        } else if (inGeneral(loc) and ty.isSse()) {
            if (ty == .f32) {
                y = try f.before(v, .{ .op = .bitcast, .ty = .i32, .from = .f32, .a = x });
            } else {
                const two = try halvesAt(f, loc);
                y = try f.before(v, .{ .op = .unpack, .ty = .i32, .from = .f64, .a = x, .imm = 0 });
                to = two[0];
                new[2 * n] = try f.before(v, .{ .op = .unpack, .ty = .i32, .from = .f64, .a = x, .imm = 1 });
                new[2 * n + 1] = two[1];
                n += 1;
            }
        }
        new[2 * n] = y;
        new[2 * n + 1] = to;
        n += 1;
    }
    return n;
}
/// What a call returns.
fn got(f: *Func, v: V) Error!void {
    const c = f.call(v);
    const ty = f.insts[v].ty;
    if (single(c.ret[0]) == null) if (single(c.ret[1])) |r| {
        // Behind another whole register: only its own lower half can be meant.
        if (r & 1 != 0) return error.Unsupported;
        c.ret[1] = Loc.sse(r >> 1);
    };
    if (!ty.isSse()) return;
    if (single(c.ret[0]) != null and c.more[0] != none) return gotMany(f, v);
    const nx = f.insts[v].next;
    const second: V = if (nx != none and f.insts[nx].op == .callres) nx else none;
    if (single(c.ret[0])) |r| {
        if (ty != .f32 or r & 1 != 0) return error.Unsupported;
        c.ret[0] = Loc.sse(r >> 1);
        if (c.ret[1] == none) return;
        if (single(c.ret[1]) != r + 1) return error.Unsupported;
        c.ret[1] = none;
        f.insts[v].ty = .f64;
        if (second != none) turn(f, second, .{ .op = .unpack, .ty = .f32, .from = .f64, .a = v, .imm = 1 });
        const lo = try f.make(.{ .op = .unpack, .ty = .f32, .from = .f64, .a = v, .imm = 0, .loc = f.insts[v].loc });
        f.linkAfter(v, lo);
        rename(f, v, lo, second);
        return;
    }
    if (!inGeneral(c.ret[0])) return;
    if (second != none or c.ret[1] != none) return error.Unsupported;
    f.insts[v].ty = .i32;
    const loc = f.insts[v].loc;
    if (ty == .f32) {
        const x = try f.make(.{ .op = .bitcast, .ty = .f32, .from = .i32, .a = v, .loc = loc });
        f.linkAfter(v, x);
        return rename(f, v, x, none);
    }
    c.ret = try halvesAt(f, c.ret[0]);
    const hi = try f.make(.{ .op = .callres, .ty = .i32, .a = v, .loc = loc });
    f.linkAfter(v, hi);
    const x = try f.make(.{ .op = .pack, .ty = .f64, .from = .i32, .a = v, .b = hi, .loc = loc });
    f.linkAfter(hi, x);
    rename(f, v, x, hi);
}
/// Three or four f32, from s0 on: two of them are the halves of each f64 that is a result then.
fn gotMany(f: *Func, v: V) Error!void {
    const c = f.call(v);
    const loc = f.insts[v].loc;
    var n: u32 = 0;
    while (n < ir.Call.max_results and c.place(n) != none) : (n += 1) if (single(c.place(n)) != n) return error.Unsupported;
    if (n > 4 or f.insts[v].ty != .f32) return error.Unsupported;
    const hi = try f.make(.{ .op = .callres, .ty = .f64, .a = v, .loc = loc });
    const first = try f.make(.{ .op = .unpack, .ty = .f32, .from = .f64, .a = v, .imm = 0, .loc = loc });
    rename(f, v, first, none);
    var x = f.insts[v].next;
    while (x != none and f.insts[x].op == .callres) : (x = f.insts[x].next) {
        const k = f.insts[x].imm + 1;
        turn(f, x, .{ .op = .unpack, .ty = .f32, .from = .f64, .a = if (k < 2) v else hi, .imm = k & 1 });
    }
    f.insts[v].ty = .f64;
    f.linkAfter(v, hi);
    f.linkAfter(hi, first);
    c.ret = .{ Loc.sse(0), Loc.sse(1) };
    c.more = @splat(none);
}
/// Everybody else reads `to` for `from`.
fn rename(f: *Func, from: V, to: V, but: V) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (v == to or v == but) continue;
            var k: u32 = 0;
            while (f.operand(v, k)) |x| : (k += 1) if (x.* == from) {
                x.* = to;
            };
        }
    }
}
/// `v` does what `i` says from now on.
pub fn turn(f: *Func, v: V, i: ir.Inst) void {
    const o = &f.insts[v];
    const block, const prev, const next, const loc = .{ o.block, o.prev, o.next, o.loc };
    o.* = i;
    o.block = block;
    o.prev = prev;
    o.next = next;
    o.loc = loc;
}

/// What the allocator asks.
pub const Target = struct {
    pub const Config = Conf;
    pub const regs = 64;
    pub const vec = as.vec;
    pub const fixed = [_]u8{ t0, t1, sp, pc };

    pub fn allowed(g: u32, ty: Ty) bool {
        if (g < 16) return true;
        return if (ty.isVec()) g >= quad and g < quad + 8 else g >= as.vec and g < quad;
    }
    /// The upper registers have no short instructions in Thumb.
    pub fn costly(g: usize) bool {
        return g >= 8 and g < 16;
    }
    /// Operands read after the result's register, or those a call destroys, have been written.
    pub fn isLate(f: *const Func, v: V, k: u32, _: Conf) bool {
        return switch (f.insts[v].op) {
            .swap, .fetchadd, .cas => true,
            .fma => k <= 1,
            .fmin, .fmax => f.insts[v].ty.isVec() and k <= 1,
            .blend => k >= 1,
            .machine => k >= 1 and vector.isTied(f.insts[v].imm),
            .call => k == 0,
            // The target of a jump to another function, whose arguments are in place by then.
            .ret => f.insts[v].imm == 2 and k + 1 == f.rets(v).len / 2,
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
            .call => k > 0,
            // One instruction in either set.
            .selcc => k > 0 and d.imm > -257 and d.imm < 256,
            else => false,
        };
    }
    pub fn constraints(r: *ra.Ra, conf: Conf) Error!void {
        const f = r.f;
        if (record(f, conf)) @memset(r.busy[conf.fp()], ~@as(u64, 0));
        for (f.rpo[0..f.nr]) |b| {
            const w = ra.freq(f, b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                switch (i.op) {
                    .copy, .trunc, .zext, .pack, .blend => tie(r, v, i.a, w),
                    .bitcast, .unpack => if (i.ty.isSse() == i.from.isSse()) tie(r, v, i.a, w),
                    .selcc => {
                        tie(r, v, i.b, w);
                        tie(r, v, i.c, w);
                    },
                    .fma => tie(r, v, i.c, w),
                    .machine => if (vector.isTied(i.imm)) tie(r, v, i.a, w),
                    .ret => if (i.imm == 2) for (0..4) |g| r.hold(@intCast(g), .{ .start = r.pos[v] + ra.late, .end = r.pos[v] + ra.late, .next = 0 }),
                    .memcpy, .memmove, .memset => return error.Unsupported,
                    else => {},
                }
            }
        }
    }
    fn tie(r: *ra.Ra, v: V, x: V, w: f32) void {
        r.addTie(v, x, 0, w);
        r.addTie(x, v, 0, w);
    }
};

/// The function has a frame pointer.
pub fn record(f: *const Func, conf: Conf) bool {
    if (conf.naked) return false;
    if (conf.frame or conf.varargs) return true;
    for (f.slots[0..f.ns]) |x| if (x.log2_align > 3) return true;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) if (f.insts[v].op == .frame) return true;
    }
    return false;
}

// Selection.

/// An operand's shift by a constant travels in `scale` (how far) and `from` (which way) of
/// add, sub, and, or, xor and cmpf.
const Way = struct {
    const lsl: Ty = .void;
    const lsr: Ty = .i8;
    const asr: Ty = .i16;
};

pub fn select(f: *Func, s: *Scratch, conf: Conf) Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    try sel.prepare(f);
    try expand(f, conf);
    try legal(f, conf);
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
    try tidy(f, uses);
}
/// What selection has left without a use goes, and stack addresses get a register where an
/// instruction wants one.
pub fn tidy(f: *Func, uses: []u32) Error!void {
    @memset(uses, 0);
    sel.count(f, uses);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].last;
        while (v != none) {
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            if (uses[v] == 0 and (i.op.isPure() or i.op == .setcc or i.op == .selcc or (i.op == .load and !i.flags.@"volatile"))) {
                sel.drop(f, v, uses);
            }
            v = pv;
        }
    }
    // Flags nobody reads, from the back: those of an upper half read those of the lower.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].last;
        while (v != none) {
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            switch (i.op) {
                .cmpf, .testf, .fcmpf, .sbcf, .addf, .subf => {
                    var u = i.next;
                    while (u != none and quiet(f.insts[u].op)) u = f.insts[u].next;
                    if (u == none or !reads(&f.insts[u])) switch (i.op) {
                        .addf => i.op = .add,
                        .subf => i.op = .sub,
                        else => f.remove(v),
                    };
                },
                else => {},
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
                const c = try f.make(.{ .op = .lea, .ty = .i32, .a = x });
                f.linkBefore(at, c);
                f.operand(v, k).?.* = c;
            }
        }
    }
}
/// Its instructions leave the flags alone, and may stand between them and their reader.
pub fn quiet(op: ir.Op) bool {
    return switch (op) {
        .iconst, .sym, .lea, .reload, .spill, .nop, .slot => true,
        else => false,
    };
}
pub fn reads(i: *const ir.Inst) bool {
    return switch (i.op) {
        .setcc, .selcc, .brcc, .sbcf => true,
        .adc, .sbb => i.c == none,
        else => false,
    };
}

/// The atomic operation `v` becomes a call of the library.
pub fn synchronized(f: *Func, v: V, conf: Conf) Error!void {
    const i = f.insts[v];
    const lib = conf.sync orelse return error.Unsupported;
    const k: usize = switch (i.ty) {
        .i8 => 0,
        .i16 => 1,
        .i32 => 2,
        else => return error.Unsupported,
    };
    const sym = switch (i.op) {
        .swap => lib.swap[k],
        .fetchadd => lib.fetchadd[k],
        else => lib.cas[k],
    };
    if (sym == none) return error.Unsupported;
    var x = [2]V{ i.c, i.b };
    const n: u32 = if (i.op == .cas) 2 else 1;
    // Arguments are whole registers.
    if (i.ty != .i32) for (x[0..n]) |*y| {
        y.* = try f.before(v, .{ .op = .zext, .ty = .i32, .from = i.ty, .a = y.* });
    };
    const at = try f.newExtra(ir.Call.words + 2 * (1 + n));
    turn(f, v, .{ .op = .call, .ty = i.ty, .aux = sym, .info = at });
    f.call(v).* = .{
        .gp_clobber = conf.lib_gp,
        .sse_clobber = conf.lib_sse,
        .ret = .{ Loc.gp(0), none },
        .stack_size = 0,
        .noreturn_ = 0,
        .nargs = 1 + n,
    };
    const ar = f.args(v);
    ar[0..4].* = .{ i.a, Loc.gp(0), x[0], Loc.gp(1) };
    if (n == 2) ar[4..6].* = .{ x[1], Loc.gp(2) };
    f.has_call = true;
}

/// The division `v` becomes a call of the library.
pub fn divided(f: *Func, v: V, conf: Conf) Error!void {
    const i = f.insts[v];
    if (i.ty != .i32) return error.Unsupported;
    const rem = i.op == .urem or i.op == .srem;
    const signed = i.op == .sdiv or i.op == .srem;
    const sym = if (rem) (if (signed) conf.sdivmod else conf.udivmod) else if (signed) conf.sdiv else conf.udiv;
    if (sym == none) return error.Unsupported;
    const y = if (i.b != none) i.b else try f.iconst(v, .i32, i.imm);
    const at = try f.newExtra(ir.Call.words + 4);
    turn(f, v, .{ .op = .call, .ty = .i32, .aux = sym, .info = at });
    f.call(v).* = .{
        .gp_clobber = conf.lib_gp,
        .sse_clobber = conf.lib_sse,
        .ret = .{ Loc.gp(if (rem) 1 else 0), none },
        .stack_size = 0,
        .noreturn_ = 0,
        .nargs = 2,
    };
    f.args(v)[0..4].* = .{ i.a, Loc.gp(0), y, Loc.gp(1) };
    f.has_call = true;
}

/// Operations this processor needs several instructions or the library for.
fn expand(f: *Func, conf: Conf) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = f.insts[v];
            switch (i.op) {
                .popcnt => {
                    if (i.ty != .i32) return error.Unsupported;
                    // Sums of 1, 2, 4 and 8 bits next to each other, then all four bytes.
                    const h = struct {
                        fn by(g: *Func, at: V, op: ir.Op, x: V, k: i64) Error!V {
                            return g.before(at, .{ .op = op, .ty = .i32, .a = x, .imm = ir.signExtend(k, 32) });
                        }
                        fn two(g: *Func, at: V, op: ir.Op, x: V, y: V) Error!V {
                            return g.before(at, .{ .op = op, .ty = .i32, .a = x, .b = y });
                        }
                    };
                    var x = try h.two(f, v, .sub, i.a, try h.by(f, v, .@"and", try h.by(f, v, .shr, i.a, 1), 0x5555_5555));
                    x = try h.two(f, v, .add, try h.by(f, v, .@"and", x, 0x3333_3333), try h.by(f, v, .@"and", try h.by(f, v, .shr, x, 2), 0x3333_3333));
                    x = try h.by(f, v, .@"and", try h.two(f, v, .add, x, try h.by(f, v, .shr, x, 4)), 0x0f0f_0f0f);
                    x = try h.by(f, v, .mul, x, 0x0101_0101);
                    turn(f, v, .{ .op = .shr, .ty = .i32, .a = x, .imm = 24 });
                },
                .udiv, .sdiv, .urem, .srem => if (!conf.hdiv) try divided(f, v, conf),
                .fptosi => if (!i.ty.isSse()) {
                    // The number appears in a float register.
                    const x = try f.before(v, .{ .op = .fptosi, .ty = .f32, .from = i.from, .a = i.a });
                    if (i.ty == .i32) {
                        turn(f, v, .{ .op = .bitcast, .ty = .i32, .from = .f32, .a = x });
                    } else {
                        const y = try f.before(v, .{ .op = .bitcast, .ty = .i32, .from = .f32, .a = x });
                        turn(f, v, .{ .op = .trunc, .ty = i.ty, .from = .i32, .a = y });
                    }
                },
                .sitofp => if (i.from != .i32) return error.Unsupported,
                .swap, .fetchadd, .cas => if (i.ty != .i32 and !conf.narrow_atomics) try synchronized(f, v, conf),
                .fma => if (!conf.fma) return error.Unsupported,
                .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax, .fcmp, .fneg, .fabs, .fsqrt, .fpext, .fptrunc => {
                    // `softfloat` has left only what the processor does.
                    if (conf.fpu == .none or (conf.fpu == .single and (i.ty == .f64 or i.from == .f64))) return error.Unsupported;
                },
                .fround => if (!conf.round) return error.Unsupported,
                .machine => if (!conf.neon or !vector.known(i.imm)) return error.Unsupported,
                else => {},
            }
            const ty = f.typeOf(v);
            if (ty == .i64 or (ty.isVec() and (!conf.neon or ty.size() != 16)) or (conf.fpu == .none and ty.isSse())) return error.Unsupported;
        }
    }
}

/// What this block has computed already, for `legal`.
pub const Known = struct {
    v: [16]V = @splat(none),
    n: usize = 0,

    pub fn get(k: *Known, f: *Func, at: V, i: ir.Inst) Error!V {
        for (k.v) |v| if (v != none) {
            const x = &f.insts[v];
            if (x.op == i.op and x.ty == i.ty and x.a == i.a and x.b == i.b and x.scale == i.scale and x.imm == i.imm) return v;
        };
        const v = try f.before(at, i);
        k.v[k.n % k.v.len] = v;
        k.n += 1;
        return v;
    }
    fn has(k: *const Known, f: *const Func, a: V, b: V, scale: u8) bool {
        for (k.v) |v| if (v != none) {
            const x = &f.insts[v];
            if (x.op == .lea and x.a == a and x.b == b and x.scale == scale and x.imm == 0) return true;
        };
        return false;
    }
    pub fn con(k: *Known, f: *Func, at: V, ty: Ty, x: i64) Error!V {
        return k.get(f, at, .{ .op = .iconst, .ty = ty, .imm = ir.signExtend(x, ty.bits()), .flags = .{ .mark = true } });
    }
};

/// The constant of a comparison.
fn flagFits(x: i64, thumb: bool) bool {
    return as.fits(x, thumb) or as.negFits(x, thumb);
}

/// Every address and constant becomes one an instruction can hold.
fn legal(f: *Func, conf: Conf) Error!void {
    const t = conf.thumb;
    for (f.rpo[0..f.nr]) |b| {
        var known: Known = .{};
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            const imm = i.b == none and i.ty.isInt();
            switch (i.op) {
                .iconst => if (i.ty.isInt() and i.imm != 0) {
                    i.flags.mark = true;
                },
                .load, .store => try address(f, v, &known, t),
                .lea => {
                    if (i.b != none and f.insts[i.a].op == .slot) {
                        const a = try known.get(f, v, .{ .op = .lea, .ty = .i32, .a = i.a });
                        f.insts[v].a = a;
                    }
                    const x = f.insts[v].imm;
                    if (x == 0 or as.addFits(x, t) or f.insts[f.insts[v].a].op == .slot) continue;
                    const c = try known.con(f, v, .i32, x);
                    const j = &f.insts[v];
                    j.imm = 0;
                    if (j.b == none) {
                        j.b = c;
                        j.scale = 0;
                    } else {
                        const a = try known.get(f, v, .{ .op = .add, .ty = .i32, .a = j.a, .b = c });
                        f.insts[v].a = a;
                    }
                },
                .add, .sub, .icmp => if (imm) {
                    if (i.op == .icmp and i.ty.size() < 4) i.imm = if (i.cc.isSigned()) ir.signExtend(i.imm, i.ty.bits()) else ir.zeroExtend(i.imm, i.ty.bits());
                    if (if (i.op == .icmp) flagFits(i.imm, t) else as.addFits(i.imm, t)) continue;
                    // In 32 bits: a narrow comparison's operands are widened too, and this is one already.
                    const c = try known.con(f, v, if (i.op == .icmp) .i32 else i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .adc, .sbb, .icmpc => if (i.b == none) {
                    if (as.fits(i.imm, t) or as.fits(~i.imm, t)) continue;
                    const c = try known.con(f, v, .i32, i.imm);
                    f.insts[v].b = c;
                },
                .@"and", .@"or", .xor => if (imm) {
                    if (as.fits(i.imm, t) or (i.op == .xor and i.imm == -1)) continue;
                    if ((i.op == .@"and" or (t and i.op == .@"or")) and as.fits(~i.imm, t)) continue;
                    if (i.op == .@"and" and ir.zeroExtend(i.imm, i.ty.bits()) == 0xffff) continue; // uxth
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .mul, .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem => if (imm) {
                    if (i.op == .mul and i.imm > 2 and (std.math.isPowerOfTwo(i.imm - 1) or std.math.isPowerOfTwo(i.imm + 1))) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                else => {},
            }
        }
    }
}
fn address(f: *Func, v: V, known: *Known, thumb: bool) Error!void {
    const ty = f.insts[v].ty;
    if (f.insts[v].from != .void) return error.Unsupported; // made only by `lower`
    if (f.insts[v].b != none) {
        const i = f.insts[v];
        const slot = f.insts[i.a].op == .slot;
        if (as.indexFits(i.scale, ty, false, thumb)) {
            if (i.imm == 0 and !slot) return;
            if (!shared(f, v) and !known.has(f, i.a, i.b, i.scale) and (slot or as.addFits(i.imm, thumb))) {
                // The fixed part once, in front of the loop if there is one.
                const a = try known.get(f, v, .{ .op = .lea, .ty = .i32, .a = i.a, .imm = i.imm });
                f.insts[v].a = a;
                f.insts[v].imm = 0;
                return;
            }
        }
        const base = if (slot) try known.get(f, v, .{ .op = .lea, .ty = .i32, .a = i.a }) else i.a;
        const a = try known.get(f, v, .{ .op = .lea, .ty = .i32, .a = base, .b = i.b, .scale = i.scale });
        const j = &f.insts[v];
        j.a = a;
        j.b = none;
        j.scale = 0;
    }
    const i = f.insts[v];
    // A vector's address is a register alone: the output adds the rest, in one step.
    if (f.insts[i.a].op == .slot or as.offsetFits(i.imm, ty, false, thumb) or (ty.isVec() and as.addFits(i.imm, thumb))) return;
    const low: i64 = if (ty.isSse()) 0x3fc else if (ty == .i16 and !thumb) 0xff else 0xfff;
    const hi = i.imm & ~low;
    if (as.addFits(hi, thumb) and as.offsetFits(i.imm - hi, ty, false, thumb)) {
        const a = try known.get(f, v, .{ .op = .lea, .ty = .i32, .a = i.a, .imm = hi });
        f.insts[v].a = a;
        f.insts[v].imm = i.imm - hi;
        return;
    }
    const c = try known.con(f, v, .i32, i.imm);
    if (ty.isSse()) {
        const a = try known.get(f, v, .{ .op = .add, .ty = .i32, .a = i.a, .b = c });
        f.insts[v].a = a;
    } else {
        f.insts[v].b = c;
        f.insts[v].scale = 0;
    }
    f.insts[v].imm = 0;
}
/// Another access near `v` differs only in its fixed part.
fn shared(f: *const Func, v: V) bool {
    const i = &f.insts[v];
    var u = i.next;
    for (0..32) |_| {
        if (u == none) return false;
        const x = &f.insts[u];
        if ((x.op == .load or x.op == .store) and x.a == i.a and x.b == i.b and x.scale == i.scale and x.imm != i.imm) return true;
        u = x.next;
    }
    return false;
}

/// Nothing but zeros above the bits of this narrow value.
pub fn clean(f: *const Func, v: V, depth: u32) bool {
    const i = &f.insts[v];
    if (depth == 0) return false;
    return switch (i.op) {
        .load => !(i.from != .void and i.flags.nsw),
        .icmp, .icmpc, .fcmp, .setcc, .swap, .fetchadd, .cas, .zext => true,
        .iconst => i.imm >= 0,
        .@"and" => (if (i.b == none) i.imm >= 0 else i.scale == 0 and clean(f, i.b, depth - 1)) or clean(f, i.a, depth - 1),
        .@"or", .xor => (if (i.b == none) i.imm >= 0 else i.scale == 0 and clean(f, i.b, depth - 1)) and clean(f, i.a, depth - 1),
        .select, .selcc => clean(f, i.b, depth - 1) and clean(f, i.c, depth - 1),
        .copy => clean(f, i.a, depth - 1),
        else => false,
    };
}
/// `x` with the bits above its narrow type made right.
pub fn wide(f: *Func, at: V, x: V, ty: Ty, signed: bool, uses: []u32) Error!V {
    if (f.insts[x].op == .iconst and f.insts[x].ty == .i32) return x; // by `legal`
    if (!signed and clean(f, x, 4)) return x;
    const e = try f.before(at, .{ .op = if (signed) .sext else .zext, .ty = .i32, .from = ty, .a = x });
    uses[e] = 1;
    return e;
}

/// Sets the carry as addition does (`borrow` false), or as subtraction does: set when nothing
/// is borrowed. In front of `at`, which uses operand `c` no longer.
fn carry(f: *Func, at: V, c: V, borrow: bool, uses: []u32, thumb: bool) Error!void {
    const d = f.insts[c];
    if (d.op == .icmp and d.cc == .ult and d.ty == .i32) {
        if (borrow and (d.b != none or flagFits(d.imm, thumb))) {
            sel.release(f, c, uses);
            // The lower half's own subtraction, when it is right here.
            var u = f.insts[at].prev;
            while (u != none and quiet(f.insts[u].op)) u = f.insts[u].prev;
            if (u != none) {
                const x = &f.insts[u];
                if (x.op == .sub and x.ty == .i32 and x.scale == 0 and x.a == d.a and x.b == d.b and x.imm == d.imm) {
                    x.op = .subf;
                    uses[d.a] -= 1;
                    if (d.b != none) uses[d.b] -= 1;
                    return;
                }
            }
            _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = d.a, .b = d.b, .imm = d.imm });
            return;
        }
        const x = f.insts[d.a];
        const sum = x.op == .add and x.ty == .i32 and x.scale == 0 and
            (if (d.b != none) d.b == x.a or d.b == x.b else x.b == none and d.imm == x.imm);
        if (!borrow and sum and (x.b != none or flagFits(x.imm, thumb))) {
            sel.release(f, c, uses);
            uses[d.a] -= 1;
            if (d.b != none) uses[d.b] -= 1;
            var u = f.insts[at].prev;
            while (u != none and u != d.a and quiet(f.insts[u].op)) u = f.insts[u].prev;
            if (u == d.a) {
                f.insts[u].op = .addf;
                return;
            }
            // The addition again, for its flags only.
            uses[x.a] += 1;
            if (x.b != none) uses[x.b] += 1;
            _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = x.a, .b = x.b, .imm = x.imm, .flags = .{ .mark = true } });
            return;
        }
    }
    // It is 0 or 1: compared with 1 for a carry, and 0 with it for no borrow.
    if (borrow) {
        const zero = try f.before(at, .{ .op = .iconst, .ty = .i32, .flags = .{ .mark = true } });
        uses[zero] = 1;
        _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = zero, .b = try wide(f, at, c, .i8, false, uses) });
    } else _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = try wide(f, at, c, .i8, false, uses), .imm = 1 });
}

const Flags = struct { cc: ir.Cc, float: bool };
/// The flags of condition `c`, computed in front of `at`; what to test.
fn flags(f: *Func, at: V, c: V, uses: []u32, thumb: bool) Error!Flags {
    const d = f.insts[c];
    if (d.op == .icmpc) {
        if (at != c) sel.release(f, c, uses);
        try carry(f, at, d.c, true, uses, thumb);
        _ = try f.before(at, .{ .op = .sbcf, .a = d.a, .b = d.b, .imm = d.imm });
        return .{ .cc = d.cc, .float = false };
    }
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) sel.release(f, c, uses);
        const small = d.ty.size() < 4;
        if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne)) {
            const e = f.insts[d.a];
            // Not one that has taken in a shift already.
            if (e.op == .@"and" and e.ty == d.ty and e.scale == 0) {
                const m = ir.zeroExtend(e.imm, e.ty.bits());
                if ((e.b == none and as.fits(m, thumb)) or (e.b != none and !small)) {
                    sel.release(f, d.a, uses);
                    _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = e.a, .b = e.b, .imm = m });
                    return .{ .cc = d.cc, .float = false };
                }
            }
            if (d.ty == .i8 and !clean(f, d.a, 4)) {
                _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = d.a, .imm = 0xff });
                return .{ .cc = d.cc, .float = false };
            }
        }
        var a = d.a;
        var b = d.b;
        if (small) {
            a = try wide(f, at, a, d.ty, d.cc.isSigned(), uses);
            if (b == d.a) b = a else if (b != none) b = try wide(f, at, b, d.ty, d.cc.isSigned(), uses);
        }
        _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = a, .b = b, .imm = d.imm });
        return .{ .cc = d.cc, .float = false };
    }
    if (d.op == .fcmp and !d.ty.isVec()) {
        if (at != c) sel.release(f, c, uses);
        var a = d.a;
        var b = d.b;
        var cc = d.cc;
        if (cc == .ult or cc == .ule) {
            std.mem.swap(V, &a, &b);
            cc = cc.swap();
        }
        if (f.insts[b].op == .iconst and f.insts[b].imm == 0) {
            uses[b] -= 1;
            b = none;
        }
        _ = try f.before(at, .{ .op = .fcmpf, .ty = d.ty, .a = a, .b = b });
        return .{ .cc = cc, .float = true };
    }
    if (clean(f, c, 4)) {
        _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = c });
    } else _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = c, .imm = 0xff });
    return .{ .cc = .ne, .float = false };
}

fn lower(f: *Func, v: V, uses: []u32, conf: Conf) Error!void {
    const t = conf.thumb;
    const i = &f.insts[v];
    switch (i.op) {
        .cbr => {
            const r = try flags(f, v, i.a, uses, t);
            i.op = .brcc;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
        },
        .select => {
            const r = try flags(f, v, i.a, uses, t);
            i.op = .selcc;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
        },
        .icmp, .icmpc, .fcmp => {
            if (uses[v] == 0) return;
            const r = try flags(f, v, v, uses, t);
            i.op = .setcc;
            i.ty = .i8;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
            i.b = none;
            i.c = none;
            i.imm = 0;
        },
        .adc, .sbb => {
            const c = i.c;
            i.c = none;
            try carry(f, v, c, i.op == .sbb, uses, t);
        },
        .add, .sub, .@"and", .@"or", .xor, .cmpf => if (i.ty == .i32 and i.b != none and i.scale == 0) {
            if (i.op == .cmpf and i.flags.mark) return;
            if (i.op == .@"or" and turned(f, v, uses)) return;
            if (i.op == .sub and f.insts[i.a].op == .iconst and as.fits(f.insts[i.a].imm, t)) {
                // imm - a
                uses[i.a] -= 1;
                i.op = .neg;
                i.imm = f.insts[i.a].imm;
                i.a = i.b;
                i.b = none;
                return;
            }
            if (i.op == .add or (i.op == .sub and conf.v7)) {
                inline for (.{ .{ "b", "a" }, .{ "a", "b" } }) |n| {
                    const x = @field(i, n[0]);
                    const d = f.insts[x];
                    if (i.a != i.b and (i.op == .add or n[0][0] == 'b') and d.op == .mul and d.ty == i.ty and d.b != none and uses[x] == 1) {
                        const other = @field(i, n[1]);
                        i.op = if (i.op == .add) .madd else .msub;
                        i.a = d.a;
                        i.b = d.b;
                        i.c = other;
                        f.remove(x);
                        return;
                    }
                }
            }
            if (i.op.commutes() and !shifted(f, i.b, i.ty, uses) and shifted(f, i.a, i.ty, uses)) std.mem.swap(V, &i.a, &i.b);
            if (i.a != i.b and shifted(f, i.b, i.ty, uses)) {
                const d = f.insts[i.b];
                const old = i.b;
                i.b = d.a;
                i.scale = @intCast(d.imm);
                i.from = switch (d.op) {
                    .shl => Way.lsl,
                    .shr => Way.lsr,
                    else => Way.asr,
                };
                f.remove(old);
            }
        },
        .zext, .sext => if (sel.foldableLoad(f, i.a, v, uses) and f.insts[i.a].from == .void and !f.insts[i.a].flags.ordered) {
            const d = f.insts[i.a];
            const old = i.a;
            const signed = i.op == .sext;
            const slot = f.insts[d.a].op == .slot;
            if (d.b != none and !as.indexFits(d.scale, d.ty, signed, t)) return;
            if (d.b == none and !slot and !as.offsetFits(d.imm, d.ty, signed, t)) return;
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
}
fn shifted(f: *const Func, x: V, ty: Ty, uses: []const u32) bool {
    const d = &f.insts[x];
    return (d.op == .shl or d.op == .shr or d.op == .sar) and d.b == none and d.ty == ty and uses[x] == 1 and d.imm > 0 and d.imm < ty.bits();
}
/// (x << n) | (x >> (bits - n)) turns the bits around.
fn turned(f: *Func, v: V, uses: []u32) bool {
    const i = &f.insts[v];
    for ([_][2]V{ .{ i.a, i.b }, .{ i.b, i.a } }) |p| {
        const l = f.insts[p[0]];
        const r = f.insts[p[1]];
        if (l.op != .shl or r.op != .shr or !shifted(f, p[0], i.ty, uses) or !shifted(f, p[1], i.ty, uses)) continue;
        if (l.a != r.a or l.imm + r.imm != i.ty.bits()) continue;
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

// Output.

/// Where things are in the frame, from the stack pointer up: arguments of calls and slots
/// (`size`), saved floats, saved registers, and the arguments of this function.
const Frame = struct {
    size: u32,
    gp: u32, // the set
    nsse: u32, // from d8 on
    record: bool,
    realign: u32,

    fn make(lay: emit.Layout, conf: *const Conf, r: *const ra.Result, rec: bool, save_lr: bool) Frame {
        var gp = r.used_gp & conf.saved_gp & 0x1fff & ~@as(u32, 1 << t0);
        if (rec) gp |= @as(u32, 1) << @intCast(conf.fp());
        if (rec or save_lr) gp |= 1 << lr;
        const high = r.used_sse & conf.saved_sse & 0xff00;
        const odd: u32 = 4 * (@popCount(gp) & 1);
        return .{
            .size = if (lay.size == 0 and !save_lr and !rec) 0 else std.mem.alignForward(u32, lay.size + odd, 8) - odd,
            .gp = gp,
            .nsse = if (high == 0) 0 else 24 - @clz(high),
            .record = rec,
            .realign = if (lay.need > 8) lay.need else 0,
        };
    }
    fn saved(x: *const Frame) u32 {
        return 4 * @as(u32, @popCount(x.gp)) + 8 * x.nsse;
    }
};

/// How to undo the frame, from a byte of the code on; the words are those of RISC-V.
pub const Unwind = struct {
    at: u32,
    op: Op,

    pub const Op = @import("riscv64.sig").Unwind.Op;
};

/// Tells a sink that wants to know (it has frame(Unwind.Op)) how the frame is undone. Only
/// functions with a frame record are described.
pub fn told(e: anytype, op: Unwind.Op) !void {
    const S = switch (@typeInfo(@TypeOf(e.sink))) {
        .pointer => |p| p.child,
        else => @TypeOf(e.sink),
    };
    if (comptime !@hasDecl(S, "frame")) return;
    if (e.frame.record) try e.sink.frame(op);
}
/// The registers of `set` have been pushed, or popped, `above` bytes below the stack pointer the
/// caller had.
pub fn toldSet(e: anytype, set: u32, above: u32, push: bool) !void {
    var off = -@as(i64, above) - 4 * @as(i64, @popCount(set));
    for (0..16) |g| if ((set >> @intCast(g)) & 1 != 0) {
        try told(e, if (push) .{ .saved = .{ .reg = @intCast(g), .off = off } } else .{ .restored = @intCast(g) });
        off += 4;
    };
}

/// Finds out what the output needs, and keeps none of it.
const Dry = struct {
    pub fn label(_: *Dry, _: B) Error!void {}
    pub fn inst(_: *Dry, _: M) Error!void {}
    pub fn guardBegin(_: *Dry) Error!void {}
    pub fn guardEnd(_: *Dry, _: u32, _: B) Error!void {}
};

fn E(comptime Sink: type) type {
    return struct {
        const Self = @This();
        f: *Func,
        r: *const ra.Result,
        conf: *const Conf,
        sink: Sink,
        moves: []emit.Move,
        nm: usize = 0,
        loc: u32 = 0,
        frame: Frame,
        /// The slot for copies in a circle.
        spare: u32 = none,
        used_lr: bool = false,
        used_spare: bool = false,

        fn out(e: *Self, m0: M) !void {
            var m = m0;
            m.loc = e.loc;
            if (m.d == t1 or m.op == .bl or m.op == .blx) e.used_lr = true;
            try e.sink.inst(m);
        }
        fn reg(e: *Self, v: V) Error!u8 {
            if (v == none) return as.no;
            const g = e.r.reg[v];
            if (g == ra.no_reg) return error.Unsupported;
            return g;
        }
        fn slotMem(e: *Self, slot: u32, off: i64) emit.Mem {
            return .{ .base = sp, .disp = @intCast(@as(i64, e.f.slots[slot].off) + off) };
        }
        fn copy(e: *Self, ty: Ty, d: u8, s: u8) !void {
            if (d == s) return;
            if (d < vec) return e.out(.{ .op = .mov, .d = d, .b = s });
            if (d >= quad) return e.out(.{ .op = .vorr, .ty = .v2i64, .d = d, .a = s, .b = s });
            if (ty == .f64 and e.conf.fpu != .double) {
                try e.out(.{ .op = .vhalf, .d = d, .a = s, .imm = 0 });
                return e.out(.{ .op = .vhalf, .d = d, .a = s, .imm = 3 });
            }
            try e.out(.{ .op = .vmov, .ty = ty, .d = d, .a = s });
        }
        /// Leaves the flags alone.
        fn movImm(e: *Self, d: u8, x0: i64) !void {
            const t = e.conf.thumb;
            const x: u32 = @truncate(@as(u64, @bitCast(x0)));
            if (as.fits(x, t)) return e.out(.{ .op = .mov, .d = d, .imm = x });
            if (as.fits(~x, t)) return e.out(.{ .op = .mvn, .d = d, .imm = ~x });
            if (e.conf.v7) {
                try e.out(.{ .op = .movw, .d = d, .imm = x & 0xffff });
                if (x >> 16 != 0) try e.out(.{ .op = .movt, .d = d, .imm = x >> 16 });
                return;
            }
            // Byte by byte.
            var first = true;
            for (0..4) |k| {
                const y = x & (@as(u32, 0xff) << @intCast(8 * k));
                if (y == 0) continue;
                try e.out(.{ .op = if (first) .mov else .orr, .d = d, .a = if (first) as.no else d, .imm = y });
                first = false;
            }
        }
        /// d <- a + x; both may be the stack pointer. A far x goes through t0, or d if that is t1.
        fn addImm(e: *Self, d: u8, a: u8, x: i64) !void {
            const t = e.conf.thumb;
            if (x == 0) return e.copy(.i32, d, a);
            if (as.fits(x, t)) return e.out(.{ .op = .add, .d = d, .a = a, .imm = x });
            if (as.negFits(x, t)) return e.out(.{ .op = .sub, .d = d, .a = a, .imm = -x });
            if (t and x > -4096 and x < 4096) return e.out(.{ .op = .addw, .d = d, .a = a, .imm = x });
            const far: u8 = if (d == t1 and a != t1) t1 else t0;
            try e.movImm(far, x);
            try e.out(.{ .op = .add, .d = d, .a = a, .b = far });
        }
        /// A load or store of `m` at [base + off]; a far address goes through t0.
        fn access(e: *Self, m0: M, base: u8, off: i64) !void {
            var m = m0;
            m.a = base;
            m.imm = off;
            if (!as.offsetFits(off, m.ty, m.op == .ldrs, e.conf.thumb)) {
                try e.addImm(t0, base, off);
                m.a = t0;
                m.imm = 0;
            }
            try e.out(m);
        }
        fn memory(e: *Self, m0: M, i: *const ir.Inst) !void {
            var m = m0;
            const d = &e.f.insts[i.a];
            if (d.op == .slot) {
                if (i.b != none) return error.Unsupported;
                return e.access(m, sp, e.slotMem(d.aux, d.imm + i.imm).disp);
            }
            if (i.b == none) return e.access(m, try e.reg(i.a), i.imm);
            m.a = try e.reg(i.a);
            m.b = try e.reg(i.b);
            m.shift = i.scale;
            try e.out(m);
        }

        // Parallel copies.
        pub fn temp(_: *Self, _: bool) u8 {
            return circle;
        }
        pub fn exchange(e: *Self, a: u8, b: u8) !bool {
            if (a >= vec or b >= vec) return false;
            try e.out(.{ .op = .eor, .d = a, .a = a, .b = b });
            try e.out(.{ .op = .eor, .d = b, .a = a, .b = b });
            try e.out(.{ .op = .eor, .d = a, .a = a, .b = b });
            return true;
        }
        fn move(e: *Self, d: Place, v: V, ty: Ty) Error!void {
            const i = &e.f.insts[v];
            var s: Place = undefined;
            if (i.op == .slot) {
                s = .{ .addr = e.slotMem(i.aux, i.imm) };
            } else if (i.op == .iconst and i.ty.isInt()) {
                // Its register, if it has one, is held for other users only.
                s = .{ .imm = i.imm };
            } else if (e.r.reg[v] != ra.no_reg) {
                s = .{ .reg = e.r.reg[v] };
            } else if (e.r.slot[v] != none) {
                s = .{ .mem = e.slotMem(e.r.slot[v], emit.inSpill(e.f, ty)) };
            } else return error.Unsupported;
            try e.push(d, s, ty);
        }
        fn push(e: *Self, d: Place, s: Place, ty: Ty) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = ty };
            e.nm += 1;
        }
        fn real(e: *Self, p: Place) Place {
            if (p != .reg or p.reg != circle) return p;
            e.used_spare = true;
            return .{ .mem = if (e.spare == none) .{ .base = sp } else e.slotMem(e.spare, 0) };
        }
        pub fn one(e: *Self, m: emit.Move) !void {
            const s0 = e.real(m.s);
            switch (e.real(m.d)) {
                .reg => |d| switch (s0) {
                    .reg => |s| try e.copy(m.ty, d, s),
                    .imm => |x| try e.movImm(d, x),
                    .mem => |x| try e.access(.{ .op = .ldr, .ty = m.ty, .d = d }, x.base, x.disp),
                    .addr => |x| try e.addImm(d, x.base, x.disp),
                },
                .mem => |d| switch (s0) {
                    .reg => |s| try e.access(.{ .op = .str, .ty = m.ty, .d = s }, d.base, d.disp),
                    .imm => |x| {
                        try e.movImm(t1, x);
                        try e.access(.{ .op = .str, .ty = m.ty, .d = t1 }, d.base, d.disp);
                    },
                    .mem => |x| {
                        const ty: Ty = if (m.ty.size() >= 4) .i32 else m.ty;
                        var off: i32 = 0;
                        while (off < @as(i32, @intCast(m.ty.size()))) : (off += 4) {
                            try e.access(.{ .op = .ldr, .ty = ty, .d = t1 }, x.base, x.disp + off);
                            try e.access(.{ .op = .str, .ty = ty, .d = t1 }, d.base, d.disp + off);
                        }
                    },
                    .addr => |x| {
                        try e.addImm(t1, x.base, x.disp);
                        try e.access(.{ .op = .str, .d = t1 }, d.base, d.disp);
                    },
                },
                else => return error.Unsupported,
            }
        }
        fn flush(e: *Self) !void {
            return emit.parallel(e, vec);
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
                try e.move(p, f.inputs(v)[k], emit.spillTy(f.insts[v].ty));
            }
        }

        /// Where `varargs` stores the registers that arguments come in.
        const args_size = 16;
        /// The registers that Thumb saves second, so that a frame record is where it should be.
        fn upperSet(e: *Self) u32 {
            return if (e.conf.thumb and e.frame.record) e.frame.gp & 0x0f00 else 0;
        }
        fn enter(e: *Self) !void {
            if (e.conf.naked) return;
            const x = &e.frame;
            const args: u32 = if (e.conf.varargs) args_size else 0;
            if (e.conf.varargs) {
                try e.sink.inst(.{ .op = .push, .imm = 0x000f });
                try told(e, .{ .cfa = .{ .reg = sp, .off = args } });
            }
            const second = e.upperSet();
            const first = x.gp & ~second;
            const high = args + 4 * @as(u32, @popCount(first));
            if (first != 0) try e.sink.inst(.{ .op = .push, .imm = first });
            if (x.record) {
                const fp = e.conf.fp();
                try told(e, .{ .cfa = .{ .reg = sp, .off = high } });
                try toldSet(e, first, args, true);
                const under = 4 * @as(i64, @popCount(first & ((@as(u32, 1) << @intCast(fp)) - 1)));
                try e.addImm(fp, sp, under);
                try told(e, .{ .cfa = .{ .reg = fp, .off = high - under } });
            }
            if (second != 0) {
                try e.sink.inst(.{ .op = .push, .imm = second });
                try toldSet(e, second, high, true);
            }
            if (x.nsse != 0) try e.out(.{ .op = .vpush, .d = vec + 8, .imm = x.nsse });
            // Each page in turn, so that a full stack is noticed.
            const done: i64 = if (e.conf.probe) x.size & ~@as(u32, 4095) else 0;
            if (done != 0) {
                try e.addImm(t0, sp, -done);
                try e.out(.{ .op = .sub, .d = sp, .a = sp, .imm = 4096 });
                try e.access(.{ .op = .str, .ty = .i32, .d = t0 }, sp, 0);
                try e.out(.{ .op = .cmp, .a = sp, .b = t0 });
                try e.out(.{ .op = .b, .cc = .ne, .imm = -3 });
            }
            if (x.realign != 0) {
                try e.addImm(t0, sp, -(x.size - done));
                const low = @as(i64, x.realign) - 1;
                try e.out(.{ .op = .bic, .d = t0, .a = t0, .imm = low });
                try e.out(.{ .op = .mov, .d = sp, .b = t0 });
            } else if (x.size != 0) try e.addImm(sp, sp, -(x.size - done));
        }
        /// `to`: this instead of a return. Its registers are not touched, r12 among them.
        fn leave(e: *Self, to: ?M) !void {
            const x = &e.frame;
            if (to != null and e.conf.varargs) return error.Unsupported;
            const second = e.upperSet();
            const first = x.gp & ~second;
            const args: u32 = if (e.conf.varargs) args_size else 0;
            try told(e, .remember);
            if (x.realign != 0) {
                const fp = e.conf.fp();
                const below = 4 * @as(u32, @popCount(second | (first & ((@as(u32, 1) << @intCast(fp)) - 1)))) + 8 * x.nsse;
                const t: u8 = if (to != null) t1 else t0;
                try e.addImm(t, fp, -@as(i64, below));
                try e.out(.{ .op = .mov, .d = sp, .b = t });
            } else if (to != null and !as.fits(x.size, e.conf.thumb)) {
                try e.addImm(t1, sp, x.size);
                try e.out(.{ .op = .mov, .d = sp, .b = t1 });
            } else if (x.size != 0) try e.addImm(sp, sp, x.size);
            if (x.nsse != 0) try e.out(.{ .op = .vpop, .d = vec + 8, .imm = x.nsse });
            if (second != 0) {
                try e.sink.inst(.{ .op = .pop, .imm = second });
                try toldSet(e, second, 0, false);
            }
            if (e.conf.varargs) {
                // Its frame record has the return address.
                try e.sink.inst(.{ .op = .pop, .imm = first });
                try told(e, .{ .cfa = .{ .reg = sp, .off = args } });
                try toldSet(e, first, 0, false);
                try e.addImm(sp, sp, args_size);
                try told(e, .{ .cfa = .{ .reg = sp, .off = 0 } });
                try e.sink.inst(.{ .op = .bx, .a = lr });
                return told(e, .recall);
            }
            if (to) |m| {
                if (first != 0) try e.sink.inst(.{ .op = .pop, .imm = first });
                try told(e, .{ .cfa = .{ .reg = sp, .off = 0 } });
                try toldSet(e, first, 0, false);
                try e.sink.inst(m);
                return told(e, .recall);
            }
            if (first & (1 << lr) != 0) {
                try e.sink.inst(.{ .op = .pop, .imm = (first & ~@as(u32, 1 << lr)) | (1 << pc) });
                return told(e, .recall);
            }
            if (first != 0) try e.sink.inst(.{ .op = .pop, .imm = first });
            try told(e, .{ .cfa = .{ .reg = sp, .off = 0 } });
            try toldSet(e, first, 0, false);
            try e.sink.inst(.{ .op = .bx, .a = lr });
            try told(e, .recall);
        }

        fn three(e: *Self, op: as.Op, i: *const ir.Inst, d: u8) !void {
            try e.out(.{ .op = op, .ty = i.ty, .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b) });
        }
        /// Integer arithmetic with a register, which may be shifted.
        fn arith(e: *Self, op: as.Op, i: *const ir.Inst, d: u8, s: bool) !void {
            try e.out(.{
                .op = op,
                .s = s,
                .d = d,
                .a = try e.reg(i.a),
                .b = try e.reg(i.b),
                .shift = i.scale,
                .sh = if (i.scale == 0) .lsl else if (i.from == Way.lsr) .lsr else if (i.from == Way.asr) .asr else .lsl,
            });
        }
        /// d <- a + x or a - x, with the flags. `d` none: only those.
        fn sumFlags(e: *Self, i: *const ir.Inst, d: u8, add: bool) !void {
            const only = d == as.no;
            if (i.b != none) return e.arith(if (add) (if (only) .cmn else .add) else if (only) .cmp else .sub, i, d, !only);
            // The other operation with the other sign sets the same flags, except for 0, which fits.
            const straight = as.fits(i.imm, e.conf.thumb);
            const x = if (straight) i.imm else -i.imm;
            try e.out(.{ .op = if (add == straight) (if (only) .cmn else .add) else if (only) .cmp else .sub, .s = !only, .d = d, .a = try e.reg(i.a), .imm = x });
        }
        /// d <- a + b + carry, or a - b - borrow; the borrow is a carry that is not set.
        fn sumCarry(e: *Self, i: *const ir.Inst, d: u8, add: bool, s: bool) !void {
            if (i.b != none) return e.out(.{ .op = if (add) .adc else .sbc, .s = s, .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b) });
            const straight = as.fits(i.imm, e.conf.thumb);
            try e.out(.{ .op = if (add == straight) .adc else .sbc, .s = s, .d = d, .a = try e.reg(i.a), .imm = if (straight) i.imm else ~i.imm });
        }
        /// An instruction of arm32_vector.sig.
        fn vectorOp(e: *Self, i: *const ir.Inst, d: u8) !void {
            if (!vector.known(i.imm)) return error.Unsupported;
            const form = vector.rowOf(i.imm).form;
            var x: [3]u8 = @splat(as.no);
            for ([_]V{ i.a, i.b, i.c }, &x) |o, *g| g.* = try e.reg(o);
            if (vector.isTied(i.imm)) {
                if (x[1] == d or (i.c != none and x[2] == d)) return error.Unsupported;
                try e.copy(i.ty, d, x[0]);
                x[0] = d;
            }
            // 8 bytes from half to half: `imm` as `vword` has it, 1 the upper one of d, 2 that of a.
            const n: i64 = i.scale;
            switch (form) {
                .halves, .zip => {
                    try e.out(.{ .op = .vword, .d = d, .a = x[0], .imm = 0 });
                    try e.out(.{ .op = .vword, .d = d, .a = x[1], .imm = 1 });
                    if (form == .halves) return;
                },
                .copy_d => return e.out(.{ .op = .vword, .d = d, .a = x[0], .imm = 2 * n }),
                .copy_q => {
                    // The half that is read comes last: it may be one of these.
                    try e.out(.{ .op = .vword, .d = d, .a = x[0], .imm = (1 - n) | (2 * n) });
                    return e.out(.{ .op = .vword, .d = d, .a = x[0], .imm = 3 * n });
                },
                .put_d => return e.out(.{ .op = .vword, .d = d, .a = x[1], .imm = (n & 1) | (2 * (n >> 4)) }),
                else => {},
            }
            try e.out(.{ .op = .machine, .ty = i.ty, .d = d, .a = x[0], .b = x[1], .c = x[2], .imm = i.imm, .shift = i.scale });
        }
        fn barrier(e: *Self) !void {
            if (e.conf.v7) return e.out(.{ .op = .dmb });
            try e.movImm(t0, 0);
            try e.out(.{ .op = .mcr_dmb, .a = t0 });
        }
        /// Again until nobody was in between.
        fn exclusive(e: *Self, i: *const ir.Inst, d: u8) !void {
            const a = try e.reg(i.a);
            const ty = i.ty;
            if (ty != .i32 and !e.conf.narrow_atomics) return error.Unsupported;
            if (i.flags.ordered) try e.barrier();
            try e.out(.{ .op = .ldrex, .ty = ty, .d = d, .a = a });
            var new: u8 = undefined;
            var back: i64 = -3;
            switch (i.op) {
                .swap => new = try e.reg(i.c),
                .fetchadd => {
                    new = t1;
                    try e.out(.{ .op = .add, .d = t1, .a = d, .b = try e.reg(i.c) });
                    back = -4;
                },
                else => {
                    new = try e.reg(i.b);
                    var c = try e.reg(i.c);
                    back = -5;
                    if (ty != .i32) {
                        try e.out(.{ .op = if (ty == .i8) .uxtb else .uxth, .d = t1, .a = c });
                        c = t1;
                        back = -6;
                    }
                    try e.out(.{ .op = .cmp, .a = d, .b = c });
                    // Past the store and its test.
                    try e.out(.{ .op = .b, .cc = .ne, .imm = 4 });
                },
            }
            try e.out(.{ .op = .strex, .ty = ty, .d = new, .a = a, .b = t0 });
            try e.out(.{ .op = .cmp, .a = t0, .imm = 0 });
            try e.out(.{ .op = .b, .cc = .ne, .imm = back });
            if (i.flags.ordered) try e.barrier();
        }

        fn branch(e: *Self, t: *const ir.Inst, not: bool, to: B) !void {
            const cc = as.cond(if (not) t.cc.invert() else t.cc, t.from != .void);
            try e.out(.{ .op = .b, .cc = cc, .aux = to });
        }
        /// d <- operand `k` of `v`, if `cc`.
        fn choose(e: *Self, v: V, k: u32, d: u8, cc: as.Cond) !void {
            const x = e.f.operand(v, k).?.*;
            const i = &e.f.insts[x];
            if (Target.isDirect(e.f, v, k)) {
                if (i.op == .slot) return error.Unsupported;
                return e.out(.{ .op = if (i.imm < 0) .mvn else .mov, .cc = cc, .d = d, .imm = if (i.imm < 0) ~i.imm else i.imm });
            }
            const s = try e.reg(x);
            if (s == d) return;
            if (d < vec) return e.out(.{ .op = .mov, .cc = cc, .d = d, .b = s });
            const ty = e.f.insts[v].ty;
            if (ty.isVec() or (ty == .f64 and e.conf.fpu != .double)) return error.Unsupported;
            try e.out(.{ .op = .vmov, .ty = ty, .cc = cc, .d = d, .a = s });
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            const ty = i.ty;
            const thumb = e.conf.thumb;
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot, .br, .brcc, .invoke, .unreach => {},
                .iconst => {
                    if (d == ra.no_reg) return;
                    if (!ty.isSse()) return e.movImm(d, i.imm);
                    if (ty.isVec()) return if (i.imm == 0) e.out(.{ .op = .vzero, .ty = ty, .d = d }) else error.Unsupported;
                    const bits: u64 = @bitCast(i.imm);
                    if (ty == .f32) {
                        if (e.conf.vfp3) if (as.floatImm(bits & 0xffff_ffff, ty)) |k| return e.out(.{ .op = .vmov_imm, .ty = ty, .d = d, .imm = k });
                        try e.movImm(t0, @intCast(bits & 0xffff_ffff));
                        return e.out(.{ .op = .vmov_to, .d = d, .a = t0 });
                    }
                    if (e.conf.vfp3 and e.conf.fpu == .double) if (as.floatImm(bits, ty)) |k| return e.out(.{ .op = .vmov_imm, .ty = ty, .d = d, .imm = k });
                    const lo = bits & 0xffff_ffff;
                    const hi = bits >> 32;
                    try e.movImm(t0, @intCast(lo));
                    if (hi != lo) try e.movImm(t1, @intCast(hi));
                    try e.out(.{ .op = .vmov2_to, .d = d, .a = t0, .b = if (hi != lo) t1 else t0 });
                },
                .sym => try e.out(.{ .op = .sym, .d = d, .aux = i.aux, .imm = i.imm }),
                .add => if (ty.isVec()) try e.three(.vadd, i, d) else if (i.b == none) try e.addImm(d, try e.reg(i.a), i.imm) else try e.arith(.add, i, d, false),
                .sub => if (ty.isVec()) try e.three(.vsub, i, d) else if (i.b == none) try e.addImm(d, try e.reg(i.a), -i.imm) else try e.arith(.sub, i, d, false),
                .addf, .subf => try e.sumFlags(i, d, i.op == .addf),
                .adc, .sbb => {
                    if (i.c != none) return error.Unsupported;
                    try e.sumCarry(i, d, i.op == .adc, false);
                },
                .sbcf => try e.sumCarry(i, t0, false, true),
                .@"and", .@"or", .xor => {
                    if (ty.isVec()) return e.three(switch (i.op) {
                        .@"and" => .vand,
                        .@"or" => .vorr,
                        else => .veor,
                    }, i, d);
                    if (i.b != none) return e.arith(switch (i.op) {
                        .@"and" => .@"and",
                        .@"or" => .orr,
                        else => .eor,
                    }, i, d, false);
                    const a = try e.reg(i.a);
                    if (i.op == .xor and i.imm == -1) return e.out(.{ .op = .mvn, .d = d, .b = a });
                    if (as.fits(i.imm, thumb)) return e.out(.{ .op = switch (i.op) {
                        .@"and" => .@"and",
                        .@"or" => .orr,
                        else => .eor,
                    }, .d = d, .a = a, .imm = i.imm });
                    if (as.fits(~i.imm, thumb) and i.op != .xor) return e.out(.{ .op = if (i.op == .@"and") .bic else .orn, .d = d, .a = a, .imm = ~i.imm });
                    if (i.op != .@"and" or ir.zeroExtend(i.imm, ty.bits()) != 0xffff) return error.Unsupported;
                    try e.out(.{ .op = .uxth, .d = d, .a = a });
                },
                .mul => {
                    if (ty.isVec()) return e.three(.vmul, i, d);
                    const a = try e.reg(i.a);
                    if (i.b != none) return e.three(.mul, i, d);
                    // 2^n + 1, 2^n - 1
                    const up = std.math.isPowerOfTwo(i.imm - 1);
                    try e.out(.{ .op = if (up) .add else .rsb, .d = d, .a = a, .b = a, .shift = @intCast(@ctz(if (up) i.imm - 1 else i.imm + 1)) });
                },
                .madd, .msub => try e.out(.{ .op = if (i.op == .madd) .mla else .mls, .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b), .c = try e.reg(i.c) }),
                .extr => try e.out(.{ .op = .mov, .d = d, .b = try e.reg(i.a), .sh = .ror, .shift = @intCast(i.imm) }),
                .shl, .shr, .sar => {
                    if (ty.isVec()) {
                        if (i.b != none) return error.Unsupported;
                        if (i.imm == 0) return e.copy(ty, d, try e.reg(i.a));
                        return e.out(.{ .op = switch (i.op) {
                            .shl => .vshl,
                            .shr => .vshr,
                            else => .vsar,
                        }, .ty = ty, .d = d, .a = try e.reg(i.a), .imm = i.imm });
                    }
                    const sh: as.Shift = switch (i.op) {
                        .shl => .lsl,
                        .shr => .lsr,
                        else => .asr,
                    };
                    const a = try e.reg(i.a);
                    if (i.b != none) return e.out(.{ .op = .shift, .sh = sh, .d = d, .a = a, .b = try e.reg(i.b) });
                    const n: u8 = @intCast(i.imm & 31);
                    if (n == 0) return e.copy(.i32, d, a);
                    try e.out(.{ .op = .mov, .d = d, .b = a, .sh = sh, .shift = n });
                },
                .mulhu, .mulhs => try e.out(.{ .op = if (i.op == .mulhu) .umull else .smull, .d = t0, .c = d, .a = try e.reg(i.a), .b = try e.reg(i.b) }),
                .udiv, .sdiv => try e.three(if (i.op == .udiv) .udiv else .sdiv, i, d),
                .urem, .srem => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    try e.out(.{ .op = if (i.op == .urem) .udiv else .sdiv, .d = t0, .a = a, .b = b });
                    try e.out(.{ .op = .mls, .d = d, .a = t0, .b = b, .c = a });
                },
                .neg => try e.out(.{ .op = .rsb, .d = d, .a = try e.reg(i.a), .imm = i.imm }),
                .not => try e.out(.{ .op = .mvn, .d = d, .b = try e.reg(i.a) }),
                .bswap, .clz => {
                    if (ty != .i32) return error.Unsupported;
                    try e.out(.{ .op = if (i.op == .bswap) .rev else .clz, .d = d, .a = try e.reg(i.a) });
                },
                .ctz => {
                    if (ty != .i32) return error.Unsupported;
                    const a = try e.reg(i.a);
                    if (e.conf.v7) {
                        try e.out(.{ .op = .rbit, .d = d, .a = a });
                        return e.out(.{ .op = .clz, .d = d, .a = d });
                    }
                    // The zeros at the end, as ones.
                    try e.out(.{ .op = .sub, .d = t0, .a = a, .imm = 1 });
                    try e.out(.{ .op = .bic, .d = t0, .a = t0, .b = a });
                    try e.out(.{ .op = .clz, .d = d, .a = t0 });
                    try e.out(.{ .op = .rsb, .d = d, .a = d, .imm = 32 });
                },
                .fadd => try e.three(.vadd, i, d),
                .fsub => try e.three(.vsub, i, d),
                .fmul => try e.three(.vmul, i, d),
                .fdiv => try e.three(.vdiv, i, d),
                .fmin, .fmax => {
                    // The second operand when either is not a number, as the IR says.
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (ty.isVec()) {
                        try e.out(.{ .op = .vcgt, .ty = ty, .d = d, .a = if (i.op == .fmin) b else a, .b = if (i.op == .fmin) a else b });
                        return e.out(.{ .op = .vbsl, .ty = ty, .d = d, .a = a, .b = b });
                    }
                    const cc: as.Cond = if (i.op == .fmin) .mi else .gt;
                    try e.out(.{ .op = .vcmp, .ty = ty, .a = a, .b = b });
                    try e.out(.{ .op = .vmrs });
                    if (a == b) return e.copy(ty, d, a);
                    if (d == a) return e.out(.{ .op = .vmov, .ty = ty, .cc = as.invert(cc), .d = d, .a = b });
                    try e.copy(ty, d, b);
                    try e.out(.{ .op = .vmov, .ty = ty, .cc = cc, .d = d, .a = a });
                },
                .smin => try e.three(.vsmin, i, d),
                .smax => try e.three(.vsmax, i, d),
                .umin => try e.three(.vumin, i, d),
                .umax => try e.three(.vumax, i, d),
                .mask => switch (i.cc) {
                    .eq => try e.three(.vceq, i, d),
                    .sgt => if (ty.isFloat()) return error.Unsupported else try e.three(.vcgt, i, d),
                    // Of floats, and there is only "greater".
                    .ult, .ule => {
                        if (!ty.isFloat()) return error.Unsupported;
                        try e.out(.{ .op = if (i.cc == .ult) .vcgt else .vcge, .ty = ty, .d = d, .a = try e.reg(i.b), .b = try e.reg(i.a) });
                    },
                    else => return error.Unsupported,
                },
                .blend => {
                    const b = try e.reg(i.b);
                    const c = try e.reg(i.c);
                    if (b == d or c == d) return error.Unsupported;
                    try e.copy(ty, d, try e.reg(i.a));
                    try e.out(.{ .op = .vbsl, .ty = ty, .d = d, .a = b, .b = c });
                },
                .splat => {
                    const a = try e.reg(i.a);
                    if (a < vec) return e.out(.{ .op = .vdup, .ty = ty, .d = d, .a = a });
                    if (i.from == .f32) return e.out(.{ .op = .vdup_lane, .ty = ty, .d = d, .a = a });
                    if (i.from != .f64) return error.Unsupported;
                    try e.out(.{ .op = .vword, .d = d, .a = a, .imm = 0 });
                    try e.out(.{ .op = .vword, .d = d, .a = a, .imm = 1 });
                },
                .extract => {
                    const a = try e.reg(i.a);
                    if (d < vec) return e.out(.{ .op = .vget, .from = i.from, .d = d, .a = a, .imm = i.imm });
                    if (ty == .f64) return e.out(.{ .op = .vword, .d = d, .a = a, .imm = 2 * i.imm });
                    // The lower half of the register that comes out is all that counts.
                    try e.out(.{ .op = .vdup_lane, .ty = ty, .d = d, .a = a, .imm = i.imm });
                },
                .machine => try e.vectorOp(i, d),
                .fma => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    try e.copy(ty, d, try e.reg(i.c));
                    try e.out(.{ .op = .vfma, .ty = ty, .d = d, .a = a, .b = b });
                },
                .fneg, .fabs, .fsqrt, .fround => try e.out(.{ .op = switch (i.op) {
                    .fneg => .vneg,
                    .fabs => .vabs,
                    .fsqrt => .vsqrt,
                    else => .vrint,
                }, .ty = ty, .d = d, .a = try e.reg(i.a), .imm = i.imm }),
                .cmpf => {
                    if (i.b != none and i.scale != 0) return e.arith(.cmp, i, as.no, false);
                    try e.sumFlags(i, as.no, i.flags.mark);
                },
                .testf => {
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.out(.{ .op = .tst, .a = a, .imm = i.imm });
                    try e.out(.{ .op = .tst, .a = a, .b = try e.reg(i.b) });
                },
                .fcmpf => {
                    const a = try e.reg(i.a);
                    if (i.b == none) try e.out(.{ .op = .vcmp_zero, .ty = ty, .a = a }) else try e.out(.{ .op = .vcmp, .ty = ty, .a = a, .b = try e.reg(i.b) });
                    try e.out(.{ .op = .vmrs });
                },
                .setcc => {
                    try e.out(.{ .op = .mov, .d = d, .imm = 0 });
                    try e.out(.{ .op = .mov, .cc = as.cond(i.cc, i.from != .void), .d = d, .imm = 1 });
                },
                .selcc => {
                    const cc = as.cond(i.cc, i.from != .void);
                    // What is in the result's register already stays there.
                    if (!Target.isDirect(f, v, 1) and try e.reg(i.b) == d) return e.choose(v, 2, d, as.invert(cc));
                    try e.choose(v, 2, d, .al);
                    try e.choose(v, 1, d, cc);
                },
                .copy => try e.copy(ty, d, try e.reg(i.a)),
                .trunc => try e.copy(.i32, d, try e.reg(i.a)),
                .zext, .sext => {
                    const a = try e.reg(i.a);
                    if (i.op == .zext and a == d and clean(f, i.a, 3)) return;
                    const byte = i.from == .i8;
                    if (!byte and i.from != .i16) return error.Unsupported;
                    try e.out(.{ .op = if (i.op == .zext) (if (byte) .uxtb else .uxth) else if (byte) .sxtb else .sxth, .d = d, .a = a });
                },
                .bitcast => {
                    const a = try e.reg(i.a);
                    if (ty.size() != i.from.size()) return error.Unsupported;
                    if (ty.isVec() != i.from.isVec()) return error.Unsupported;
                    if (ty.isSse() == i.from.isSse()) return e.copy(ty, d, a);
                    if (ty.size() != 4) return error.Unsupported;
                    try e.out(.{ .op = if (ty.isSse()) .vmov_to else .vmov_from, .d = d, .a = a });
                },
                .pack => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (i.from == .i32) return e.out(.{ .op = .vmov2_to, .d = d, .a = a, .b = b });
                    // The upper half first: `b` may be in the register, in its lower one.
                    try e.out(.{ .op = .vhalf, .d = d, .a = b, .imm = 1 });
                    if (a != d) try e.out(.{ .op = .vhalf, .d = d, .a = a, .imm = 0 });
                },
                .unpack => {
                    const a = try e.reg(i.a);
                    if (ty == .i32) return e.out(.{ .op = .vmov2_from, .d = if (i.imm == 0) d else t0, .c = if (i.imm == 0) t0 else d, .a = a });
                    if (i.imm == 0) return e.copy(.f32, d, a);
                    try e.out(.{ .op = .vhalf, .d = d, .a = a, .imm = 2 });
                },
                .sitofp => {
                    if (i.from != .i32) return error.Unsupported;
                    try e.out(.{ .op = .vmov_to, .d = d, .a = try e.reg(i.a) });
                    try e.out(.{ .op = .vcvt_from_int, .ty = ty, .d = d, .a = d });
                },
                .fptosi => try e.out(.{ .op = .vcvt_to_int, .ty = .f32, .from = i.from, .d = d, .a = try e.reg(i.a) }),
                .fpext, .fptrunc => try e.out(.{ .op = .vcvt, .ty = ty, .from = i.from, .d = d, .a = try e.reg(i.a) }),
                .load => {
                    const from = if (i.from == .void) ty else i.from;
                    if (i.flags.ordered and ty.isSse()) return error.Unsupported;
                    const signed = i.from != .void and i.flags.nsw;
                    try e.memory(.{ .op = if (signed) .ldrs else .ldr, .ty = from, .d = d }, i);
                    if (i.flags.ordered) try e.barrier();
                },
                .store => {
                    if (i.flags.ordered and ty.isSse()) return error.Unsupported;
                    if (i.flags.ordered) try e.barrier();
                    try e.memory(.{ .op = .str, .ty = ty, .d = try e.reg(i.c) }, i);
                    // Later loads see it done too: the strongest order asks for that.
                    if (i.flags.ordered) try e.barrier();
                },
                .lea => {
                    const s = &f.insts[i.a];
                    if (s.op == .slot) {
                        if (i.b != none) return error.Unsupported;
                        return e.addImm(d, sp, e.slotMem(s.aux, s.imm + i.imm).disp);
                    }
                    var a = try e.reg(i.a);
                    if (i.b != none) {
                        try e.out(.{ .op = .add, .d = d, .a = a, .b = try e.reg(i.b), .shift = i.scale });
                        if (i.imm == 0) return;
                        a = d;
                    }
                    try e.addImm(d, a, i.imm);
                },
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = emit.spillTy(ty) }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = emit.spillTy(ty) }),
                .call => {
                    const c = f.call(v);
                    const ar = f.args(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: Loc = @bitCast(ar[k + 1]);
                        const at = f.insts[ar[k]].ty;
                        const to: Place = if (loc.kind == .stack) .{ .mem = .{ .base = sp, .disp = @intCast(loc.n) } } else .{ .reg = ra.regOf(Target, ar[k + 1]) };
                        try e.move(to, ar[k], if (loc.kind == .stack) at else emit.spillTy(at));
                    }
                    try e.flush();
                    // The allocator kept the function's address away from the arguments' registers.
                    if (i.a != none) try e.out(.{ .op = .blx, .a = try e.reg(i.a) }) else try e.out(.{ .op = .bl, .aux = i.aux });
                    if (e.place(v)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.ret[0]) }, emit.spillTy(ty));
                    var other = i.next;
                    while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                        if (e.place(other)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) }, emit.spillTy(f.insts[other].ty));
                    }
                    try e.flush();
                },
                .swap, .fetchadd, .cas => try e.exclusive(i, d),
                .fence => if (i.imm != 0) try e.barrier(),
                .frame => if (i.imm == 2)
                    try e.addImm(d, e.conf.fp(), 8)
                else if (i.imm == 0)
                    try e.out(.{ .op = .ldr, .d = d, .a = e.conf.fp(), .imm = 4 })
                else
                    try e.copy(.i32, d, e.conf.fp()),
                .ret => {
                    const ar = f.rets(v);
                    const n = if (i.imm == 2) ar.len - 2 else ar.len;
                    var k: usize = 0;
                    while (k < n) : (k += 2) {
                        const loc: Loc = @bitCast(ar[k + 1]);
                        const at = f.insts[ar[k]].ty;
                        if (loc.kind != .stack) {
                            try e.move(.{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k], emit.spillTy(at));
                            continue;
                        }
                        // The next function's arguments, in the place of this one's.
                        if (i.imm == 0) return error.Unsupported;
                        var to = e.above();
                        to.disp += @intCast(loc.n);
                        try e.move(.{ .mem = to }, ar[k], at);
                    }
                    try e.flush();
                    if (i.imm == 0) return e.leave(null);
                    if (i.imm == 1) return e.leave(.{ .op = .tail, .aux = i.info });
                    // The allocator kept it away from the arguments' registers.
                    if (ar[n + 1] != tail) return error.Unsupported;
                    try e.move(.{ .reg = t0 }, ar[n], .i32);
                    try e.flush();
                    try e.leave(.{ .op = .bx, .a = t0 });
                },
                .trap => try e.out(.{ .op = .udf }),
                else => return error.Unsupported,
            }
        }

        /// The arguments on the stack: above the frame, or above the frame record.
        fn above(e: *Self) emit.Mem {
            if (e.frame.record) return .{ .base = e.conf.fp(), .disp = if (e.conf.varargs) 8 + args_size else 8 };
            return .{ .base = sp, .disp = @intCast(e.frame.size + e.frame.saved()) };
        }
        fn body(e: *Self, fwd: []const B) !void {
            const f = e.f;
            e.loc = 0;
            e.used_lr = false;
            e.used_spare = false;
            try e.enter();
            for (f.rpo[0..f.nr], 0..) |b, k| {
                if (fwd[b] != b) continue;
                try e.sink.label(b);
                if (b == 0) {
                    const args = e.above();
                    var v = f.blocks[0].first;
                    while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                        var p = e.place(v) orelse continue;
                        const ty = f.insts[v].ty;
                        const loc: Loc = @bitCast(f.insts[v].aux);
                        if (loc.kind == .stack) {
                            if (p == .mem) p.mem.disp += emit.inSpill(f, ty);
                            try e.push(p, .{ .mem = .{ .base = args.base, .disp = args.disp + @as(i32, @intCast(loc.n)) } }, ty);
                        } else try e.push(p, .{ .reg = ra.regOf(Target, f.insts[v].aux) }, emit.spillTy(ty));
                    }
                    try e.flush();
                }
                const guarded = f.guarded(b);
                var v = f.blocks[b].first;
                while (v != none) : (v = f.insts[v].next) {
                    if (f.insts[v].loc != 0) e.loc = f.insts[v].loc;
                    if (v == guarded) try emit.guardBegin(e.sink);
                    try e.inst(v);
                    if (v == guarded) try emit.guardEnd(e.sink, f.insts[f.term(b)].aux, f.blocks[b].succ[1]);
                }
                const t = &f.insts[f.term(b)];
                if (t.op == .invoke) {
                    const p = f.blocks[f.blocks[b].succ[1]].first;
                    if (guarded == none or (p != none and f.insts[p].op == .phi)) return error.Unsupported; // no place for its move
                } else if (t.op != .br and t.op != .brcc) continue;
                var next: B = none;
                for (f.rpo[k + 1 .. f.nr]) |q| if (fwd[q] == q) {
                    next = q;
                    break;
                };
                const s0 = fwd[f.blocks[b].succ[0]];
                if (t.op == .br or t.op == .invoke) {
                    try e.edge(b, f.blocks[b].succ[0]);
                    try e.flush();
                    if (s0 != next) try e.out(.{ .op = .b, .aux = s0 });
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
                    if (s1 != next) try e.out(.{ .op = .b, .aux = s1 });
                }
            }
        }
    };
}

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !void {
    const mark = s.pos;
    defer s.pos = mark;
    const rec = record(f, conf);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .frame => if (conf.naked or (f.insts[v].imm == 2 and !conf.varargs)) return error.Unsupported,
            .param, .ret => if (conf.naked) return error.Unsupported,
            .call => if (rec) {
                // Inline assembly may want the frame pointer's register for itself.
                const c = f.call(v);
                const fp: u32 = conf.fp();
                if ((c.gp_clobber >> @intCast(fp)) & 1 != 0) return error.Unsupported;
                for (0..f.args(v).len / 2) |k| if (f.args(v)[2 * k + 1] == Loc.gp(fp)) return error.Unsupported;
            },
            else => {},
        };
    }
    var lay = try emit.layout(f, r);
    if (conf.naked and lay.size != 0) return error.Unsupported;
    if (lay.size >= 1 << 28) return error.Unsupported;
    var save_lr = true;
    var nothing: Dry = .{};
    var dry: E(*Dry) = .{
        .f = f,
        .r = r,
        .conf = &conf,
        .sink = &nothing,
        .moves = try s.take(emit.Move, lay.max_moves),
        .frame = .make(lay, &conf, r, rec, save_lr),
    };
    const fwd = try emit.forward(f, s, &dry);
    // What the output uses decides on the frame, and that on the output: until both agree.
    var rounds: u32 = 0;
    while (true) : (rounds += 1) {
        if (rounds == 4) return error.Unsupported;
        try dry.body(fwd);
        var again = false;
        if (dry.used_spare and dry.spare == none) {
            dry.spare = try f.newSlot(if (conf.neon) 16 else 8, 3);
            f.slots[dry.spare].used = true;
            lay = try emit.layout(f, r);
            again = true;
        }
        if (dry.used_lr != save_lr) {
            // Once saved for a reason, it stays: no going back and forth.
            if (dry.used_lr or rounds == 0) {
                save_lr = dry.used_lr;
                again = true;
            }
        }
        if (!again) break;
        dry.frame = .make(lay, &conf, r, rec, save_lr);
    }
    var e: E(@TypeOf(sink)) = .{
        .f = f,
        .r = r,
        .conf = &conf,
        .sink = sink,
        .moves = dry.moves,
        .frame = dry.frame,
        .spare = dry.spare,
    };
    f.slots_at = .{ .reg = sp };
    f.frame_at = if (rec) .{ .reg = conf.fp() } else .{};
    try e.body(fwd);
    if (e.used_lr and !save_lr and !conf.naked) return error.Unsupported;
}

/// A sink that makes machine code. Symbols are left to the caller: `sym` takes `sym_bytes`
/// bytes, and `refs` says where they and the calls are.
pub const Words = struct {
    b: []u8,
    n: u32 = 0,
    isa: as.Isa,
    labels: []u32, // per block, `none` at first
    /// Where each instruction starts, for jumps that count them.
    starts: []u32,
    ns: u32 = 0,
    jumps: []Jump,
    nj: usize = 0,
    refs: []Ref,
    nr: usize = 0,
    sym_bytes: u32,
    /// By symbol, where it is not `sym_bytes`, or not 4 for a call.
    each: []const u16 = &.{},
    each_call: []const u16 = &.{},
    /// Thumb-1 only, where constants and addresses stand behind the code, or in a gap of it, and
    /// a jump is as long as its distance wants: for each jump how long it is, 0 at first.
    /// `sym_bytes` and `each` are `Reach` there.
    long: []u8 = &.{},
    pool: thumb1.Pool = .{},
    /// A jump goes so far that it destroys lr.
    lost_lr: bool = false,
    /// Room for what `Unwind` says; empty: nobody asks.
    unwind: []Unwind = &.{},
    nu: usize = 0,
    /// Where the code of another place in the source begins (`M.loc`); empty: nobody asks.
    lines: []Line = &.{},
    nl: usize = 0,
    /// Room for the places of the numbers of four bytes in Thumb-1 code, which stand between its
    /// instructions with the lowest byte first; empty: nobody asks. Those of `refs` are not here.
    data: []u32 = &.{},
    nd: usize = 0,

    pub const Jump = struct { at: u32, nr: u32, m: M };
    /// In Thumb-1 `at` is, for a `sym`, where the number stands. `near`: with `relative` and
    /// `table`, how far that is behind the place the distance counts from.
    pub const Ref = struct { at: u32, m: M, near: u32 = 0 };
    /// How a register gets the address of a symbol in Thumb-1.
    pub const Reach = struct {
        /// The number is the address: ldr.
        pub const absolute = 2;
        /// The distance: ldr; add d, pc.
        pub const relative = 4;
        /// The distance of the address in memory: ldr; add d, pc; ldr d, [d].
        pub const table = 6;
    };

    pub const Line = struct { at: u32, loc: u32 };

    pub fn frame(p: *Words, op: Unwind.Op) Error!void {
        if (p.unwind.len == 0) return;
        if (p.nu == p.unwind.len) return error.NoSpace;
        p.unwind[p.nu] = .{ .at = p.n, .op = op };
        p.nu += 1;
    }
    pub fn put(p: *Words, c: as.Code) Error!void {
        if (p.b.len - p.n < c.n) return error.NoSpace;
        @memcpy(p.b[p.n..][0..c.n], c.b[0..c.n]);
        p.n += c.n;
    }
    pub fn label(p: *Words, b: B) Error!void {
        p.labels[b] = p.n;
    }
    pub fn inst(p: *Words, m: M) Error!void {
        if (p.lines.len != 0 and m.loc != 0 and (p.nl == 0 or p.lines[p.nl - 1].loc != m.loc)) {
            if (p.nl == p.lines.len) return error.NoSpace;
            p.lines[p.nl] = .{ .at = p.n, .loc = m.loc };
            p.nl += 1;
        }
        if (p.isa.thumb1) return thumb1.write(p, m);
        if (p.ns == p.starts.len) return error.NoSpace;
        p.starts[p.ns] = p.n;
        p.ns += 1;
        switch (m.op) {
            .b => {
                if (p.nj == p.jumps.len) return error.NoSpace;
                p.jumps[p.nj] = .{ .at = p.n, .nr = p.ns - 1, .m = m };
                p.nj += 1;
                return p.put(.{ .n = 4 });
            },
            .bl, .tail, .sym => {
                if (p.nr == p.refs.len) return error.NoSpace;
                p.refs[p.nr] = .{ .at = p.n, .m = m };
                p.nr += 1;
                const call = m.op != .sym;
                const each = if (call) p.each_call else p.each;
                const size: u32 = if (m.aux < each.len) each[m.aux] else if (call) 4 else p.sym_bytes;
                if (call and size == 4) return p.put(try as.encode(m, 0, p.isa));
                if (p.b.len - p.n < size) return error.NoSpace;
                @memset(p.b[p.n..][0..size], 0);
                p.n += size;
                return;
            },
            else => {},
        }
        try p.put(try as.encode(m, 0, p.isa));
    }
    /// Where `j` goes to.
    pub fn target(p: *const Words, j: *const Jump) Error!i64 {
        if (j.m.aux != none) return p.labels[j.m.aux];
        const k = @as(i64, j.nr) + j.m.imm;
        if (k < 0 or k > p.ns) return error.Unsupported;
        return if (k == p.ns) p.n else p.starts[@intCast(k)];
    }
    /// Thumb-1: writes what is still open. False: some jumps are longer than was thought; again
    /// from the start, after `restart`.
    pub fn settled(p: *Words) Error!bool {
        return if (p.isa.thumb1) thumb1.settled(p) else true;
    }
    pub fn restart(p: *Words) void {
        p.n = 0;
        p.ns = 0;
        p.nj = 0;
        p.nr = 0;
        p.nu = 0;
        p.nl = 0;
        p.nd = 0;
        p.pool = .{ .tries = p.pool.tries };
        p.lost_lr = false;
        @memset(p.labels, none);
    }
    /// A jump has destroyed lr.
    pub fn losesLr(p: *const Words) bool {
        return p.lost_lr;
    }
    pub fn finish(p: *Words) Error!void {
        // Its jumps are in place already.
        if (p.isa.thumb1) return if (try p.settled()) {} else error.Unsupported;
        for (p.jumps[0..p.nj]) |*j| {
            const to = try p.target(j);
            const c = try as.encode(j.m, to - j.at, p.isa);
            @memcpy(p.b[j.at..][0..4], c.b[0..4]);
        }
    }
};
