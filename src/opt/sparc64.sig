//! SPARC, V9 with 64 bits and V8 with 32 (`Config.model`): instruction selection, what the register allocator has to know, and the
//! output as sparc64_asm.sig's instructions. The order of the steps is that of x86-64.
//!
//! Above an i8, i16 or i32 in a register there may be garbage. An f32 is the second half of its
//! register, and memory comes with the most significant byte first.
//!
//! Comparisons set condition codes: one of 32 bits, one of 64 bits, one of floats. A comparison
//! stands directly before the `setcc`, `selcc` or `brcc` that asks for it; what the allocator
//! may put between the two (loads, stores, copies, constants, addresses) leaves the codes alone.
//!
//! A function that calls others or needs memory takes a new window of registers and with it a
//! frame: `save` turns its caller's out registers into its in registers. All others are leaves:
//! they work with what a function may change, in their caller's window and frame.
//!
//! The frame: from the stack pointer (plus `as.bias`) up 128 bytes for the window, 48 that
//! whoever this function calls may use for its first six arguments, stack arguments, slots.
//! What stands behind a jump is done before it; `Code.finish` finds something for there.
//!
//! With 32 bits: 64 bytes for the window, 4 for the address that a structure is given back at, 24
//! for the six arguments; stack arguments begin at 92. Integers of 64 bits are pairs (split64.sig),
//! the upper half first. The program may still run on a V9 processor and use what that has for 32
//! bits. V8 has no conditional moves: a jump over one instruction does it.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const loops = @import("loops.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
const split64 = @import("split64.sig");
pub const as = @import("sparc64_asm.sig");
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
const fp = as.fp;
const g0 = as.g0;
/// No value lives in these: constants, and what goes around in a cycle of moves; far addresses;
/// between calls of a function with a window the return address of the last one; d30.
const t0 = 1;
const t1 = 5;
const t2 = as.o7;
const v0 = vec + 15;
/// The target of an indirect tail call comes here, which outlives a window.
pub const target = 4;

/// With 32 bits: the number of the place on the stack where the address of a structure goes that
/// the function gives back, below the arguments.
pub const hidden = (1 << 24) - 8;

pub const Model = enum {
    /// Registers and addresses of 64 bits.
    v9,
    /// Addresses of 32 bits on a V9 processor. Local and in registers keep 32 bits.
    v8plus,
    v8,
};
pub const Config = struct {
    model: Model = .v9,
    /// V8: the compare and swap of LEON processors. Without it swap of 32 bits is all there is.
    leon: bool = false,
    /// With 32 bits: this function gives back a structure in memory. Its caller has a word behind
    /// the call that says so (`Call.pop`), which the way back passes.
    structure: bool = false,
    /// Registers that only a window gives: %l0-%l7, %i0-%i5.
    saved_gp: u32 = 0x3fff_0000,
    saved_sse: u32 = 0,
    /// Features of the processor, named as the compiler names them.
    popc: bool = false,
    fmaf: bool = false,
    vis3: bool = false,
    /// Every function has a window, so that the way back can be followed.
    frame: bool = false,
    /// The function takes a variable number of arguments: it stores the first six where its
    /// caller has room for them; `frame` with imm 2 is where that room begins, and those on the
    /// stack follow after 48 bytes.
    varargs: bool = false,
    /// Nothing but the body: no frame, no return, every register as it comes. A body that needs
    /// more is `error.Unsupported`.
    naked: bool = false,
    /// A large frame touches every page of the stack in turn, so that a full one is noticed.
    probe: bool = false,

    pub fn small(c: Config) bool {
        return c.model != .v9;
    }
    /// How far the stack pointer is below the stack.
    pub fn bias(c: Config) i64 {
        return if (c.small()) 0 else as.bias;
    }
    /// Below the arguments on the stack.
    pub fn area(c: Config) i64 {
        return if (c.small()) 92 else 176;
    }
    /// From the stack pointer: where the first six arguments have their places.
    fn home(c: Config) i64 {
        return if (c.small()) 68 else as.bias + 128;
    }
    /// This function's use of what its caller left for the arguments, and of its own frame for a
    /// moment: bytes that no call and no value is in, at a multiple of 8.
    fn scratch(c: Config) i64 {
        return if (c.small()) 72 else as.bias + 128;
    }
    fn has(c: Config, x: as.Ext) bool {
        return switch (x) {
            .v9 => true,
            inline else => |t| @field(c, @tagName(t)),
        };
    }
};
const Conf = Config;

/// Everything after the machine-independent passes. `sink` has label(block) and inst(M), and may
/// have frame(Unwind.Op).
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    if (f.ptr != @as(Ty, if (conf.small()) .i32 else .i64) or (conf.small() and !f.big)) return error.Unsupported;
    if (conf.model == .v8 and (conf.popc or conf.fmaf or conf.vis3)) return error.Unsupported;
    if (conf.small()) {
        try split64.run(f, s);
        try split64.simple(f, s);
    }
    try select(f, s, conf);
    // With a window its registers cost nothing.
    var c = conf;
    if (windowed(f, conf)) c.saved_gp = 0;
    const r = try ra.For(Target).run(f, s, c);
    try run(f, s, conf, &r, sink);
}

/// Known before registers are given out: the arguments of this function are in %i0 and so on.
fn windowed(f: *const Func, conf: Config) bool {
    if (conf.naked) return false;
    if (conf.frame or conf.varargs) return true;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .call, .frame => return true,
            // These want a third register for themselves.
            .cas, .swap, .fetchadd => if (f.insts[v].ty.size() < 4) return true,
            else => {},
        };
    }
    return false;
}
/// Where a function with a window finds what its caller left in, or takes from, `loc`.
fn inside(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return if (l.kind == .gp and l.n >= as.o0 and l.n < as.o0 + 6) ir.Loc.gp(l.n + 16) else loc;
}

/// What the allocator asks.
pub const Target = struct {
    pub const Config = Conf;
    pub const regs = as.regs;
    pub const vec = as.vec;
    pub const fixed = [_]u8{ g0, t0, t1, 6, 7, sp, t2, fp, as.i7_, v0 } ++ halves;
    /// The first halves of doubles are no registers for values.
    const halves = blk: {
        var h: [16]u8 = undefined;
        for (&h, 0..) |*x, k| x.* = @intCast(as.vec + 16 + k);
        break :blk h;
    };

    pub fn allowed(_: u32, ty: Ty) bool {
        return !ty.isVec();
    }
    pub fn costly(_: usize) bool {
        return false;
    }
    /// Operands read after the result's register has been written.
    pub fn isLate(f: *const Func, v: V, _: u32, _: Conf) bool {
        return switch (f.insts[v].op) {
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
    pub fn constraints(r: *ra.Ra, _: Conf) Error!void {
        const f = r.f;
        for (f.rpo[0..f.nr]) |b| {
            const w = ra.freq(f, b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                switch (i.op) {
                    .copy, .trunc, .bitcast => both(r, v, i.a, w),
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
    const window = windowed(f, conf);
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
                .param => if (window) {
                    f.insts[v].aux = inside(f.insts[v].aux);
                },
                .ret => if (window) {
                    const ar = f.rets(v);
                    var k: usize = 1;
                    while (k < ar.len) : (k += 2) ar[k] = inside(ar[k]);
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
                const c = try f.make(.{ .op = .lea, .ty = f.ptr, .a = x });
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

/// Ones at one end of `x`, at least 13 of them, and zeros: how many zeros.
fn margin(x: i64) ?struct { zeros: u32, high: bool } {
    const u: u64 = @bitCast(x);
    if (u == 0 or u == ~@as(u64, 0)) return null;
    if (u & (u +% 1) == 0) return .{ .zeros = @clz(u), .high = true };
    const y = ~u;
    if (y & (y +% 1) == 0) return .{ .zeros = @ctz(u), .high = false };
    return null;
}
/// A sum with this constant is one instruction.
fn adds(x: i64) bool {
    return as.fits(x, 13) or x == 4096;
}

/// Every address and constant becomes one an instruction can hold, and what the processor
/// does not have becomes what it has.
fn legal(f: *Func, conf: Config) Error!void {
    if (conf.small()) try doubleParams(f);
    for (f.rpo[0..f.nr]) |b| {
        var known: Known = .{};
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.ty.isVec() or (conf.small() and (i.ty == .i64 or i.from == .i64))) return error.Unsupported;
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
                    if (adds(i.imm)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .icmp => if (imm) {
                    if (i.ty.size() < 4) i.imm = if (i.cc.isSigned()) ir.signExtend(i.imm, i.ty.bits()) else ir.zeroExtend(i.imm, i.ty.bits());
                    if (i.ty == .i32) i.imm = ir.signExtend(i.imm, 32);
                    if (as.fits(i.imm, 13)) continue;
                    // As it is, not cut to the type: `wide` lets it stand.
                    const c = try known.get(f, v, .{ .op = .iconst, .ty = if (i.ty.size() < 4) .i32 else i.ty, .imm = i.imm, .flags = .{ .mark = true } });
                    f.insts[v].b = c;
                },
                .@"and", .@"or", .xor => if (imm) {
                    i.imm = ir.signExtend(i.imm, i.ty.bits());
                    if (i.op == .xor and i.imm == -1) {
                        i.op = .not;
                        i.imm = 0;
                        continue;
                    }
                    if (as.fits(i.imm, 13) or (i.op == .@"and" and margin(i.imm) != null)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .mul => if (imm) {
                    i.imm = ir.signExtend(i.imm, i.ty.bits());
                    if (as.fits(i.imm, 13)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem => {
                    if (imm) {
                        const c = try known.con(f, v, i.ty, i.imm);
                        f.insts[v].b = c;
                    }
                    const j = &f.insts[v];
                    if (j.ty != .i64 or (j.op != .mulhu and j.op != .mulhs)) continue;
                    const u = try upper(f, v, j.a, j.b, conf);
                    if (f.insts[v].op == .mulhs) try signed(f, v, u) else become(f, v, u);
                },
                .popcnt => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    if (conf.popc) continue;
                    become(f, v, try ones(f, v, i.a, conf, &known));
                },
                .ctz => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    // The zeros below the lowest one.
                    const a = i.a;
                    const y = try f.before(v, .{ .op = .not, .ty = i.ty, .a = a });
                    const z = try f.before(v, .{ .op = .add, .ty = i.ty, .a = a, .imm = -1 });
                    const x = try f.before(v, .{ .op = .@"and", .ty = i.ty, .a = y, .b = z });
                    become(f, v, try ones(f, v, x, conf, &known));
                },
                .clz => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    if (conf.vis3) continue;
                    // Ones from the highest one down; how many are none.
                    var x = i.a;
                    var by: i64 = 1;
                    while (by < i.ty.bits()) : (by *= 2) {
                        const y = try f.before(v, .{ .op = .shr, .ty = i.ty, .a = x, .imm = by });
                        x = try f.before(v, .{ .op = .@"or", .ty = i.ty, .a = x, .b = y });
                    }
                    x = try f.before(v, .{ .op = .not, .ty = i.ty, .a = x });
                    become(f, v, try ones(f, v, x, conf, &known));
                },
                .bswap => {
                    if (i.ty == .i8) return error.Unsupported;
                    if (conf.model == .v8) try reversed(f, v);
                },
                .call => if (conf.small()) try doubles(f, v),
                else => {},
            }
        }
    }
}
/// With 32 bits, C takes an f64 in two general registers: the halves become arguments of their own.
fn doubles(f: *Func, v: V) Error!void {
    const old = f.args(v);
    var more: u32 = 0;
    for (0..old.len / 2) |k| more += @intFromBool(inTwo(f, old[2 * k], old[2 * k + 1]));
    if (more == 0) return;
    const count = @as(u32, @intCast(old.len / 2)) + more;
    const at = try f.newExtra(ir.Call.words + 2 * count);
    const head = f.call(v).*;
    f.insts[v].info = at;
    f.call(v).* = head;
    f.call(v).nargs = count;
    const new = f.args(v);
    var n: usize = 0;
    for (0..old.len / 2) |k| {
        const x = old[2 * k];
        const loc = old[2 * k + 1];
        if (!inTwo(f, x, loc)) {
            new[n] = x;
            new[n + 1] = loc;
            n += 2;
            continue;
        }
        const g = @as(ir.Loc, @bitCast(loc)).n;
        if (g >= as.o0 + 5) return error.Unsupported;
        for (0..2) |half| {
            new[n] = try f.before(v, .{ .op = .unpack, .ty = .i32, .from = .f64, .a = x, .imm = @intCast(1 - half) });
            new[n + 1] = ir.Loc.gp(@intCast(g + half));
            n += 2;
        }
    }
}
/// The same for this function's own parameters: two of 32 bits each, and behind all of them the f64.
fn doubleParams(f: *Func) Error!void {
    if (f.nr == 0) return;
    var last: V = none;
    var v = f.blocks[f.rpo[0]].first;
    while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) last = v;
    if (last == none) return;
    const end = f.insts[last].next;
    v = f.blocks[f.rpo[0]].first;
    while (v != end) {
        const next = f.insts[v].next;
        defer v = next;
        if (!inTwo(f, v, f.insts[v].aux)) continue;
        const g = @as(ir.Loc, @bitCast(f.insts[v].aux)).n;
        if (g >= as.o0 + 5) return error.Unsupported;
        const high = try f.before(v, .{ .op = .param, .ty = .i32, .aux = ir.Loc.gp(@intCast(g)) });
        const low = try f.before(v, .{ .op = .param, .ty = .i32, .aux = ir.Loc.gp(@intCast(g + 1)) });
        f.unlink(v);
        const i = &f.insts[v];
        i.op = .pack;
        i.from = .i32;
        i.a = low;
        i.b = high;
        i.aux = none;
        if (end == none) f.linkLast(f.rpo[0], v) else f.linkBefore(end, v);
    }
}
fn inTwo(f: *const Func, x: V, loc: u32) bool {
    return f.typeOf(x) == .f64 and @as(ir.Loc, @bitCast(loc)).kind == .gp;
}
/// The bytes of `v` the other way around, with shifts.
fn reversed(f: *Func, v: V) Error!void {
    const ty = f.insts[v].ty;
    const a = f.insts[v].a;
    const Make = struct {
        f: *Func,
        v: V,
        fn by(m: @This(), op: ir.Op, x: V, n: i64) Error!V {
            return m.f.before(m.v, .{ .op = op, .ty = .i32, .a = x, .imm = n });
        }
        fn both(m: @This(), x: V, y: V) Error!V {
            return m.f.before(m.v, .{ .op = .@"or", .ty = .i32, .a = x, .b = y });
        }
    };
    const m: Make = .{ .f = f, .v = v };
    if (ty == .i16) {
        const lo = try m.by(.@"and", try m.by(.shr, a, 8), 0xff);
        return become(f, v, try m.both(try m.by(.shl, a, 8), lo));
    }
    if (ty != .i32) return error.Unsupported;
    // One whole byte at each end, and the two in the middle from both.
    const ends = try m.both(try m.by(.shl, a, 24), try m.by(.shr, a, 24));
    const up = try m.by(.shl, try m.by(.@"and", try m.by(.shr, a, 8), 0xff), 16);
    const down = try m.by(.shl, try m.by(.@"and", try m.by(.shr, a, 16), 0xff), 8);
    become(f, v, try m.both(ends, try m.both(up, down)));
}
/// `v` is what `x` is.
fn become(f: *Func, v: V, x: V) void {
    const j = &f.insts[v];
    j.op = .copy;
    j.a = x;
    j.b = none;
    j.imm = 0;
}
/// The upper half of a product without signs.
fn upper(f: *Func, v: V, a: V, b: V, conf: Config) Error!V {
    if (conf.vis3) return f.before(v, .{ .op = .mulhu, .ty = .i64, .a = a, .b = b });
    const Make = struct {
        f: *Func,
        v: V,
        fn two(m: @This(), op: ir.Op, x: V, y: V) Error!V {
            return m.f.before(m.v, .{ .op = op, .ty = .i64, .a = x, .b = y });
        }
        fn low(m: @This(), x: V) Error!V {
            return m.f.before(m.v, .{ .op = .@"and", .ty = .i64, .a = x, .imm = 0xffff_ffff });
        }
        fn high(m: @This(), x: V) Error!V {
            return m.f.before(m.v, .{ .op = .shr, .ty = .i64, .a = x, .imm = 32 });
        }
    };
    const m: Make = .{ .f = f, .v = v };
    const al = try m.low(a);
    const ah = try m.high(a);
    const bl = try m.low(b);
    const bh = try m.high(b);
    // Three products of 32 bits and two numbers of 32 bits fit in 64.
    const x = try m.high(try m.two(.mul, al, bl));
    const y = try m.two(.add, try m.two(.mul, ah, bl), x);
    const z = try m.two(.add, try m.two(.mul, al, bh), try m.low(y));
    const w = try m.two(.add, try m.two(.mul, ah, bh), try m.high(y));
    return m.two(.add, w, try m.high(z));
}
/// The same with signs, from the one without.
fn signed(f: *Func, v: V, u: V) Error!void {
    const i = f.insts[v];
    const sa = try f.before(v, .{ .op = .sar, .ty = .i64, .a = i.a, .imm = 63 });
    const sb = try f.before(v, .{ .op = .sar, .ty = .i64, .a = i.b, .imm = 63 });
    const xa = try f.before(v, .{ .op = .@"and", .ty = .i64, .a = sa, .b = i.b });
    const xb = try f.before(v, .{ .op = .@"and", .ty = .i64, .a = sb, .b = i.a });
    const x = try f.before(v, .{ .op = .sub, .ty = .i64, .a = u, .b = xa });
    const j = &f.insts[v];
    j.op = .sub;
    j.a = x;
    j.b = xb;
}
/// How many bits of `a`, a value of `v`'s type, are set.
fn ones(f: *Func, v: V, a: V, conf: Config, known: *Known) Error!V {
    const Make = struct {
        f: *Func,
        v: V,
        ty: Ty,
        k: *Known,
        fn two(m: @This(), op: ir.Op, x: V, y: V) Error!V {
            return m.f.before(m.v, .{ .op = op, .ty = m.ty, .a = x, .b = y });
        }
        fn by(m: @This(), op: ir.Op, x: V, n: i64) Error!V {
            return m.f.before(m.v, .{ .op = op, .ty = m.ty, .a = x, .imm = n });
        }
        /// The byte `x` in every place.
        fn mask(m: @This(), x: u64) Error!V {
            return m.k.con(m.f, m.v, m.ty, @bitCast(x));
        }
    };
    const m: Make = .{ .f = f, .v = v, .ty = f.insts[v].ty, .k = known };
    if (conf.popc) return f.before(v, .{ .op = .popcnt, .ty = m.ty, .a = a });
    const m1 = try m.mask(0x5555_5555_5555_5555);
    const m2 = try m.mask(0x3333_3333_3333_3333);
    const m4 = try m.mask(0x0f0f_0f0f_0f0f_0f0f);
    const h = try m.mask(0x0101_0101_0101_0101);
    var x = try m.two(.sub, a, try m.two(.@"and", try m.by(.shr, a, 1), m1));
    x = try m.two(.add, try m.two(.@"and", x, m2), try m.two(.@"and", try m.by(.shr, x, 2), m2));
    x = try m.two(.@"and", try m.two(.add, x, try m.by(.shr, x, 4)), m4);
    x = try m.two(.mul, x, h);
    return m.by(.shr, x, m.ty.bits() - 8);
}
/// A register and another, or a register or slot and 13 bits.
fn address(f: *Func, v: V, known: *Known) Error!void {
    const i = f.insts[v];
    var b = i.b;
    if (b != none and i.scale != 0) b = try known.get(f, v, .{ .op = .shl, .ty = f.ptr, .a = b, .imm = i.scale });
    var a = i.a;
    var off = i.imm;
    const slot = f.insts[a].op == .slot;
    if (slot and b != none) {
        a = try known.get(f, v, .{ .op = .lea, .ty = f.ptr, .a = a });
    }
    // Slots have a distance of their own, which `access` looks at.
    if ((!slot or b != none) and !as.fits(off, 13)) {
        // The upper part once for all that are near each other.
        const lo = ir.signExtend(off, 13);
        const c = try known.con(f, v, f.ptr, off -% lo);
        a = try known.get(f, v, .{ .op = .add, .ty = f.ptr, .a = a, .b = c });
        off = lo;
    }
    if (b != none and off != 0) {
        a = try known.get(f, v, .{ .op = .add, .ty = f.ptr, .a = a, .b = b });
        b = none;
    }
    const j = &f.insts[v];
    if (j.op == .lea and !(slot and b == none and f.insts[a].op == .slot)) j.op = .add;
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

const Asked = struct { cc: ir.Cc, on: Ty };
/// Puts a comparison directly in front of `at`, which asks for condition `c`.
fn condition(f: *Func, at: V, c: V, uses: []u32) Error!Asked {
    const d = f.insts[c];
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) sel.release(f, c, uses);
        const ty: Ty = if (d.ty == .i64) .i64 else .i32;
        if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne)) {
            // Some bits against 0.
            const e = f.insts[d.a];
            const m = ir.zeroExtend(e.imm, d.ty.bits());
            if (e.op == .@"and" and e.ty == d.ty and (if (e.b == none) as.fits(m, 13) or (as.fits(e.imm, 13) and d.ty.size() >= 4) else d.ty.size() >= 4)) {
                sel.release(f, d.a, uses);
                _ = try f.before(at, .{ .op = .testf, .ty = ty, .a = e.a, .b = e.b, .imm = if (e.b != none) 0 else if (as.fits(m, 13)) m else e.imm });
                return .{ .cc = d.cc, .on = ty };
            }
            if (d.ty == .i8) {
                _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = d.a, .imm = 0xff });
                return .{ .cc = d.cc, .on = .i32 };
            }
        }
        const a = try wide(f, at, d.a, d.ty, d.cc.isSigned(), uses);
        const b = if (d.b == none) none else if (d.b == d.a) a else try wide(f, at, d.b, d.ty, d.cc.isSigned(), uses);
        _ = try f.before(at, .{ .op = .cmpf, .ty = ty, .cc = d.cc, .a = a, .b = b, .imm = d.imm });
        return .{ .cc = d.cc, .on = ty };
    }
    if (d.op == .fcmp) {
        if (at != c) sel.release(f, c, uses);
        _ = try f.before(at, .{ .op = .fcmpf, .ty = d.ty, .a = d.a, .b = d.b });
        return .{ .cc = d.cc, .on = d.ty };
    }
    _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = c, .imm = 0xff });
    return .{ .cc = .ne, .on = .i32 };
}

/// What asks for a condition has in `from` the type that was compared.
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
            j.from = r.on;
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
            j.from = r.on;
            j.a = none;
            j.b = none;
            j.imm = 0;
        },
        .zext, .sext => if (i.ty.isInt() and sel.foldableLoad(f, i.a, v, uses) and f.insts[i.a].from == .void and f.insts[i.a].ty == i.from and f.insts[i.a].scale == 0) {
            const sign = i.op == .sext;
            const from = f.insts[i.a].ty;
            load(f, v);
            i.from = from;
            i.flags.nsw = sign;
        },
        // `scale` 1: the least byte comes first.
        .bswap => if (sel.foldableLoad(f, i.a, v, uses) and f.insts[i.a].from == .void and f.insts[i.a].ty == i.ty and f.insts[i.a].scale == 0) {
            load(f, v);
            i.scale = 1;
        },
        .store => {
            const d = f.insts[i.c];
            if (d.op != .bswap or d.ty != i.ty or uses[i.c] != 1 or i.scale != 0) return;
            const old = i.c;
            i.c = d.a;
            i.scale = 1;
            f.remove(old);
        },
        else => {},
    }
}
/// The only user of a load becomes that load.
fn load(f: *Func, v: V) void {
    const i = &f.insts[v];
    const old = i.a;
    const d = f.insts[old];
    i.op = .load;
    i.a = d.a;
    i.b = d.b;
    i.scale = d.scale;
    i.imm = d.imm;
    i.flags = d.flags;
    f.remove(old);
}

// Output.

/// Whole registers on the stack.
fn register(f: *const Func, ty: Ty) Ty {
    return if (ty.isInt()) f.ptr else ty;
}
fn loadOp(ty: Ty, sign: bool) Error!as.Op {
    return switch (ty) {
        .i8 => if (sign) .ldsb else .ldub,
        .i16 => if (sign) .ldsh else .lduh,
        .i32 => if (sign) .ldsw else .lduw,
        .i64 => .ldx,
        .f32 => .ld,
        .f64 => .ldd,
        else => error.Unsupported,
    };
}
fn storeOp(ty: Ty) Error!as.Op {
    return switch (ty) {
        .i8 => .stb,
        .i16 => .sth,
        .i32 => .stw,
        .i64 => .stx,
        .f32 => .st,
        .f64 => .std,
        else => error.Unsupported,
    };
}
fn turned(op: as.Op) Error!as.Op {
    return switch (op) {
        .lduh => .lduha_le,
        .lduw => .lduwa_le,
        .ldx => .ldxa_le,
        .sth => .stha_le,
        .stw => .stwa_le,
        .stx => .stxa_le,
        else => error.Unsupported,
    };
}
fn condOf(cc: ir.Cc, float: bool) u8 {
    const c = as.cond;
    if (float) return switch (cc) {
        .eq => c.feq,
        .ne => c.fne,
        .slt, .ult => c.flt,
        .sle, .ule => c.fle,
        .sgt, .ugt => c.fgt,
        .sge, .uge => c.fge,
    };
    return switch (cc) {
        .eq => c.e,
        .ne => c.ne,
        .slt => c.l,
        .sle => c.le,
        .sgt => c.g,
        .sge => c.ge,
        .ult => c.lu,
        .ule => c.leu,
        .ugt => c.gu,
        .uge => c.geu,
    };
}
/// Which code a comparison of this type sets.
fn codes(ty: Ty) as.Cc {
    return if (ty.isSse()) .fcc else if (ty == .i64) .xcc else .icc;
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
        window: bool,
        /// The window came only when registers had been given out: `inside` has not been asked.
        late: bool,
        realign: u32,
        /// %g1 holds a value that goes around in a cycle of moves.
        cycle: bool = false,

        fn out(e: *Self, m0: M) !void {
            if (!e.conf.has(as.info(m0.op).e) or (e.conf.model == .v8 and !as.isV8(m0.op))) return error.Unsupported;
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
        fn two(e: *Self, op: as.Op, d: u8, a: u8) !void {
            try e.out(.{ .op = op, .d = d, .a = a });
        }
        fn three(e: *Self, op: as.Op, d: u8, a: u8, b: u8) !void {
            try e.out(.{ .op = op, .d = d, .a = a, .b = b });
        }
        fn imm(e: *Self, op: as.Op, d: u8, a: u8, x: i64) !void {
            try e.out(.{ .op = op, .d = d, .a = a, .imm = x });
        }
        /// A jump, and room behind it.
        fn jump(e: *Self, m: M) !void {
            try e.out(m);
            try e.out(.{ .op = .nop });
        }
        fn slotMem(e: *Self, slot: u32, off: i64) emit.Mem {
            const at = e.conf.bias() + e.slots + @as(i64, e.f.slots[slot].off) + off;
            // From the other end, if that is nearer.
            if (!as.fits(at, 13) and e.realign == 0 and as.fits(at - e.size, 13)) return .{ .base = fp, .disp = @intCast(at - e.size) };
            return .{ .base = sp, .disp = @intCast(at) };
        }
        fn mov(e: *Self, d: u8, a: u8) !void {
            try e.three(.@"or", d, g0, a);
        }
        /// Between the two kinds of registers the bits stay.
        fn copy(e: *Self, ty: Ty, d: u8, a: u8) !void {
            if (d == a) return;
            const single = ty.size() == 4;
            // Two words have two registers there, and `pack` between them.
            if (e.conf.small() and !single and (d < vec) != (a < vec)) return error.Unsupported;
            if (d >= vec and a >= vec) {
                if (single or e.conf.model != .v8) return e.two(if (single) .fmovs else .fmovd, d, a);
                try e.two(.fmovs, d + 16, a + 16);
                return e.two(.fmovs, d, a);
            }
            if (d < vec and a < vec) return e.mov(d, a);
            if (e.conf.vis3) {
                if (d >= vec) return e.two(if (single) .movwtos else .movxtod, d, a);
                return e.two(if (single) .movstouw else .movdtox, d, a);
            }
            if (d >= vec) {
                try e.aside(if (single) .stw else .stx, a);
                return e.aside(if (single) .ld else .ldd, d);
            }
            try e.aside(if (single) .st else .std, a);
            try e.aside(if (single) .lduw else .ldx, d);
        }
        /// A store to, or a load from, `scratch`.
        fn aside(e: *Self, op: as.Op, x: u8) !void {
            return e.asideAt(op, x, 0);
        }
        fn asideAt(e: *Self, op: as.Op, x: u8, off: i64) !void {
            // Where a naked function's stack pointer points is not known.
            if (e.conf.naked) return error.Unsupported;
            try e.imm(op, x, sp, e.conf.scratch() + off);
        }
        /// d <- a, or `imm` if `a` is `constant`, if the last comparison says `c`; else it stays.
        fn choose(e: *Self, ty: Ty, d: u8, a: u8, x: i64, c: u8, cc: as.Cc) !void {
            if (ty.isInt() and e.conf.model != .v8) return e.out(.{ .op = .movcc, .d = d, .b = a, .imm = x, .c = c, .cc = cc });
            const dbl = ty == .f64;
            if (e.conf.model != .v8) return e.out(.{ .op = if (dbl) .fmovdcc else .fmovscc, .d = d, .a = a, .c = c, .cc = cc });
            const over: M = .{ .op = if (cc == .fcc) .fbfcc_a else .bicc_a, .c = c, .to = 2 };
            if (cc == .xcc) return error.Unsupported;
            if (dbl) {
                try e.held(over);
                try e.held(.{ .op = .fmovs, .d = d + 16, .a = a + 16 });
            }
            try e.held(over);
            try e.held(if (ty.isInt()) .{ .op = .@"or", .d = d, .b = a, .imm = x } else .{ .op = .fmovs, .d = d, .a = a });
        }
        /// %y <- a, in time for the next instruction.
        fn above(e: *Self, a: u8) !void {
            try e.held(.{ .op = .wry, .a = a, .b = g0 });
            for (0..3) |_| try e.held(.{ .op = .nop });
        }
        fn movImm(e: *Self, d: u8, x0: i64) !void {
            const x = if (e.conf.small()) ir.signExtend(x0, 32) else x0;
            var buf: [as.li_max]M = undefined;
            for (as.li(d, x, &buf)) |m| try e.out(m);
        }
        fn addImm(e: *Self, d: u8, a: u8, x: i64) !void {
            if (x == 0) return e.copy(e.f.ptr, d, a);
            if (as.fits(x, 13)) return e.imm(.add, d, a, x);
            if (x == 4096) return e.imm(.sub, d, a, -4096);
            const t: u8 = if (d == a) t1 else d;
            if (a == t) return error.Unsupported;
            try e.movImm(t, x);
            try e.three(.add, d, a, t);
        }
        /// `op` between a register and [base + off].
        fn access(e: *Self, op: as.Op, x: u8, base: u8, off: i64) !void {
            if (as.fits(off, 13)) return e.imm(op, x, base, off);
            if (base == t1 or x == t1) return error.Unsupported;
            try e.movImm(t1, off);
            try e.three(op, x, base, t1);
        }
        fn memory(e: *Self, op: as.Op, x: u8, i: *const ir.Inst) !void {
            const d = &e.f.insts[i.a];
            const at: emit.Mem = if (d.op == .slot) e.slotMem(d.aux, d.imm + i.imm) else .{ .base = try e.reg(i.a), .disp = std.math.cast(i32, i.imm) orelse return error.Unsupported };
            if (i.scale == 0) {
                if (i.b == none) return e.access(op, x, at.base, at.disp);
                if (at.disp != 0) return error.Unsupported;
                return e.three(op, x, at.base, try e.reg(i.b));
            }
            if (i.scale != 1 or x == t1) return error.Unsupported;
            const o = try turned(op);
            if (i.b != none) {
                if (at.disp != 0) return error.Unsupported;
                return e.three(o, x, at.base, try e.reg(i.b));
            }
            if (at.disp == 0) return e.three(o, x, at.base, g0);
            try e.addImm(t1, at.base, at.disp);
            try e.three(o, x, t1, g0);
        }

        // Parallel copies.
        pub fn temp(e: *Self, sse: bool) u8 {
            if (sse) return v0;
            e.cycle = true;
            return t0;
        }
        pub fn exchange(e: *Self, a: u8, b: u8) !bool {
            try e.three(.xor, a, a, b);
            try e.three(.xor, b, a, b);
            try e.three(.xor, a, a, b);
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
            try e.push(d, s, register(e.f, ty));
        }
        fn push(e: *Self, d: Place, s: Place, ty: Ty) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = ty };
            e.nm += 1;
        }
        pub fn one(e: *Self, m: emit.Move) !void {
            if (e.conf.small() and m.ty.size() == 8) {
                // Arguments on the stack are at multiples of 4 only.
                const d = m.d;
                const s0 = m.s;
                if (d == .mem and s0 == .mem) {
                    const t: u8 = if (!e.cycle) t0 else if (e.window) t2 else return error.Unsupported;
                    for ([_]i64{ 0, 4 }) |k| {
                        try e.access(.lduw, t, s0.mem.base, s0.mem.disp + k);
                        try e.access(.stw, t, d.mem.base, d.mem.disp + k);
                    }
                    return;
                }
                if (d == .reg and s0 == .mem and s0.mem.disp & 7 != 0) {
                    try e.access(.ld, d.reg + 16, s0.mem.base, s0.mem.disp);
                    return e.access(.ld, d.reg, s0.mem.base, s0.mem.disp + 4);
                }
                if (d == .mem and s0 == .reg and d.mem.disp & 7 != 0) {
                    try e.access(.st, s0.reg + 16, d.mem.base, d.mem.disp);
                    return e.access(.st, s0.reg, d.mem.base, d.mem.disp + 4);
                }
            }
            // Memory to memory, whatever it is, goes through a general register. Only between
            // calls is there a cycle through %g1.
            const plain: Ty = Ty.int(m.ty.size());
            const by: u8 = if (!e.cycle) t0 else if (e.window) t2 else return error.Unsupported;
            switch (m.d) {
                .reg => |d| switch (m.s) {
                    .reg => |s| try e.copy(m.ty, d, s),
                    .imm => |x| try e.movImm(d, x),
                    .mem => |x| try e.access(try loadOp(if (d < vec) plain else m.ty, false), d, x.base, x.disp),
                    .addr => |x| try e.addImm(d, x.base, x.disp),
                },
                .mem => |d| switch (m.s) {
                    .reg => |s| try e.access(try storeOp(if (s < vec) plain else m.ty), s, d.base, d.disp),
                    .imm => |x| {
                        if (x != 0) try e.movImm(by, x);
                        try e.access(try storeOp(plain), if (x != 0) by else g0, d.base, d.disp);
                    },
                    .mem => |x| {
                        try e.access(try loadOp(plain, false), by, x.base, x.disp);
                        try e.access(try storeOp(plain), by, d.base, d.disp);
                    },
                    .addr => |x| {
                        try e.addImm(by, x.base, x.disp);
                        try e.access(try storeOp(plain), by, d.base, d.disp);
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
        fn argument(e: *const Self, base: u8, n: u32, ty: Ty) Place {
            if (e.conf.small()) return .{ .mem = .{ .base = base, .disp = @intCast(if (n == hidden) 64 else e.conf.area() + n) } };
            return .{ .mem = .{ .base = base, .disp = @intCast(as.bias + e.conf.area() + n + @as(u32, if (ty == .f32) 4 else 0)) } };
        }
        /// The place of a value that comes here from another function in `loc`. The first half of
        /// a double goes to the second: call this before the moves.
        fn arrives(e: *Self, loc: u32) !u8 {
            const g = ra.regOf(Target, loc);
            if (g == ra.no_reg) return error.Unsupported;
            if (g < vec + 16) return g;
            try e.two(.fmovs, g - 16, g);
            return g - 16;
        }
        /// The other way: call this behind the moves.
        fn leaves(e: *Self, list: []const u32) !void {
            var k: usize = 1;
            while (k < list.len) : (k += 2) {
                const g = ra.regOf(Target, list[k]);
                if (g != ra.no_reg and g >= vec + 16) try e.two(.fmovs, g, g - 16);
            }
        }
        fn whole(g: u8) u8 {
            return if (g >= vec + 16 and g < as.regs) g - 16 else g;
        }

        /// For whoever finds the way back up the stack: `Code.unwind`. A sink need not listen.
        fn frame(e: *Self, op: Unwind.Op) !void {
            const S = switch (@typeInfo(Sink)) {
                .pointer => |p| p.child,
                else => Sink,
            };
            if (@hasDecl(S, "frame")) try e.sink.frame(op);
        }
        fn enter(e: *Self) !void {
            if (!e.window) return;
            if (as.fits(-e.size, 13)) {
                try e.imm(.save, sp, sp, -e.size);
            } else {
                try e.movImm(t0, -e.size);
                try e.three(.save, sp, sp, t0);
            }
            try e.frame(.window);
            const pages = e.size & ~@as(i64, 4095);
            if (e.conf.probe and pages != 0) {
                try e.addImm(t0, sp, e.conf.bias() + pages);
                try e.addImm(t1, sp, e.conf.bias());
                if (pages != e.size) try e.imm(.lduw, g0, t0, 0);
                try e.imm(.add, t0, t0, -4096);
                try e.imm(.lduw, g0, t0, 0);
                try e.three(.subcc, g0, t0, t1);
                var m: M = .{ .op = if (e.conf.model == .v8) .bicc else .bpcc, .c = condOf(.ne, false), .to = -3 };
                if (m.op == .bpcc) m.cc = codes(e.f.ptr);
                try e.jump(m);
            }
            if (e.realign != 0) {
                // The stack pointer is always one that a window can be stored at.
                try e.imm(.add, t0, sp, e.conf.bias());
                try e.imm(.@"and", t0, t0, -@as(i64, e.realign));
                try e.imm(.add, sp, t0, -e.conf.bias());
            }
            if (e.conf.varargs) for (0..6) |k| {
                const n = e.f.ptr.size();
                try e.imm(if (n == 4) .stw else .stx, @intCast(as.i0_ + k), fp, e.conf.home() + @as(i64, @intCast(n * k)));
            };
        }
        /// The jump `m` out of this function.
        fn leave(e: *Self, m: M) !void {
            if (e.window) {
                try e.out(m);
                return e.out(.{ .op = .restore, .b = g0 });
            }
            if (m.op != .tail) return e.jump(m);
            // The way back goes along.
            try e.mov(t0, as.o7);
            try e.out(m);
            try e.mov(as.o7, t0);
        }

        /// The comparison `v` as an instruction of its own.
        fn compare(e: *Self, v: V) !void {
            const i = &e.f.insts[v];
            const a = try e.reg(i.a);
            const op: as.Op = switch (i.op) {
                .testf => .andcc,
                .cmpf => .subcc,
                else => if (i.ty == .f64) .fcmpd else .fcmps,
            };
            if (i.b == none and i.op != .fcmpf) return e.imm(op, g0, a, i.imm);
            try e.three(op, 0, a, try e.reg(i.b));
            // V8: no jump may ask right behind it.
            if (i.op == .fcmpf and e.conf.model == .v8) try e.held(.{ .op = .nop });
        }
        /// The comparison before a branch becomes a part of it: a register against 0.
        fn joined(f: *const Func, v: V) ?u8 {
            const i = &f.insts[v];
            if (i.op != .cmpf or i.ty != .i64 or i.b != none or i.imm != 0) return null;
            if (i.next == none or f.insts[i.next].op != .brcc) return null;
            const c = as.cond;
            return switch (i.cc) {
                .eq => c.rz,
                .ne => c.rnz,
                .slt => c.rlz,
                .sle => c.rlez,
                .sgt => c.rgz,
                .sge => c.rgez,
                else => null,
            };
        }
        fn branch(e: *Self, tv: V, not: bool, to: B) !void {
            const t = &e.f.insts[tv];
            const c = t.prev;
            var m: M = undefined;
            if (c != none and joined(e.f, c) != null) {
                m = .{ .op = .bpr, .a = try e.reg(e.f.insts[c].a), .c = joined(e.f, c).?, .aux = to };
            } else {
                const cc = codes(t.from);
                const old = e.conf.model == .v8;
                m = .{ .op = if (cc == .fcc) (if (old) .fbfcc else .fbcc) else if (old) .bicc else .bpcc, .c = condOf(t.cc, cc == .fcc), .aux = to };
                // `fbcc` has none, and `decode` says so.
                if (cc != .fcc and !old) m.cc = cc;
            }
            try e.jump(if (not) as.invert(m) else m);
        }

        /// d <- a and x
        fn mask(e: *Self, d: u8, a: u8, x: i64) !void {
            if (as.fits(x, 13)) return e.imm(.@"and", d, a, x);
            if (x == 0xffff_ffff) return e.imm(.srl, d, a, 0);
            const z = margin(x) orelse return error.Unsupported;
            if (e.conf.small()) {
                // `x` has its sign above the word.
                const n = if (z.high) z.zeros - 32 else z.zeros;
                try e.imm(if (z.high) .sll else .srl, d, a, n);
                return e.imm(if (z.high) .srl else .sll, d, d, n);
            }
            try e.imm(if (z.high) .sllx else .srlx, d, a, z.zeros);
            try e.imm(if (z.high) .srlx else .sllx, d, d, z.zeros);
        }
        /// d <- a, whole, which holds a number of 32 bits.
        fn whole32(e: *Self, sign: bool, d: u8, a: u8) !void {
            try e.imm(if (sign) .sra else .srl, d, a, 0);
        }

        /// One of a sequence whose jumps count instructions.
        fn held(e: *Self, m0: M) !void {
            var m = m0;
            m.keep = true;
            try e.out(m);
        }
        /// The lowest `n` bits of %g1 and no others.
        fn cut(e: *Self, n: u32) !void {
            if (n == 8) return e.held(.{ .op = .@"and", .d = t0, .a = t0, .imm = 0xff });
            try e.held(.{ .op = .sll, .d = t0, .a = t0, .imm = 16 });
            try e.held(.{ .op = .srl, .d = t0, .a = t0, .imm = 16 });
        }
        /// swap, fetchadd and cas; the result has garbage above it. Everybody sees stores in
        /// their order, and these are in step with all that stands around them.
        fn exclusive(e: *Self, v: V) !void {
            const i = &e.f.insts[v];
            const d = e.r.reg[v];
            const a = try e.reg(i.a);
            const c = try e.reg(i.c);
            const x = i.ty == .i64;
            const n: u32 = i.ty.bits();
            const old = e.conf.model == .v8;
            if (d == ra.no_reg) return error.Unsupported;
            if (e.conf.small() and i.op == .swap and i.ty == .i32) {
                try e.mov(t0, c);
                try e.held(.{ .op = .swapw, .d = t0, .a = a });
                return e.mov(d, t0);
            }
            if (old and !e.conf.leon) return error.Unsupported;
            const cs: as.Op = if (x) .casx else if (old) .casa_leon else .cas;
            const cc: as.Cc = if (x) .xcc else .icc;
            const again: M = if (old) .{ .op = .bicc, .c = as.cond.ne } else .{ .op = .bpcc, .c = as.cond.ne, .cc = cc };
            if (i.ty.size() >= 4) {
                if (i.op == .cas) {
                    try e.mov(t0, try e.reg(i.b));
                    try e.three(cs, t0, a, c);
                    return e.mov(d, t0);
                }
                try e.held(.{ .op = if (x) .ldx else .lduw, .d = d, .a = a });
                try e.held(.{ .op = .@"or", .d = t1, .b = d });
                try e.held(if (i.op == .swap) .{ .op = .@"or", .d = t0, .b = c } else .{ .op = .add, .d = t0, .a = d, .b = c });
                try e.held(.{ .op = cs, .d = t0, .a = a, .b = t1 });
                try e.held(.{ .op = .subcc, .a = t1, .b = t0 });
                var m = again;
                m.to = -4;
                try e.held(m);
                return e.held(.{ .op = .@"or", .d = d, .b = t0 });
            }
            if (!e.window) return error.Unsupported;
            // The word around it, and how many bits there are below it: 24, 16, 8, 0 or 16, 0.
            const ends: i64 = if (n == 8) 3 else 2;
            try e.held(.{ .op = .andn, .d = t2, .a = a, .imm = 3 });
            try e.held(.{ .op = .@"and", .d = t1, .a = a, .imm = ends });
            try e.held(.{ .op = .xor, .d = t1, .a = t1, .imm = ends });
            try e.held(.{ .op = .sll, .d = t1, .a = t1, .imm = 3 });
            // What changes in it, turned around bit by bit.
            try e.held(.{ .op = .lduw, .d = d, .a = t2 });
            var back: i32 = 0; // instructions from there to the jump
            switch (i.op) {
                .swap => {
                    try e.held(.{ .op = .srl, .d = t0, .a = d, .b = t1 });
                    try e.held(.{ .op = .xor, .d = t0, .a = t0, .b = c });
                    back = 3;
                },
                .fetchadd => {
                    try e.held(.{ .op = .srl, .d = t0, .a = d, .b = t1 });
                    try e.held(.{ .op = .add, .d = t0, .a = t0, .b = c });
                    try e.held(.{ .op = .sll, .d = t0, .a = t0, .b = t1 });
                    try e.held(.{ .op = .xor, .d = t0, .a = t0, .b = d });
                    try e.held(.{ .op = .srl, .d = t0, .a = t0, .b = t1 });
                    back = 6;
                },
                else => {
                    // Not what was expected: out, past the store and its loop.
                    try e.held(.{ .op = .srl, .d = t0, .a = d, .b = t1 });
                    try e.held(.{ .op = .xor, .d = t0, .a = t0, .b = c });
                    try e.held(.{ .op = .sll, .d = t0, .a = t0, .imm = 32 - @as(i64, n) });
                    try e.held(.{ .op = .subcc, .a = t0, .b = g0 });
                    var m = again;
                    m.to = 9 + @as(i32, if (n == 8) 1 else 2);
                    try e.held(m);
                    try e.held(.{ .op = .srl, .d = t0, .a = d, .b = t1 });
                    try e.held(.{ .op = .xor, .d = t0, .a = t0, .b = try e.reg(i.b) });
                    back = 8;
                },
            }
            try e.cut(n);
            back += if (n == 8) 1 else 2;
            try e.held(.{ .op = .sll, .d = t0, .a = t0, .b = t1 });
            try e.held(.{ .op = .xor, .d = t0, .a = t0, .b = d });
            try e.held(.{ .op = cs, .d = t0, .a = t2, .b = d });
            try e.held(.{ .op = .subcc, .a = t0, .b = d });
            var m = again;
            m.to = -(back + 4);
            try e.held(m);
            try e.held(.{ .op = .nop });
            try e.held(.{ .op = .srl, .d = d, .a = d, .b = t1 });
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
                    if (dbl and e.conf.small()) {
                        for ([_]i64{ x >> 32, x }, 0..) |y0, k| {
                            const y = ir.signExtend(y0, 32);
                            if (y != 0) try e.movImm(t0, y);
                            try e.asideAt(.stw, if (y != 0) t0 else g0, @intCast(4 * k));
                        }
                        return e.aside(.ldd, d);
                    }
                    if (x != 0) try e.movImm(t0, x);
                    try e.copy(ty, d, if (x != 0) t0 else g0);
                },
                .sym => try e.out(.{ .op = .sym, .d = d, .aux = i.aux, .imm = i.imm }),
                .add => {
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(d, a, i.imm);
                    try e.three(.add, d, a, try e.reg(i.b));
                },
                .sub => try e.three(.sub, d, try e.reg(i.a), try e.reg(i.b)),
                .neg => try e.three(.sub, d, g0, try e.reg(i.a)),
                .@"and", .@"or", .xor => {
                    const a = try e.reg(i.a);
                    const op: as.Op = switch (i.op) {
                        .@"and" => .@"and",
                        .@"or" => .@"or",
                        else => .xor,
                    };
                    if (i.b != none) return e.three(op, d, a, try e.reg(i.b));
                    if (i.op == .@"and") return e.mask(d, a, i.imm);
                    try e.imm(op, d, a, i.imm);
                },
                .not => try e.three(.xnor, d, try e.reg(i.a), g0),
                .mul => {
                    const a = try e.reg(i.a);
                    const op: as.Op = if (e.conf.model == .v8) .umul else .mulx;
                    if (i.b == none) return e.imm(op, d, a, i.imm);
                    try e.three(op, d, a, try e.reg(i.b));
                },
                .shl, .shr, .sar => {
                    // `sel.prepare` has made narrow right shifts 32 bits wide.
                    const l = ty != .i64;
                    const op: as.Op = switch (i.op) {
                        .shl => if (l) .sll else .sllx,
                        .shr => if (l) .srl else .srlx,
                        else => if (l) .sra else .srax,
                    };
                    const a = try e.reg(i.a);
                    if (i.b != none) return e.three(op, d, a, try e.reg(i.b));
                    try e.imm(op, d, a, i.imm & @as(i64, if (l) 31 else 63));
                },
                .mulhu, .mulhs => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (w) {
                        const sign = i.op == .mulhs;
                        if (e.conf.model == .v8) {
                            try e.held(.{ .op = if (sign) .smul else .umul, .d = t0, .a = a, .b = b });
                            return e.held(.{ .op = .rdy, .d = d });
                        }
                        try e.whole32(sign, t0, a);
                        try e.whole32(sign, t1, b);
                        try e.three(.mulx, t0, t0, t1);
                        return e.imm(.srlx, d, t0, 32);
                    }
                    if (ty != .i64 or i.op == .mulhs) return error.Unsupported;
                    try e.three(.umulxhi, d, a, b);
                },
                .udiv, .sdiv, .urem, .srem => {
                    var a = try e.reg(i.a);
                    var b = try e.reg(i.b);
                    if (!w and ty != .i64) return error.Unsupported;
                    const sign = i.op == .sdiv or i.op == .srem;
                    if (e.conf.model == .v8) {
                        const quotient = i.op == .udiv or i.op == .sdiv;
                        if (sign) try e.imm(.sra, t0, a, 31);
                        try e.above(if (sign) t0 else g0);
                        try e.held(.{ .op = if (sign) .sdiv else .udiv, .d = if (quotient) d else t0, .a = a, .b = b });
                        if (quotient) return;
                        try e.three(.umul, t0, t0, b);
                        return e.three(.sub, d, a, t0);
                    }
                    if (w) {
                        try e.whole32(sign, t0, a);
                        try e.whole32(sign, t1, b);
                        a = t0;
                        b = t1;
                    }
                    const op: as.Op = if (sign) .sdivx else .udivx;
                    if (i.op == .udiv or i.op == .sdiv) return e.three(op, d, a, b);
                    try e.three(op, t0, a, b);
                    try e.three(.mulx, t0, t0, b);
                    // Of 32 bits the lower half is right, whatever was above.
                    try e.three(.sub, d, try e.reg(i.a), t0);
                },
                .bswap => {
                    const plain = try storeOp(ty);
                    if (e.conf.naked) return error.Unsupported;
                    try e.aside(plain, try e.reg(i.a));
                    try e.imm(.add, t1, sp, e.conf.scratch());
                    try e.three(try turned(try loadOp(ty, false)), d, t1, g0);
                },
                .clz => {
                    var a = try e.reg(i.a);
                    if (w) {
                        try e.whole32(false, t0, a);
                        a = t0;
                    }
                    try e.two(.lzcnt, d, a);
                    if (w) try e.imm(.add, d, d, -32);
                },
                .popcnt => {
                    var a = try e.reg(i.a);
                    if (w) {
                        try e.whole32(false, t0, a);
                        a = t0;
                    }
                    try e.two(.popc, d, a);
                },
                .fadd, .fsub, .fmul, .fdiv => try e.three(switch (i.op) {
                    .fadd => if (dbl) .faddd else .fadds,
                    .fsub => if (dbl) .fsubd else .fsubs,
                    .fmul => if (dbl) .fmuld else .fmuls,
                    else => if (dbl) .fdivd else .fdivs,
                }, d, try e.reg(i.a), try e.reg(i.b)),
                .fma => try e.out(.{ .op = if (dbl) .fmaddd else .fmadds, .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b), .c = try e.reg(i.c) }),
                .fmin, .fmax => {
                    if (ty.isInt()) return error.Unsupported;
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    // The second operand when either is not a number, as the IR says.
                    const c: u8 = if (i.op == .fmin) as.cond.flt else as.cond.fgt;
                    const old = e.conf.model == .v8;
                    try e.three(if (dbl) .fcmpd else .fcmps, 0, a, b);
                    if (old) try e.held(.{ .op = .nop });
                    if (d == a) return e.choose(ty, d, b, 0, c ^ 8, .fcc);
                    try e.copy(ty, d, b);
                    try e.choose(ty, d, a, 0, c, .fcc);
                },
                .fneg, .fabs => if (dbl and e.conf.model == .v8) {
                    // The sign is in the first half.
                    const a = try e.reg(i.a);
                    try e.two(if (i.op == .fneg) .fnegs else .fabss, d + 16, a + 16);
                    if (d != a) try e.two(.fmovs, d, a);
                } else if (i.op == .fneg) try e.two(if (dbl) .fnegd else .fnegs, d, try e.reg(i.a)) else try e.two(if (dbl) .fabsd else .fabss, d, try e.reg(i.a)),
                .fsqrt => try e.two(if (dbl) .fsqrtd else .fsqrts, d, try e.reg(i.a)),
                .cmpf, .testf, .fcmpf => if (joined(f, v) == null) try e.compare(v),
                .setcc => {
                    const cc = codes(i.from);
                    // The borrow itself.
                    if (cc == .icc and i.cc == .ult) return e.imm(.addx, d, g0, 0);
                    if (cc == .icc and i.cc == .uge) return e.imm(.subx, d, g0, -1);
                    try e.movImm(d, 0);
                    try e.choose(.i32, d, as.constant, 1, condOf(i.cc, cc == .fcc), cc);
                },
                .selcc => {
                    const cc = codes(i.from);
                    var c = condOf(i.cc, cc == .fcc);
                    var x = try e.reg(i.b);
                    const y = try e.reg(i.c);
                    if (d == x) {
                        x = y;
                        c ^= 8;
                    } else try e.copy(ty, d, y);
                    if (x == d) return;
                    try e.choose(ty, d, x, 0, c, cc);
                },
                .copy => try e.copy(register(f, ty), d, try e.reg(i.a)),
                .trunc => try e.copy(f.ptr, d, try e.reg(i.a)),
                .pack => {
                    const lo = try e.reg(i.a);
                    const hi = try e.reg(i.b);
                    if (i.from == .f32) {
                        // The second half is where a single is anyway.
                        try e.two(.fmovs, d + 16, hi);
                        return e.copy(.f32, d, lo);
                    }
                    try e.asideAt(.stw, hi, 0);
                    try e.asideAt(.stw, lo, 4);
                    try e.aside(.ldd, d);
                },
                .unpack => {
                    const a = try e.reg(i.a);
                    const g = if (i.imm == 0) a else a + 16;
                    if (ty == .f32) return e.copy(.f32, d, g);
                    try e.aside(.st, g);
                    try e.aside(.lduw, d);
                },
                .zext, .sext => {
                    const a = try e.reg(i.a);
                    const sign = i.op == .sext;
                    const n: i64 = switch (i.from) {
                        .i8 => 24,
                        .i16 => 16,
                        .i32 => 0,
                        else => return error.Unsupported,
                    };
                    if (n == 24 and !sign) return e.imm(.@"and", d, a, 0xff);
                    if (n == 0) return e.whole32(sign, d, a);
                    try e.imm(.sll, d, a, n);
                    try e.imm(if (sign) .sra else .srl, d, d, n);
                },
                .bitcast => {
                    if (ty.size() < 4 and ty.isSse() != i.from.isSse()) return error.Unsupported;
                    if (ty.size() != i.from.size()) return error.Unsupported;
                    const a = try e.reg(i.a);
                    try e.copy(if (ty.isInt() and i.from.isInt()) f.ptr else ty, d, a);
                },
                .sitofp => {
                    const x = i.from == .i64;
                    if (!x and i.from != .i32) return error.Unsupported;
                    // The number passes through the result's register, or for an f32 of 64 bits d30.
                    const t = if (x and !dbl) v0 else d;
                    try e.copy(if (x) .f64 else .f32, t, try e.reg(i.a));
                    try e.two(if (dbl) (if (x) .fxtod else .fitod) else if (x) .fxtos else .fitos, d, t);
                },
                .fptosi => {
                    const x = i.from == .f64;
                    const l = ty == .i64;
                    if (!l and !w) return error.Unsupported;
                    try e.two(if (x) (if (l) .fdtox else .fdtoi) else if (l) .fstox else .fstoi, v0, try e.reg(i.a));
                    try e.copy(ty, d, v0);
                },
                .fpext, .fptrunc => {
                    if (i.from == ty) return e.copy(ty, d, try e.reg(i.a));
                    try e.two(if (dbl) .fstod else .fdtos, d, try e.reg(i.a));
                },
                // Loads stay in order by themselves.
                .load => try e.memory(try loadOp(if (i.from == .void) ty else i.from, i.from != .void and i.flags.nsw), d, i),
                .store => {
                    var x: u8 = g0;
                    if (Target.isDirect(f, v, 2)) {
                        const k = &f.insts[i.c];
                        if (k.op == .slot) return error.Unsupported;
                        const y = ir.signExtend(k.imm, ty.bits());
                        if (y != 0) {
                            x = t0;
                            try e.movImm(t0, y);
                        }
                    } else x = try e.reg(i.c);
                    try e.memory(try storeOp(ty), x, i);
                    // Only a store and a load behind it may change places.
                    if (i.flags.ordered) try e.barrier();
                },
                .lea => {
                    const a = &f.insts[i.a];
                    if (a.op != .slot or i.b != none) return error.Unsupported;
                    const x = e.slotMem(a.aux, a.imm + i.imm);
                    try e.addImm(d, x.base, x.disp);
                },
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = register(f, ty) }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = register(f, ty) }),
                .call => {
                    const c = f.call(v);
                    const ar = f.args(v);
                    var k: usize = 0;
                    // Inline assembly may want something in %g5, which far places take on the way,
                    // or in %g1, which a cycle of moves does (the number of a system call is there).
                    var last: ?u8 = null;
                    var known: ?i64 = null;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        const at = f.typeOf(ar[k]);
                        if (loc.kind == .gp and loc.n == t0 and f.insts[ar[k]].op == .iconst) {
                            known = f.insts[ar[k]].imm;
                            continue;
                        }
                        if (loc.kind == .gp and (loc.n == t0 or loc.n == t1) and !e.conf.naked) {
                            if (i.a != none or last != null) return error.Unsupported;
                            last = @intCast(loc.n);
                            try e.move(.{ .reg = t2 }, ar[k], at);
                            continue;
                        }
                        try e.move(if (loc.kind == .stack) e.argument(sp, loc.n, at) else .{ .reg = whole(ra.regOf(Target, ar[k + 1])) }, ar[k], at);
                    }
                    if (i.a != none) try e.move(.{ .reg = t2 }, i.a, f.ptr);
                    try e.flush();
                    try e.leaves(ar);
                    if (last) |g| try e.mov(g, t2);
                    if (known) |x| try e.movImm(t0, x);
                    try e.jump(if (i.a != none) .{ .op = .jmpl, .d = as.o7, .a = t2, .imm = 0 } else .{ .op = .call, .aux = i.aux });
                    if (c.pop != 0) {
                        if (!e.conf.small()) return error.Unsupported;
                        try e.held(.{ .op = .unimp, .imm = c.pop });
                    }
                    if (e.place(v)) |p| try e.push(p, .{ .reg = try e.arrives(c.ret[0]) }, register(f, ty));
                    var other = i.next;
                    while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                        if (e.place(other)) |p| try e.push(p, .{ .reg = try e.arrives(c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) }, register(f, f.insts[other].ty));
                    }
                    try e.flush();
                },
                .swap, .fetchadd, .cas => try e.exclusive(v),
                .fence => if (i.imm != 0) try e.barrier(),
                .frame => switch (i.imm) {
                    0 => try e.mov(d, as.i7_),
                    1 => try e.imm(.add, d, fp, e.conf.bias()),
                    2 => try e.imm(.add, d, fp, e.conf.home()),
                    else => return error.Unsupported,
                },
                .ret => {
                    const ar = f.rets(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const own = if (e.late) inside(ar[k + 1]) else ar[k + 1];
                        const loc: ir.Loc = @bitCast(own);
                        const at = f.typeOf(ar[k]);
                        // On the stack, those of a tail call: where this function's own arguments came.
                        try e.move(if (loc.kind == .stack) e.argument(if (e.window) fp else sp, loc.n, at) else .{ .reg = whole(ra.regOf(Target, own)) }, ar[k], at);
                    }
                    try e.flush();
                    try e.leaves(ar);
                    switch (i.imm) {
                        0 => try e.leave(.{ .op = .jmpl, .a = if (e.window) as.i7_ else as.o7, .imm = if (e.conf.structure) 12 else 8 }),
                        1 => try e.leave(.{ .op = .tail, .aux = i.info }),
                        2 => try e.leave(.{ .op = .jmpl, .a = target, .imm = 0 }),
                        else => return error.Unsupported,
                    }
                },
                .trap => try e.out(.{ .op = .ta, .imm = 5 }),
                else => return error.Unsupported,
            }
        }
        /// Everything stored before is seen before anything is read after.
        fn barrier(e: *Self) !void {
            // V8: what reads and writes at once waits for all that was stored.
            if (e.conf.model == .v8) return e.held(.{ .op = .ldstub, .d = g0, .a = sp, .imm = -1 });
            try e.out(.{ .op = .membar, .imm = 0xf });
        }
    };
}

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !void {
    const mark = s.pos;
    defer s.pos = mark;
    const lay = try emit.layout(f, r);
    if (conf.naked) {
        if (lay.size != 0 or lay.need > 8) return error.Unsupported;
        for (f.rpo[0..f.nr]) |b| {
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
                .cas, .swap, .fetchadd => if (f.insts[v].ty.size() < 4) return error.Unsupported,
                .frame, .param, .ret => return error.Unsupported,
                else => {},
            };
        }
    }
    if (conf.structure and !conf.small()) return error.Unsupported;
    const early = windowed(f, conf);
    // What the stack pointer is a multiple of, always.
    const even: u32 = if (conf.small()) 8 else 16;
    const kept: u32 = 0x3fff_0000;
    const late = !early and !conf.naked and (r.used_gp & kept != 0 or lay.size != 0 or lay.need > even);
    // Behind the callee's part come arguments for it, then slots, which may want more alignment.
    const slots = std.mem.alignForward(i64, conf.area(), @max(even, lay.need));
    const size: i64 = if (early or late) std.mem.alignForward(i64, slots + lay.size, even) else 0;
    if (size >= 1 << 30) return error.Unsupported;
    if (!conf.varargs) for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) if (f.insts[v].op == .frame and f.insts[v].imm == 2) return error.Unsupported;
    };
    var e: E(@TypeOf(sink)) = .{
        .f = f,
        .r = r,
        .conf = conf,
        .sink = sink,
        .moves = try s.take(emit.Move, lay.max_moves),
        .size = size,
        .slots = slots,
        .window = early or late,
        .late = late,
        .realign = if (lay.need > even) lay.need else 0,
    };
    const fwd = try emit.forward(f, s, &e);
    f.slots_at = .{ .reg = sp, .off = conf.bias() + slots };
    f.frame_at = if (e.window) .{ .reg = fp, .off = conf.bias() } else .{};
    try e.enter();
    for (f.rpo[0..f.nr], 0..) |b, k| {
        if (fwd[b] != b) continue;
        try sink.label(b);
        if (b == 0) {
            var v = f.blocks[0].first;
            while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                const ty = register(f, f.insts[v].ty);
                const own = if (late) inside(f.insts[v].aux) else f.insts[v].aux;
                const loc: ir.Loc = @bitCast(own);
                try e.push(p, if (loc.kind == .stack) e.argument(if (e.window) fp else sp, loc.n, ty) else .{ .reg = try e.arrives(own) }, ty);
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
            if (s0 != next) try e.jump(.{ .op = .ba, .aux = s0 });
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
            if (s1 != next) try e.jump(.{ .op = .ba, .aux = s1 });
        }
    }
}

/// How to undo the frame, from an instruction on. At first the CFA is the stack pointer plus
/// `as.bias`, the way back is in %o7, and every register is what the caller left in it.
pub const Unwind = struct {
    /// The index of the instruction; `Code.at` has its place.
    at: u32,
    op: Op,

    pub const Op = union(enum) {
        /// From here on the CFA is %fp (30) plus `as.bias`, the way back is in %i7 (31), the
        /// caller's stack pointer in %fp, and its %l and %i registers are at the CFA, 8 bytes
        /// each, once the windows are in memory. It stays so to the end.
        window,
    };
    /// The number of a register in debug information.
    pub fn dwarf(reg: u8) u8 {
        if (reg < vec) return reg;
        // Singles count from 32 on; so do doubles, by their first half.
        return if (reg < vec + 16) 32 + ((reg - vec) * 2) else 32 + ((reg - vec - 16) * 2);
    }
};

/// A sink that makes machine code: something useful goes behind the jumps, and a jump that does
/// not reach becomes the opposite one over a long one. Symbols are left to the caller: `sym`
/// takes `sym_size` bytes, a call one instruction, and `refs` says where they are.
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
    /// Up to 32 bits of address in two instructions.
    sym_size: u16 = 8,
    /// By symbol instead, for as many as there are; multiples of 4.
    each_sym: []const u16 = &.{},
    /// The distance behind the symbol is added afterwards, not a part of its address: `behind`
    /// has the instructions. By symbol; false for the others.
    apart: []const bool = &.{},

    pub const Ref = struct { at: u32, size: u16, m: M };

    pub const behind_max = as.li_max + 1;
    /// d <- d + x, with %g5.
    pub fn behind(d: u8, x: i64, buf: *[behind_max]M) []M {
        if (x == 0) return buf[0..0];
        if (as.fits(x, 13)) {
            buf[0] = .{ .op = .add, .d = d, .a = d, .imm = x };
            return buf[0..1];
        }
        const n = as.li(t1, x, buf[0..as.li_max]).len;
        buf[n] = .{ .op = .add, .d = d, .a = d, .b = t1 };
        return buf[0 .. n + 1];
    }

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
    /// The instruction that the jump `k` goes to.
    fn goal(p: *const Code, k: usize) Error!u32 {
        const m = &p.m[k];
        const to = if (m.aux != none) p.labels[m.aux] else std.math.cast(u32, @as(i64, @intCast(k)) + m.to) orelse return error.Unsupported;
        if (to > p.n) return error.Unsupported; // a block that was never printed
        return to;
    }
    /// How far the jump `k` goes, in bytes.
    fn far(p: *const Code, k: usize) Error!i64 {
        return @as(i64, p.at[try p.goal(k)]) - p.at[k];
    }
    fn reaches(op: as.Op, by: i64) bool {
        return switch (op) {
            .bpr => as.fits(by, 18),
            .ba, .ba_a, .bicc, .bicc_a, .fbfcc, .fbfcc_a => as.fits(by, 24),
            else => as.fits(by, 21),
        };
    }
    /// Instructions that can wait until after the jump behind them. Needs `m`, `labels` and, as
    /// room, `size`; for those who write the text themselves.
    pub fn fill(p: *Code) Error!void {
        const list = p.m[0..p.n];
        // Where a jump lands nothing may be missing.
        const landing = p.size[0..p.n];
        @memset(landing, 0);
        for (p.labels) |l| if (l != none and l < p.n) {
            landing[l] = 1;
        };
        for (list, 0..) |*m, k| if (as.isJump(m.op) and m.aux == none) {
            const to = try p.goal(k);
            if (to < p.n) landing[to] = 1;
        };
        for (list, 0..) |*m, k| {
            if (!as.waits(m.op) or m.keep or k + 1 >= list.len or list[k + 1].op != .nop or landing[k + 1] != 0) continue;
            const us = Touch.of(m.*) orelse Touch{};
            var reads = us.reads;
            var writes = us.writes;
            var loads = false;
            var stores = false;
            var j = k;
            const found = while (j > 0 and k - j < 6 and landing[j] == 0) {
                j -= 1;
                if (list[j].op == .gone) continue;
                // What stands behind another jump stays there.
                if (j > 0 and as.waits(list[j - 1].op)) break false;
                const t = Touch.of(list[j]) orelse break false;
                const free = t.moves and t.writes & (reads | writes) == 0 and t.reads & writes == 0 and
                    !(t.store and (loads or stores)) and !(t.load and stores);
                if (free) break true;
                reads |= t.reads;
                writes |= t.writes;
                loads = loads or t.load;
                stores = stores or t.store;
            } else false;
            if (found) {
                list[k + 1] = list[j];
                list[j] = .{ .op = .gone, .loc = list[j].loc };
            } else if (m.op == .ba) {
                m.op = .ba_a;
                list[k + 1].op = .gone;
            }
        }
    }
    pub fn finish(p: *Code) Error!void {
        const list = p.m[0..p.n];
        if (p.at.len <= list.len or p.size.len < list.len) return error.NoSpace;
        try p.fill();
        for (list, p.size[0..p.n]) |*m, *size| {
            size.* = if (m.op == .gone) 0 else 4;
            if (m.op != .sym) continue;
            size.* = if (m.aux < p.each_sym.len) p.each_sym[m.aux] else p.sym_size;
            if (m.aux < p.apart.len and p.apart[m.aux]) {
                var buf: [behind_max]M = undefined;
                size.* += @intCast(4 * behind(m.d, m.imm, &buf).len);
            }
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
                if (!as.isJump(m.op) or reaches(m.op, try p.far(k))) continue;
                if (m.op == .ba or m.op == .ba_a or m.keep or k + 1 >= list.len) return error.Unsupported;
                // The long jump stands behind what the short one waits for.
                if (p.size[k + 1] == 8) continue;
                p.size[k + 1] = 8;
                again = true;
            }
        }
        if (p.at[p.n] > p.bytes.len) return error.NoSpace;
        p.len = 0;
        var long: ?u32 = null;
        for (list, 0..) |*m, k| {
            if (m.op == .gone) continue;
            if (as.info(m.op).f == .pseudo) {
                if (p.nr == p.refs.len) return error.NoSpace;
                const size = p.size[k];
                p.refs[p.nr] = .{ .at = p.at[k], .size = size, .m = m.* };
                p.nr += 1;
                // Nothing may run into a symbol that nobody filled in.
                @memset(p.bytes[p.len..][0..size], 0);
                p.len += size;
                continue;
            }
            var x = m.*;
            const over = as.isJump(m.op) and k + 1 < list.len and p.size[k + 1] == 8 and list[k + 1].op != .sym;
            if (over) {
                x = as.invert(x);
                x.to = 12;
                long = try p.goal(k);
            } else if (as.isJump(m.op)) x.to = @intCast(try p.far(k));
            try p.word(try as.encode(x));
            if (!over) if (long) |to| {
                const by = @as(i64, p.at[to]) - p.len;
                if (!reaches(.ba, by)) return error.Unsupported;
                try p.word(try as.encode(.{ .op = .ba_a, .to = @intCast(by) }));
                long = null;
            };
        }
    }
    fn word(p: *Code, x: u32) Error!void {
        if (p.bytes.len - p.len < 4) return error.NoSpace;
        std.mem.writeInt(u32, p.bytes[p.len..][0..4], x, .big);
        p.len += 4;
    }
};

/// What an instruction has to do with others: a bit for each register, 0 for the condition codes
/// of whole numbers (%g0 is always the same) and 63 for those of floats.
const Touch = struct {
    reads: u64 = 0,
    writes: u64 = 0,
    load: bool = false,
    store: bool = false,
    /// It may stand behind a jump.
    moves: bool = false,

    const whole_code: u64 = 1;
    const float_code: u64 = 1 << 63;

    fn bit(g: u8) u64 {
        if (g == g0 or g >= as.regs) return 0;
        return @as(u64, 1) << @intCast(if (g >= vec + 16) g - 16 else g);
    }
    /// null: nothing goes past it.
    fn of(m: M) ?Touch {
        if (m.keep) return null;
        var t: Touch = .{ .reads = bit(m.a), .writes = bit(m.d), .moves = true };
        if (m.b != as.constant) t.reads |= bit(m.b);
        const asks = if (m.cc == .fcc) float_code else whole_code;
        switch (as.info(m.op).f) {
            .three => switch (m.op) {
                .save, .restore, .udiv, .sdiv, .wry => return null,
                .addx, .subx => t.reads |= whole_code,
                .jmpl => t.moves = false,
                .addcc, .subcc, .andcc, .orcc => {
                    t.writes |= whole_code;
                    t.moves = false;
                },
                else => {},
            },
            .unary, .shift, .fun, .fbin => {},
            .sethi => t.reads = 0,
            .fma => t.reads |= bit(m.c),
            .mem, .alt => switch (m.op) {
                .cas, .casx, .casa_leon, .ldstub, .swapw => return null,
                .stb, .sth, .stw, .stx, .st, .std, .stha_le, .stwa_le, .stxa_le => {
                    t.reads |= bit(m.d);
                    t.writes = 0;
                    t.store = true;
                },
                else => t.load = true,
            },
            .fcmp => t = .{ .reads = t.reads, .writes = float_code },
            // Without the condition the old value stays.
            .movcc, .fmovcc => t.reads |= bit(m.d) | asks,
            .bpcc => t = .{ .reads = whole_code },
            .fbcc => t = .{ .reads = float_code },
            .bicc => t = .{ .reads = if (m.op == .bicc or m.op == .bicc_a) whole_code else float_code },
            .bpr => t = .{ .reads = bit(m.a) },
            .ba => t = .{},
            .pseudo => switch (m.op) {
                .call, .tail => t = .{ .writes = bit(as.o7) },
                .sym => t = .{ .writes = bit(m.d) | bit(t1) },
                else => return null,
            },
            else => return null,
        }
        // The stack pointer only ever moves where it stands.
        if (t.writes & bit(sp) != 0) return null;
        return t;
    }
};

test "branches reach" {
    // A loop of `n` instructions around a branch out of it, short and long.
    const S = struct {
        var m: [300000]M = undefined;
        var at: [300001]u32 = undefined;
        var size: [300000]u16 = undefined;
        var bytes: [1200000]u8 = undefined;
    };
    var refs: [4]Code.Ref = undefined;
    for ([_]u32{ 1, 1000, 32763, 32764, 32765, 32766, 262139, 262140, 262141, 262142, 262143, 299000 }) |n| for ([_]as.Op{ .bpcc, .bpr }) |op| {
        var labels = @as([3]u32, @splat(none));
        var p: Code = .{ .m = &S.m, .at = &S.at, .size = &S.size, .labels = &labels, .bytes = &S.bytes, .refs = &refs };
        try p.label(0);
        try p.inst(.{ .op = .add, .d = 9, .a = 9, .imm = 1 });
        try p.inst(.{ .op = op, .a = 8, .c = if (op == .bpr) as.cond.rz else as.cond.e, .aux = 2 });
        try p.inst(.{ .op = .nop });
        for (0..n) |_| try p.inst(.{ .op = .add, .d = 8, .a = 8, .b = 9 });
        try p.label(1);
        // Nothing can wait: the sum is what the jump asks for.
        try p.inst(.{ .op = .ba, .aux = 0 });
        try p.inst(.{ .op = .nop });
        try p.label(2);
        try p.inst(.{ .op = .jmpl, .a = as.o7, .imm = 8 });
        try p.inst(.{ .op = .nop });
        try p.finish();
        // The first sum went behind the branch, the last one (nothing lands at the jump: one
        // label does) stayed.
        const end = p.at[labels[2]];
        const word = struct {
            fn at(q: *const Code, k: usize) as.M {
                return as.decode(std.mem.readInt(u32, q.bytes[k..][0..4], .big)).?;
            }
        }.at;
        const first = word(&p, 0);
        try std.testing.expectEqual(op, first.op);
        try std.testing.expectEqual(as.Op.add, word(&p, 4).op);
        const reach: u32 = if (op == .bpr) 1 << 17 else 1 << 20;
        if (first.to != 12 or n == 1) {
            try std.testing.expect(end < reach);
            try std.testing.expectEqual(@as(i32, @intCast(end)), first.to);
        } else {
            try std.testing.expect(end >= reach);
            const long = word(&p, 8);
            try std.testing.expectEqual(as.Op.ba_a, long.op);
            try std.testing.expectEqual(@as(i32, @intCast(end)) - 8, long.to);
        }
        const back = word(&p, end - 4);
        try std.testing.expectEqual(as.Op.ba_a, back.op);
        try std.testing.expectEqual(-(@as(i32, @intCast(end)) - 4), back.to);
        try std.testing.expectEqual(end + 8, p.len);
    };
}
