//! z/Architecture (s390x): instruction selection, what the register allocator has to know, and
//! the output as s390x_asm.sig's instructions. The order of the steps is that of x86-64.
//!
//! Instructions of 32 bits leave the upper half of a register as it is, so above an i32 there
//! is garbage, as above an i8 or i16. An f32 is the upper half of its register.
//!
//! Comparisons set the condition code: 0 equal, 1 less, 2 greater, 3 not a number. A comparison
//! stands directly before the `setcc`, `selcc` or `brcc` that asks for it; what the allocator
//! may put between the two (loads, stores, copies, constants, addresses) leaves the code alone.
//! Those of whole numbers know their `cc` too, because there are two kinds of them; before a
//! `brcc` they become one instruction with the jump.
//!
//! Most instructions of the first processors write into their first operand.
//!
//! The frame: 160 bytes at the bottom belong to whoever this function calls, who saves
//! registers there, and stack arguments follow. r11 is the stack pointer as the function found it.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const loops = @import("loops.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
pub const as = @import("s390x_asm.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const M = as.M;
const none = ir.none;
const Place = emit.Place;

const vec = as.vec;
const sp = as.sp;
/// The return address; between the prologue and the epilogue, the target of an indirect call.
const lr = as.ra;
/// Arguments come in r2 to r6, results go back in the first two.
const a0 = 2;
/// The stack pointer as the function found it.
const fp = 11;
/// No value lives in these: r0 and r1, a pair for multiplications and divisions, constants and
/// far addresses; f1.
const t0 = 0;
const t1 = 1;
const v0 = vec + 1;

/// What every function has at the bottom of its frame for those it calls.
const area = 160;

pub const Config = struct {
    /// Registers a function must give back as it found them: r6 to r13, f8 to f15.
    saved_gp: u32 = 0x3fc0,
    saved_sse: u32 = 0xff00,
    /// Features of the processor, named as the compiler names them.
    distinct_ops: bool = false,
    load_store_on_cond: bool = false,
    miscellaneous_extensions_3: bool = false,
    /// The way back can be followed from frame to frame: r11 even where nothing needs it, and
    /// the caller's stack pointer at the bottom of the frame.
    frame: bool = false,
    /// The function takes a variable number of arguments: it stores r2 to r6 and, with
    /// `floats`, f0, f2, f4 and f6 where its caller has room for them; `frame` with imm 2 is
    /// where that room begins (r2 is 16 bytes further, f0 128, the stack's arguments 160).
    varargs: bool = false,
    floats: bool = true,
    /// Nothing but the body: no frame, no return, every register as it comes. A body that needs
    /// more is `error.Unsupported`.
    naked: bool = false,
    /// A large frame touches every page of the stack in turn, so that a full one is noticed.
    probe: bool = false,

    fn has(c: Config, x: as.Ext) bool {
        return switch (x) {
            .z => true,
            inline else => |t| @field(c, @tagName(t)),
        };
    }
};
const Conf = Config;

/// Everything after the machine-independent passes. `sink` has label(block) and inst(M), and may
/// have frame(Unwind.Op).
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    try select(f, s, conf);
    const r = try ra.For(Target).run(f, s, conf);
    try run(f, s, conf, &r, sink);
}

/// What the allocator asks.
pub const Target = struct {
    pub const Config = Conf;
    pub const regs = 32;
    pub const vec = as.vec;
    pub const fixed = [_]u8{ t0, t1, fp, lr, sp, v0 };

    pub fn allowed(_: u32, ty: Ty) bool {
        return !ty.isVec();
    }
    pub fn costly(_: usize) bool {
        return false;
    }
    /// Operands read after the result's register has been written.
    pub fn isLate(f: *const Func, v: V, k: u32, conf: Conf) bool {
        const i = &f.insts[v];
        return switch (i.op) {
            // Of a sum either operand can be the one that is written over.
            .sub => k == 1 and !conf.distinct_ops,
            .fsub, .fdiv => k == 1,
            .fma => k != 2,
            .cas, .swap, .fetchadd => true,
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
            .store => k == 2,
            else => false,
        };
    }
    pub fn constraints(r: *ra.Ra, conf: Conf) Error!void {
        const f = r.f;
        for (f.rpo[0..f.nr]) |b| {
            const w = ra.freq(f, b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                switch (i.op) {
                    .copy, .trunc, .bitcast => both(r, v, i.a, w),
                    .@"and", .@"or", .xor => {
                        if (i.b != none and conf.distinct_ops) continue;
                        if (i.b == none and i.op == .@"and" and stretch(i.imm) != null) continue;
                        both(r, v, i.a, w);
                        if (i.b != none) both(r, v, i.b, w * 0.5);
                    },
                    .sub => if (!conf.distinct_ops) both(r, v, i.a, w),
                    .mul, .fadd, .fmul => {
                        both(r, v, i.a, w);
                        if (i.b != none) both(r, v, i.b, w * 0.5);
                    },
                    .fsub, .fdiv, .not => both(r, v, i.a, w),
                    .fma => both(r, v, i.c, w),
                    .selcc => {
                        both(r, v, i.b, w);
                        both(r, v, i.c, w);
                    },
                    .memcpy, .memmove, .memset => return error.Unsupported,
                    else => {},
                }
            }
        }
    }
    fn both(r: *ra.Ra, v: V, x: V, w: f32) void {
        if (r.f.insts[v].ty.isSse() != r.f.insts[x].ty.isSse()) return;
        r.addTie(v, x, 0, w);
        r.addTie(x, v, 0, w);
    }
};

// Selection.

pub fn select(f: *Func, s: *Scratch, conf: Config) Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    try sel.prepare(f);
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
            try lower(f, v, uses);
            v = f.insts[v].prev;
        }
    }
    @memset(uses, 0);
    sel.count(f, uses);
    // Blocks backwards: a user is gone before what it used is looked at.
    var ri = f.nr;
    while (ri > 0) {
        ri -= 1;
        var v = f.blocks[f.rpo[ri]].last;
        while (v != none) {
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            if (uses[v] == 0 and (i.op.isPure() or i.op == .setcc or i.op == .selcc or i.op == .copy or (i.op == .load and !i.flags.@"volatile"))) sel.drop(f, v, uses);
            v = pv;
        }
    }
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            switch (f.insts[v].op) {
                // Conditions nobody asks for any more.
                .cmpf, .testf, .fcmpf => switch (f.insts[nx].op) {
                    .setcc, .selcc, .brcc => {},
                    else => {
                        f.remove(v);
                        v = nx;
                        continue;
                    },
                },
                // r6 takes an argument though no call may change it.
                .call => {
                    const ar = f.args(v);
                    var k: usize = 1;
                    while (k < ar.len) : (k += 2) {
                        const l: ir.Loc = @bitCast(ar[k]);
                        if (l.kind == .gp) f.call(v).gp_clobber |= @as(u32, 1) << @intCast(l.n);
                    }
                },
                else => {},
            }
            // Stack addresses wanted in a register.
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
                // Not between a condition and who asks for it: `inst` looks at neighbours.
                const before = f.insts[at].prev;
                if (before != none and switch (f.insts[before].op) {
                    .cmpf, .testf, .fcmpf => true,
                    else => false,
                }) at = before;
                const x = p.*;
                const c = try f.make(.{ .op = .lea, .ty = .i64, .a = x });
                f.linkBefore(at, c);
                f.operand(v, k).?.* = c;
            }
            v = nx;
        }
    }
}

/// What this block has computed already, for `legal`.
const Known = struct {
    v: [16]V = @splat(none),
    n: usize = 0,

    fn get(k: *Known, f: *Func, at: V, i: ir.Inst) Error!V {
        for (k.v) |v| if (v != none) {
            const x = &f.insts[v];
            if (x.op == i.op and x.ty == i.ty and x.a == i.a and x.b == i.b and x.scale == i.scale and x.imm == i.imm) return v;
        };
        const v = try f.before(at, i);
        k.v[k.n % k.v.len] = v;
        k.n += 1;
        return v;
    }
    fn con(k: *Known, f: *Func, at: V, ty: Ty, x: i64) Error!V {
        return k.get(f, at, .{ .op = .iconst, .ty = ty, .imm = ir.signExtend(x, ty.bits()), .flags = .{ .mark = true } });
    }
};

/// The ones of `x` are one run, which may go on at the bottom behind bit 63.
fn stretch(x: i64) ?struct { lo: u32, n: u32 } {
    const u: u64 = @bitCast(x);
    if (u == 0 or u == ~@as(u64, 0)) return null;
    // Turned so that the run begins at bit 0.
    const at: u32 = if (u & 1 == 0) @ctz(u) else (64 - @as(u32, @clz(~u))) & 63;
    const t = std.math.rotr(u64, u, @as(u6, @intCast(at)));
    const n: u32 = @ctz(~t);
    if (n < 64 and t >> @intCast(n) != 0) return null;
    return .{ .lo = at, .n = n };
}

/// The other operand of an integer comparison can be this constant.
fn compares(cc: ir.Cc, ty: Ty, x: i64) bool {
    if (ty != .i64) return true;
    return switch (cc) {
        .eq, .ne => as.fits(x, 32) or as.fitsU(x, 32),
        .slt, .sge, .sle, .sgt => as.fits(x, 32),
        .ult, .uge, .ule, .ugt => as.fitsU(x, 32),
    };
}

/// Every address and constant becomes one an instruction can hold, and what the processor
/// does not have becomes what it has.
fn legal(f: *Func, conf: Config) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var known: Known = .{};
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.ty.isVec()) return error.Unsupported;
            const imm = i.b == none and i.ty.isInt();
            switch (i.op) {
                .iconst => if (i.ty.isInt()) {
                    i.flags.mark = true;
                },
                .load, .store, .lea => try address(f, v, &known),
                .add, .sub => if (imm) {
                    if (i.op == .sub) {
                        i.op = .add;
                        i.imm = 0 -% i.imm;
                    }
                    i.imm = ir.signExtend(i.imm, i.ty.bits());
                    if (as.fits(i.imm, 32)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .icmp => if (imm) {
                    if (i.ty.size() < 4) i.imm = if (i.cc.isSigned()) ir.signExtend(i.imm, i.ty.bits()) else ir.zeroExtend(i.imm, i.ty.bits());
                    if (compares(i.cc, i.ty, i.imm)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .@"and", .@"or", .xor => if (imm) {
                    i.imm = ir.signExtend(i.imm, i.ty.bits());
                    if (i.op == .xor and i.imm == -1) {
                        i.op = .not;
                        i.imm = 0;
                    }
                },
                .mul => if (imm) {
                    i.imm = ir.signExtend(i.imm, i.ty.bits());
                    if (as.fits(i.imm, 32)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem => {
                    if (imm) {
                        const c = try known.con(f, v, i.ty, i.imm);
                        f.insts[v].b = c;
                    }
                    if (f.insts[v].op == .mulhs and f.insts[v].ty == .i64) try signed(f, v);
                },
                .popcnt => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    if (conf.miscellaneous_extensions_3) continue;
                    try count(f, v, &known);
                },
                .clz, .ctz => if (i.ty != .i32 and i.ty != .i64) return error.Unsupported,
                .bswap => if (i.ty == .i8) return error.Unsupported,
                else => {},
            }
        }
    }
}
/// The upper half of a product with signs, from the one without.
fn signed(f: *Func, v: V) Error!void {
    const i = f.insts[v];
    const sa = try f.before(v, .{ .op = .sar, .ty = .i64, .a = i.a, .imm = 63 });
    const sb = try f.before(v, .{ .op = .sar, .ty = .i64, .a = i.b, .imm = 63 });
    const xa = try f.before(v, .{ .op = .@"and", .ty = .i64, .a = sa, .b = i.b });
    const xb = try f.before(v, .{ .op = .@"and", .ty = .i64, .a = sb, .b = i.a });
    const u = try f.before(v, .{ .op = .mulhu, .ty = .i64, .a = i.a, .b = i.b });
    const x = try f.before(v, .{ .op = .sub, .ty = .i64, .a = u, .b = xa });
    const j = &f.insts[v];
    j.op = .sub;
    j.a = x;
    j.b = xb;
}
/// How many bits are set, by shifts and masks.
fn count(f: *Func, v: V, known: *Known) Error!void {
    const Make = struct {
        f: *Func,
        v: V,
        ty: Ty,
        k: *Known,
        fn two(m: @This(), op: ir.Op, a: V, b: V) Error!V {
            return m.f.before(m.v, .{ .op = op, .ty = m.ty, .a = a, .b = b });
        }
        fn by(m: @This(), op: ir.Op, a: V, n: i64) Error!V {
            return m.f.before(m.v, .{ .op = op, .ty = m.ty, .a = a, .imm = n });
        }
        /// The byte `x` in every place.
        fn mask(m: @This(), x: u64) Error!V {
            return m.k.con(m.f, m.v, m.ty, @bitCast(x));
        }
    };
    const i = f.insts[v];
    const m: Make = .{ .f = f, .v = v, .ty = i.ty, .k = known };
    const m1 = try m.mask(0x5555_5555_5555_5555);
    const m2 = try m.mask(0x3333_3333_3333_3333);
    const m4 = try m.mask(0x0f0f_0f0f_0f0f_0f0f);
    const h = try m.mask(0x0101_0101_0101_0101);
    var x = try m.two(.sub, i.a, try m.two(.@"and", try m.by(.shr, i.a, 1), m1));
    x = try m.two(.add, try m.two(.@"and", x, m2), try m.two(.@"and", try m.by(.shr, x, 2), m2));
    x = try m.two(.@"and", try m.two(.add, x, try m.by(.shr, x, 4)), m4);
    x = try m.two(.mul, x, h);
    const j = &f.insts[v];
    j.op = .shr;
    j.a = x;
    j.b = none;
    j.imm = i.ty.bits() - 8;
}
/// A register or slot, another register, and 20 bits.
fn address(f: *Func, v: V, known: *Known) Error!void {
    const i = f.insts[v];
    var b = i.b;
    if (b != none and i.scale != 0) b = try known.get(f, v, .{ .op = .shl, .ty = .i64, .a = b, .imm = i.scale });
    var a = i.a;
    var off = i.imm;
    // Slots have a distance of their own, which `access` looks at.
    if (f.insts[a].op != .slot and !as.fits(off, 20)) {
        // The upper part once for all that are near each other.
        const lo = ir.signExtend(off, 20);
        const c = try known.con(f, v, .i64, off -% lo);
        a = try known.get(f, v, .{ .op = .add, .ty = .i64, .a = a, .b = c });
        off = lo;
    }
    const j = &f.insts[v];
    j.a = a;
    j.b = b;
    j.scale = 0;
    j.imm = off;
}

/// Nothing but zeros between the bits of this narrow value and bit 32.
fn clean(f: *const Func, v: V, depth: u32) bool {
    const i = &f.insts[v];
    if (depth == 0) return false;
    return switch (i.op) {
        .load => (i.ty.size() < 4 and i.from == .void) or (i.from != .void and !i.flags.nsw),
        .icmp, .fcmp, .setcc, .zext => true,
        .iconst => i.imm >= 0,
        .@"and" => (if (i.b == none) i.imm >= 0 else clean(f, i.b, depth - 1)) or clean(f, i.a, depth - 1),
        .@"or", .xor => (if (i.b == none) i.imm >= 0 else clean(f, i.b, depth - 1)) and clean(f, i.a, depth - 1),
        .select, .selcc => clean(f, i.b, depth - 1) and clean(f, i.c, depth - 1),
        .copy => clean(f, i.a, depth - 1),
        else => false,
    };
}

/// `x`, an operand of type `ty`, as a value of at least 32 bits.
fn wide(f: *Func, at: V, x: V, ty: Ty, sign: bool, uses: []u32) Error!V {
    if (ty.size() >= 4) return x;
    if (f.constOf(x)) |k| if (k == if (sign) ir.signExtend(k, ty.bits()) else ir.zeroExtend(k, ty.bits())) return x;
    if (!sign and clean(f, x, 4)) return x;
    const e = try f.before(at, .{ .op = if (sign) .sext else .zext, .ty = .i32, .from = ty, .a = x });
    uses[e] = 1;
    return e;
}

/// Which 16 bits of a register the bits of `x` lie in, if in only one of the four.
fn quarter(x: i64) ?u2 {
    if (x == 0) return null;
    const n: u2 = @intCast(@ctz(x) / 16);
    return if (@as(u64, @bitCast(x)) & ~(@as(u64, 0xffff) << (@as(u6, n) * 16)) == 0) n else null;
}

const Asked = struct { cc: ir.Cc, float: Ty = .void };
/// Puts a comparison directly in front of `at`, which asks for condition `c`.
fn condition(f: *Func, at: V, c: V, uses: []u32) Error!Asked {
    const d = f.insts[c];
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) sel.release(f, c, uses);
        if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne)) {
            // Some bits against 0.
            const e = f.insts[d.a];
            if (e.op == .@"and" and e.ty == d.ty and e.b == none) if (quarter(ir.zeroExtend(e.imm, e.ty.bits())) != null) {
                const m = ir.zeroExtend(e.imm, e.ty.bits());
                sel.release(f, d.a, uses);
                _ = try f.before(at, .{ .op = .testf, .ty = .i64, .a = e.a, .imm = m });
                return .{ .cc = d.cc };
            };
            if (d.ty.size() < 4) {
                _ = try f.before(at, .{ .op = .testf, .ty = .i64, .a = d.a, .imm = ir.zeroExtend(-1, d.ty.bits()) });
                return .{ .cc = d.cc };
            }
        }
        const ty: Ty = if (d.ty == .i64) .i64 else .i32;
        const a = try wide(f, at, d.a, d.ty, d.cc.isSigned(), uses);
        const b = if (d.b == none) none else if (d.b == d.a) a else try wide(f, at, d.b, d.ty, d.cc.isSigned(), uses);
        _ = try f.before(at, .{ .op = .cmpf, .ty = ty, .cc = d.cc, .a = a, .b = b, .imm = d.imm });
        return .{ .cc = d.cc };
    }
    if (d.op == .fcmp) {
        if (at != c) sel.release(f, c, uses);
        _ = try f.before(at, .{ .op = .fcmpf, .ty = d.ty, .a = d.a, .b = d.b });
        return .{ .cc = d.cc, .float = d.ty };
    }
    _ = try f.before(at, .{ .op = .testf, .ty = .i64, .a = c, .imm = 0xff });
    return .{ .cc = .ne };
}

fn lower(f: *Func, v: V, uses: []u32) Error!void {
    const i = &f.insts[v];
    switch (i.op) {
        .cbr, .select => {
            if (i.op == .select and i.ty.isVec()) return error.Unsupported;
            const c = i.a;
            const r = try condition(f, v, c, uses);
            const j = &f.insts[v];
            j.op = if (j.op == .cbr) .brcc else .selcc;
            j.cc = r.cc;
            j.from = r.float;
            j.a = none;
        },
        .icmp, .fcmp => {
            if (uses[v] == 0) return;
            if (i.ty.isVec()) return error.Unsupported;
            const r = try condition(f, v, v, uses);
            const j = &f.insts[v];
            j.op = .setcc;
            j.ty = .i8;
            j.cc = r.cc;
            j.from = r.float;
            j.a = none;
            j.b = none;
            j.imm = 0;
        },
        .add => {
            // A sum of three.
            if (i.ty != .i64 or i.b == none) return;
            for ([_][2]V{ .{ i.b, i.a }, .{ i.a, i.b } }) |p| {
                const d = f.insts[p[0]];
                if (d.op != .add or d.b != none or d.ty != .i64 or uses[p[0]] != 1 or p[0] == p[1] or !as.fits(d.imm, 20)) continue;
                i.op = .lea;
                i.scale = 0;
                i.a = p[1];
                i.b = d.a;
                i.imm = d.imm;
                f.remove(p[0]);
                return;
            }
        },
        .@"or" => _ = turn(f, v, uses),
        .@"and" => if (i.b == none) part(f, v, uses),
        .zext, .sext => if (i.ty.isInt() and sel.foldableLoad(f, i.a, v, uses) and f.insts[i.a].from == .void and f.insts[i.a].ty == i.from) {
            const d = f.insts[i.a];
            const old = i.a;
            const sign = i.op == .sext;
            i.op = .load;
            i.from = d.ty;
            i.a = d.a;
            i.b = d.b;
            i.scale = d.scale;
            i.imm = d.imm;
            i.flags = d.flags;
            i.flags.nsw = sign;
            f.remove(old);
        },
        else => {},
    }
}
/// (x >> n) & ones: some bits from the middle.
fn part(f: *Func, v: V, uses: []u32) void {
    const i = &f.insts[v];
    const n = @ctz(~i.imm);
    if (n == 0 or n >= 63 or i.imm != (@as(i64, 1) << @intCast(n)) - 1) return;
    const d = f.insts[i.a];
    if ((d.op != .shr and d.op != .sar) or d.b != none or d.ty != i.ty or d.ty.size() < 4) return;
    if (uses[i.a] != 1 or d.imm <= 0 or d.imm + n > i.ty.bits()) return;
    const old = i.a;
    i.op = .extr;
    i.a = d.a;
    i.imm = d.imm;
    i.scale = n;
    f.remove(old);
}
/// (x << n) | (x >> (bits - n)) turns the bits around; `imm` is how far to the left.
fn turn(f: *Func, v: V, uses: []u32) bool {
    const i = &f.insts[v];
    if (i.b == none or (i.ty != .i32 and i.ty != .i64)) return false;
    for ([_][2]V{ .{ i.a, i.b }, .{ i.b, i.a } }) |p| {
        const l = f.insts[p[0]];
        const r = f.insts[p[1]];
        if (l.op != .shl or r.op != .shr or l.b != none or r.b != none or l.ty != i.ty or r.ty != i.ty) continue;
        if (uses[p[0]] != 1 or uses[p[1]] != 1 or l.a != r.a or l.imm <= 0 or r.imm <= 0 or l.imm + r.imm != i.ty.bits()) continue;
        i.op = .extr;
        i.scale = 0;
        i.a = l.a;
        i.b = none;
        i.imm = l.imm;
        uses[l.a] -= 1;
        f.remove(p[0]);
        f.remove(p[1]);
        return true;
    }
    return false;
}

// Output.

/// Whole registers on the stack.
fn whole64(ty: Ty) Ty {
    return if (ty.isInt()) .i64 else ty;
}
/// `sign`: null where nobody looks above the value.
fn loadOp(ty: Ty, sign: ?bool) Error!as.Op {
    const minus = sign orelse false;
    return switch (ty) {
        .i8 => if (minus) .lgb else .llgc,
        .i16 => if (minus) .lgh else .llgh,
        .i32 => if (sign == null) .l else if (minus) .lgf else .llgf,
        .i64 => .lg,
        .f32 => .le,
        .f64 => .ld,
        else => error.Unsupported,
    };
}
fn storeOp(ty: Ty) Error!as.Op {
    return switch (ty) {
        .i8 => .stc,
        .i16 => .sth,
        .i32 => .st,
        .i64 => .stg,
        .f32 => .ste,
        .f64 => .std,
        else => error.Unsupported,
    };
}
fn isStore(op: as.Op) bool {
    return switch (op) {
        .stc, .sth, .st, .stg => true,
        else => false,
    };
}
/// The condition codes for which a comparison says `cc`.
fn maskOf(cc: ir.Cc, float: bool) u8 {
    return switch (cc) {
        .eq => 8,
        .ne => if (float) 7 else 6,
        .slt, .ult => 4,
        .sgt, .ugt => 2,
        .sle, .ule => 12,
        .sge, .uge => 10,
    };
}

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
        /// The whole frame, and where in it slots begin.
        size: i64,
        slots: i64,
        /// The first of the registers up to r15 that are saved together; 16: none.
        first: u8,
        saved: []const u8,
        record: bool,
        realign: u32,
        /// r0 holds a value that goes around in a cycle of moves.
        cycle: bool = false,

        fn out(e: *Self, m0: M) !void {
            if (!e.conf.has(as.info(m0.op).x)) return error.Unsupported;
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
        /// d <- d op a, or d <- op a
        fn two(e: *Self, op: as.Op, d: u8, a: u8) !void {
            try e.out(.{ .op = op, .d = d, .a = a });
        }
        fn three(e: *Self, op: as.Op, d: u8, a: u8, b: u8) !void {
            try e.out(.{ .op = op, .d = d, .a = a, .b = b });
        }
        fn imm(e: *Self, op: as.Op, d: u8, x: i64) !void {
            try e.out(.{ .op = op, .d = d, .imm = x });
        }
        /// d <- a turned left by `by`, of it `n` bits from bit `lo` on.
        fn field(e: *Self, d: u8, a: u8, lo: u32, n: u32, by: u32, zero: bool) !void {
            try e.out(.{ .op = .risbg, .d = d, .a = a, .imm = as.bits(lo, n, by, zero) });
        }
        fn skip(e: *Self, mask: u8, to: i32) !void {
            try e.out(.{ .op = .brc, .c = mask, .to = to });
        }
        fn slotMem(e: *Self, slot: u32, off: i64) emit.Mem {
            return .{ .base = sp, .disp = @intCast(e.slots + @as(i64, e.f.slots[slot].off) + off) };
        }
        /// Between the two kinds of registers the bits stay.
        fn copy(e: *Self, ty: Ty, d: u8, a: u8) !void {
            if (d == a) return;
            const single = ty.size() == 4;
            if (d >= vec and a >= vec) return e.two(.ldr, d, a);
            if (d >= vec) {
                if (single) {
                    try e.shift(.sllg, t0, a, 32);
                    return e.two(.ldgr, d, t0);
                }
                return e.two(.ldgr, d, a);
            }
            if (a >= vec) {
                try e.two(.lgdr, d, a);
                if (single) try e.shift(.srlg, d, d, 32);
                return;
            }
            try e.two(.lgr, d, a);
        }
        fn shift(e: *Self, op: as.Op, d: u8, a: u8, n: i64) !void {
            try e.out(.{ .op = op, .d = d, .a = a, .imm = n });
        }
        fn movImm(e: *Self, d: u8, x: i64) !void {
            var buf: [as.li_max]M = undefined;
            for (as.li(d, x, &buf)) |m| try e.out(m);
        }
        /// d <- a + x, which leaves the condition code alone if it is an address.
        fn addImm(e: *Self, d: u8, a: u8, x: i64) !void {
            if (x == 0) return e.copy(.i64, d, a);
            if (as.fits(x, 20) and a != 0) return e.out(.{ .op = .la, .d = d, .a = a, .imm = x });
            if (!as.fits(x, 32)) return error.Unsupported;
            if (d != a and d != 0) {
                try e.movImm(d, x);
                if (a != 0) return e.out(.{ .op = .la, .d = d, .a = d, .b = a });
            }
            if (d != a) try e.copy(.i64, d, a);
            try e.imm(.agfi, d, x);
        }
        /// `op` between a register and [base + index + off]; index 0 is none.
        fn access(e: *Self, op: as.Op, x: u8, base: u8, index: u8, off: i64) !void {
            var b = index;
            var o = off;
            if (!as.fits(o, 20)) {
                if (base == t1 or index == t1 or (x == t1 and isStore(op))) return error.Unsupported;
                try e.movImm(t1, o);
                if (index != 0) try e.out(.{ .op = .la, .d = t1, .a = t1, .b = index });
                b = t1;
                o = 0;
            }
            try e.out(.{ .op = op, .d = x, .a = base, .b = b, .imm = o });
        }
        fn memory(e: *Self, op: as.Op, x: u8, i: *const ir.Inst) !void {
            if (i.scale != 0) return error.Unsupported;
            const d = &e.f.insts[i.a];
            const b = if (i.b == none) 0 else try e.reg(i.b);
            if (d.op == .slot) return e.access(op, x, sp, b, e.slotMem(d.aux, d.imm + i.imm).disp);
            try e.access(op, x, try e.reg(i.a), b, i.imm);
        }

        // Parallel copies.
        pub fn temp(e: *Self, sse: bool) u8 {
            if (sse) return v0;
            e.cycle = true;
            return t0;
        }
        pub fn exchange(e: *Self, a: u8, b: u8) !bool {
            try e.two(.xgr, a, b);
            try e.two(.xgr, b, a);
            try e.two(.xgr, a, b);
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
                s = .{ .mem = e.slotMem(e.r.slot[v], 0) };
            } else return error.Unsupported;
            try e.push(d, s, whole64(ty));
        }
        fn push(e: *Self, d: Place, s: Place, ty: Ty) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = ty };
            e.nm += 1;
        }
        pub fn one(e: *Self, m: emit.Move) !void {
            // Memory to memory, whatever it is, goes through a general register.
            const plain: Ty = Ty.int(m.ty.size());
            const by: u8 = if (e.cycle) t1 else t0;
            switch (m.d) {
                .reg => |d| switch (m.s) {
                    .reg => |s| try e.copy(m.ty, d, s),
                    .imm => |x| try e.movImm(d, x),
                    .mem => |x| try e.access(try loadOp(if (d < vec) plain else m.ty, null), d, x.base, 0, x.disp),
                    .addr => |x| try e.addImm(d, x.base, x.disp),
                },
                .mem => |d| switch (m.s) {
                    .reg => |s| try e.access(try storeOp(if (s < vec) plain else m.ty), s, d.base, 0, d.disp),
                    .imm => |x| {
                        try e.movImm(by, x);
                        try e.access(try storeOp(plain), by, d.base, 0, d.disp);
                    },
                    .mem => |x| {
                        try e.access(try loadOp(plain, null), by, x.base, 0, x.disp);
                        try e.access(try storeOp(plain), by, d.base, 0, d.disp);
                    },
                    .addr => |x| {
                        try e.addImm(by, x.base, x.disp);
                        try e.access(.stg, by, d.base, 0, d.disp);
                    },
                },
                else => return error.Unsupported,
            }
        }
        fn flush(e: *Self) !void {
            e.cycle = false;
            try emit.parallel(e, vec);
            e.cycle = false;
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
        /// Where the stack argument `n` lies above the stack pointer `base` of a call. Floats of
        /// 32 bits lie in the second half of their 8 bytes, as the least of an integer does.
        fn argument(base: u8, n: u32, ty: Ty) Place {
            return .{ .mem = .{ .base = base, .disp = @intCast(area + n + @as(u32, if (ty == .f32) 4 else 0)) } };
        }

        /// For whoever finds the way back up the stack: `Code.unwind`. A sink need not listen.
        fn frame(e: *Self, op: Unwind.Op) !void {
            const S = switch (@typeInfo(Sink)) {
                .pointer => |p| p.child,
                else => Sink,
            };
            if (@hasDecl(S, "frame")) if (!e.conf.naked) try e.sink.frame(op);
        }
        fn enter(e: *Self) !void {
            const lo: u8 = if (e.conf.varargs) a0 else e.first;
            if (lo < 16) try e.out(.{ .op = .stmg, .d = lo, .c = sp, .a = sp, .imm = 8 * @as(i64, lo) });
            for (e.first..16) |g| try e.frame(.{ .saved = .{ .reg = @intCast(g), .off = 8 * @as(i64, @intCast(g)) - area } });
            if (e.conf.varargs and e.conf.floats) for (0..4) |k| {
                try e.access(.std, @intCast(vec + 2 * k), sp, 0, @intCast(128 + 8 * k));
            };
            if (e.record) {
                try e.two(.lgr, fp, sp);
                try e.frame(.{ .cfa = .{ .reg = fp, .off = area } });
            }
            if (e.size != 0) try e.addImm(sp, sp, -e.size);
            if (e.size != 0 and !e.record) {
                try e.frame(.{ .cfa = .{ .reg = sp, .off = area + e.size } });
                if (e.first == 16) try e.frame(.sp);
            }
            const whole = e.size & ~@as(i64, 4095);
            if (e.conf.probe and whole != 0) {
                try e.addImm(t1, sp, whole);
                if (whole != e.size) try e.access(.lg, t0, t1, 0, 0);
                try e.addImm(t1, t1, -4096);
                try e.access(.lg, t0, t1, 0, 0);
                // Not equal.
                try e.out(.{ .op = .cgrj, .a = t1, .b = sp, .c = 6, .to = -2 });
            }
            // Zeros into its lowest bits.
            if (e.realign != 0) try e.imm(.nill, sp, 0x1_0000 - @as(i64, e.realign));
            if (e.conf.frame and e.record and e.slots >= area) try e.access(.stg, fp, sp, 0, 0);
            try e.floats(true);
            for (e.saved, 1..) |g, k| try e.frame(.{ .saved = .{ .reg = g, .off = -8 * @as(i64, @intCast(k)) - area } });
        }
        /// Those a function gives back, at the top of the frame.
        fn floats(e: *Self, save: bool) !void {
            for (e.saved, 1..) |g, k| {
                const off = -8 * @as(i64, @intCast(k));
                try e.access(if (save) .std else .ld, g, if (e.record) fp else sp, 0, if (e.record) off else e.size + off);
            }
        }
        /// `last`: the return, or the jump of a tail call.
        fn leave(e: *Self, last: M) !void {
            const moved = e.record or e.size != 0;
            if (moved) try e.frame(.remember);
            try e.floats(false);
            for (e.saved) |g| try e.frame(.{ .restored = g });
            if (e.first < 16) {
                const at = 8 * @as(i64, e.first);
                if (e.record) {
                    try e.out(.{ .op = .lmg, .d = e.first, .c = sp, .a = fp, .imm = at });
                } else {
                    if (!as.fits(e.size + at, 20)) return error.Unsupported;
                    try e.out(.{ .op = .lmg, .d = e.first, .c = sp, .a = sp, .imm = e.size + at });
                }
            } else if (e.size != 0) try e.addImm(sp, sp, e.size);
            // The others are still where they were saved: the caller's part of the stack.
            if (moved) try e.frame(.{ .cfa = .{ .reg = sp, .off = area } });
            try e.out(last);
            if (moved) try e.frame(.recall);
        }

        /// 1 in `d` where the condition code is in `mask`, else 0.
        fn asked(e: *Self, d: u8, cc: ir.Cc, float: bool) !void {
            try e.two(.ipm, d, 0);
            switch (maskOf(cc, float)) {
                // Of whole numbers code 1 is the only one with bit 28.
                4 => if (!float) return e.field(d, d, 0, 1, 64 - 28, true) else try e.imm(.xilf, d, 1 << 28),
                2 => if (!float) return e.field(d, d, 0, 1, 64 - 29, true) else try e.imm(.xilf, d, 2 << 28),
                10 => {
                    try e.field(d, d, 0, 1, 64 - 28, true);
                    return e.imm(.xilf, d, 1);
                },
                else => {},
            }
            // What is wanted goes below 0: code 0 (which the others have become), 0 and 1, all but 0.
            try e.imm(.afi, d, switch (maskOf(cc, float)) {
                2, 4, 8 => -(1 << 28),
                12 => -(2 << 28),
                else => 7 << 28,
            });
            try e.field(d, d, 0, 1, 64 - 31, true);
        }
        /// The comparison `v` as an instruction of its own.
        fn compare(e: *Self, v: V) !void {
            const i = &e.f.insts[v];
            const a = try e.reg(i.a);
            if (i.op == .testf) {
                const q = quarter(i.imm) orelse return error.Unsupported;
                const op: as.Op = switch (q) {
                    0 => .tmll,
                    1 => .tmlh,
                    2 => .tmhl,
                    3 => .tmhh,
                };
                return e.out(.{ .op = op, .a = a, .imm = (i.imm >> (@as(u6, q) * 16)) & 0xffff });
            }
            const w = i.ty == .i32;
            if (i.op == .cmpf and i.b == none) {
                const x = i.imm;
                const s = i.cc.isSigned() or ((i.cc == .eq or i.cc == .ne) and (w or as.fits(x, 32)));
                if (s) return e.out(.{ .op = if (w) .cfi else .cgfi, .a = a, .imm = if (w) ir.signExtend(x, 32) else x });
                return e.out(.{ .op = if (w) .clfi else .clgfi, .a = a, .imm = if (w) ir.zeroExtend(x, 32) else x });
            }
            const b = try e.reg(i.b);
            const op: as.Op = if (i.op == .fcmpf)
                (if (i.ty == .f64) .cdbr else .cebr)
            else if (i.cc.isSigned())
                (if (w) .cr else .cgr)
            else
                (if (w) .clr else .clgr);
            try e.out(.{ .op = op, .a = a, .b = b });
        }
        /// The comparison before the branch `t` becomes a part of it.
        fn joined(f: *const Func, v: V) bool {
            const i = &f.insts[v];
            if (i.op != .cmpf or i.next == none or f.insts[i.next].op != .brcc) return false;
            if (i.b != none) return true;
            return small(i) != null;
        }
        /// The constant of a comparison in one byte: with a sign or not.
        fn small(i: *const ir.Inst) ?bool {
            const x = if (i.ty == .i32) ir.signExtend(i.imm, 32) else i.imm;
            const eq = i.cc == .eq or i.cc == .ne;
            if ((eq or i.cc.isSigned()) and as.fits(x, 8)) return true;
            if ((eq or !i.cc.isSigned()) and as.fitsU(x, 8)) return false;
            return null;
        }
        fn branch(e: *Self, tv: V, not: bool, to: B) !void {
            const t = &e.f.insts[tv];
            const float = t.from != .void;
            const mask = maskOf(t.cc, float);
            const c = t.prev;
            if (c != none and joined(e.f, c)) {
                const i = &e.f.insts[c];
                const w = i.ty == .i32;
                var m: M = .{ .op = undefined, .a = try e.reg(i.a), .c = if (not) mask ^ 14 else mask, .aux = to };
                if (i.b != none) {
                    m.b = try e.reg(i.b);
                    m.op = if (i.cc.isSigned()) (if (w) .crj else .cgrj) else if (w) .clrj else .clgrj;
                } else {
                    const s = small(i).?;
                    m.imm = if (w) ir.signExtend(i.imm, 32) else i.imm;
                    m.op = if (s) (if (w) .cij else .cgij) else if (w) .clij else .clgij;
                }
                return e.out(m);
            }
            // Of bits any answer but "none" is one.
            const some: u8 = if (mask == 6) 7 else mask;
            try e.out(.{ .op = .brc, .c = if (not) some ^ 15 else some, .aux = to });
        }

        /// d <- a op b for an instruction that writes into its first operand.
        fn into(e: *Self, op: as.Op, d: u8, a: u8, b: u8, turns: bool) !void {
            if (d == a) return e.two(op, d, b);
            if (d == b) {
                if (!turns) return error.Unsupported;
                return e.two(op, d, a);
            }
            try e.copy(if (d >= vec) .f64 else .i64, d, a);
            try e.two(op, d, b);
        }
        /// d <- a op x
        fn logic(e: *Self, op: ir.Op, ty: Ty, d: u8, a: u8, x: i64) !void {
            if (op == .@"and") {
                if (x == 0) return e.movImm(d, 0);
                if (stretch(x)) |r| return e.field(d, a, r.lo, r.n, 0, true);
            }
            try e.copy(.i64, d, a);
            const same: i64 = if (op == .@"and") 0xffff_ffff else 0;
            const lo = x & 0xffff_ffff;
            const hi = (x >> 32) & 0xffff_ffff;
            if (lo != same) try e.imm(switch (op) {
                .@"and" => .nilf,
                .@"or" => .oilf,
                else => .xilf,
            }, d, lo);
            if (ty == .i64 and hi != same) try e.imm(switch (op) {
                .@"and" => .nihf,
                .@"or" => .oihf,
                else => .xihf,
            }, d, hi);
        }
        /// Everything stored before is seen before anything is read after.
        fn barrier(e: *Self) !void {
            try e.out(.{ .op = .bcr, .c = 15 });
        }

        /// swap, fetchadd and cas; the result has garbage above it.
        fn exclusive(e: *Self, v: V) !void {
            const i = &e.f.insts[v];
            const d = e.r.reg[v];
            const a = try e.reg(i.a);
            const c = try e.reg(i.c);
            const x = i.ty == .i64;
            const n: u32 = i.ty.bits();
            const cs: as.Op = if (x) .csg else .cs;
            if (d == ra.no_reg) return error.Unsupported;
            if (i.ty.size() >= 4) {
                if (i.op == .cas) {
                    try e.two(.lgr, d, c);
                    return e.out(.{ .op = cs, .d = d, .c = try e.reg(i.b), .a = a });
                }
                try e.out(.{ .op = if (x) .lg else .l, .d = d, .a = a });
                if (i.op == .fetchadd) {
                    try e.two(.lgr, t1, d);
                    try e.two(if (x) .agr else .ar, t1, c);
                }
                try e.out(.{ .op = cs, .d = d, .c = if (i.op == .swap) c else t1, .a = a });
                return e.skip(6, if (i.op == .swap) -1 else -3);
            }
            // The word around it, and how many bits from its top it lies there. 24 less that is
            // that with two bits turned.
            try e.two(.lgr, lr, a);
            try e.imm(.nill, lr, 0xfffc);
            try e.field(t1, a, 3, 2, 3, true);
            // The number to add, at the top of the half nobody looks at.
            if (i.op == .fetchadd) try e.field(t1, c, 64 - n, n, 64 - n, false);
            try e.out(.{ .op = .l, .d = d, .a = lr });
            switch (i.op) {
                .fetchadd => {
                    try e.out(.{ .op = .rll, .d = t0, .a = d, .b = t1 });
                    try e.shift(.sllg, t0, t0, 32);
                    try e.two(.agr, t0, t1);
                    try e.shift(.srlg, t0, t0, 32);
                },
                else => {
                    try e.out(.{ .op = .rll, .d = t0, .a = d, .b = t1, .imm = n });
                    if (i.op == .cas) {
                        // Past the store and its loop.
                        try e.two(.xr, t0, c);
                        try e.out(.{ .op = .tmll, .a = t0, .imm = ir.zeroExtend(-1, n) });
                        try e.skip(7, 8);
                        try e.out(.{ .op = .rll, .d = t0, .a = d, .b = t1, .imm = n });
                    }
                    try e.field(t0, try e.reg(if (i.op == .cas) i.b else i.c), 0, n, 0, false);
                },
            }
            try e.imm(.xilf, t1, 24);
            try e.out(.{ .op = .rll, .d = t0, .a = t0, .b = t1, .imm = if (i.op == .fetchadd) 8 else 40 - n });
            try e.imm(.xilf, t1, 24);
            try e.out(.{ .op = .cs, .d = d, .c = t0, .a = lr });
            try e.skip(6, switch (i.op) {
                .fetchadd => -8,
                .swap => -6,
                else => -10,
            });
            try e.out(.{ .op = .rll, .d = d, .a = d, .b = t1, .imm = n });
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            const ty = i.ty;
            const w = ty == .i32;
            const dbl = ty == .f64;
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot, .br, .brcc, .invoke, .unreach => {},
                .iconst => {
                    if (d == ra.no_reg) return;
                    if (!ty.isSse()) return e.movImm(d, i.imm);
                    const x = ir.zeroExtend(i.imm, ty.bits());
                    if (x == 0) return e.two(if (dbl) .lzdr else .lzer, d, 0);
                    try e.movImm(t0, if (dbl) x else x << 32);
                    try e.two(.ldgr, d, t0);
                },
                .sym => try e.out(.{ .op = .sym, .d = d, .aux = i.aux, .imm = i.imm }),
                .add => {
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(d, a, i.imm);
                    const b = try e.reg(i.b);
                    if (d == a) return e.two(if (ty == .i64) .agr else .ar, d, b);
                    if (d == b) return e.two(if (ty == .i64) .agr else .ar, d, a);
                    try e.out(.{ .op = .la, .d = d, .a = a, .b = b });
                },
                .sub => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    const l = ty != .i64;
                    if (d != a and e.conf.distinct_ops) return e.three(if (l) .srk else .sgrk, d, a, b);
                    try e.into(if (l) .sr else .sgr, d, a, b, false);
                },
                .neg => try e.two(if (ty == .i64) .lcgr else .lcr, d, try e.reg(i.a)),
                .@"and", .@"or", .xor => {
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.logic(i.op, ty, d, a, i.imm);
                    const b = try e.reg(i.b);
                    const l = ty != .i64;
                    if (d != a and d != b and e.conf.distinct_ops) return e.three(switch (i.op) {
                        .@"and" => if (l) .nrk else .ngrk,
                        .@"or" => if (l) .ork else .ogrk,
                        else => if (l) .xrk else .xgrk,
                    }, d, a, b);
                    try e.into(switch (i.op) {
                        .@"and" => if (l) .nr else .ngr,
                        .@"or" => if (l) .@"or" else .ogr,
                        else => if (l) .xr else .xgr,
                    }, d, a, b, true);
                },
                .not => try e.logic(.xor, ty, d, try e.reg(i.a), -1),
                .mul => {
                    const a = try e.reg(i.a);
                    const l = ty != .i64;
                    if (i.b != none) return e.into(if (l) .msr else .msgr, d, a, try e.reg(i.b), true);
                    try e.copy(.i64, d, a);
                    if (as.fits(i.imm, 16)) return e.imm(if (l) .mhi else .mghi, d, i.imm);
                    try e.imm(if (l) .msfi else .msgfi, d, i.imm);
                },
                .extr => {
                    const a = try e.reg(i.a);
                    if (i.scale != 0) return e.field(d, a, 0, i.scale, @intCast(64 - i.imm), true);
                    try e.shift(if (w) .rll else .rllg, d, a, i.imm);
                },
                .shl, .shr, .sar => {
                    const a = try e.reg(i.a);
                    const l = ty != .i64;
                    // `sel.prepare` has made narrow right shifts 32 bits wide.
                    if (i.b == none) {
                        const n = i.imm & @as(i64, if (l) 31 else 63);
                        if (i.op == .shl) return e.shift(.sllg, d, a, n);
                        if (!l) return e.shift(if (i.op == .shr) .srlg else .srag, d, a, n);
                        if (i.op == .shr) return e.field(d, a, 0, @intCast(32 - n), @intCast(64 - n), true);
                        try e.copy(.i64, d, a);
                        return e.imm(.sra, d, n);
                    }
                    var b = try e.reg(i.b);
                    if (l) {
                        // Those of 32 bits look at 6 bits of the distance too.
                        const y = &f.insts[i.b];
                        if (!(y.op == .@"and" and y.b == none and y.imm >= 0 and y.imm < 32)) {
                            try e.field(t1, b, 0, 5, 0, true);
                            b = t1;
                        } else if (b == d and d != a) {
                            try e.two(.lgr, t1, b);
                            b = t1;
                        }
                    }
                    if (!l or i.op == .shl) return e.three(switch (i.op) {
                        .shl => .sllg,
                        .shr => .srlg,
                        else => .srag,
                    }, d, a, b);
                    try e.copy(.i64, d, a);
                    try e.out(.{ .op = if (i.op == .shr) .srl else .sra, .d = d, .b = b });
                },
                .mulhu, .mulhs => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (w) {
                        const op: as.Op = if (i.op == .mulhu) .llgfr else .lgfr;
                        try e.two(op, t0, a);
                        try e.two(op, t1, b);
                        try e.two(.msgr, t1, t0);
                        return e.shift(.srlg, d, t1, 32);
                    }
                    if (ty != .i64 or i.op == .mulhs) return error.Unsupported;
                    try e.two(.lgr, t1, a);
                    try e.two(.mlgr, t0, b);
                    try e.two(.lgr, d, t0);
                },
                .udiv, .sdiv, .urem, .srem => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (!w and ty != .i64) return error.Unsupported;
                    if (i.op == .udiv or i.op == .urem) {
                        try e.two(.lgr, t1, a);
                        try e.imm(.lghi, t0, 0);
                        try e.two(if (w) .dlr else .dlgr, t0, b);
                    } else {
                        try e.two(if (w) .lgfr else .lgr, t1, a);
                        try e.two(if (w) .dsgfr else .dsgr, t0, b);
                    }
                    try e.two(.lgr, d, if (i.op == .udiv or i.op == .sdiv) t1 else t0);
                },
                .bswap => {
                    const a = try e.reg(i.a);
                    try e.two(if (ty == .i64) .lrvgr else .lrvr, d, a);
                    if (ty == .i16) try e.imm(.srl, d, 16);
                },
                .clz => {
                    const a = try e.reg(i.a);
                    if (w) try e.two(.llgfr, t0, a);
                    try e.two(.flogr, t0, if (w) t0 else a);
                    try e.two(.lgr, d, t0);
                    if (w) try e.imm(.aghi, d, -32);
                },
                .ctz => {
                    // The bits below the lowest one: x & (x - 1) ^ (x - 1).
                    try e.two(.lgr, t1, try e.reg(i.a));
                    if (w) try e.imm(.oihf, t1, 1);
                    try e.out(.{ .op = .la, .d = t0, .a = t1, .imm = -1 });
                    try e.two(.ngr, t1, t0);
                    try e.two(.xgr, t0, t1);
                    try e.two(.flogr, t0, t0);
                    try e.imm(.lghi, d, 64);
                    try e.two(.sgr, d, t0);
                },
                .popcnt => {
                    const a = try e.reg(i.a);
                    if (w) try e.two(.llgfr, t0, a);
                    try e.out(.{ .op = .popcnt, .d = d, .a = if (w) t0 else a, .c = 8 });
                },
                .fadd, .fsub, .fmul, .fdiv => try e.into(switch (i.op) {
                    .fadd => if (dbl) .adbr else .aebr,
                    .fsub => if (dbl) .sdbr else .sebr,
                    .fmul => if (dbl) .mdbr else .meebr,
                    else => if (dbl) .ddbr else .debr,
                }, d, try e.reg(i.a), try e.reg(i.b), i.op == .fadd or i.op == .fmul),
                .fmin, .fmax => {
                    if (ty.isInt()) return error.Unsupported;
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    // The second operand when either is not a number, as the IR says.
                    try e.out(.{ .op = if (dbl) .cdbr else .cebr, .a = a, .b = b });
                    try e.two(.ldr, v0, a);
                    try e.skip(if (i.op == .fmin) 4 else 2, 2);
                    try e.two(.ldr, v0, b);
                    try e.out(.{ .op = .ldr, .d = d, .a = v0 });
                },
                .fma => {
                    try e.copy(.f64, d, try e.reg(i.c));
                    try e.three(if (dbl) .madbr else .maebr, d, try e.reg(i.a), try e.reg(i.b));
                },
                .fneg, .fabs => try e.two(if (i.op == .fneg) .lcdfr else .lpdfr, d, try e.reg(i.a)),
                .fsqrt => try e.two(if (dbl) .sqdbr else .sqebr, d, try e.reg(i.a)),
                .fround => {
                    const how: u8 = switch (i.imm) {
                        1 => 7,
                        2 => 6,
                        3 => 5,
                        else => return error.Unsupported,
                    };
                    try e.out(.{ .op = if (dbl) .fidbr else .fiebr, .d = d, .a = try e.reg(i.a), .c = how });
                },
                .cmpf, .testf, .fcmpf => if (!joined(f, v)) try e.compare(v),
                .setcc => try e.asked(d, i.cc, i.from != .void),
                .selcc => {
                    var mask = maskOf(i.cc, i.from != .void);
                    if (mask == 6) mask = 7;
                    var x = try e.reg(i.b);
                    const y = try e.reg(i.c);
                    if (d == x) {
                        x = y;
                        mask ^= 15;
                    } else try e.copy(if (d >= vec) .f64 else .i64, d, y);
                    if (x == d) return;
                    if (d < vec and e.conf.load_store_on_cond) return e.out(.{ .op = .locgr, .d = d, .a = x, .c = mask });
                    try e.skip(mask ^ 15, 2);
                    try e.copy(if (d >= vec) .f64 else .i64, d, x);
                },
                .copy => try e.copy(if (ty.isSse()) .f64 else .i64, d, try e.reg(i.a)),
                .trunc => try e.copy(.i64, d, try e.reg(i.a)),
                .zext => {
                    const a = try e.reg(i.a);
                    try e.two(switch (i.from) {
                        .i8 => .llgcr,
                        .i16 => .llghr,
                        .i32 => .llgfr,
                        else => return error.Unsupported,
                    }, d, a);
                },
                .sext => {
                    const a = try e.reg(i.a);
                    try e.two(switch (i.from) {
                        .i8 => .lgbr,
                        .i16 => .lghr,
                        .i32 => .lgfr,
                        else => return error.Unsupported,
                    }, d, a);
                },
                .bitcast => {
                    if (ty.size() < 4 and ty.isSse() != i.from.isSse()) return error.Unsupported;
                    if (ty.size() != i.from.size()) return error.Unsupported;
                    const a = try e.reg(i.a);
                    try e.copy(if (ty.isInt() and i.from.isInt()) .i64 else ty, d, a);
                },
                .sitofp => {
                    const x = i.from == .i64;
                    if (!x and i.from != .i32) return error.Unsupported;
                    try e.two(if (dbl) (if (x) .cdgbr else .cdfbr) else if (x) .cegbr else .cefbr, d, try e.reg(i.a));
                },
                .fptosi => {
                    const x = i.from == .f64;
                    const l = ty == .i64;
                    if (!l and !w) return error.Unsupported;
                    try e.out(.{ .op = if (x) (if (l) .cgdbr else .cfdbr) else if (l) .cgebr else .cfebr, .d = d, .a = try e.reg(i.a), .c = 5 });
                },
                .fpext, .fptrunc => {
                    if (i.from == ty) return e.copy(ty, d, try e.reg(i.a));
                    try e.two(if (dbl) .ldebr else .ledbr, d, try e.reg(i.a));
                },
                // Loads stay in order by themselves.
                .load => {
                    const from = if (i.from == .void) ty else i.from;
                    try e.memory(try loadOp(from, if (i.from == .void) null else i.flags.nsw), d, i);
                },
                .store => {
                    var x: u8 = t0;
                    if (Target.isDirect(f, v, 2)) {
                        const k = &f.insts[i.c];
                        if (k.op == .slot) return error.Unsupported;
                        try e.movImm(t0, ir.signExtend(k.imm, ty.bits()));
                    } else x = try e.reg(i.c);
                    try e.memory(try storeOp(ty), x, i);
                    // Only a store and a load behind it may change places.
                    if (i.flags.ordered) try e.barrier();
                },
                .lea => try e.memory(.la, d, i),
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = whole64(ty) }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = whole64(ty) }),
                .call => {
                    const c = f.call(v);
                    const ar = f.args(v);
                    var k: usize = 0;
                    // Inline assembly may want something in r1, which far places take on the way.
                    var late = false;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        const at = f.typeOf(ar[k]);
                        if (loc.kind == .gp and loc.n == t1 and i.a == none and e.size >= 1 << 18) {
                            late = true;
                            try e.move(.{ .reg = lr }, ar[k], at);
                            continue;
                        }
                        try e.move(if (loc.kind == .stack) argument(sp, loc.n, at) else .{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k], at);
                    }
                    if (i.a != none) try e.move(.{ .reg = lr }, i.a, .i64);
                    try e.flush();
                    if (late) try e.two(.lgr, t1, lr);
                    if (i.a != none) try e.two(.basr, lr, lr) else try e.out(.{ .op = .call, .aux = i.aux });
                    if (e.place(v)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.ret[0]) }, whole64(ty));
                    var other = i.next;
                    while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                        if (e.place(other)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) }, whole64(f.insts[other].ty));
                    }
                    try e.flush();
                },
                .swap, .fetchadd, .cas => try e.exclusive(v),
                .fence => if (i.imm != 0) try e.barrier(),
                .frame => switch (i.imm) {
                    0 => try e.access(.lg, d, fp, 0, 8 * lr),
                    1, 2 => try e.two(.lgr, d, fp),
                    else => return error.Unsupported,
                },
                .ret => {
                    const ar = f.rets(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        const at = f.typeOf(ar[k]);
                        // The way out brings back what r6 was.
                        if (loc.kind == .gp and (e.conf.saved_gp >> @intCast(loc.n)) & 1 != 0) return error.Unsupported;
                        // On the stack, those of a tail call: where this function's own arguments came.
                        try e.move(if (loc.kind == .stack) argument(fp, loc.n, at) else .{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k], at);
                    }
                    try e.flush();
                    switch (i.imm) {
                        0 => try e.leave(.{ .op = .bcr, .c = 15, .a = lr }),
                        1 => try e.leave(.{ .op = .tail, .aux = i.info }),
                        2 => {
                            // The target came in the link register, which gets its old value back.
                            try e.two(.lgr, t1, lr);
                            try e.leave(.{ .op = .bcr, .c = 15, .a = t1 });
                        },
                        else => return error.Unsupported,
                    }
                },
                .trap => try e.out(.{ .op = .trap }),
                else => return error.Unsupported,
            }
        }
    };
}

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !void {
    const mark = s.pos;
    defer s.pos = mark;
    const lay = try emit.layout(f, r);
    var buf: [16]u8 = undefined;
    var n: usize = 0;
    for (0..16) |g| if (((r.used_sse & conf.saved_sse) >> @intCast(g)) & 1 != 0) {
        buf[n] = @intCast(vec + g);
        n += 1;
    };
    const kept = r.used_gp & conf.saved_gp;
    var first: u8 = if (kept == 0) 16 else @ctz(kept);
    var record = conf.frame or conf.varargs or lay.has_call or lay.need > 8;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .frame or (i.op == .param and @as(ir.Loc, @bitCast(i.aux)).kind == .stack)) record = true;
            if (i.op == .frame and i.imm == 2 and !conf.varargs) return error.Unsupported;
            if (i.op == .ret and i.imm != 0) {
                // An indirect target passes through the link register.
                if (i.imm == 2) record = true;
                const ar = f.rets(v);
                var j: usize = 1;
                while (j < ar.len) : (j += 2) if (@as(ir.Loc, @bitCast(ar[j])).kind == .stack) {
                    record = true;
                };
            }
            const atomic = (i.op == .swap or i.op == .fetchadd or i.op == .cas) and i.ty.size() < 4;
            // These borrow the link register.
            if (atomic) record = true;
            if (conf.naked and (atomic or i.op == .frame or i.op == .param or i.op == .ret)) return error.Unsupported;
        }
    }
    if (conf.naked) {
        if (lay.size != 0 or lay.need > 8) return error.Unsupported;
        n = 0;
        first = 16;
        record = false;
    }
    if (record) first = @min(first, fp);
    // Behind the callee's part come arguments for it, then slots, which may want more alignment.
    const slots: i64 = if (lay.has_call or (conf.frame and record)) std.mem.alignForward(i64, area, @max(8, lay.need)) else 0;
    const size: i64 = if (conf.naked) 0 else std.mem.alignForward(i64, slots + lay.size + 8 * @as(i64, @intCast(n)), 8);
    if (size >= 1 << 30) return error.Unsupported;
    var e: E(@TypeOf(sink)) = .{
        .f = f,
        .r = r,
        .conf = conf,
        .sink = sink,
        .moves = try s.take(emit.Move, lay.max_moves),
        .size = size,
        .slots = slots,
        .first = first,
        .saved = buf[0..n],
        .record = record,
        .realign = if (lay.need > 8 and !conf.naked) lay.need else 0,
    };
    const fwd = try emit.forward(f, s, &e);
    f.slots_at = .{ .reg = sp, .off = slots };
    f.frame_at = if (record) .{ .reg = fp } else .{};
    try e.enter();
    for (f.rpo[0..f.nr], 0..) |b, k| {
        if (fwd[b] != b) continue;
        try sink.label(b);
        if (b == 0) {
            var v = f.blocks[0].first;
            while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                const ty = whole64(f.insts[v].ty);
                const loc: ir.Loc = @bitCast(f.insts[v].aux);
                try e.push(p, if (loc.kind == .stack) @TypeOf(e).argument(fp, loc.n, ty) else .{ .reg = ra.regOf(Target, f.insts[v].aux) }, ty);
            }
            try e.flush();
        }
        const guarded = f.guarded(b);
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (f.insts[v].loc != 0) e.loc = f.insts[v].loc;
            if (v == guarded) try emit.guardBegin(sink);
            try e.inst(v);
            if (v == guarded) try emit.guardEnd(sink, f.insts[f.term(b)].aux, f.blocks[b].succ[1]);
        }
        const tv = f.term(b);
        const t = &f.insts[tv];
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
            if (s0 != next) try e.out(.{ .op = .brc, .c = 15, .aux = s0 });
            continue;
        }
        const s1 = fwd[f.blocks[b].succ[1]];
        for (f.blocks[b].succ) |q| {
            const p = f.blocks[q].first;
            if (p != none and f.insts[p].op == .phi) return error.Unsupported; // no place for its move
        }
        if (s0 == next) {
            try e.branch(tv, true, s1);
        } else {
            try e.branch(tv, false, s0);
            if (s1 != next) try e.out(.{ .op = .brc, .c = 15, .aux = s1 });
        }
    }
}

/// How to undo the frame, from an instruction on. At first the "CFA" is 160 behind r15, and every
/// register is what the caller left in it.
pub const Unwind = struct {
    /// The index of the instruction; `Code.at` has its place.
    at: u32,
    op: Op,

    pub const Op = union(enum) {
        /// The CFA is this register plus `off`.
        cfa: struct { reg: u8, off: i64 },
        /// The caller's `reg` is in memory, `off` behind the CFA.
        saved: struct { reg: u8, off: i64 },
        /// The caller's r15 is 160 below the CFA. (Otherwise it is saved.)
        sp,
        restored: u8,
        /// Keep all this, and go back to it: behind a return that is not the end.
        remember,
        recall,
    };
    /// The number of a register in debug information.
    pub fn dwarf(reg: u8) u8 {
        if (reg < vec) return reg;
        const n = reg - vec;
        // f0, f2, f4, f6, f1, f3, f5, f7, and the same from f8 on.
        return 16 + (n & 8) + ((n & 7) >> 1) + ((n & 1) << 2);
    }
};

/// A sink that makes machine code: a jump that does not reach becomes a long one, a comparison
/// with a jump the opposite one over a long one. Symbols are left to the caller: `sym` takes
/// `sym_size` bytes, a call `call_size`, and `refs` says where they are.
pub const Code = struct {
    /// Room for what `Unwind` says, no more than there are instructions; empty: nobody asks.
    unwind: []Unwind = &.{},
    nu: usize = 0,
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
    sym_size: u16 = 6,
    call_size: u16 = 6,
    /// By symbol instead, for as many as there are; multiples of 2.
    each_sym: []const u16 = &.{},
    each_call: []const u16 = &.{},
    /// What becomes of a distance behind the symbol, by symbol; `half` for the others.
    offsets: []const Offset = &.{},

    pub const Offset = enum {
        /// `larl` counts halves: an odd distance takes `la d,1(d)` as well.
        half,
        /// Any distance is in the code of `each_sym` already.
        inside,
        /// Added afterwards: `lay d,imm(d)`, or `lgfi r1,imm` and `la d,0(r1,d)`.
        behind,
    };
    /// The bytes that the distance takes.
    pub fn more(how: Offset, imm: i64) u16 {
        return switch (how) {
            .half => if (imm & 1 != 0) 4 else 0,
            .inside => 0,
            .behind => if (imm == 0) 0 else if (as.fits(imm, 20)) 6 else 10,
        };
    }

    pub const Ref = struct { at: u32, size: u16, m: M };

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
    /// How far the jump `k` goes, in bytes.
    fn far(p: *const Code, k: usize) Error!i64 {
        const m = &p.m[k];
        const to = if (m.aux != none) p.labels[m.aux] else std.math.cast(u32, @as(i64, @intCast(k)) + m.to) orelse return error.Unsupported;
        if (to > p.n) return error.Unsupported; // a block that was never printed
        return @as(i64, p.at[to]) - p.at[k];
    }
    pub fn finish(p: *Code) Error!void {
        const list = p.m[0..p.n];
        if (p.at.len <= list.len or p.size.len < list.len) return error.NoSpace;
        for (list, p.size[0..p.n]) |*m, *size| {
            size.* = as.size(m.*);
            if (as.info(m.op).f != .pseudo) continue;
            const each = if (m.op == .sym) p.each_sym else p.each_call;
            size.* = if (m.op == .sym) p.sym_size else p.call_size;
            if (m.aux < each.len) size.* = each[m.aux];
            if (m.op == .sym) size.* += more(if (m.aux < p.offsets.len) p.offsets[m.aux] else .half, m.imm);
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
            for (list, 0..) |*m, k| {
                if (!as.isJump(m.op) or p.size[k] != as.size(m.*) or as.fits(try p.far(k), 17)) continue;
                p.size[k] = if (m.op == .brc) 6 else 12;
                again = true;
            }
        }
        if (p.at[p.n] > p.bytes.len) return error.NoSpace;
        p.len = 0;
        for (list, 0..) |*m, k| {
            const size = p.size[k];
            if (as.info(m.op).f == .pseudo) {
                if (p.nr == p.refs.len) return error.NoSpace;
                p.refs[p.nr] = .{ .at = p.at[k], .size = size, .m = m.* };
                p.nr += 1;
                // Nothing may run into a symbol that nobody filled in.
                @memset(p.bytes[p.len..][0..size], 0);
                p.len += size;
                continue;
            }
            var x = m.*;
            if (as.isJump(m.op)) {
                const to = try p.far(k);
                if (size != as.size(x)) {
                    if (m.op != .brc) {
                        var over = as.invert(x);
                        over.to = 12;
                        try p.word(try as.encode(over));
                    }
                    const behind: i64 = if (m.op == .brc) 0 else 6;
                    try p.word(try as.long(if (m.op == .brc) m.c else 15, to - behind));
                    continue;
                }
                x.to = @intCast(to);
            }
            try p.word(try as.encode(x));
        }
    }
    fn word(p: *Code, x: as.Word) Error!void {
        try as.put(x, p.bytes[p.len..]);
        p.len += x.len;
    }
};

test "branches reach" {
    // A loop of `n` instructions around a branch out of it, short and long.
    const S = struct {
        var m: [40000]M = undefined;
        var at: [40001]u32 = undefined;
        var size: [40000]u16 = undefined;
        var bytes: [160000]u8 = undefined;
    };
    var refs: [4]Code.Ref = undefined;
    for ([_]u32{ 1, 1000, 16380, 16381, 16382, 16383, 39000 }) |n| for ([_]as.Op{ .brc, .cgrj }) |op| {
        var labels = @as([3]u32, @splat(none));
        var p: Code = .{ .m = &S.m, .at = &S.at, .size = &S.size, .labels = &labels, .bytes = &S.bytes, .refs = &refs };
        try p.label(0);
        try p.inst(.{ .op = op, .a = 4, .b = 5, .c = 8, .aux = 2 });
        for (0..n) |_| try p.inst(.{ .op = .agr, .d = 4, .a = 5 });
        try p.label(1);
        try p.inst(.{ .op = .brc, .c = 15, .aux = 0 });
        try p.label(2);
        try p.inst(.{ .op = .bcr, .c = 15, .a = 14 });
        try p.finish();
        const short: u32 = if (op == .brc) 4 else 6;
        const back: u32 = p.size[n + 1];
        const far = short + 4 * n + back >= 1 << 16;
        const long: u32 = if (op == .brc) 6 else 12;
        try std.testing.expectEqual(if (far) long else short, p.size[0]);
        try std.testing.expectEqual(p.size[0] + 4 * n + back + 2, p.len);
        if (far) {
            const at: usize = if (op == .brc) 0 else 6;
            const mask: u8 = if (op == .brc) 8 else 15;
            try std.testing.expectEqual(0xc0, S.bytes[at]);
            try std.testing.expectEqual((mask << 4) | 4, S.bytes[at + 1]);
            try std.testing.expectEqual((6 + 4 * n + back) / 2, std.mem.readInt(u32, S.bytes[at + 2 ..][0..4], .big));
            if (op == .cgrj) try std.testing.expectEqual(as.M{ .op = .cgrj, .a = 4, .b = 5, .c = 6, .to = 12 }, as.decode(&S.bytes).?);
        } else {
            try std.testing.expectEqual(@as(i32, @intCast(short + 4 * n + back)), as.decode(&S.bytes).?.to);
        }
    };
}
test "runs of ones" {
    const eq = std.testing.expectEqual;
    try eq(null, stretch(0));
    try eq(null, stretch(-1));
    try eq(null, stretch(5));
    for (0..64) |lo| for (1..64) |n| {
        const x = std.math.rotl(u64, (@as(u64, 1) << @intCast(n)) - 1, @as(u6, @intCast(lo)));
        const r = stretch(@bitCast(x)).?;
        try eq(@as(u32, @intCast(lo)), r.lo);
        try eq(@as(u32, @intCast(n)), r.n);
    };
}
