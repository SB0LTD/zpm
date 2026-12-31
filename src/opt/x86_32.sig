//! 32-bit x86 with SSE2: instruction selection, what the register allocator has to know, and
//! the output as x86_32_asm.sig's instructions. The order of the steps is that of x86-64.
//!
//! Six general registers hold values (ebp is the frame's, esp the stack's); bytes only fit
//! the first four. Nothing is kept free for the output: what needs one more register takes a
//! vector register or the stack. 64-bit integers are pairs (split64.sig) that meet again in
//! add/adc, sub/sbb and cmp/sbb. Conventions that give floats back on the x87 stack name
//! `as.st0` as the place.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
const split64 = @import("split64.sig");
const softfloat = @import("softfloat.sig");
pub const as = @import("x86_32_asm.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const x86_vector = @import("x86_vector.sig");
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const M = as.M;
const none = ir.none;
const Place = emit.Place;

const vec = as.vec;
/// For masks and copy cycles, and for copies from memory to memory; no value lives there.
const x6 = vec + 6;
const x7 = vec + 7;

/// The location of a float a convention returns on the x87 stack.
pub const top: u32 = ir.Loc.sse(as.st0 - as.vec);
/// The same for 80 bits, which no register here holds: what goes there is the address of the
/// value, a slot. As a `ret` operand it is where the value lies; as an argument of a call it is
/// where the value the callee gives back is put.
pub const top80: u32 = ir.Loc.sse(as.st0 - as.vec + 1);

/// Where a `ret` that jumps to another function has its target's address (`imm` 2): in a register
/// that is still free then, or in the frame.
pub const tail: u32 = ir.Loc.stack(0xff_ffff);

pub const Config = struct {
    /// Registers a function must give back as it found them.
    saved_gp: u32 = (1 << as.ebx) | (1 << as.esi) | (1 << as.edi),
    saved_sse: u32 = 0,
    sse41: bool = false,
    /// `.x86` is written with VEX, and vectors may have 32 bytes.
    avx: bool = false,
    popcnt: bool = false,
    lzcnt: bool = false,
    bmi: bool = false,
    /// Alignment of the stack pointer where this function is called, and what its calls need.
    in_align: u32 = 16,
    call_align: u32 = 16,
    /// Bytes of its own arguments that this function takes off the stack when it returns.
    pop: u32 = 0,
    /// Nothing is put around the body, which then may not need a frame.
    naked: bool = false,
    /// The function, its landing pads, and what follows its calls if they may return again
    /// (`twice`) begin with `endbr`.
    landing: bool = false,
    twice: bool = false,
    /// Only general registers may be used.
    general: bool = false,
    /// How each symbol is reached; those past the end are absolute.
    how: []const as.How = &.{},
    /// Receives the operation there is no code for when the function is refused because of one.
    refused: ?*ir.Op = null,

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

pub const Frame = struct {
    size: u32,
    /// Alignment forced on the stack pointer; 0: it was right already.
    realign: u32,
    saved_gp: u32,
};

/// Everything after the machine-independent passes. `sink` has label(block) and inst(as.M).
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !Frame {
    if (conf.general and softfloat.hasFloats(f)) return error.Unsupported;
    try select(f, s, &conf);
    const r = try ra.For(Target).run(f, s, conf);
    return run(f, s, conf, &r, sink);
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
/// A jump to another function that has to know where it goes to.
fn isFar(conf: *const Config, i: *const ir.Inst) bool {
    return i.op == .ret and (i.imm == 2 or (i.imm == 1 and conf.reach(i.info) == .got));
}
/// A register that no function gives back and that has no argument of the `ret`.
fn free(f: *const Func, v: V) ?u8 {
    const ar = f.rets(v);
    for ([_]u8{ as.eax, as.ecx, as.edx }) |g| {
        var k: usize = 0;
        while (k < ar.len) : (k += 2) {
            if (ra.regOf(Target, ar[k + 1]) == g) break;
        } else return g;
    }
    return null;
}
/// Atomics on 8 bytes work on slots (see `atomics`).
fn isEight(i: *const ir.Inst) bool {
    return i.op.isAtomic() and i.op != .fence and i.ty == .void;
}

/// What the allocator asks.
pub const Target = struct {
    pub const Config = Conf;
    pub const regs = as.st0 + 2;
    pub const vec = as.vec;
    pub const fixed = [_]u8{ as.esp, as.ebp, x6, x7, as.st0, as.st0 + 1 };

    pub fn allowed(g: u32, ty: Ty) bool {
        return ty != .i8 or g < 4;
    }
    pub fn costly(_: usize) bool {
        return false;
    }
    /// Operands read after the result's register, or one of the fixed ones, has been written.
    pub fn isLate(f: *const Func, v: V, k: u32, conf: Conf) bool {
        const i = &f.insts[v];
        return switch (i.op) {
            .x86 => x86_vector.isLate(i.aux, k, conf.avx),
            .sub, .sbb, .fsub, .fdiv, .fmin, .fmax => k >= 1,
            .add, .adc, .mul, .@"and", .@"or", .xor, .fadd, .fmul => i.flags.mem and k >= 1,
            .udiv, .sdiv, .urem, .srem, .mulhu, .mulhs => k == 1,
            .selcc => k == @as(u32, if (isBoth(i)) 2 else 1),
            .swap, .fetchadd => k == 0,
            .cas => if (isEight(i)) k == 0 else k <= 1,
            .pack => k == 1,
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
            else => i.flags.mem and k == 1 and isFixed(f, x),
        };
    }

    /// Registers that instructions insist on, and copies worth saving.
    pub fn constraints(r: *ra.Ra, conf: Conf) Error!void {
        const f = r.f;
        for (f.rpo[0..f.nr]) |b| {
            const w = ra.freq(f, b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                const p = r.pos[v];
                const at = p + ra.late;
                switch (i.op) {
                    .memcpy, .memmove, .memset => return error.Unsupported,
                    .udiv, .sdiv, .urem, .srem, .mulhu, .mulhs => {
                        for ([_]u32{ as.eax, as.edx }) |g| r.hold(g, .{ .start = at, .end = at, .next = 0 });
                        r.addTie(v, none, if (i.op == .udiv or i.op == .sdiv) as.eax else as.edx, w);
                        r.addTie(i.a, none, as.eax, w);
                    },
                    .cas, .swap, .fetchadd => {
                        if (isEight(i)) {
                            for (0..4) |g| r.hold(@intCast(g), .{ .start = at, .end = at, .next = 0 });
                        } else if (i.op == .cas) {
                            r.hold(as.eax, .{ .start = at, .end = at, .next = 0 });
                            r.addTie(v, none, as.eax, w);
                            r.addTie(i.c, none, as.eax, w);
                        } else both(r, v, i.c, w);
                    },
                    .shl, .shr, .sar => {
                        if (i.b != none) {
                            r.hold(as.ecx, .{ .start = at, .end = p + ra.def_at, .next = 0 });
                            r.addTie(i.b, none, as.ecx, w);
                        }
                        both(r, v, i.a, w);
                    },
                    .selcc => both(r, v, if (isBoth(i)) i.b else i.c, w),
                    .add, .sub, .adc, .sbb, .mul, .@"and", .@"or", .xor, .neg, .not, .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax, .fneg, .fabs, .copy, .trunc, .zext, .sext, .bswap, .bitcast, .pack => {
                        both(r, v, i.a, w);
                        if ((i.op.commutes() or i.op == .adc) and i.b != none and !i.flags.mem) both(r, v, i.b, w * 0.9);
                    },
                    .x86 => if (x86_vector.isTied(i.aux, conf.avx)) both(r, v, i.a, w),
                    else => {},
                }
            }
        }
    }
    fn both(r: *ra.Ra, x: V, y: V, w: f32) void {
        r.addTie(x, y, 0, w);
        r.addTie(y, x, 0, w);
    }
};
/// Equality of floats takes two flags; the choice is made the other way round then.
fn isBoth(i: *const ir.Inst) bool {
    return i.from != .void and i.cc == .eq;
}

// Selection.

pub fn select(f: *Func, s: *Scratch, conf: *const Config) Error!void {
    if (f.ptr != .i32) return error.Unsupported;
    try atomics(f, conf.general);
    try split64.run(f, s);
    const mark = s.pos;
    defer s.pos = mark;
    try sel.prepare(f);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) f.insts[v].flags.mark = false;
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
    try sweep(f, uses);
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
    try sweep(f, uses);
}

/// Reads the flags the instruction in front of it leaves.
fn wantsFlags(i: *const ir.Inst) bool {
    return switch (i.op) {
        .setcc, .selcc, .brcc => true,
        .adc, .sbb => i.c == none or i.flags.mem,
        else => false,
    };
}
/// Removes what nobody uses, value or flags.
fn sweep(f: *Func, uses: []u32) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].last;
        while (v != none) {
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            const gone = switch (i.op) {
                .cmpf, .testf, .fcmpf => !readsFlags(f, i.next),
                .add, .sub, .adc, .sbb => uses[v] == 0 and !(i.flags.mark and readsFlags(f, i.next)),
                .setcc, .selcc, .fcmp => uses[v] == 0,
                .load => uses[v] == 0 and !i.flags.@"volatile",
                else => uses[v] == 0 and i.op.isPure(),
            };
            if (gone) sel.drop(f, v, uses);
            v = pv;
        }
    }
}
/// Whether the flags are still wanted at `v`: only copies, which leave them alone, may stand
/// between who sets them and who reads them.
fn readsFlags(f: *const Func, v0: V) bool {
    var v = v0;
    while (v != none) : (v = f.insts[v].next) {
        const i = &f.insts[v];
        if (wantsFlags(i)) return true;
        switch (i.op) {
            .nop, .iconst, .copy, .reload, .spill, .sym, .slot => {},
            .lea => {},
            else => return false,
        }
    }
    return false;
}

/// 8-byte atomics, before 64-bit integers are split. A vector register reads or writes 8 bytes
/// at once; the others are cmpxchg8b, whose operands wait in slots: b holds what is expected
/// and receives what was there, c the operand. If only general registers may be used, that reads
/// and writes too: a comparison with 0 that would write 0, and an exchange.
fn atomics(f: *Func, general: bool) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var i = f.insts[v];
            if (i.ty != .i64) continue;
            if (general and i.flags.ordered and (i.op == .load or i.op == .store)) {
                if (i.b != none or i.imm != 0) i.a = try f.before(v, .{ .op = .lea, .ty = .i32, .a = i.a, .b = i.b, .scale = i.scale, .imm = i.imm });
                i.b = none;
                if (i.op == .load) {
                    i.op = .cas;
                    i.b = try f.iconst(v, .i64, 0);
                    i.c = i.b;
                } else i.op = .swap;
            }
            switch (i.op) {
                // Where the second half comes back; the front end may name only the first.
                .call => {
                    const c = f.call(v);
                    const h = f.halves orelse return error.Unsupported;
                    if (c.ret[1] == none) c.ret[1] = h.ret_hi;
                },
                .load => if (i.flags.ordered) {
                    var x = i;
                    x.ty = .f64;
                    x.flags.@"volatile" = true;
                    x.prev = none;
                    x.next = none;
                    const y = try f.before(v, x);
                    const j = &f.insts[v];
                    j.* = .{ .op = .bitcast, .ty = .i64, .from = .f64, .a = y, .block = j.block, .prev = j.prev, .next = j.next, .loc = j.loc };
                },
                .store => if (i.flags.ordered) {
                    const y = try f.before(v, .{ .op = .bitcast, .ty = .f64, .from = .i64, .a = i.c });
                    const j = &f.insts[v];
                    j.ty = .f64;
                    j.c = y;
                    j.flags.@"volatile" = true;
                },
                .swap, .fetchadd, .cas => {
                    const was = try f.before(v, .{ .op = .slot, .ty = .i32, .aux = try f.newSlot(8, 3) });
                    const arg = try f.before(v, .{ .op = .slot, .ty = .i32, .aux = try f.newSlot(8, 3) });
                    _ = try f.before(v, .{ .op = .store, .ty = .i64, .a = arg, .c = if (i.op == .cas) i.b else i.c });
                    if (i.op == .cas) _ = try f.before(v, .{ .op = .store, .ty = .i64, .a = was, .c = i.c });
                    _ = try f.before(v, .{ .op = i.op, .a = i.a, .b = was, .c = arg, .flags = i.flags });
                    const j = &f.insts[v];
                    j.* = .{ .op = .load, .ty = .i64, .a = was, .block = j.block, .prev = j.prev, .next = j.next, .loc = j.loc };
                },
                else => {},
            }
        }
    }
}

/// `x` in a register that has bytes.
fn narrow(f: *Func, at: V, k: u32) Error!void {
    const x = f.operand(at, k).?.*;
    if (x == none or isConst(f, x)) return;
    const from = f.typeOf(x);
    if (from == .i8) return;
    if (!from.isInt()) return error.Unsupported;
    const y = try f.before(at, .{ .op = .trunc, .ty = .i8, .from = from, .a = x });
    f.operand(at, k).?.* = y;
}

/// Every operation becomes one the processor has, constants go where it takes them.
fn legal(f: *Func, v: V, conf: *const Config) Error!void {
    const i = &f.insts[v];
    if (i.ty == .i64 or i.from == .i64) return error.Unsupported;
    switch (i.op) {
        .sym => i.flags.mark = conf.reach(i.aux) == .absolute,
        .add, .@"and", .@"or", .xor, .mul, .adc => {
            if (i.ty.isInt() and i.b != none and isConst(f, i.a) and !isConst(f, i.b)) std.mem.swap(V, &i.a, &i.b);
            immediate(f, i);
        },
        .sub, .sbb, .shl, .shr, .sar, .icmpc => immediate(f, i),
        .icmp => {
            if (i.ty == .i8) {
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
        .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem => if (i.b == none) {
            const c = try f.iconst(v, i.ty, i.imm);
            f.insts[v].b = c;
            f.insts[v].imm = 0;
        },
        .load, .lea, .store => {
            if (i.op == .store and i.ty == .i8) try narrow(f, v, 2);
            const j = &f.insts[v];
            if (j.b != none and isConst(f, j.b)) {
                j.imm +%= f.insts[j.b].imm << @intCast(j.scale);
                j.b = none;
                j.scale = 0;
            }
            j.imm = ir.signExtend(j.imm, 32);
        },
        .zext, .sext => if (i.from == .i8) try narrow(f, v, 0),
        .swap, .fetchadd => if (i.ty == .i8) try narrow(f, v, 2),
        .cas => if (i.ty == .i8) {
            try narrow(f, v, 1);
            try narrow(f, v, 2);
        },
        .call => if (i.a != none) {
            // The target's register may be wanted by an argument: it waits above the others.
            const args = f.args(v);
            var k: usize = 1;
            while (k < args.len) : (k += 2) if (@as(ir.Loc, @bitCast(args[k])).kind != .stack) {
                f.call(v).stack_size += 4;
                break;
            };
        },
        .clz, .ctz => {
            if (i.ty != .i32) return error.Unsupported;
            if (if (i.op == .clz) conf.lzcnt else conf.bmi) return;
            // Marked: the operand is not 0.
            const x = i.a;
            const op = i.op;
            const zero = try f.before(v, .{ .op = .icmp, .ty = .i32, .cc = .eq, .a = x });
            if (op == .clz) {
                const y = try f.before(v, .{ .op = .@"or", .ty = .i32, .a = x, .imm = 1 });
                const n = try f.before(v, .{ .op = .clz, .ty = .i32, .a = y, .flags = .{ .mark = true } });
                const one = try f.before(v, .{ .op = .zext, .ty = .i32, .from = .i8, .a = zero });
                const j = &f.insts[v];
                j.op = .add;
                j.a = n;
                j.b = one;
            } else {
                const n = try f.before(v, .{ .op = .ctz, .ty = .i32, .a = x, .flags = .{ .mark = true } });
                const all = try f.iconst(v, .i32, 32);
                const j = &f.insts[v];
                j.op = .select;
                j.a = zero;
                j.b = all;
                j.c = n;
            }
        },
        .popcnt => {
            if (i.ty != .i32) return error.Unsupported;
            if (conf.popcnt) return;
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
        else => {},
    }
}
fn immediate(f: *const Func, i: *ir.Inst) void {
    if (i.b == none or (!i.ty.isInt() and i.op != .icmpc)) return;
    if (!isConst(f, i.b)) return;
    i.imm = f.insts[i.b].imm;
    i.b = none;
}

const Flags = struct { cc: ir.Cc, float: bool };
/// The flags of condition `c`, computed in front of `at`; what to test. `at` is `c` itself
/// when the condition is wanted as a value.
fn flags(f: *Func, at: V, c: V, uses: []u32) Error!Flags {
    const d = f.insts[c];
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) sel.release(f, c, uses);
        if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne)) {
            const e = f.insts[d.a];
            // Not one that reads memory: another block may have folded its load in already.
            if (e.op == .@"and" and e.ty == d.ty and !e.flags.mem and (e.ty != .i8 or bytes(f, &e))) {
                sel.release(f, d.a, uses);
                _ = try f.before(at, .{ .op = .testf, .ty = d.ty, .a = e.a, .b = e.b, .imm = e.imm });
                return .{ .cc = d.cc, .float = false };
            }
            _ = try f.before(at, .{ .op = .testf, .ty = d.ty, .a = d.a, .b = d.a });
            return .{ .cc = d.cc, .float = false };
        }
        _ = try f.before(at, .{ .op = .cmpf, .ty = d.ty, .a = d.a, .b = d.b, .imm = d.imm });
        return .{ .cc = d.cc, .float = false };
    }
    if (d.op == .icmpc) {
        // cmp of the lower halves, then sbb of the upper ones: its flags are the whole's.
        if (at != c) sel.release(f, c, uses);
        try borrow(f, at, d.c, uses);
        _ = try f.before(at, .{ .op = .sbb, .ty = .i32, .a = d.a, .b = d.b, .imm = d.imm, .flags = .{ .mark = true } });
        return .{ .cc = d.cc, .float = false };
    }
    if (d.op == .fcmp and !d.ty.isVec() and d.ty.isFloat()) {
        if (at != c) sel.release(f, c, uses);
        var a = d.a;
        var b = d.b;
        var cc = d.cc;
        if (cc == .ult or cc == .ule) {
            std.mem.swap(V, &a, &b);
            cc = cc.swap();
        }
        _ = try f.before(at, .{ .op = .fcmpf, .ty = d.ty, .a = a, .b = b });
        return .{ .cc = cc, .float = cc == .eq or cc == .ne };
    }
    if (f.typeOf(c) == .i8) {
        _ = try f.before(at, .{ .op = .testf, .ty = .i8, .a = c, .b = c });
    } else _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = c, .imm = 0xff });
    return .{ .cc = .ne, .float = false };
}
/// Both operands are in registers that have bytes.
fn bytes(f: *const Func, i: *const ir.Inst) bool {
    return f.typeOf(i.a) == .i8 and (i.b == none or f.typeOf(i.b) == .i8);
}
/// Sets carry in front of `at` where `c` is 1; the use of `c` by who asks is over.
fn borrow(f: *Func, at: V, c: V, uses: []u32) Error!void {
    const d = f.insts[c];
    if (d.op == .icmp and d.cc == .ult and d.ty.isInt()) {
        sel.release(f, c, uses);
        _ = try f.before(at, .{ .op = .cmpf, .ty = d.ty, .a = d.a, .b = d.b, .imm = d.imm });
        return;
    }
    if (d.op == .icmp and d.cc == .ugt and d.ty.isInt() and d.b != none) {
        sel.release(f, c, uses);
        _ = try f.before(at, .{ .op = .cmpf, .ty = d.ty, .a = d.b, .b = d.a });
        return;
    }
    if (f.constOf(c)) |x| {
        // 0 < x
        uses[c] -= 1;
        const zero = try f.iconst(at, .i32, 0);
        uses[zero] = 1;
        _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = zero, .imm = x & 1 });
        return;
    }
    const zero = try f.iconst(at, .i8, 0);
    uses[zero] = 1;
    _ = try f.before(at, .{ .op = .cmpf, .ty = .i8, .a = zero, .b = c });
}

fn lower(f: *Func, v: V, uses: []u32) Error!void {
    const i = &f.insts[v];
    switch (i.op) {
        .cbr => {
            const r = try flags(f, v, i.a, uses);
            i.op = .brcc;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
        },
        .select => {
            if (i.ty.isVec()) return error.Unsupported;
            const r = try flags(f, v, i.a, uses);
            i.op = .selcc;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
        },
        .icmp, .icmpc, .fcmp => {
            if (uses[v] == 0) return;
            if (i.op != .icmpc and i.ty.isVec()) return error.Unsupported;
            if (i.op == .fcmp and (i.cc == .eq or i.cc == .ne)) {
                // A mask in a vector register: no second register for the parity.
                i.from = i.ty;
                i.ty = .i8;
                return;
            }
            const r = try flags(f, v, v, uses);
            i.* = .{ .op = .setcc, .ty = .i8, .cc = r.cc, .block = i.block, .prev = i.prev, .next = i.next, .loc = i.loc };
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
            try borrow(f, v, c, uses);
            f.insts[v].c = none;
        },
        .add => if (i.b != none and i.ty == .i32) {
            // x + (y << n)
            inline for (.{ .{ "a", "b" }, .{ "b", "a" } }) |n| {
                const d = f.insts[@field(i, n[0])];
                if (i.op == .add and !i.flags.mark and d.op == .shl and d.b == none and d.imm <= 3 and d.ty == i.ty and uses[@field(i, n[0])] == 1) {
                    const base = @field(i, n[1]);
                    const old = @field(i, n[0]);
                    i.op = .lea;
                    i.a = base;
                    i.b = d.a;
                    i.scale = @intCast(d.imm);
                    i.imm = 0;
                    f.remove(old);
                }
            }
            if (i.op == .lea) return;
        },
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
        .add, .sub, .@"and", .@"or", .xor, .mul => j.ty == .i32,
        .adc, .sbb => j.c == none,
        .cmpf, .fcmpf => true,
        .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax => !j.ty.isVec(),
        else => false,
    };
    if (!fold or j.b == none or j.c != none) return;
    // The flags' user already names what they were made of.
    if (j.op.commutes() and !j.flags.mark and !sel.foldableLoad(f, j.b, v, uses) and sel.foldableLoad(f, j.a, v, uses)) std.mem.swap(V, &j.a, &j.b);
    if (j.a == j.b or !sel.foldableLoad(f, j.b, v, uses)) return;
    const d = f.insts[j.b];
    if (d.from != .void or d.ty != j.ty) return;
    const old = j.b;
    j.b = d.a;
    j.c = d.b;
    j.scale = d.scale;
    j.imm = d.imm;
    j.flags.mem = true;
    f.remove(old);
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
            .phi => false,
            .ret => f.rets(v)[2 * k + 1] == top80,
            .call => k > 0,
            .load, .lea, .store => k == 0,
            else => (it.flags.mem and k == 1) or (isEight(it) and k > 0),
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
        // Not between flags and their user.
        while (wantsFlags(&f.insts[at]) and f.insts[at].prev != none) {
            const q = f.insts[at].prev;
            at = q;
            switch (f.insts[q].op) {
                .cmpf, .testf, .fcmpf, .add, .sub => break,
                else => {},
            }
        }
        const c = try f.make(i);
        f.linkBefore(at, c);
        // The operand array may be the instruction's own fields: take the pointer again.
        f.operand(v, k).?.* = c;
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
        frame: Frame,

        fn out(e: *Self, m0: M) !void {
            var m = m0;
            m.loc = e.loc;
            try e.sink.inst(m);
        }
        fn reg(e: *Self, v: V) Error!u8 {
            if (v == none) return error.Unsupported;
            const g = e.r.reg[v];
            if (g == ra.no_reg) return error.Unsupported;
            return g;
        }
        fn slotMem(e: *Self, slot: u32, off: i64) emit.Mem {
            return .{ .base = as.esp, .disp = @intCast(@as(i64, e.f.slots[slot].off) + off) };
        }
        fn mem(m: emit.Mem) as.Arg {
            return .{ .mem = .{ .base = m.base, .index = m.index, .scale = m.scale, .disp = m.disp } };
        }
        /// [a + (b << scale) + imm]
        fn address(e: *Self, a: V, b: V, scale: u8, imm: i64) Error!as.Mem {
            const d = &e.f.insts[a];
            var m: as.Mem = .{ .disp = @truncate(imm) };
            if (d.op == .slot) {
                m.base = as.esp;
                m.disp = @truncate(@as(i64, e.f.slots[d.aux].off) + d.imm + imm);
            } else if (isConst(e.f, a)) {
                m.disp = @truncate(imm +% d.imm);
            } else if (isFixed(e.f, a)) {
                m.sym = d.aux;
                m.disp = @truncate(imm +% d.imm);
            } else m.base = try e.reg(a);
            if (b != none) {
                m.index = try e.reg(b);
                m.scale = scale;
            }
            return m;
        }
        /// Operand b of a two-operand instruction.
        fn right(e: *Self, i: *const ir.Inst) Error!as.Arg {
            if (i.flags.mem) return .{ .mem = try e.address(i.b, i.c, i.scale, i.imm) };
            if (i.b == none) return .{ .imm = i.imm };
            return .{ .reg = try e.reg(i.b) };
        }
        fn grow(e: *Self, by: i32) !void {
            // Without touching the flags.
            try e.out(.{ .op = .lea, .d = as.esp, .b = .{ .mem = .{ .base = as.esp, .disp = by } } });
        }
        fn copy(e: *Self, ty: Ty, d: u8, s: u8) !void {
            if (d == s) return;
            if (d >= vec and s >= vec) return e.out(.{ .op = .fmov, .ty = ty, .d = d, .b = .{ .reg = s } });
            if (d >= vec) return e.out(.{ .op = .movd, .d = d, .b = .{ .reg = s } });
            if (s >= vec) return e.out(.{ .op = .movd, .d = d, .a = s });
            try e.out(.{ .op = .mov, .d = d, .b = .{ .reg = s } });
        }

        // Parallel copies.
        fn move(e: *Self, d: Place, v: V, ty: Ty) Error!void {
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
            try e.push(d, s, ty);
        }
        fn push(e: *Self, d: Place, s: Place, ty: Ty) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = ty };
            e.nm += 1;
        }
        /// In a vector register, 4 bytes are a float's.
        fn shape(ty: Ty) Ty {
            return if (ty.isInt()) .f32 else ty;
        }
        pub fn one(e: *Self, m: emit.Move) !void {
            switch (m.d) {
                .reg => |d| if (d == as.st0) switch (m.s) {
                    .reg => |s| {
                        try e.grow(-8);
                        try e.out(.{ .op = .fstore, .ty = m.ty, .a = s, .b = .{ .mem = .{ .base = as.esp } } });
                        try e.out(.{ .op = .fld, .ty = m.ty, .b = .{ .mem = .{ .base = as.esp } } });
                        try e.grow(8);
                    },
                    .mem => |x| try e.out(.{ .op = .fld, .ty = m.ty, .b = mem(x) }),
                    else => return error.Unsupported,
                } else switch (m.s) {
                    .reg => |s| if (s == as.st0) {
                        try e.grow(-8);
                        try e.out(.{ .op = .fstp, .ty = m.ty, .b = .{ .mem = .{ .base = as.esp } } });
                        try e.out(.{ .op = .fload, .ty = m.ty, .d = d, .b = .{ .mem = .{ .base = as.esp } } });
                        try e.grow(8);
                    } else try e.copy(m.ty, d, s),
                    .imm => |x| if (d >= vec)
                        return error.Unsupported
                    else if (ir.signExtend(x, m.ty.bits()) == 0)
                        // Copies are never made between flags and their user.
                        try e.out(.{ .op = .xor, .d = d, .b = .{ .reg = d } })
                    else
                        try e.out(.{ .op = .mov, .d = d, .b = .{ .imm = x } }),
                    .mem => |x| if (d >= vec)
                        try e.out(.{ .op = .fload, .ty = shape(m.ty), .d = d, .b = mem(x) })
                    else if (m.ty.size() < 4)
                        try e.out(.{ .op = .movzx, .from = m.ty, .d = d, .b = mem(x) })
                    else
                        try e.out(.{ .op = .mov, .d = d, .b = mem(x) }),
                    .addr => |x| try e.out(.{ .op = .lea, .d = d, .b = mem(x) }),
                },
                .mem => |d| switch (m.s) {
                    .reg => |s| if (s == as.st0)
                        try e.out(.{ .op = .fstp, .ty = m.ty, .b = mem(d) })
                    else if (s >= vec)
                        try e.out(.{ .op = .fstore, .ty = shape(m.ty), .a = s, .b = mem(d) })
                    else
                        try e.out(.{ .op = .store, .ty = m.ty, .a = s, .b = mem(d) }),
                    .imm => |x| try e.out(.{ .op = .store, .ty = m.ty, .b = mem(d), .imm = x }),
                    .mem => |x| {
                        if (m.ty.size() == 4 and e.conf.general) {
                            // The first counts from the stack pointer as it was, the second as it is again.
                            try e.out(.{ .op = .push, .b = mem(x) });
                            return e.out(.{ .op = .pop, .b = mem(d) });
                        }
                        if (m.ty.size() >= 4) {
                            const ty = shape(m.ty);
                            try e.out(.{ .op = .fload, .ty = ty, .d = x7, .b = mem(x) });
                            return e.out(.{ .op = .fstore, .ty = ty, .a = x7, .b = mem(d) });
                        }
                        // Exactly its bytes: a stack argument has neighbours.
                        var from = x;
                        var to = d;
                        if (from.base == as.esp) from.disp += 4;
                        if (to.base == as.esp) to.disp += 4;
                        try e.out(.{ .op = .push, .b = .{ .reg = as.eax } });
                        try e.out(.{ .op = .movzx, .from = m.ty, .d = as.eax, .b = mem(from) });
                        try e.out(.{ .op = .store, .ty = m.ty, .a = as.eax, .b = mem(to) });
                        try e.out(.{ .op = .pop, .b = .{ .reg = as.eax } });
                    },
                    .addr => |x| {
                        if (x.base != as.esp or x.index != ra.no_reg) return error.Unsupported;
                        try e.out(.{ .op = .store, .a = as.esp, .b = mem(d) });
                        if (x.disp != 0) try e.out(.{ .op = .add, .b = mem(d), .imm = x.disp });
                    },
                },
                else => return error.Unsupported,
            }
        }
        fn flush(e: *Self) !void {
            return emit.parallel(e, vec);
        }
        pub fn temp(_: *Self, _: bool) u8 {
            return x6;
        }
        pub fn exchange(e: *Self, x: u8, y: u8) !bool {
            if (x >= vec or y >= vec) return false;
            try e.out(.{ .op = .xchg, .d = x, .a = y });
            return true;
        }
        /// Exchanges two places of which one or both are in memory, where no vector register may help.
        pub fn swap(e: *Self, x: Place, y: Place, ty: Ty) !bool {
            if (!e.conf.general or ty.size() != 4) return false;
            if (x == .mem and y == .mem) {
                try e.out(.{ .op = .push, .b = mem(x.mem) });
                try e.out(.{ .op = .push, .b = mem(deeper(y.mem)) });
                try e.out(.{ .op = .pop, .b = mem(deeper(x.mem)) });
                try e.out(.{ .op = .pop, .b = mem(y.mem) });
                return true;
            }
            const g = if (x == .reg) x.reg else if (y == .reg) y.reg else return false;
            const m = if (x == .mem) x.mem else if (y == .mem) y.mem else return false;
            if (g >= vec) return false;
            try e.out(.{ .op = .push, .b = .{ .reg = g } });
            try e.out(.{ .op = .mov, .d = g, .b = mem(deeper(m)) });
            try e.out(.{ .op = .pop, .b = mem(m) });
            return true;
        }
        /// `m` while there are 4 more bytes on the stack.
        fn deeper(m0: emit.Mem) emit.Mem {
            var m = m0;
            if (m.base == as.esp) m.disp += 4;
            return m;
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

        fn enter(e: *Self) !void {
            if (e.conf.landing) try e.out(.{ .op = .endbr });
            try e.out(.{ .op = .push, .b = .{ .reg = as.ebp } });
            try e.out(.{ .op = .mov, .d = as.ebp, .b = .{ .reg = as.esp } });
            for (0..8) |g| if ((e.frame.saved_gp >> @intCast(g)) & 1 != 0) try e.out(.{ .op = .push, .b = .{ .reg = @intCast(g) } });
            if (e.frame.realign != 0) try e.out(.{ .op = .@"and", .d = as.esp, .b = .{ .imm = -@as(i64, e.frame.realign) } });
            // Every page is touched, in order: the stack grows only that way.
            var size: i64 = e.frame.size;
            if (size >= far) {
                const whole = size & ~@as(i64, page - 1);
                try e.out(.{ .op = .lea, .d = as.edi, .b = .{ .mem = .{ .base = as.esp, .disp = @intCast(-whole) } } });
                try e.out(.{ .op = .probe, .d = as.edi });
                size -= whole;
            }
            while (size >= page) : (size -= page) {
                try e.out(.{ .op = .sub, .d = as.esp, .b = .{ .imm = page } });
                try e.out(.{ .op = .@"test", .d = as.esp, .b = .{ .mem = .{ .base = as.esp } } });
            }
            if (size != 0) try e.out(.{ .op = .sub, .d = as.esp, .b = .{ .imm = size } });
        }
        /// What was in the registers and the stack when this function began.
        fn restore(e: *Self) !void {
            const n: i32 = @popCount(e.frame.saved_gp);
            if (e.frame.size != 0 or e.frame.realign != 0) {
                if (n == 0) {
                    try e.out(.{ .op = .mov, .d = as.esp, .b = .{ .reg = as.ebp } });
                } else try e.out(.{ .op = .lea, .d = as.esp, .b = .{ .mem = .{ .base = as.ebp, .disp = -4 * n } } });
            }
            var g: u8 = 8;
            while (g > 0) {
                g -= 1;
                if ((e.frame.saved_gp >> @intCast(g)) & 1 != 0) try e.out(.{ .op = .pop, .b = .{ .reg = g } });
            }
            try e.out(.{ .op = .pop, .b = .{ .reg = as.ebp } });
        }
        /// Where a jump's target waits if no register is free: under the saved ones.
        fn waits(e: *Self) emit.Mem {
            return .{ .base = as.ebp, .disp = -4 * (@as(i32, @popCount(e.frame.saved_gp)) + 1) };
        }
        /// The function ends with a jump to another one, whose arguments are in place.
        fn onward(e: *Self, v: V) !void {
            const i = &e.f.insts[v];
            if (!isFar(&e.conf, i)) {
                try e.restore();
                return e.out(.{ .op = .jmp_sym, .aux = i.info, .how = e.conf.reach(i.info) });
            }
            if (free(e.f, v)) |g| {
                try e.restore();
                return e.out(if (i.imm == 2) .{ .op = .jmp_reg, .b = .{ .reg = g } } else .{ .op = .jmp_sym, .d = g, .aux = i.info, .how = .got });
            }
            // The target takes the place of the caller's ebp, right under the return address: a
            // return goes there, and leaves the stack as a call of it would have.
            const wait = e.waits();
            try e.out(if (i.imm == 2) .{ .op = .mov, .d = as.ebx, .b = mem(wait) } else .{ .op = .sym, .d = as.ebx, .aux = i.info, .how = .got });
            try e.out(.{ .op = .xchg_mem, .d = as.ebx, .b = .{ .mem = .{ .base = as.ebp } } });
            try e.out(.{ .op = .store, .a = as.ebx, .b = mem(wait) });
            try e.out(.{ .op = .lea, .d = as.esp, .b = mem(wait) });
            try e.out(.{ .op = .pop, .b = .{ .reg = as.ebp } });
            var g: u8 = 8;
            while (g > 0) {
                g -= 1;
                if ((e.frame.saved_gp >> @intCast(g)) & 1 != 0) try e.out(.{ .op = .pop, .b = .{ .reg = g } });
            }
            try e.out(.{ .op = .ret });
        }

        /// d <- a op b, for the machine's d <- d op b.
        fn binary(e: *Self, op: as.Op, ty: Ty, i: *const ir.Inst, d: u8) !void {
            var a = try e.reg(i.a);
            var b = try e.right(i);
            if (b == .imm and d >= vec) return error.Unsupported;
            if (b == .reg and b.reg == d and d != a) {
                if (!i.op.commutes() and i.op != .adc) return error.Unsupported;
                b = .{ .reg = a };
                a = d;
            }
            try e.copy(ty, d, a);
            try e.out(.{ .op = op, .ty = ty, .d = d, .b = b });
        }
        /// Sign bits, or all but them, in x6.
        fn signs(e: *Self, ty: Ty, sign: bool) !void {
            const wide = ty.elem() == .f64;
            const it: Ty = if (wide) .v2i64 else .v4i32;
            try e.out(.{ .op = .vones, .ty = it, .d = x6 });
            try e.out(.{ .op = if (sign) .vshl else .vshr, .ty = it, .d = x6, .imm = if (!sign) 1 else if (wide) 63 else 31 });
        }
        fn number(e: *Self, i: *const ir.Inst, d: u8) !void {
            const sp: as.Arg = .{ .mem = .{ .base = as.esp } };
            const lo = ir.signExtend(i.imm, 32);
            const hi = i.imm >> 32;
            if (i.imm == 0 or (i.ty == .f32 and lo == 0)) return e.out(.{ .op = .fxor, .ty = i.ty, .d = d, .b = .{ .reg = d } });
            if (i.ty.isVec()) return error.Unsupported;
            if (i.ty == .f32) {
                try e.out(.{ .op = .push, .b = .{ .imm = lo } });
                try e.out(.{ .op = .fload, .ty = .f32, .d = d, .b = sp });
                return e.grow(4);
            }
            // Written in halves, so read in halves.
            try e.out(.{ .op = .push, .b = .{ .imm = hi } });
            if (lo == 0) {
                try e.out(.{ .op = .fload, .ty = .f32, .d = d, .b = sp });
                try e.out(.{ .op = .vshl, .ty = .v2i64, .d = d, .imm = 32 });
                return e.grow(4);
            }
            try e.out(.{ .op = .push, .b = .{ .imm = lo } });
            try e.out(.{ .op = .fload, .ty = .f32, .d = d, .b = sp });
            try e.out(.{ .op = .fload, .ty = .f32, .d = x6, .b = .{ .mem = .{ .base = as.esp, .disp = 4 } } });
            try e.out(.{ .op = .interleave, .ty = .v4i32, .d = d, .b = .{ .reg = x6 } });
            try e.grow(8);
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot => {},
                .iconst => {
                    if (d == ra.no_reg) return;
                    if (i.ty.isSse()) return e.number(i, d);
                    const x = ir.signExtend(i.imm, i.ty.bits());
                    if (x == 0 and !readsFlags(f, i.next)) return e.out(.{ .op = .xor, .d = d, .b = .{ .reg = d } });
                    try e.out(.{ .op = .mov, .d = d, .b = .{ .imm = x } });
                },
                .sym => if (d != ra.no_reg) try e.out(.{ .op = .sym, .d = d, .aux = i.aux, .imm = i.imm, .how = e.conf.reach(i.aux) }),
                .add => {
                    if (i.ty.isVec()) return e.binary(.vadd, i.ty, i, d);
                    const a = try e.reg(i.a);
                    if (d != a and !i.flags.mem and !i.flags.mark) {
                        if (i.b == none) return e.out(.{ .op = .lea, .d = d, .b = .{ .mem = .{ .base = a, .disp = @truncate(i.imm) } } });
                        const x = try e.reg(i.b);
                        if (x != d) return e.out(.{ .op = .lea, .d = d, .b = .{ .mem = .{ .base = a, .index = x } } });
                    }
                    try e.binary(.add, .i32, i, d);
                },
                .sub => try e.binary(if (i.ty.isVec()) .vsub else .sub, if (i.ty.isVec()) i.ty else .i32, i, d),
                .@"and" => try e.binary(if (i.ty.isVec()) .vand else .@"and", if (i.ty.isVec()) i.ty else .i32, i, d),
                .@"or" => try e.binary(if (i.ty.isVec()) .vor else .@"or", if (i.ty.isVec()) i.ty else .i32, i, d),
                .xor => try e.binary(if (i.ty.isVec()) .vxor else .xor, if (i.ty.isVec()) i.ty else .i32, i, d),
                .adc, .sbb => {
                    if (i.c != none and !i.flags.mem) return error.Unsupported;
                    try e.binary(if (i.op == .adc) .adc else .sbb, .i32, i, d);
                },
                .mul => {
                    if (i.ty.isVec()) return e.binary(.vmul, i.ty, i, d);
                    if (i.b == none) {
                        const a = try e.reg(i.a);
                        switch (i.imm) {
                            3, 5, 9 => return e.out(.{ .op = .lea, .d = d, .b = .{ .mem = .{ .base = a, .index = a, .scale = @intCast(@ctz(@as(u64, @intCast(i.imm - 1)))) } } }),
                            else => {},
                        }
                        return e.out(.{ .op = .imul3, .d = d, .b = .{ .reg = a }, .imm = i.imm });
                    }
                    try e.binary(.imul, .i32, i, d);
                },
                .shl, .shr, .sar => {
                    if (i.ty.isVec()) {
                        if (i.b != none) return error.Unsupported;
                        try e.copy(i.ty, d, try e.reg(i.a));
                        return e.out(.{ .op = switch (i.op) {
                            .shl => .vshl,
                            .shr => .vshr,
                            else => .vsar,
                        }, .ty = i.ty, .d = d, .imm = i.imm });
                    }
                    const op: as.Op = switch (i.op) {
                        .shl => .shl,
                        .shr => .shr,
                        else => .sar,
                    };
                    if (i.b == none) {
                        try e.copy(.i32, d, try e.reg(i.a));
                        if (i.imm & 31 != 0) try e.out(.{ .op = op, .d = d, .b = .{ .imm = i.imm } });
                        return;
                    }
                    try e.push(.{ .reg = d }, .{ .reg = try e.reg(i.a) }, .i32);
                    try e.push(.{ .reg = as.ecx }, .{ .reg = try e.reg(i.b) }, .i32);
                    try e.flush();
                    try e.out(.{ .op = op, .d = d, .b = .{ .reg = as.ecx } });
                },
                .mulhu, .mulhs => {
                    if (i.ty != .i32) return error.Unsupported;
                    const x = try e.reg(i.b);
                    try e.copy(.i32, as.eax, try e.reg(i.a));
                    try e.out(.{ .op = if (i.op == .mulhu) .mul else .imul1, .b = .{ .reg = x } });
                    try e.copy(.i32, d, as.edx);
                },
                .udiv, .sdiv, .urem, .srem => {
                    if (i.ty != .i32) return error.Unsupported;
                    const signed = i.op == .sdiv or i.op == .srem;
                    const x = try e.reg(i.b);
                    try e.copy(.i32, as.eax, try e.reg(i.a));
                    try e.out(if (signed) .{ .op = .cdq } else .{ .op = .xor, .d = as.edx, .b = .{ .reg = as.edx } });
                    try e.out(.{ .op = if (signed) .idiv else .div, .b = .{ .reg = x } });
                    try e.copy(.i32, d, if (i.op == .udiv or i.op == .sdiv) as.eax else as.edx);
                },
                .neg, .not, .bswap => {
                    if (!i.ty.isInt() or (i.op == .bswap and i.ty != .i32)) return error.Unsupported;
                    try e.copy(.i32, d, try e.reg(i.a));
                    try e.out(.{ .op = switch (i.op) {
                        .neg => .neg,
                        .not => .not,
                        else => .bswap,
                    }, .d = d });
                },
                .clz, .ctz, .popcnt => {
                    if (i.ty != .i32) return error.Unsupported;
                    const a: as.Arg = .{ .reg = try e.reg(i.a) };
                    if (i.op == .popcnt) return e.out(.{ .op = .popcnt, .d = d, .b = a });
                    if (!i.flags.mark) return e.out(.{ .op = if (i.op == .clz) .lzcnt else .tzcnt, .d = d, .b = a });
                    try e.out(.{ .op = if (i.op == .clz) .bsr else .bsf, .d = d, .b = a });
                    if (i.op == .clz) try e.out(.{ .op = .xor, .d = d, .b = .{ .imm = 31 } });
                },
                .fadd => try e.binary(.fadd, i.ty, i, d),
                .fsub => try e.binary(.fsub, i.ty, i, d),
                .fmul => try e.binary(.fmul, i.ty, i, d),
                .fdiv => try e.binary(.fdiv, i.ty, i, d),
                .fmin => try e.binary(.fmin, i.ty, i, d),
                .fmax => try e.binary(.fmax, i.ty, i, d),
                .fneg, .fabs => {
                    try e.signs(i.ty, i.op == .fneg);
                    try e.copy(i.ty, d, try e.reg(i.a));
                    try e.out(.{ .op = if (i.op == .fneg) .fxor else .fand, .ty = i.ty, .d = d, .b = .{ .reg = x6 } });
                },
                .fsqrt => try e.out(.{ .op = .fsqrt, .ty = i.ty, .d = d, .b = .{ .reg = try e.reg(i.a) } }),
                .fround => {
                    if (!e.conf.sse41) return error.Unsupported;
                    try e.out(.{ .op = .fround, .ty = i.ty, .d = d, .b = .{ .reg = try e.reg(i.a) }, .imm = 8 | i.imm });
                },
                .cmpf => try e.out(.{ .op = .cmp, .ty = i.ty, .d = try e.reg(i.a), .b = try e.right(i) }),
                .testf => try e.out(.{ .op = .@"test", .ty = i.ty, .d = try e.reg(i.a), .b = try e.right(i) }),
                .fcmpf => try e.out(.{ .op = .fcmp, .ty = i.ty, .d = try e.reg(i.a), .b = try e.right(i) }),
                .fcmp => {
                    try e.copy(i.from, x6, try e.reg(i.a));
                    try e.out(.{ .op = if (i.cc == .eq) .fcmpeq else .fcmpne, .ty = i.from, .d = x6, .b = .{ .reg = try e.reg(i.b) } });
                    try e.out(.{ .op = .movd, .d = d, .a = x6 });
                    try e.out(.{ .op = .@"and", .d = d, .b = .{ .imm = 1 } });
                },
                .setcc => {
                    if (i.from != .void) return error.Unsupported;
                    try e.out(.{ .op = .setcc, .cc = as.cond(i.cc), .d = d });
                },
                .selcc => {
                    const fl = i.ty.isSse();
                    const swapped = isBoth(i);
                    const from = try e.reg(if (swapped) i.b else i.c);
                    const b: as.Arg = .{ .reg = try e.reg(if (swapped) i.c else i.b) };
                    try e.copy(i.ty, d, from);
                    const op: as.Op = if (fl) .fcmov else .cmov;
                    // Floats are unequal where zero is clear or, with a NaN, parity is set.
                    try e.out(.{ .op = op, .ty = i.ty, .cc = if (swapped) .ne else as.cond(i.cc), .d = d, .b = b });
                    if (i.from != .void) try e.out(.{ .op = op, .ty = i.ty, .cc = .p, .d = d, .b = b });
                },
                .copy => try e.copy(i.ty, d, try e.reg(i.a)),
                .trunc => try e.copy(.i32, d, try e.reg(i.a)),
                .zext, .sext => {
                    if (i.from != .i8 and i.from != .i16) return error.Unsupported;
                    try e.out(.{ .op = if (i.op == .zext) .movzx else .movsx, .from = i.from, .d = d, .b = .{ .reg = try e.reg(i.a) } });
                },
                .bitcast => {
                    if (i.ty.isSse() != i.from.isSse() and i.ty.size() != 4) return error.Unsupported;
                    try e.copy(i.ty, d, try e.reg(i.a));
                },
                .pack => {
                    try e.copy(i.ty, d, try e.reg(i.a));
                    var hi = try e.reg(i.b);
                    if (hi < vec) {
                        try e.copy(.f32, x6, hi);
                        hi = x6;
                    }
                    try e.out(.{ .op = .interleave, .ty = .v4i32, .d = d, .b = .{ .reg = hi } });
                },
                .unpack => {
                    var a = try e.reg(i.a);
                    if (i.imm != 0) {
                        const t = if (d >= vec) d else x6;
                        try e.out(.{ .op = .shuffle, .ty = .v4i32, .d = t, .b = .{ .reg = a }, .imm = 0x55 });
                        a = t;
                    }
                    try e.copy(.f64, d, a);
                },
                .sitofp => {
                    // Its upper lanes would wait for who wrote them last.
                    try e.out(.{ .op = .fxor, .ty = i.ty, .d = d, .b = .{ .reg = d } });
                    try e.out(.{ .op = .cvt_int_float, .ty = i.ty, .from = i.from, .d = d, .b = .{ .reg = try e.reg(i.a) } });
                },
                .fptosi => try e.out(.{ .op = .cvt_float_int, .ty = i.ty, .from = i.from, .d = d, .b = .{ .reg = try e.reg(i.a) } }),
                .fpext, .fptrunc => try e.out(.{ .op = .cvt_float, .ty = i.ty, .from = i.from, .d = d, .b = .{ .reg = try e.reg(i.a) } }),
                .splat => {
                    if (i.ty.size() != 16) return error.Unsupported;
                    var a = try e.reg(i.a);
                    const size = i.ty.elem().size();
                    if (a < vec) {
                        if (size == 8) return error.Unsupported;
                        try e.copy(.f32, d, a);
                        a = d;
                    }
                    if (size == 1) {
                        try e.copy(i.ty, d, a);
                        try e.out(.{ .op = .interleave, .ty = .v16i8, .d = d, .b = .{ .reg = d } });
                        a = d;
                    }
                    if (size < 4) {
                        try e.out(.{ .op = .shuffle_low, .ty = .v8i16, .d = d, .b = .{ .reg = a } });
                        a = d;
                    }
                    try e.out(.{ .op = .shuffle, .ty = .v4i32, .d = d, .b = .{ .reg = a }, .imm = if (size == 8) 0x44 else 0 });
                },
                .extract => {
                    var a = try e.reg(i.a);
                    const wide = i.ty.size() == 8;
                    if (i.from.size() != 16 or i.ty.size() < 4 or (wide and d < vec)) return error.Unsupported;
                    if (i.imm != 0) {
                        const t = if (d >= vec) d else x6;
                        try e.out(.{ .op = .shuffle, .ty = .v4i32, .d = t, .b = .{ .reg = a }, .imm = if (wide) 0xee else i.imm * 0x55 });
                        a = t;
                    }
                    try e.copy(i.ty, d, a);
                },
                .load => {
                    const m: as.Arg = .{ .mem = try e.address(i.a, i.b, i.scale, i.imm) };
                    if (i.ty.isSse()) return e.out(.{ .op = .fload, .ty = i.ty, .d = d, .b = m });
                    const from = if (i.from == .void) i.ty else i.from;
                    if (from == .i32) return e.out(.{ .op = .mov, .d = d, .b = m });
                    try e.out(.{ .op = if (i.from != .void and i.flags.nsw) .movsx else .movzx, .from = from, .d = d, .b = m });
                },
                .store => {
                    const m: as.Arg = .{ .mem = try e.address(i.a, i.b, i.scale, i.imm) };
                    if (isConst(f, i.c)) return e.out(.{ .op = .store, .ty = i.ty, .b = m, .imm = f.insts[i.c].imm });
                    try e.out(.{ .op = if (i.ty.isSse()) .fstore else .store, .ty = i.ty, .a = try e.reg(i.c), .b = m });
                },
                .lea => {
                    const m = try e.address(i.a, i.b, i.scale, i.imm);
                    if (m.base == as.no_reg and m.index == as.no_reg and m.sym == none) return e.out(.{ .op = .mov, .d = d, .b = .{ .imm = m.disp } });
                    try e.out(.{ .op = .lea, .d = d, .b = .{ .mem = m } });
                },
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = emit.spillTy(i.ty) }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = emit.spillTy(i.ty) }),
                .call => try e.call(v),
                .swap, .fetchadd => {
                    if (isEight(i)) return e.eight(i);
                    const m: as.Arg = .{ .mem = try e.address(i.a, none, 0, 0) };
                    try e.copy(.i32, d, try e.reg(i.c));
                    try e.out(.{ .op = if (i.op == .swap) .xchg_mem else .xadd_mem, .ty = i.ty, .d = d, .b = m });
                },
                .cas => {
                    if (isEight(i)) return e.eight(i);
                    const m: as.Arg = .{ .mem = try e.address(i.a, none, 0, 0) };
                    const x = try e.reg(i.b);
                    try e.copy(.i32, as.eax, try e.reg(i.c));
                    try e.out(.{ .op = .cas_mem, .ty = i.ty, .a = x, .b = m });
                    try e.copy(.i32, d, as.eax);
                },
                .fence => if (i.imm != 0) try e.out(.{ .op = .mfence }),
                .frame => switch (i.imm) {
                    0 => try e.out(.{ .op = .mov, .d = d, .b = .{ .mem = .{ .base = as.ebp, .disp = 4 } } }),
                    // The arguments on the stack begin 8 bytes behind it.
                    1 => try e.copy(.i32, d, as.ebp),
                    else => return error.Unsupported,
                },
                .br, .brcc, .invoke, .unreach => {},
                .ret => {
                    // A naked function leaves by itself.
                    if (e.conf.naked) return error.Unsupported;
                    const ar = f.rets(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        const ty = f.insts[ar[k]].ty;
                        if (ar[k + 1] == top80) {
                            try e.out(.{ .op = .fld, .ty = .void, .b = mem(try e.home(ar[k])) });
                        } else if (ar[k + 1] == tail) {
                            if (i.imm != 2) return error.Unsupported;
                            try e.move(if (free(f, v)) |g| .{ .reg = g } else .{ .mem = e.waits() }, ar[k], .i32);
                        } else if (loc.kind == .stack) {
                            // The next function's arguments, in the place of this one's.
                            if (i.imm == 0) return error.Unsupported;
                            try e.move(.{ .mem = .{ .base = as.ebp, .disp = 8 + @as(i32, @intCast(loc.n)) } }, ar[k], ty);
                        } else try e.move(.{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k], emit.spillTy(ty));
                    }
                    try e.flush();
                    if (i.imm != 0) return e.onward(v);
                    try e.restore();
                    try e.out(.{ .op = .ret, .imm = e.conf.pop });
                },
                .trap => try e.out(.{ .op = .ud2 }),
                .x86 => {
                    var o: x86_vector.Bytes = .{};
                    var r: x86_vector.Regs = .{ .d = numbered(d), .a = numbered(try e.reg(i.a)) };
                    if (i.b != none) r.b = numbered(try e.reg(i.b));
                    if (i.c != none) r.c = numbered(try e.reg(i.c));
                    try x86_vector.write(&o, .of(i.aux), i.imm, r, .{ .vex = e.conf.avx, .long = false, .s1 = numbered(x6), .s2 = numbered(x7) });
                    if (o.n != 0) try e.out(.{ .op = .bytes, .ty = i.ty, .d = d, .aux = i.aux, .bytes = &o });
                },
                else => return error.Unsupported,
            }
        }
        /// A register as x86_vector.sig numbers it.
        fn numbered(g: u8) u8 {
            return if (g >= vec) g - vec + 16 else g;
        }
        /// Atomics on 8 bytes; the slots b (what was there) and c (the operand).
        fn eight(e: *Self, i: *const ir.Inst) !void {
            const m = try e.address(i.a, none, 0, 0);
            var was = try e.address(i.b, none, 0, 0);
            var arg = try e.address(i.c, none, 0, 0);
            const from = if (i.op == .cas) was else m;
            var from_hi = from;
            from_hi.disp += 4;
            try e.out(.{ .op = .mov, .d = as.eax, .b = .{ .mem = from } });
            try e.out(.{ .op = .mov, .d = as.edx, .b = .{ .mem = from_hi } });
            if (i.op != .fetchadd) {
                try e.out(.{ .op = .mov, .d = as.ebx, .b = .{ .mem = arg } });
                arg.disp += 4;
                try e.out(.{ .op = .mov, .d = as.ecx, .b = .{ .mem = arg } });
            }
            try e.out(.{ .op = switch (i.op) {
                .cas => .cas8_mem,
                .swap => .xchg8_mem,
                else => .xadd8_mem,
            }, .b = .{ .mem = m }, .m2 = arg });
            try e.out(.{ .op = .store, .a = as.eax, .b = .{ .mem = was } });
            was.disp += 4;
            try e.out(.{ .op = .store, .a = as.edx, .b = .{ .mem = was } });
        }
        /// The slot whose address is `v`.
        fn home(e: *Self, v: V) Error!emit.Mem {
            const d = &e.f.insts[v];
            if (d.op != .slot) return error.Unsupported;
            return e.slotMem(d.aux, d.imm);
        }
        fn call(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const c = f.call(v);
            const ar = f.args(v);
            var fast = false;
            var k: usize = 0;
            while (k < ar.len) : (k += 2) {
                if (ar[k + 1] == top80) continue;
                const loc: ir.Loc = @bitCast(ar[k + 1]);
                const ty = f.insts[ar[k]].ty;
                const stack = loc.kind == .stack;
                if (!stack) fast = true;
                try e.move(
                    if (stack) .{ .mem = .{ .base = as.esp, .disp = @intCast(loc.n) } } else .{ .reg = ra.regOf(Target, ar[k + 1]) },
                    ar[k],
                    if (stack) ty else emit.spillTy(ty),
                );
            }
            if (i.a == none) {
                try e.flush();
                const how = e.conf.reach(i.aux);
                var t: u8 = as.no_reg;
                if (how == .got) {
                    // One that has no argument and is the callee's anyway.
                    t = for ([_]u8{ as.eax, as.ecx, as.edx }) |g| {
                        if ((c.gp_clobber >> @intCast(g)) & 1 == 0) continue;
                        k = 0;
                        while (k < ar.len) : (k += 2) {
                            if (ar[k + 1] != top80 and ra.regOf(Target, ar[k + 1]) == g) break;
                        } else break g;
                    } else return error.Unsupported;
                }
                try e.out(.{ .op = .call_sym, .d = t, .aux = i.aux, .how = how });
            } else {
                const t = try e.reg(i.a);
                const wait: emit.Mem = .{ .base = as.esp, .disp = if (fast) @intCast(c.stack_size - 4) else 0 };
                if (fast) try e.push(.{ .mem = wait }, .{ .reg = t }, .i32);
                try e.flush();
                try e.out(.{ .op = .call, .b = if (fast) mem(wait) else .{ .reg = t } });
            }
            if (e.conf.landing and e.conf.twice) try e.out(.{ .op = .endbr });
            // The callee took its arguments off; this frame keeps the room.
            if (c.pop != 0) try e.grow(-@as(i32, @intCast(c.pop)));
            k = 0;
            while (k < ar.len) : (k += 2) if (ar[k + 1] == top80)
                try e.out(.{ .op = .fstp, .ty = .void, .b = mem(try e.home(ar[k])) });
            const to = e.place(v);
            if (to) |p| {
                try e.push(p, .{ .reg = ra.regOf(Target, c.ret[0]) }, emit.spillTy(i.ty));
            } else if (c.ret[0] == top) try e.out(.{ .op = .fstp });
            var other = i.next;
            while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                if (e.place(other)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) }, emit.spillTy(f.insts[other].ty));
            }
            try e.flush();
        }

        fn jump(e: *Self, cc: as.Cond, to: B) !void {
            try e.out(.{ .op = .jcc, .cc = cc, .aux = to });
        }
        fn branch(e: *Self, t: *const ir.Inst, s0: B, s1: B, next: B) !void {
            if (t.from != .void) {
                // Equal: zero is set and parity is not.
                const yes = if (t.cc == .eq) s0 else s1;
                const no = if (t.cc == .eq) s1 else s0;
                try e.jump(.ne, no);
                if (yes == next) return e.jump(.p, no);
                try e.jump(.np, yes);
                if (no != next) try e.out(.{ .op = .jmp, .aux = no });
                return;
            }
            const cc = as.cond(t.cc);
            if (s0 == next) return e.jump(as.invert(cc), s1);
            try e.jump(cc, s0);
            if (s1 != next) try e.out(.{ .op = .jmp, .aux = s1 });
        }
    };
}

const page = 4096;
/// From this size on, a loop touches the pages.
const far = 8 * page;

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !Frame {
    const mark = s.pos;
    defer s.pos = mark;
    const lay = try emit.layout(f, r);
    if (lay.size > 1 << 30) return error.Unsupported;
    // A jump to another function may need a place for its target, and a register.
    var size = lay.size;
    for (f.rpo[0..f.nr]) |b| {
        const t = f.term(b);
        if (!isFar(&conf, &f.insts[t]) or free(f, t) != null) continue;
        if ((conf.saved_gp >> as.ebx) & 1 == 0) return error.Unsupported;
        size = lay.size + 4;
    }
    var need = @max(4, lay.need);
    if (lay.has_call) need = @max(need, conf.call_align);
    var frame: Frame = .{ .size = size, .realign = 0, .saved_gp = if (conf.naked) 0 else r.used_gp & conf.saved_gp };
    if (size != lay.size) frame.saved_gp |= 1 << as.ebx;
    // cmpxchg8b wants a half in ebx, where no value may ever have been.
    if (!conf.naked) for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .cas, .swap, .fetchadd => if (isEight(&f.insts[v])) {
                frame.saved_gp |= conf.saved_gp & (1 << as.ebx);
            },
            else => {},
        };
    };
    if (size + 256 >= far) {
        // The loop counts in edi, which has to be this function's own.
        if ((conf.saved_gp >> as.edi) & 1 == 0) return error.Unsupported;
        frame.saved_gp |= 1 << as.edi;
    }
    // Nobody knows how a naked function leaves the stack: its assembly gets no room under it.
    if (!conf.naked and (size > 0 or lay.has_call)) {
        if (need > conf.in_align) {
            frame.realign = need;
            frame.size = std.mem.alignForward(u32, size, need);
        } else {
            const above = 8 + 4 * @as(u32, @popCount(frame.saved_gp));
            frame.size = std.mem.alignForward(u32, above + size, need) - above;
        }
    }
    var e: E(@TypeOf(sink)) = .{ .f = f, .r = r, .conf = conf, .sink = sink, .moves = try s.take(emit.Move, lay.max_moves + 1), .frame = frame };
    const fwd = try emit.forward(f, s, &e);
    if (conf.naked and (frame.size != 0 or frame.realign != 0 or frame.saved_gp != 0)) return error.Unsupported;
    f.slots_at = .{ .reg = as.esp };
    f.frame_at = if (conf.naked) .{} else .{ .reg = as.ebp };
    const pushed = 4 * @as(u32, @popCount(frame.saved_gp));
    f.built = if (conf.naked) null else .{ .size = 4 + pushed + frame.size, .saved = pushed };
    const pads: []const bool = if (conf.landing) try emit.landingPads(f, s) else &.{};
    if (!conf.naked) try e.enter();
    for (f.rpo[0..f.nr], 0..) |b, n| {
        if (fwd[b] != b) continue;
        try sink.label(b);
        if (conf.landing and pads[b]) try e.out(.{ .op = .endbr });
        if (b == 0) {
            var v = f.blocks[0].first;
            while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                const ty = emit.spillTy(f.insts[v].ty);
                const loc: ir.Loc = @bitCast(f.insts[v].aux);
                try e.push(p, if (loc.kind == .stack)
                    .{ .mem = .{ .base = as.ebp, .disp = 8 + @as(i32, @intCast(loc.n)) } }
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
            if (s0 != next) try e.out(.{ .op = .jmp, .aux = s0 });
            continue;
        }
        for (f.blocks[b].succ) |q| {
            const p = f.blocks[q].first;
            if (p != none and f.insts[p].op == .phi) return error.Unsupported; // no place for its move
        }
        try e.branch(t, s0, fwd[f.blocks[b].succ[1]], next);
    }
    return frame;
}
