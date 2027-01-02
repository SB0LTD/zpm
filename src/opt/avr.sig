//! AVR: from the IR to machine code. `Func.ptr` is `.i16`; the front end has no floats left.
//!
//! The processor has 32 registers of 8 bits, and little of what select.sig and regalloc.sig count
//! on, so nothing of those two is used here:
//!
//! 1. Lowering (`L`) takes the IR apart into bytes. A value is a list of what its bytes are: a
//!    register, a constant, a byte of an address. Widening, cutting off, swapping bytes and shifts
//!    by whole bytes only make another list. What remains becomes instructions of one byte (`I`),
//!    whose registers are virtual: from 32 on, two for each `Unit`, which gets one register, or two
//!    that stand together from an even one on. Constants, addresses and comparisons are made where
//!    they are used.
//! 2. The allocator (`Ra`) knows for every byte where it is alive, gives registers to the units
//!    that are used most for their length first, and puts the rest in memory, with new short units
//!    around each use, until everything fits.
//! 3. Output (`E`): the frame, addresses, constants in the lower registers, jumps.
//!
//! r0 is a temporary and r1 zero, as avr-gcc has it. Y is the frame, in functions that have one.
//! Between a comparison and what uses its flags stand only instructions that keep the flags; what
//! the allocator adds keeps them too.

const std = @import("std");
const ir = @import("ir.sig");
pub const as = @import("avr_asm.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const none = ir.none;

/// A register: up to 31 the processor's own; none: no register.
const R = u32;
const virtual = 32;
const zero_reg = 1;

/// Registers a called function may change (and r0).
pub const call_clobber: u32 = 0xcffc_0001;
/// Those it gives back as they were.
pub const call_saved: u32 = 0x3003_fffc;

/// The caller's symbols of functions with conventions of their own, or C's; `none`: there is none.
pub const Lib = struct {
    /// r24 * r22: r24
    mulqi: u32 = none,
    /// C's, as the following
    mulhi: u32 = none,
    mulsi: u32 = none,
    muldi: u32 = none,
    /// The upper 64 bits of a product
    umulh: u32 = none,
    smulh: u32 = none,
    /// r24 by r22: r24, the rest in r25
    udivmodqi: u32 = none,
    divmodqi: u32 = none,
    /// r25:r24 by r23:r22: r23:r22, the rest in r25:r24
    udivmodhi: u32 = none,
    divmodhi: u32 = none,
    /// r25...r22 by r21...r18: r21...r18, the rest in r25...r22
    udivmodsi: u32 = none,
    divmodsi: u32 = none,
    /// C's
    udivdi: u32 = none,
    umoddi: u32 = none,
    divdi: u32 = none,
    moddi: u32 = none,
    memcpy: u32 = none,
    memmove: u32 = none,
    memset: u32 = none,
};

pub const Config = struct {
    /// mul (r1:r0)
    mul: bool = true,
    movw: bool = true,
    /// jmp and call
    far: bool = true,
    /// Return addresses of three bytes, eicall.
    long_pc: bool = false,
    /// What `in` and `out` call 0 is here in memory.
    io: u8 = 0x20,
    /// The lower half of a peripheral's 16 bits is written first (XMEGA), not last.
    low_first: bool = false,
    /// RAMPZ says which 64 KB elpm reads: an interrupt gives it back.
    rampz: bool = false,
    kind: enum {
        normal,
        /// Called by an interrupt: gives every register back.
        signal,
        /// The same, and other interrupts may come in between.
        interrupt,
        /// Nothing but the body.
        naked,
    } = .normal,
    /// A frame where nothing needs one, too.
    frame: bool = false,
    lib: Lib = .{},
};

/// Everything after the machine-independent passes. `sink`: see `Code`.
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    if (f.ptr != .i16 or f.big or f.strict) return error.Unsupported;
    const mark = s.pos;
    defer s.pos = mark;
    var l = try L.init(f, s, conf);
    try l.run();
    var ra: Ra = .{ .l = &l };
    try ra.run();
    var e: E(@TypeOf(sink)) = .{ .l = &l, .ra = &ra, .sink = sink };
    try e.run();
}

const X = enum(u8) {
    nop,
    mov,
    ldi,
    add,
    adc,
    sub,
    sbc,
    @"and",
    @"or",
    eor,
    cp,
    cpc,
    mul,
    /// r1 is zero again. Keeps the carry.
    clr1,
    com,
    neg,
    swap,
    inc,
    dec,
    asr,
    lsr,
    ror,
    subi,
    sbci,
    andi,
    ori,
    cpi,
    /// d: all bits as the carry.
    fill,
    /// The pair d += k. The flags mean nothing.
    addw,
    /// r: a pair. The flags mean nothing.
    ld,
    st,
    /// The address `sym` + k, or k.
    lds,
    sts,
    in,
    out,
    /// In the frame, at `at` + k.
    fld,
    fst,
    /// The pair d: that address. The flags mean nothing.
    lea,
    call,
    icall,
    cli,
    // the last of a block
    brcc,
    /// To the first successor if the bit k of d is `part`.
    brbit,
    jmp,
    ret,
    trap,
    dead,
};
const Cc = enum(u8) {
    eq,
    ne,
    lo,
    sh,
    lt,
    ge,
    mi,
    pl,

    fn invert(c: Cc) Cc {
        return switch (c) {
            .eq => .ne,
            .ne => .eq,
            .lo => .sh,
            .sh => .lo,
            .lt => .ge,
            .ge => .lt,
            .mi => .pl,
            .pl => .mi,
        };
    }
    fn bit(c: Cc) u8 {
        return switch (c) {
            .eq, .ne => as.flag.z,
            .lo, .sh => as.flag.c,
            .lt, .ge => as.flag.s,
            .mi, .pl => as.flag.n,
        };
    }
    fn isSet(c: Cc) bool {
        return switch (c) {
            .eq, .lo, .lt, .mi => true,
            else => false,
        };
    }
};
const Where = enum(u8) {
    spill,
    /// `sym`: the slot
    slot,
    /// Arguments of calls.
    out,
    /// This function's own arguments.
    in,
    /// The return address: k 0 the lower byte, 1 the upper one.
    ret,
    /// Y itself.
    frame,
};
const I = struct {
    op: X,
    cc: Cc = .eq,
    part: u8 = 0,
    at: Where = .spill,
    d: R = none,
    r: R = none,
    k: i32 = 0,
    sym: u32 = none,
    loc: u32 = 0,
};

const Shape = struct {
    d: enum { none, use, def, both } = .none,
    r: bool = false,
    /// Pairs.
    dw: bool = false,
    rw: bool = false,
};
fn shape(op: X) Shape {
    return switch (op) {
        .mov => .{ .d = .def, .r = true },
        .ldi, .in, .lds, .fld, .fill => .{ .d = .def },
        .add, .adc, .sub, .sbc, .@"and", .@"or", .eor => .{ .d = .both, .r = true },
        .cp, .cpc, .mul => .{ .d = .use, .r = true },
        .cpi, .sts, .out, .fst, .brbit => .{ .d = .use },
        .com, .neg, .swap, .inc, .dec, .asr, .lsr, .ror, .subi, .sbci, .andi, .ori => .{ .d = .both },
        .addw => .{ .d = .both, .dw = true },
        .lea => .{ .d = .def, .dw = true },
        .ld => .{ .d = .def, .r = true, .rw = true },
        .st => .{ .d = .use, .r = true, .rw = true },
        .nop, .clr1, .call, .icall, .cli, .brcc, .jmp, .ret, .trap, .dead => .{},
    };
}
/// Makes its result and nothing else.
fn isPure(op: X) bool {
    return switch (op) {
        .mov, .ldi, .lea, .fld => true,
        else => false,
    };
}
const Use = struct { r: R, use: bool, def: bool };
fn refs(i: *const I, buf: *[4]Use) []const Use {
    const sh = shape(i.op);
    var n: usize = 0;
    if (sh.d != .none) for (0..@as(u32, if (sh.dw) 2 else 1)) |k| {
        buf[n] = .{ .r = i.d + @as(u32, @intCast(k)), .use = sh.d != .def, .def = sh.d != .use };
        n += 1;
    };
    if (sh.r) for (0..@as(u32, if (sh.rw) 2 else 1)) |k| {
        buf[n] = .{ .r = i.r + @as(u32, @intCast(k)), .use = true, .def = false };
        n += 1;
    };
    return buf[0..n];
}

/// Registers of the processor that a call or a return reads, writes and spoils.
const Set = struct { use: u32 = 0, def: u32 = 0, clobber: u32 = 0 };
const Unit = struct {
    wide: bool,
    /// Lives only around one instruction and has to get a register.
    temp: bool = false,
    /// That one of X, Y, Z.
    ptr: bool = false,
    /// The block whose phi it is.
    phi: u32 = none,
};
const Blk = struct {
    first: u32 = 0,
    end: u32 = 0,
    succ: [2]u32 = .{ none, none },
    depth: u16 = 0,
};

/// What a byte of a value is.
const By = packed struct(u32) {
    v: u27,
    part: u3 = 0,
    kind: enum(u2) { reg, con, sym },

    fn reg(r: R) By {
        return .{ .v = @intCast(r), .kind = .reg };
    }
    fn con(x: u8) By {
        return .{ .v = x, .kind = .con };
    }
    fn is(b: By, x: u8) bool {
        return b.kind == .con and b.v == x;
    }
};
const Bys = struct {
    b: [8]By = @splat(By{ .v = 0, .kind = .con }),
    n: u32,

    fn constant(x: u64, n: u32) Bys {
        var r: Bys = .{ .n = n };
        for (r.b[0..n], 0..) |*o, k| o.* = .con(@truncate(x >> @intCast(8 * k)));
        return r;
    }
    fn known(a: *const Bys) ?u64 {
        var x: u64 = 0;
        for (a.b[0..a.n], 0..) |o, k| {
            if (o.kind != .con) return null;
            x |= @as(u64, o.v) << @intCast(8 * k);
        }
        return x;
    }
    fn of(regs: []const R) Bys {
        var r: Bys = .{ .n = @intCast(regs.len) };
        for (regs, r.b[0..regs.len]) |g, *o| o.* = .reg(g);
        return r;
    }
};
const Cond = union(enum) {
    cc: Cc,
    bit: struct { r: R, n: u8, set: bool },
};
const Regs = struct {
    r: [8]R = @splat(none),
    n: u32,

    fn slice(a: *const Regs) []const R {
        return a.r[0..a.n];
    }
};

fn full(n: u32) u64 {
    return if (n >= 8) ~@as(u64, 0) else (@as(u64, 1) << @intCast(8 * n)) - 1;
}

// Lowering.

const L = struct {
    f: *Func,
    s: *Scratch,
    conf: Config,
    list: []I,
    /// As long as `list`; the allocator writes there.
    other: []I,
    n: u32 = 0,
    blk: []Blk,
    nb: u32,
    order: []u32,
    no: u32 = 0,
    cur: u32 = 0,
    depth: u16 = 0,
    units: []Unit,
    nu: u32 = 0,
    sets: []Set,
    ns: u32 = 0,
    /// Of each value the first of its bytes in `pool`.
    first: []u32,
    pool: []By,
    np: u32 = 0,
    /// Comparisons that are made again at every use, and `and`s that only test a bit.
    lazy: []bool,
    loc: u32 = 0,
    out_size: u32 = 0,
    spill_size: u32 = 0,
    frame: bool = false,

    fn init(f: *Func, s: *Scratch, conf: Config) Error!L {
        var bytes: usize = 0;
        var calls: usize = 0;
        for (f.insts[0..f.n]) |*i| {
            bytes += if (i.op == .icmp) 1 else i.ty.size();
            if (i.op == .call or i.op == .ret) calls += 1;
        }
        // What the library does is a call as well.
        const sets = calls + f.n;
        const first = try s.fill(u32, f.n, none);
        const lazy = try s.fill(bool, f.n, false);
        const pool = try s.take(By, bytes);
        const spoils = try s.take(Set, sets);
        const nblk = @as(usize, f.nb) + f.n * 2 + 8;
        const blk = try s.take(Blk, nblk);
        const order = try s.take(u32, nblk);
        // What is left: the instructions twice, and what the allocator notes about each.
        const left = s.mem.len - @min(s.mem.len, s.pos);
        const room = left / 150;
        if (room < 64) return error.NoSpace;
        for (blk[0..f.nb]) |*b| b.* = .{};
        return .{
            .f = f,
            .s = s,
            .conf = conf,
            .list = try s.take(I, room),
            .other = try s.take(I, room),
            .units = try s.take(Unit, room),
            .blk = blk,
            .nb = f.nb,
            .order = order,
            .sets = spoils,
            .first = first,
            .pool = pool,
            .lazy = lazy,
        };
    }

    fn emit(l: *L, i: I) Error!void {
        if (l.n == l.list.len) return error.NoSpace;
        l.list[l.n] = i;
        l.list[l.n].loc = l.loc;
        l.n += 1;
    }
    fn two(l: *L, op: X, d: R, r: R) Error!void {
        try l.emit(.{ .op = op, .d = d, .r = r });
    }
    fn imm(l: *L, op: X, d: R, k: i32) Error!void {
        try l.emit(.{ .op = op, .d = d, .k = k });
    }
    fn set(l: *L, x: Set) Error!i32 {
        if (l.ns == l.sets.len) return error.NoSpace;
        l.sets[l.ns] = x;
        l.ns += 1;
        return @intCast(l.ns - 1);
    }

    fn newBlock(l: *L) Error!u32 {
        if (l.nb == l.blk.len) return error.NoSpace;
        l.blk[l.nb] = .{};
        l.nb += 1;
        return l.nb - 1;
    }
    fn begin(l: *L, b: u32) void {
        l.cur = b;
        l.blk[b].first = l.n;
        l.blk[b].depth = l.depth;
        l.order[l.no] = b;
        l.no += 1;
    }
    fn end(l: *L, s0: u32, s1: u32) void {
        l.blk[l.cur].end = l.n;
        l.blk[l.cur].succ = .{ s0, s1 };
    }
    fn jump(l: *L, b: u32) Error!void {
        try l.emit(.{ .op = .jmp });
        l.end(b, none);
    }
    fn split(l: *L, c: Cond, yes: u32, nope: u32) Error!void {
        switch (c) {
            .cc => |cc| try l.emit(.{ .op = .brcc, .cc = cc }),
            .bit => |b| try l.emit(.{ .op = .brbit, .d = b.r, .k = b.n, .part = @intFromBool(b.set) }),
        }
        l.end(yes, nope);
    }

    fn unit(l: *L, u: Unit) Error!R {
        if (l.nu == l.units.len) return error.NoSpace;
        l.units[l.nu] = u;
        l.nu += 1;
        return virtual + 2 * (l.nu - 1);
    }
    /// Registers for `n` bytes, in pairs as far as that goes.
    fn fresh(l: *L, n: u32) Error!Regs {
        var r: Regs = .{ .n = n };
        var k: u32 = 0;
        while (k < n) : (k += 2) {
            const wide = k + 1 < n;
            const u = try l.unit(.{ .wide = wide });
            r.r[k] = u;
            if (wide) r.r[k + 1] = u + 1;
        }
        return r;
    }
    fn byte(l: *L) Error!R {
        return l.unit(.{ .wide = false });
    }

    /// What the bytes of `v` are. May lose the flags.
    fn get(l: *L, v: V) Error!Bys {
        const i = &l.f.insts[v];
        const n = l.f.typeOf(v).size();
        if (n == 0 or n > 8) return error.Unsupported;
        var r: Bys = .{ .n = n };
        switch (i.op) {
            .iconst => return .constant(@bitCast(i.imm), n),
            .sym => {
                for (r.b[0..n], 0..) |*o, k| o.* = .{ .v = @intCast(v), .part = @intCast(k), .kind = .sym };
                return r;
            },
            .slot => {
                const d = try l.fresh(2);
                try l.emit(.{ .op = .lea, .d = d.r[0], .at = .slot, .sym = i.aux, .k = short(i.imm) });
                return .of(d.slice());
            },
            else => {},
        }
        const at = l.first[v];
        if (at == none) return error.Unsupported;
        @memcpy(r.b[0..n], l.pool[at..][0..n]);
        return r;
    }
    fn put(l: *L, v: V, x: Bys) Error!void {
        const n = l.f.typeOf(v).size();
        if (x.n != n) return error.Unsupported;
        if (l.pool.len - l.np < n) return error.NoSpace;
        l.first[v] = l.np;
        @memcpy(l.pool[l.np..][0..n], x.b[0..n]);
        l.np += n;
    }
    fn putRegs(l: *L, v: V, x: Regs) Error!void {
        try l.put(v, .of(x.slice()));
    }
    fn rhs(l: *L, i: *const ir.Inst, n: u32) Error!Bys {
        return if (i.b == none) .constant(@bitCast(i.imm), n) else l.get(i.b);
    }

    /// d <- the byte. Keeps the flags.
    fn load(l: *L, d: R, b: By) Error!void {
        switch (b.kind) {
            .reg => if (b.v != d) try l.two(.mov, d, b.v),
            .con => if (b.v == 0) try l.two(.mov, d, zero_reg) else try l.imm(.ldi, d, b.v),
            .sym => {
                const i = &l.f.insts[b.v];
                try l.emit(.{ .op = .ldi, .d = d, .sym = i.aux, .k = short(i.imm), .part = b.part });
            },
        }
    }
    /// A register that has the byte, only to be read. Keeps the flags.
    fn reg(l: *L, b: By) Error!R {
        if (b.kind == .reg) return b.v;
        if (b.is(0)) return zero_reg;
        const d = try l.byte();
        try l.load(d, b);
        return d;
    }
    /// The bytes in registers of their own, to be changed.
    fn copy(l: *L, x: []const By) Error!Regs {
        const d = try l.fresh(@intCast(x.len));
        for (d.slice(), x) |g, b| try l.load(g, b);
        return d;
    }
    /// The two bytes of an address in one unit.
    fn pair(l: *L, x: *const Bys) Error!R {
        if (x.n != 2) return error.Unsupported;
        const a = x.b[0];
        const b = x.b[1];
        if (a.kind == .reg and b.kind == .reg and a.v >= virtual and a.v & 1 == 0 and b.v == a.v + 1) return a.v;
        return (try l.copy(x.b[0..2])).r[0];
    }

    fn run(l: *L) Error!void {
        const f = l.f;
        for (f.rpo[0..f.nr]) |b| {
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
                // Those of a loop come before what they are made of.
                .phi => {
                    const d = try l.fresh(f.insts[v].ty.size());
                    for (d.slice()) |g| l.units[(g - virtual) / 2].phi = b;
                    try l.putRegs(v, d);
                },
                .icmp => l.lazy[v] = true,
                .@"and" => l.lazy[v] = l.tested(v) != null,
                else => {},
            };
        }
        for (f.rpo[0..f.nr]) |b| {
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                var k: u32 = 0;
                while (f.operand(v, k)) |o| : (k += 1) {
                    if (o.* == none or !l.lazy[o.*]) continue;
                    const d = &f.insts[o.*];
                    if (d.op == .icmp) {
                        if (k != 0 or (i.op != .cbr and i.op != .select) or d.block != b) l.lazy[o.*] = false;
                    } else if (k != 0 or i.op != .icmp or !(i.cc == .eq or i.cc == .ne) or !l.isZero(i)) l.lazy[o.*] = false;
                }
            }
        }
        // An `and` that a comparison needs which is made where it stands is read there: it stays lazy.
        for (f.rpo[0..f.nr]) |b| {
            l.depth = f.blocks[b].depth;
            l.begin(b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                if (f.insts[v].loc != 0) l.loc = f.insts[v].loc;
                try l.inst(b, v);
            }
        }
    }
    fn isZero(l: *const L, i: *const ir.Inst) bool {
        return if (i.b == none) i.imm == 0 else if (l.f.constOf(i.b)) |x| x == 0 else false;
    }
    /// The only bit that an `and` leaves.
    fn tested(l: *const L, v: V) ?u32 {
        const i = &l.f.insts[v];
        const m = if (i.b == none) i.imm else l.f.constOf(i.b) orelse return null;
        const x: u64 = @as(u64, @bitCast(m)) & full(i.ty.size());
        return if (@popCount(x) == 1) @ctz(x) else null;
    }

    // Arithmetic on lists of bytes.

    fn add(l: *L, a0: Bys, b0: Bys, minus: bool) Error!Bys {
        const n = a0.n;
        var a = a0;
        var b = b0;
        if (!minus and a.known() != null) std.mem.swap(Bys, &a, &b);
        if (b.known()) |x| {
            const k = (if (minus) x else 0 -% x) & full(n);
            if (a.known()) |y| return .constant(y -% k, n);
            if (k == 0) return a;
            // Below the first byte that is not zero nothing changes.
            const from: u32 = @ctz(k) / 8;
            const d = try l.copy(a.b[from..n]);
            const m = k >> @intCast(8 * from);
            var r = a;
            for (d.slice(), r.b[from..n]) |g, *o| o.* = .reg(g);
            if (d.n == 1) {
                if (m == 1) {
                    try l.imm(.dec, d.r[0], 0);
                } else if (m == 0xff) {
                    try l.imm(.inc, d.r[0], 0);
                } else try l.imm(.subi, d.r[0], @intCast(m));
            } else if (d.n == 2) {
                try l.imm(.addw, d.r[0], short(-@as(i64, @intCast(m))));
            } else for (d.slice(), 0..) |g, j| {
                const x8: i32 = @intCast((m >> @intCast(8 * j)) & 0xff);
                try l.imm(if (j == 0) .subi else .sbci, g, x8);
            }
            return r;
        }
        const d = try l.copy(a.b[0..n]);
        var rs: [8]R = undefined;
        for (rs[0..n], b.b[0..n]) |*g, o| g.* = try l.reg(o);
        for (d.slice(), rs[0..n], 0..) |g, r, k| {
            const op: X = if (minus) (if (k == 0) .sub else .sbc) else if (k == 0) .add else .adc;
            try l.two(op, g, r);
        }
        return .of(d.slice());
    }
    fn bits(l: *L, op: ir.Op, a: Bys, b: Bys) Error!Bys {
        const n = a.n;
        var r: Bys = .{ .n = n };
        var todo: [8]bool = @splat(false);
        for (r.b[0..n], a.b[0..n], b.b[0..n], todo[0..n]) |*o, p, q, *t| {
            if (p.kind == .con and q.kind == .con) {
                const x: u8 = @intCast(p.v);
                const y: u8 = @intCast(q.v);
                o.* = .con(switch (op) {
                    .@"and" => x & y,
                    .@"or" => x | y,
                    else => x ^ y,
                });
                continue;
            }
            const c = if (p.kind == .con) p else q;
            const other = if (p.kind == .con) q else p;
            if (c.kind == .con) switch (op) {
                .@"and" => if (c.v == 0 or c.v == 0xff) {
                    o.* = if (c.v == 0) c else other;
                    continue;
                },
                .@"or" => if (c.v == 0 or c.v == 0xff) {
                    o.* = if (c.v == 0) other else c;
                    continue;
                },
                else => if (c.v == 0) {
                    o.* = other;
                    continue;
                },
            };
            if (p.kind == .reg and q.kind == .reg and p.v == q.v) {
                o.* = if (op == .xor) .con(0) else p;
                continue;
            }
            t.* = true;
        }
        var k: u32 = 0;
        while (k < n) : (k += 2) {
            const wide = k + 1 < n and todo[k] and todo[k + 1];
            const u = if (wide) try l.unit(.{ .wide = true }) else none;
            for (k..@min(n, k + 2)) |j| if (todo[j]) {
                const d = if (wide) u + @as(u32, @intCast(j - k)) else try l.byte();
                const first_con = a.b[j].kind == .con;
                const p = if (first_con) b.b[j] else a.b[j];
                const q = if (first_con) a.b[j] else b.b[j];
                if (q.kind == .con and op != .xor) {
                    try l.load(d, p);
                    try l.imm(if (op == .@"and") .andi else .ori, d, q.v);
                } else if (q.is(0xff)) {
                    try l.load(d, p);
                    try l.imm(.com, d, 0);
                } else {
                    const y = try l.reg(q);
                    try l.load(d, p);
                    try l.two(if (op == .@"and") .@"and" else if (op == .@"or") .@"or" else .eor, d, y);
                }
                r.b[j] = .reg(d);
            };
        }
        return r;
    }
    fn negate(l: *L, a: Bys) Error!Bys {
        const d = try l.copy(a.b[0..a.n]);
        const g = d.slice();
        if (d.n == 1) {
            try l.imm(.neg, g[0], 0);
        } else if (d.n == 2) {
            try l.imm(.neg, g[1], 0);
            try l.imm(.neg, g[0], 0);
            try l.two(.sbc, g[1], zero_reg);
        } else {
            for (g) |x| try l.imm(.com, x, 0);
            for (g, 0..) |x, k| try l.imm(if (k == 0) .subi else .sbci, x, 0xff);
        }
        return .of(g);
    }
    /// All bits as the top one of `b`.
    fn signOf(l: *L, b: By) Error!By {
        if (b.kind == .con) return .con(if (b.v & 0x80 != 0) 0xff else 0);
        const t = try l.byte();
        try l.load(t, b);
        try l.two(.add, t, t);
        const d = try l.byte();
        try l.imm(.fill, d, 0);
        return .reg(d);
    }
    fn extend(l: *L, a: Bys, n: u32, signed: bool) Error!Bys {
        var r = a;
        r.n = n;
        if (n <= a.n) return r;
        const x: By = if (signed) try l.signOf(a.b[a.n - 1]) else .con(0);
        for (r.b[a.n..n]) |*o| o.* = x;
        return r;
    }
    /// One step of a shift. The bit that falls out is the carry.
    fn step(l: *L, op: ir.Op, d: []const R) Error!void {
        if (op == .shl) {
            for (d, 0..) |g, k| try l.two(if (k == 0) .add else .adc, g, g);
        } else for (0..d.len) |k| {
            const g = d[d.len - 1 - k];
            try l.imm(if (k != 0) .ror else if (op == .sar) .asr else .lsr, g, 0);
        }
    }
    fn shiftBy(l: *L, op: ir.Op, a: Bys, by: u32) Error!Bys {
        const n = a.n;
        const q = by / 8;
        const m = by % 8;
        var r: Bys = .{ .n = n };
        const fill: By = if (op == .sar and q != 0) try l.signOf(a.b[n - 1]) else .con(0);
        for (0..n) |k| {
            r.b[k] = if (op == .shl) (if (k >= q) a.b[k - q] else .con(0)) else if (k + q < n) a.b[k + q] else fill;
        }
        if (m == 0) return r;
        const from = if (op == .shl) q else 0;
        const left = n - q;
        const d = try l.copy(r.b[from..][0..left]);
        for (d.slice(), r.b[from..][0..left]) |g, *o| o.* = .reg(g);
        if (left == 1 and op != .sar and m >= 4) {
            try l.imm(.swap, d.r[0], 0);
            try l.imm(.andi, d.r[0], if (op == .shl) 0xf0 else 0x0f);
            for (4..m) |_| try l.step(op, d.slice());
        } else if (m * left > 10) {
            const c = try l.byte();
            try l.imm(.ldi, c, @intCast(m));
            const body = try l.newBlock();
            const out = try l.newBlock();
            try l.jump(body);
            l.depth += 1;
            l.begin(body);
            try l.step(op, d.slice());
            try l.imm(.dec, c, 0);
            try l.split(.{ .cc = .ne }, body, out);
            l.depth -= 1;
            l.begin(out);
        } else for (0..m) |_| try l.step(op, d.slice());
        return r;
    }
    fn shift(l: *L, op: ir.Op, a: Bys, by: Bys) Error!Bys {
        const width = 8 * a.n;
        if (by.known()) |x| return l.shiftBy(op, a, @intCast(x & (width - 1)));
        const c = try l.byte();
        try l.load(c, by.b[0]);
        try l.imm(.andi, c, @intCast(width - 1));
        const d = try l.copy(a.b[0..a.n]);
        const body = try l.newBlock();
        const check = try l.newBlock();
        const out = try l.newBlock();
        try l.jump(check);
        l.depth += 1;
        l.begin(body);
        try l.step(op, d.slice());
        try l.jump(check);
        l.begin(check);
        try l.imm(.dec, c, 0);
        try l.split(.{ .cc = .pl }, body, out);
        l.depth -= 1;
        l.begin(out);
        return .of(d.slice());
    }
    /// How many zeros are above or below the first bit, or how many bits are set.
    fn count(l: *L, op: ir.Op, a: Bys) Error!Bys {
        const width: i32 = @intCast(8 * a.n);
        const t = try l.copy(a.b[0..a.n]);
        const c = try l.byte();
        try l.two(.mov, c, zero_reg);
        const left: R = if (op == .popcnt) try l.byte() else none;
        if (op == .popcnt) try l.imm(.ldi, left, width);
        const body = try l.newBlock();
        const out = try l.newBlock();
        try l.jump(body);
        l.depth += 1;
        l.begin(body);
        try l.step(if (op == .clz) .shl else .shr, t.slice());
        if (op == .popcnt) {
            try l.two(.adc, c, zero_reg);
            try l.imm(.dec, left, 0);
            try l.split(.{ .cc = .ne }, body, out);
        } else {
            const more = try l.newBlock();
            try l.split(.{ .cc = .lo }, out, more);
            l.begin(more);
            try l.imm(.inc, c, 0);
            try l.imm(.cpi, c, width);
            try l.split(.{ .cc = .ne }, body, out);
        }
        l.depth -= 1;
        l.begin(out);
        var r: Bys = .{ .n = a.n };
        r.b[0] = .reg(c);
        return r;
    }

    // Functions of the library.

    const Arg = struct { x: Bys, at: u32 };
    /// `ret`: the register of the lowest byte of the result, and how many bytes.
    fn library(l: *L, sym: u32, args: []const Arg, ret: u32, n: u32) Error!Bys {
        if (sym == none) return error.Unsupported;
        var use: u32 = 0;
        for (args) |a| for (a.x.b[0..a.x.n], 0..) |b, k| {
            const g = a.at + @as(u32, @intCast(k));
            try l.load(g, b);
            use |= @as(u32, 1) << @intCast(g);
        };
        const def = span(ret, n);
        try l.emit(.{ .op = .call, .sym = sym, .k = try l.set(.{ .use = use, .def = def, .clobber = call_clobber & ~def }) });
        const d = try l.fresh(n);
        for (d.slice(), 0..) |g, k| try l.two(.mov, g, ret + @as(u32, @intCast(k)));
        return .of(d.slice());
    }
    fn mul(l: *L, a: Bys, b: Bys) Error!Bys {
        const n = a.n;
        if (a.known()) |x| if (b.known()) |y| return .constant(x *% y, n);
        if (!l.conf.mul and n == 1) return l.library(l.conf.lib.mulqi, &.{ .{ .x = a, .at = 24 }, .{ .x = b, .at = 22 } }, 24, 1);
        if (l.conf.mul) {
            // As on paper, if that is not much.
            var products: u32 = 0;
            for (0..n) |j| for (0..n - j) |k| {
                if (!a.b[j].is(0) and !b.b[k].is(0)) products += 1;
            };
            if (products <= 4) {
                var p: [8]R = @splat(none);
                var q: [8]R = @splat(none);
                for (0..n) |k| {
                    if (!a.b[k].is(0)) p[k] = try l.reg(a.b[k]);
                    if (!b.b[k].is(0)) q[k] = try l.reg(b.b[k]);
                }
                const d = try l.fresh(n);
                const low = p[0] != none and q[0] != none;
                if (low) {
                    try l.two(.mul, p[0], q[0]);
                    try l.two(.mov, d.r[0], 0);
                    if (n > 1) try l.two(.mov, d.r[1], zero_reg);
                    try l.imm(.clr1, none, 0);
                }
                for (@as(u32, if (low) @min(n, 2) else 0)..n) |k| try l.two(.mov, d.r[k], zero_reg);
                for (0..n) |j| for (0..n - j) |k| {
                    if (p[j] == none or q[k] == none or j + k == 0) continue;
                    try l.two(.mul, p[j], q[k]);
                    try l.two(.add, d.r[j + k], 0);
                    if (j + k + 1 < n) try l.two(.adc, d.r[j + k + 1], zero_reg);
                    try l.imm(.clr1, none, 0);
                    if (j + k + 2 < n) for (j + k + 2..n) |m| try l.two(.adc, d.r[m], zero_reg);
                };
                return .of(d.slice());
            }
        }
        const lib = &l.conf.lib;
        return switch (n) {
            2 => l.library(lib.mulhi, &.{ .{ .x = a, .at = 24 }, .{ .x = b, .at = 22 } }, 24, 2),
            4 => l.library(lib.mulsi, &.{ .{ .x = a, .at = 22 }, .{ .x = b, .at = 18 } }, 22, 4),
            else => l.library(lib.muldi, &.{ .{ .x = a, .at = 18 }, .{ .x = b, .at = 10 } }, 18, 8),
        };
    }
    fn upper(l: *L, a: Bys, b: Bys, signed: bool) Error!Bys {
        const n = a.n;
        if (n == 8) return l.library(if (signed) l.conf.lib.smulh else l.conf.lib.umulh, &.{ .{ .x = a, .at = 18 }, .{ .x = b, .at = 10 } }, 18, 8);
        const p = try l.mul(try l.extend(a, 2 * n, signed), try l.extend(b, 2 * n, signed));
        var r: Bys = .{ .n = n };
        @memcpy(r.b[0..n], p.b[n..][0..n]);
        return r;
    }
    fn divide(l: *L, op: ir.Op, a: Bys, b: Bys) Error!Bys {
        const lib = &l.conf.lib;
        const signed = op == .sdiv or op == .srem;
        const rest = op == .urem or op == .srem;
        return switch (a.n) {
            1 => l.library(if (signed) lib.divmodqi else lib.udivmodqi, &.{ .{ .x = a, .at = 24 }, .{ .x = b, .at = 22 } }, if (rest) 25 else 24, 1),
            2 => l.library(if (signed) lib.divmodhi else lib.udivmodhi, &.{ .{ .x = a, .at = 24 }, .{ .x = b, .at = 22 } }, if (rest) 24 else 22, 2),
            4 => l.library(if (signed) lib.divmodsi else lib.udivmodsi, &.{ .{ .x = a, .at = 22 }, .{ .x = b, .at = 18 } }, if (rest) 22 else 18, 4),
            else => l.library(switch (op) {
                .udiv => lib.udivdi,
                .urem => lib.umoddi,
                .sdiv => lib.divdi,
                else => lib.moddi,
            }, &.{ .{ .x = a, .at = 18 }, .{ .x = b, .at = 10 } }, 18, 8),
        };
    }

    // Comparisons.

    fn always(l: *L, yes: bool) Error!Cond {
        try l.two(.cp, zero_reg, zero_reg);
        return .{ .cc = if (yes) .sh else .lo };
    }
    fn compare(l: *L, a0: Bys, b0: Bys, cc0: ir.Cc) Error!Cond {
        var a = a0;
        var b = b0;
        var cc = cc0;
        const n = a.n;
        if (a.known() != null and b.known() == null) {
            std.mem.swap(Bys, &a, &b);
            cc = cc.swap();
        }
        if (a.known()) |x| if (b.known()) |y| return l.always(cc.eval(@bitCast(x), @bitCast(y), 8 * n));
        switch (cc) {
            .sgt, .ugt, .sle, .ule => if (b.known()) |x| {
                const most = if (cc.isSigned()) full(n) >> 1 else full(n);
                // Nothing is greater.
                if (x == most) return l.always(cc == .sle or cc == .ule);
                b = .constant(x +% 1, n);
                cc = switch (cc) {
                    .sgt => .sge,
                    .ugt => .uge,
                    .sle => .slt,
                    else => .ult,
                };
            } else {
                std.mem.swap(Bys, &a, &b);
                cc = cc.swap();
            },
            else => {},
        }
        const top = a.b[n - 1];
        if ((cc == .slt or cc == .sge) and top.kind == .reg) if (b.known()) |x| if (x == 0) {
            return .{ .bit = .{ .r = top.v, .n = 7, .set = cc == .slt } };
        };
        const equal = cc == .eq or cc == .ne;
        var p: [8]R = undefined;
        var q: [8]R = undefined;
        var k8: ?i32 = null;
        var m: usize = 0;
        for (a.b[0..n], b.b[0..n]) |x, y| {
            const same = @as(u32, @bitCast(x)) == @as(u32, @bitCast(y));
            if (same and (equal or m == 0)) continue;
            if (equal and x.kind == .con and y.kind == .con) return l.always(cc == .ne);
            p[m] = try l.reg(x);
            if (m == 0 and x.kind == .reg and y.kind == .con and y.v != 0) {
                k8 = y.v;
                q[m] = none;
            } else q[m] = try l.reg(y);
            m += 1;
        }
        if (m == 0) return l.always(cc == .eq or cc == .sge or cc == .uge);
        for (p[0..m], q[0..m], 0..) |x, y, k| {
            if (k == 0) {
                if (k8) |c| try l.imm(.cpi, x, c) else try l.two(.cp, x, y);
            } else try l.two(.cpc, x, y);
        }
        return .{ .cc = switch (cc) {
            .eq => .eq,
            .ne => .ne,
            .slt => .lt,
            .sge => .ge,
            .ult => .lo,
            else => .sh,
        } };
    }
    /// The flags of the comparison `v`.
    fn flags(l: *L, v: V) Error!Cond {
        const f = l.f;
        const i = &f.insts[v];
        if (l.lazy[i.a]) {
            const d = &f.insts[i.a];
            if (d.op == .@"and") {
                const n = l.tested(i.a).?;
                const x = try l.get(d.a);
                const b = x.b[n / 8];
                const set_ = i.cc == .ne;
                switch (b.kind) {
                    .reg => return .{ .bit = .{ .r = b.v, .n = @intCast(n % 8), .set = set_ } },
                    .con => return l.always(((b.v >> @intCast(n % 8)) & 1 != 0) == set_),
                    .sym => {
                        const g = try l.reg(b);
                        return .{ .bit = .{ .r = g, .n = @intCast(n % 8), .set = set_ } };
                    },
                }
            }
        }
        return l.compare(try l.get(i.a), try l.rhs(i, i.ty.size()), i.cc);
    }
    /// Whether `v`, a byte, is not zero.
    fn condition(l: *L, v: V) Error!Cond {
        if (l.f.insts[v].op == .icmp and l.lazy[v]) return l.flags(v);
        const x = try l.get(v);
        const b = x.b[0];
        if (b.kind == .con) return l.always(b.v != 0);
        try l.two(.cp, try l.reg(b), zero_reg);
        return .{ .cc = .ne };
    }

    // Memory.

    const At = struct { n: u32, k: i32 };
    const Addr = union(enum) {
        /// Its number, and the distance.
        slot: At,
        sym: At,
        fixed: i32,
        /// A pair of registers, and the distance.
        ptr: At,

        fn plus(a: Addr, n: u32) Addr {
            var r = a;
            switch (r) {
                .slot, .sym, .ptr => |*x| x.k += @intCast(n),
                .fixed => |*x| x.* += @intCast(n),
            }
            return r;
        }
    };
    fn address(l: *L, a: V, b: V, scale: u8, off: i64) Error!Addr {
        const f = l.f;
        const d = &f.insts[a];
        if (b == none) switch (d.op) {
            .slot => return .{ .slot = .{ .n = d.aux, .k = short(d.imm +% off) } },
            .sym => return .{ .sym = .{ .n = d.aux, .k = short(d.imm +% off) } },
            .iconst => return .{ .fixed = @as(u16, @bitCast(@as(i16, @truncate(d.imm +% off)))) },
            else => {
                const x = try l.get(a);
                return .{ .ptr = .{ .n = try l.pair(&x), .k = short(off) } };
            },
        };
        const x = try l.shiftBy(.shl, try l.get(b), scale);
        const y = try l.add(x, try l.get(a), false);
        return .{ .ptr = .{ .n = try l.pair(&y), .k = short(off) } };
    }
    fn fetch(l: *L, d: R, a: Addr) Error!void {
        switch (a) {
            .slot => |x| try l.emit(.{ .op = .fld, .d = d, .at = .slot, .sym = x.n, .k = x.k }),
            .sym => |x| try l.emit(.{ .op = .lds, .d = d, .sym = x.n, .k = x.k }),
            .fixed => |x| {
                const p = x & 0xffff;
                const port = p - l.conf.io;
                if (port >= 0 and port < 64) try l.imm(.in, d, port) else try l.imm(.lds, d, p);
            },
            .ptr => |x| try l.emit(.{ .op = .ld, .d = d, .r = x.n, .k = x.k }),
        }
    }
    fn write(l: *L, g: R, a: Addr) Error!void {
        switch (a) {
            .slot => |x| try l.emit(.{ .op = .fst, .d = g, .at = .slot, .sym = x.n, .k = x.k }),
            .sym => |x| try l.emit(.{ .op = .sts, .d = g, .sym = x.n, .k = x.k }),
            .fixed => |x| {
                const p = x & 0xffff;
                const port = p - l.conf.io;
                if (port >= 0 and port < 64) try l.imm(.out, g, port) else try l.imm(.sts, g, p);
            },
            .ptr => |x| try l.emit(.{ .op = .st, .d = g, .r = x.n, .k = x.k }),
        }
    }
    fn fetchAll(l: *L, a: Addr, n: u32) Error!Bys {
        const d = try l.fresh(n);
        for (d.slice(), 0..) |g, k| try l.fetch(g, a.plus(@intCast(k)));
        return .of(d.slice());
    }
    fn writeAll(l: *L, a: Addr, x: Bys, is_volatile: bool) Error!void {
        // Constants first: nothing stands between the parts.
        var rs: [8]R = undefined;
        for (rs[0..x.n], x.b[0..x.n]) |*g, b| g.* = try l.reg(b);
        // A peripheral takes both bytes when the second of them comes.
        const down = is_volatile and x.n == 2 and !l.conf.low_first;
        for (0..x.n) |j| {
            const k: u32 = @intCast(if (down) x.n - 1 - j else j);
            try l.write(rs[k], a.plus(k));
        }
    }
    /// No interrupt from here to `open`.
    fn close(l: *L) Error!R {
        const t = try l.byte();
        try l.imm(.in, t, as.io.sreg);
        try l.emit(.{ .op = .cli });
        return t;
    }
    fn open(l: *L, t: R) Error!void {
        try l.imm(.out, t, as.io.sreg);
    }

    // One instruction of the IR.

    fn inst(l: *L, block: u32, v: V) Error!void {
        const f = l.f;
        const i = &f.insts[v];
        const n = i.ty.size();
        switch (i.op) {
            .nop, .iconst, .sym, .slot, .phi, .fence => {},
            .param => try l.param(v),
            .add, .sub => {
                const a = try l.get(i.a);
                try l.put(v, try l.add(a, try l.rhs(i, n), i.op == .sub));
            },
            .@"and", .@"or", .xor => {
                if (l.lazy[v]) return;
                const a = try l.get(i.a);
                try l.put(v, try l.bits(i.op, a, try l.rhs(i, n)));
            },
            .not => try l.put(v, try l.bits(.xor, try l.get(i.a), .constant(~@as(u64, 0), n))),
            .neg => try l.put(v, try l.negate(try l.get(i.a))),
            .mul => {
                const a = try l.get(i.a);
                try l.put(v, try l.mul(a, try l.rhs(i, n)));
            },
            .mulhu, .mulhs => {
                const a = try l.get(i.a);
                try l.put(v, try l.upper(a, try l.rhs(i, n), i.op == .mulhs));
            },
            .udiv, .sdiv, .urem, .srem => {
                const a = try l.get(i.a);
                try l.put(v, try l.divide(i.op, a, try l.rhs(i, n)));
            },
            .shl, .shr, .sar => {
                const a = try l.get(i.a);
                try l.put(v, try l.shift(i.op, a, try l.rhs(i, n)));
            },
            .clz, .ctz, .popcnt => try l.put(v, try l.count(i.op, try l.get(i.a))),
            .bswap => {
                const a = try l.get(i.a);
                var r = a;
                for (0..a.n) |k| r.b[k] = a.b[a.n - 1 - k];
                try l.put(v, r);
            },
            .zext, .sext, .trunc, .bitcast, .copy => {
                var a = try l.get(i.a);
                if (i.from != .void and i.from.size() < a.n) a.n = i.from.size();
                try l.put(v, try l.extend(a, n, i.op == .sext));
            },
            .icmp => {
                if (l.lazy[v]) return;
                const c = try l.flags(v);
                try l.put(v, .of(&.{try l.truth(c)}));
            },
            .select => {
                const x = try l.get(i.b);
                const y = try l.get(i.c);
                const c = try l.condition(i.a);
                const d = try l.copy(x.b[0..n]);
                const other = try l.newBlock();
                const out = try l.newBlock();
                try l.split(c, out, other);
                l.begin(other);
                for (d.slice(), y.b[0..n]) |g, b| try l.load(g, b);
                try l.jump(out);
                l.begin(out);
                try l.putRegs(v, d);
            },
            .load => {
                const a = try l.address(i.a, i.b, i.scale, i.imm);
                const guard = i.flags.ordered and n > 1;
                const t = if (guard) try l.close() else none;
                try l.put(v, try l.fetchAll(a, n));
                if (guard) try l.open(t);
            },
            .store => {
                const x = try l.get(i.c);
                const a = try l.address(i.a, i.b, i.scale, i.imm);
                const guard = i.flags.ordered and n > 1;
                const t = if (guard) try l.close() else none;
                try l.writeAll(a, x, i.flags.@"volatile");
                if (guard) try l.open(t);
            },
            .lea => {
                const base = try l.get(i.a);
                var x = base;
                if (i.b != none) x = try l.add(try l.shiftBy(.shl, try l.get(i.b), i.scale), base, false);
                try l.put(v, try l.add(x, .constant(@bitCast(i.imm), 2), false));
            },
            .swap, .fetchadd, .cas => {
                const c = try l.get(i.c);
                const b: Bys = if (i.op == .cas) try l.get(i.b) else .{ .n = n };
                const a = try l.address(i.a, none, 0, i.imm);
                const t = try l.close();
                const old = try l.fetchAll(a, n);
                switch (i.op) {
                    .swap => try l.writeAll(a, c, true),
                    .fetchadd => try l.writeAll(a, try l.add(old, c, false), true),
                    else => {
                        const same = try l.newBlock();
                        const out = try l.newBlock();
                        try l.split(try l.compare(old, c, .eq), same, out);
                        l.begin(same);
                        try l.writeAll(a, b, true);
                        try l.jump(out);
                        l.begin(out);
                    },
                }
                try l.open(t);
                try l.put(v, old);
            },
            .memcpy, .memmove, .memset => {
                const lib = &l.conf.lib;
                const to = try l.get(i.a);
                const from = try l.extend(try l.get(i.b), 2, false);
                const len: Bys = if (i.c == none) .constant(@bitCast(i.imm), 2) else try l.get(i.c);
                const sym = switch (i.op) {
                    .memcpy => lib.memcpy,
                    .memmove => lib.memmove,
                    else => lib.memset,
                };
                _ = try l.library(sym, &.{ .{ .x = to, .at = 24 }, .{ .x = from, .at = 22 }, .{ .x = len, .at = 20 } }, 24, 2);
            },
            .frame => {
                const d = try l.fresh(2);
                switch (i.imm) {
                    0 => for (d.slice(), 0..) |g, k| try l.emit(.{ .op = .fld, .d = g, .at = .ret, .k = @intCast(k) }),
                    1 => try l.emit(.{ .op = .lea, .d = d.r[0], .at = .frame }),
                    2 => try l.emit(.{ .op = .lea, .d = d.r[0], .at = .in }),
                    else => return error.Unsupported,
                }
                try l.putRegs(v, d);
            },
            .call => try l.call(v),
            // With its call.
            .callres => if (l.first[v] == none) return error.Unsupported,
            .br => {
                const s = f.blocks[block].succ[0];
                try l.edge(block, s, 0);
                try l.jump(s);
            },
            .cbr => {
                const succ = f.blocks[block].succ;
                var to = succ;
                for (&to) |*b| if (f.blocks[b.*].first != none and f.insts[f.blocks[b.*].first].op == .phi) {
                    b.* = try l.newBlock();
                };
                try l.split(try l.condition(i.a), to[0], to[1]);
                const outer = l.depth;
                for ([_]u32{ 1, 0 }) |k| if (to[k] != succ[k]) {
                    l.depth = @min(outer, f.blocks[succ[k]].depth);
                    l.begin(to[k]);
                    try l.edge(block, succ[k], @intFromBool(k == 1 and succ[0] == succ[1]));
                    try l.jump(succ[k]);
                };
                l.depth = outer;
            },
            .ret => {
                if (i.imm != 0) return error.Unsupported;
                const rs = f.rets(v);
                var use: u32 = 0;
                var k: usize = 0;
                while (k < rs.len) : (k += 2) use |= try l.give(rs[k], rs[k + 1]);
                try l.emit(.{ .op = .ret, .k = try l.set(.{ .use = use }) });
                l.end(none, none);
            },
            .unreach, .trap => {
                try l.emit(.{ .op = if (i.op == .trap) .trap else .dead });
                l.end(none, none);
            },
            else => return error.Unsupported,
        }
    }
    /// 1 or 0 in a register.
    fn truth(l: *L, c: Cond) Error!R {
        const d = try l.byte();
        if (c == .cc and (c.cc == .lo or c.cc == .sh)) {
            try l.load(d, .con(@intFromBool(c.cc == .sh)));
            try l.two(if (c.cc == .lo) .adc else .sbc, d, zero_reg);
            return d;
        }
        try l.imm(.ldi, d, 1);
        const other = try l.newBlock();
        const out = try l.newBlock();
        try l.split(c, out, other);
        l.begin(other);
        try l.two(.mov, d, zero_reg);
        try l.jump(out);
        l.begin(out);
        return d;
    }
    fn param(l: *L, v: V) Error!void {
        const i = &l.f.insts[v];
        const loc: ir.Loc = @bitCast(i.aux);
        const d = try l.fresh(i.ty.size());
        for (d.slice(), 0..) |g, j| {
            const k: u32 = @intCast(j);
            switch (loc.kind) {
                .gp => {
                    if (loc.n + k > 31) return error.Unsupported;
                    try l.two(.mov, g, loc.n + k);
                },
                .stack => try l.emit(.{ .op = .fld, .d = g, .at = .in, .k = @intCast(loc.n + k) }),
                .sse => return error.Unsupported,
            }
        }
        try l.putRegs(v, d);
    }
    /// Puts an argument or a result where it belongs. The registers that it is in then.
    fn give(l: *L, v: V, where: u32) Error!u32 {
        const loc: ir.Loc = @bitCast(where);
        const x = try l.get(v);
        switch (loc.kind) {
            .gp => {
                if (loc.n < 2 or loc.n + x.n > 32) return error.Unsupported;
                for (x.b[0..x.n], 0..) |b, k| try l.load(loc.n + @as(u32, @intCast(k)), b);
                return span(loc.n, x.n);
            },
            .stack => {
                for (x.b[0..x.n], 0..) |b, k| try l.emit(.{ .op = .fst, .d = try l.reg(b), .at = .out, .k = @intCast(loc.n + k) });
                return 0;
            },
            .sse => return error.Unsupported,
        }
    }
    fn call(l: *L, v: V) Error!void {
        const f = l.f;
        const i = &f.insts[v];
        const c = f.call(v);
        if (c.pop != 0) return error.Unsupported;
        l.out_size = @max(l.out_size, c.stack_size);
        const ar = f.args(v);
        var use: u32 = 0;
        // Those on the stack first: they need registers on the way.
        for ([_]bool{ true, false }) |stack| {
            var k: usize = 0;
            while (k < ar.len) : (k += 2) {
                if ((@as(ir.Loc, @bitCast(ar[k + 1])).kind == .stack) == stack) use |= try l.give(ar[k], ar[k + 1]);
            }
        }
        if (i.aux == none) use |= try l.give(i.a, ir.Loc.gp(as.z));
        // The results, which are read right behind the call.
        var res: [2]V = .{ v, none };
        var q = i.next;
        while (q != none and res[1] == none) : (q = f.insts[q].next) {
            if (f.insts[q].op == .callres and f.insts[q].a == v) res[1] = q;
        }
        var def: u32 = 0;
        for (res, c.ret) |x, where| if (x != none and where != none and f.insts[x].ty != .void) {
            const loc: ir.Loc = @bitCast(where);
            const n = f.insts[x].ty.size();
            if (loc.kind != .gp or loc.n + n > 32) return error.Unsupported;
            def |= span(loc.n, n);
        };
        const spoiled = c.gp_clobber & ~def;
        try l.emit(.{
            .op = if (i.aux == none) .icall else .call,
            .sym = i.aux,
            .k = try l.set(.{ .use = use, .def = def, .clobber = spoiled | 1 }),
        });
        // Inline assembly may use it, too.
        if (c.gp_clobber & 2 != 0) try l.imm(.clr1, none, 0);
        for (res, c.ret) |x, where| if (x != none and f.insts[x].ty != .void) {
            if (where == none) continue;
            const loc: ir.Loc = @bitCast(where);
            const d = try l.fresh(f.insts[x].ty.size());
            for (d.slice(), 0..) |g, k| try l.two(.mov, g, loc.n + @as(u32, @intCast(k)));
            try l.putRegs(x, d);
        };
    }

    /// The phis of `to` for who comes from `from`; `nth`: when it is there twice.
    fn edge(l: *L, from: u32, to: u32, nth: u32) Error!void {
        const f = l.f;
        var v = f.blocks[to].first;
        if (v == none or f.insts[v].op != .phi) return;
        var at: usize = 0;
        var left = nth;
        for (f.preds(to), 0..) |p, k| if (p == from) {
            at = k;
            if (left == 0) break;
            left -= 1;
        };
        const mark = l.s.pos;
        defer l.s.pos = mark;
        var n: usize = 0;
        while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) n += 1;
        const src = try l.s.take(Bys, n);
        // What another phi is made of is read before that one is written.
        v = f.blocks[to].first;
        for (src) |*x| {
            x.* = try l.get(f.inputs(v)[at]);
            const own = try l.get(v);
            var need = false;
            for (x.b[0..x.n], own.b[0..x.n]) |b, o| need = need or l.isPhi(b, o, to);
            if (need) {
                const t = try l.fresh(x.n);
                for (x.b[0..x.n], own.b[0..x.n], t.slice()) |*b, o, g| if (l.isPhi(b.*, o, to)) {
                    try l.two(.mov, g, b.v);
                    b.* = .reg(g);
                };
            }
            v = f.insts[v].next;
        }
        v = f.blocks[to].first;
        for (src) |*x| {
            const own = try l.get(v);
            for (x.b[0..x.n], own.b[0..x.n]) |b, o| try l.load(o.v, b);
            v = f.insts[v].next;
        }
    }
    fn isPhi(l: *const L, b: By, own: By, block: u32) bool {
        return b.kind == .reg and b.v != own.v and b.v >= virtual and l.units[(b.v - virtual) / 2].phi == block;
    }
};
fn short(x: i64) i32 {
    return @as(i16, @truncate(x));
}
fn span(from: u32, n: u32) u32 {
    return @intCast(((@as(u64, 1) << @intCast(n)) - 1) << @intCast(from));
}

// Registers.

const Ra = struct {
    l: *L,
    /// Of every register of the processor, where it is taken: two places for each instruction, one
    /// where it reads and one where it writes.
    occ: []u64 = &.{},
    words: usize = 0,
    seg: []Seg = &.{},
    nseg: u32 = 0,
    /// Of each virtual register the first of its segments.
    head: []u32 = &.{},
    /// Where the register is read next, on the way up through a block.
    live: []u32 = &.{},
    live_own: [virtual]u32 = @splat(none),
    /// Of each unit: its register, or `none`.
    got: []u8 = &.{},
    weight: []f32 = &.{},
    /// How much a unit would gain from: r16 on; X, Y or Z; Y or Z; r24 on.
    wants: [][4]f32 = &.{},
    hints: []Hint = &.{},
    nhint: u32 = 0,
    hint_of: []u32 = &.{},

    const nowhere = 0xff;
    const Seg = struct { from: u32, to: u32, next: u32 };
    const Hint = struct { other: R, gain: f32, next: u32 };

    const rounds = 40;

    fn run(ra: *Ra) Error!void {
        const l = ra.l;
        l.frame = l.conf.frame or l.out_size != 0;
        for (l.list[0..l.n]) |*i| if (i.op == .fld or i.op == .fst or i.op == .lea) {
            l.frame = true;
        };
        for (l.f.slots[0..l.f.ns]) |*x| if (x.keep) {
            l.frame = true;
        };
        const mark = l.s.pos;
        for (0..rounds) |round| {
            l.s.pos = mark;
            try ra.ranges();
            const spilled = try ra.assign();
            if (spilled and !l.frame) {
                // One register pair less: again.
                l.frame = true;
                continue;
            }
            if (!try ra.repair(round > 8)) return;
        }
        return error.Unsupported;
    }

    fn bit(set: []u64, k: usize) bool {
        return (set[k / 64] >> @intCast(k % 64)) & 1 != 0;
    }
    fn put(set: []u64, k: usize) void {
        set[k / 64] |= @as(u64, 1) << @intCast(k % 64);
    }

    /// Where every register is alive.
    fn ranges(ra: *Ra) Error!void {
        const l = ra.l;
        const s = l.s;
        const nv = 2 * l.nu;
        ra.words = (2 * @as(usize, l.n) + 63) / 64 + 1;
        ra.occ = try s.fill(u64, ra.words * virtual, 0);
        ra.head = try s.fill(u32, nv, none);
        ra.live = try s.fill(u32, nv, none);
        ra.got = try s.fill(u8, l.nu, nowhere);
        ra.weight = try s.fill(f32, l.nu, 0);
        ra.wants = try s.fill([4]f32, l.nu, @splat(0));
        ra.hint_of = try s.fill(u32, nv, none);
        var moves: usize = 0;
        for (l.list[0..l.n]) |*i| if (i.op == .mov) {
            moves += 2;
        };
        ra.hints = try s.take(Hint, moves);
        ra.nhint = 0;

        // Those that more than one block knows.
        const index = try s.fill(u32, nv, none);
        const seen = try s.fill(u32, nv, none);
        var ng: u32 = 0;
        for (l.order[0..l.no]) |b| {
            for (l.list[l.blk[b].first..l.blk[b].end]) |*i| {
                var buf: [4]Use = undefined;
                for (refs(i, &buf)) |x| if (x.r >= virtual) {
                    const k = x.r - virtual;
                    if (seen[k] == none) {
                        seen[k] = b;
                    } else if (seen[k] != b and index[k] == none) {
                        index[k] = ng;
                        ng += 1;
                    }
                };
            }
        }
        const back = try s.take(u32, ng);
        for (index, 0..) |g, k| if (g != none) {
            back[g] = @intCast(k);
        };
        const w = (ng + 63) / 64;
        const need = try s.fill(u64, w * l.nb, 0);
        const made = try s.fill(u64, w * l.nb, 0);
        const in = try s.fill(u64, w * l.nb, 0);
        const out = try s.take(u64, w);
        for (l.order[0..l.no]) |b| {
            const u = need[w * b ..][0..w];
            const d = made[w * b ..][0..w];
            for (l.list[l.blk[b].first..l.blk[b].end]) |*i| {
                var buf: [4]Use = undefined;
                const rs = refs(i, &buf);
                for (rs) |x| if (x.use and x.r >= virtual) {
                    const g = index[x.r - virtual];
                    if (g != none and !bit(d, g)) put(u, g);
                };
                for (rs) |x| if (x.def and x.r >= virtual) {
                    const g = index[x.r - virtual];
                    if (g != none) put(d, g);
                };
            }
        }
        var again = w != 0;
        while (again) {
            again = false;
            var k = l.no;
            while (k > 0) {
                k -= 1;
                const b = l.order[k];
                ra.outOf(b, in, out);
                for (in[w * b ..][0..w], need[w * b ..][0..w], made[w * b ..][0..w], out) |*o, u, d, x| {
                    const y = u | (x & ~d);
                    if (y != o.*) {
                        o.* = y;
                        again = true;
                    }
                }
            }
        }
        // The segments, from the end of each block up; as many as there are writes, and one for
        // each block a register is alive in.
        var most: usize = 0;
        for (in) |x| most += @popCount(x);
        for (l.list[0..l.n]) |*i| {
            var buf: [4]Use = undefined;
            for (refs(i, &buf)) |x| if (x.def) {
                most += 1;
            };
        }
        ra.seg = try s.take(Seg, most);
        ra.nseg = 0;
        for (l.order[0..l.no]) |b| {
            const x = &l.blk[b];
            ra.outOf(b, in, out);
            for (out, 0..) |word, k| {
                var m = word;
                while (m != 0) : (m &= m - 1) ra.live[back[64 * k + @ctz(m)]] = 2 * x.end;
            }
            const gain: f32 = ([_]f32{ 1, 8, 64, 512, 4096 })[@min(x.depth, 4)];
            var i = x.end;
            while (i > x.first) {
                i -= 1;
                try ra.above(i, gain);
            }
            for (in[w * b ..][0..w], 0..) |word, k| {
                var m = word;
                while (m != 0) : (m &= m - 1) {
                    const r = back[64 * k + @ctz(m)];
                    if (ra.live[r] == none) continue; // what needed it is gone
                    try ra.segment(virtual + r, 2 * x.first, ra.live[r]);
                    ra.live[r] = none;
                }
            }
            for (&ra.live_own, 0..) |*to, g| if (to.* != none) {
                ra.take(@intCast(g), 2 * x.first, to.*);
                to.* = none;
            };
        }
    }
    fn outOf(ra: *const Ra, b: u32, in: []const u64, out: []u64) void {
        const w = out.len;
        @memset(out, 0);
        for (ra.l.blk[b].succ) |q| if (q != none) for (out, in[w * q ..][0..w]) |*o, x| {
            o.* |= x;
        };
    }
    fn liveness(ra: *Ra, r: R) *u32 {
        return if (r < virtual) &ra.live_own[r] else &ra.live[r - virtual];
    }
    fn segment(ra: *Ra, r: R, from: u32, to: u32) Error!void {
        if (from >= to) return;
        if (r < virtual) return ra.take(r, from, to);
        const k = r - virtual;
        // The one behind goes on.
        const h = ra.head[k];
        if (h != none and ra.seg[h].from == to) {
            ra.seg[h].from = from;
            return;
        }
        if (ra.nseg == ra.seg.len) return error.NoSpace;
        ra.seg[ra.nseg] = .{ .from = from, .to = to, .next = h };
        ra.head[k] = ra.nseg;
        ra.nseg += 1;
    }
    /// The instruction `n`, on the way up.
    fn above(ra: *Ra, n: u32, gain: f32) Error!void {
        const l = ra.l;
        const i = &l.list[n];
        var buf: [4]Use = undefined;
        const rs = refs(i, &buf);
        if (isPure(i.op)) {
            var needed = false;
            for (rs) |x| if (x.def and ra.liveness(x.r).* != none) {
                needed = true;
            };
            if (!needed) {
                i.op = .nop;
                return;
            }
        }
        for (rs) |x| if (x.def) {
            const to = ra.liveness(x.r);
            try ra.segment(x.r, 2 * n + 1, if (to.* == none) 2 * n + 2 else to.*);
            to.* = none;
        };
        if (i.op == .call or i.op == .icall or i.op == .ret) {
            const x = l.sets[@intCast(i.k)];
            for (0..virtual) |g| {
                const m = @as(u32, 1) << @intCast(g);
                const to = &ra.live_own[g];
                if (x.def & m != 0) {
                    ra.take(@intCast(g), 2 * n + 1, if (to.* == none) 2 * n + 2 else to.*);
                    to.* = none;
                } else if (x.clobber & m != 0) ra.take(@intCast(g), 2 * n + 1, 2 * n + 2);
                if (x.use & m != 0 and to.* == none) to.* = 2 * n + 1;
            }
        }
        for (rs) |x| if (x.use) {
            const to = ra.liveness(x.r);
            if (to.* == none) to.* = 2 * n + 1;
        };
        for (rs) |x| if (x.r >= virtual) {
            ra.weight[(x.r - virtual) / 2] += gain;
        };
        const sh = shape(i.op);
        if (sh.r and sh.rw and i.r >= virtual) {
            const w = &ra.wants[(i.r - virtual) / 2];
            w[1] += 2 * gain;
            if (i.k != 0) w[2] += 2 * gain;
        }
        if (i.d != none and i.d >= virtual) {
            const w = &ra.wants[(i.d - virtual) / 2];
            switch (i.op) {
                .subi, .sbci, .andi, .ori, .cpi => w[0] += 3 * gain,
                .ldi => if (i.k != 0 or i.sym != none) {
                    w[0] += 3 * gain;
                },
                .addw => {
                    w[0] += 3 * gain;
                    if (i.k >= -63 and i.k <= 63) w[3] += gain;
                },
                else => {},
            }
        }
        if (i.op == .mov) {
            ra.hint(i.d, i.r, gain);
            ra.hint(i.r, i.d, gain);
        }
    }
    fn hint(ra: *Ra, r: R, other: R, gain: f32) void {
        if (r < virtual or other < 2) return;
        const k = r - virtual;
        ra.hints[ra.nhint] = .{ .other = other, .gain = 2 * gain, .next = ra.hint_of[k] };
        ra.hint_of[k] = ra.nhint;
        ra.nhint += 1;
    }

    /// The bits of a word of `occ` that the places from `from` to before `to` have in word `k`.
    fn part(k: usize, from: u32, to: u32) u64 {
        const lo: u64 = if (from / 64 == k) ~@as(u64, 0) << @intCast(from % 64) else ~@as(u64, 0);
        const hi: u64 = if (to / 64 == k) (@as(u64, 1) << @intCast(to % 64)) - 1 else ~@as(u64, 0);
        return lo & hi;
    }
    fn take(ra: *Ra, g: u32, from: u32, to: u32) void {
        const row = ra.occ[ra.words * g ..][0..ra.words];
        for (row[from / 64 .. to / 64 + 1], from / 64..) |*w, k| w.* |= part(k, from, to);
    }
    fn isTaken(ra: *const Ra, g: u32, from: u32, to: u32) bool {
        const row = ra.occ[ra.words * g ..][0..ra.words];
        for (row[from / 64 .. to / 64 + 1], from / 64..) |w, k| if (w & part(k, from, to) != 0) return true;
        return false;
    }
    fn isFree(ra: *const Ra, r: R, g: u32) bool {
        var h = ra.head[r - virtual];
        while (h != none) : (h = ra.seg[h].next) if (ra.isTaken(g, ra.seg[h].from, ra.seg[h].to)) return false;
        return true;
    }
    fn occupy(ra: *Ra, r: R, g: u32) void {
        var h = ra.head[r - virtual];
        while (h != none) : (h = ra.seg[h].next) ra.take(g, ra.seg[h].from, ra.seg[h].to);
    }

    /// Whether some had to go to memory.
    fn assign(ra: *Ra) Error!bool {
        const l = ra.l;
        const list = try l.s.take(u32, l.nu);
        var n: usize = 0;
        for (0..l.nu) |k| {
            var len: u32 = 0;
            for (0..2) |half| {
                var h = ra.head[2 * k + half];
                while (h != none) : (h = ra.seg[h].next) len += ra.seg[h].to - ra.seg[h].from;
            }
            if (len == 0) continue;
            const u = &l.units[k];
            ra.weight[k] = if (u.temp) (if (u.ptr) 4e30 else if (u.wide) 3e30 else 2e30) else ra.weight[k] / @as(f32, @floatFromInt(len));
            list[n] = @intCast(k);
            n += 1;
        }
        std.mem.sortUnstable(u32, list[0..n], ra.weight, struct {
            fn less(w: []const f32, a: u32, b: u32) bool {
                return w[a] > w[b] or (w[a] == w[b] and a < b);
            }
        }.less);
        var touched: u32 = 0;
        var spilled = false;
        for (list[0..n]) |k| {
            const u = l.units[k];
            const r = virtual + 2 * k;
            var best: u8 = nowhere;
            var most: f32 = 0;
            var g: u32 = 2;
            while (g < virtual) : (g += if (u.wide) 2 else 1) {
                if (l.frame and (g == as.y or g == as.y + 1)) continue;
                if (u.ptr and g < as.x) continue;
                if (!ra.isFree(r, g) or (u.wide and !ra.isFree(r + 1, g + 1))) continue;
                const x = ra.worth(k, g, touched);
                if (best == nowhere or x > most) {
                    best = @intCast(g);
                    most = x;
                }
            }
            if (best == nowhere) {
                if (u.temp) return error.Unsupported;
                spilled = true;
                continue;
            }
            ra.got[k] = best;
            ra.occupy(r, best);
            touched |= @as(u32, 1) << @intCast(best);
            if (u.wide) {
                ra.occupy(r + 1, best + 1);
                touched |= @as(u32, 2) << @intCast(best);
            }
        }
        return spilled;
    }
    fn worth(ra: *const Ra, k: u32, g: u32, touched: u32) f32 {
        const wants = &ra.wants[k];
        var x: f32 = 0;
        if (g >= 16) x += wants[0];
        if (g >= as.x) x += wants[1];
        if (g >= as.y) x += wants[2];
        if (g >= 24) x += wants[3];
        // The scarce ones are for who needs them.
        if (g >= as.x and wants[1] == 0) x -= 0.5;
        if (g >= 16 and wants[0] == 0) x -= 0.25;
        // Has to be saved, and is not yet.
        const own = (@as(u32, if (ra.l.units[k].wide) 3 else 1) << @intCast(g)) & call_saved;
        if (own & ~touched != 0) x -= 4;
        for (0..2) |half| {
            var h = ra.hint_of[2 * k + half];
            while (h != none) : (h = ra.hints[h].next) {
                const o = ra.hints[h].other;
                const is: u32 = if (o < virtual) o else at: {
                    const b = ra.got[(o - virtual) / 2];
                    if (b == nowhere) continue;
                    break :at b + (o & 1);
                };
                if (is == g + half) x += ra.hints[h].gain;
            }
        }
        return x;
    }

    /// Puts what got no register in memory, and addresses in registers that can be ones.
    /// False: there was nothing to do. `all`: no value but a short one is an address.
    fn repair(ra: *Ra, all: bool) Error!bool {
        const l = ra.l;
        const old_units = l.nu;
        const homes = try l.s.fill(i32, old_units, -1);
        var changed = false;
        for (0..old_units) |k| if (ra.got[k] == nowhere and (ra.head[2 * k] != none or ra.head[2 * k + 1] != none)) {
            homes[k] = @intCast(l.spill_size);
            l.spill_size += if (l.units[k].wide) 2 else 1;
            changed = true;
        };
        const S = struct {
            ra: *Ra,
            homes: []const i32,
            fn isGone(s: @This(), r: R) bool {
                return r != none and r >= virtual and s.homes[(r - virtual) / 2] >= 0;
            }
            fn isBad(s: @This(), i: *const I, every: bool) bool {
                if (!shape(i.op).rw or i.r < virtual) return false;
                const k = (i.r - virtual) / 2;
                if (s.ra.l.units[k].temp) return false;
                return every or s.ra.got[k] < as.x;
            }
        };
        const s: S = .{ .ra = ra, .homes = homes };
        if (!changed) for (l.list[0..l.n]) |*i| if (i.op != .nop and s.isBad(i, false)) {
            changed = true;
            break;
        };
        if (!changed) return false;

        const to = l.other;
        var n: u32 = 0;
        const W = struct {
            fn put(list: []I, at: *u32, i: I) Error!void {
                if (at.* == list.len) return error.NoSpace;
                list[at.*] = i;
                at.* += 1;
            }
        };
        for (l.order[0..l.no]) |b| {
            const x = &l.blk[b];
            const first = n;
            // The address that the last access had, and where that is now.
            var from: R = none;
            var now: R = none;
            for (l.list[x.first..x.end]) |*i| {
                if (i.op == .nop) continue;
                const sh = shape(i.op);
                var m = i.*;
                const d_gone = sh.d != .none and s.isGone(i.d);
                const r_gone = sh.r and s.isGone(i.r);
                if (i.op == .mov and d_gone != r_gone and (r_gone or i.r >= 2)) {
                    from = none;
                    const g = if (d_gone) i.d else i.r;
                    try W.put(to, &n, .{
                        .op = if (d_gone) .fst else .fld,
                        .d = if (d_gone) i.r else i.d,
                        .k = homes[(g - virtual) / 2] + @as(i32, @intCast(g & 1)),
                        .loc = i.loc,
                    });
                    continue;
                }
                if (r_gone or s.isBad(i, all)) {
                    if (sh.rw and from == i.r) {
                        m.r = now;
                    } else {
                        const t = try l.unit(.{ .wide = sh.rw, .temp = true, .ptr = sh.rw });
                        for (0..@as(u32, if (sh.rw) 2 else 1)) |j| {
                            const h: u32 = @intCast(j);
                            const g = i.r + h;
                            try W.put(to, &n, if (r_gone)
                                .{ .op = .fld, .d = t + h, .k = homes[(g - virtual) / 2] + @as(i32, @intCast(g & 1)), .loc = i.loc }
                            else
                                .{ .op = .mov, .d = t + h, .r = g, .loc = i.loc });
                        }
                        m.r = t;
                        if (sh.rw) {
                            from = i.r;
                            now = t;
                        }
                    }
                }
                if (!sh.rw) from = none;
                if (!d_gone) {
                    try W.put(to, &n, m);
                    continue;
                }
                const width: u32 = if (sh.dw) 2 else 1;
                // Read once, when both operands are one register.
                const same = !sh.dw and !sh.rw and r_gone and i.d == i.r;
                const t = if (same) m.r else try l.unit(.{ .wide = sh.dw, .temp = true });
                m.d = t;
                const at = homes[(i.d - virtual) / 2] + @as(i32, @intCast(i.d & 1));
                if (sh.d != .def and !same) for (0..width) |j| try W.put(to, &n, .{ .op = .fld, .d = t + @as(u32, @intCast(j)), .k = at + @as(i32, @intCast(j)), .loc = i.loc });
                try W.put(to, &n, m);
                if (sh.d != .use) for (0..width) |j| try W.put(to, &n, .{ .op = .fst, .d = t + @as(u32, @intCast(j)), .k = at + @as(i32, @intCast(j)), .loc = i.loc });
            }
            x.first = first;
            x.end = n;
        }
        l.other = l.list;
        l.list = to;
        l.n = n;
        return true;
    }
};

// Output.

/// What an address in an instruction is made of: which byte of it, counted from the lowest.
pub const Item = struct {
    kind: enum {
        plain,
        /// To the block `sym`: brbs, brbc or rjmp, which grows as far as it has to.
        jump,
        /// Of the symbol `sym`.
        call,
        /// ldi with the byte `part`, or lds and sts with both, of the symbol `sym` and `k`.
        sym,
    } = .plain,
    op: as.Op = .nop,
    d: u8 = 0,
    r: u8 = 0,
    k: i32 = 0,
    sym: u32 = none,
    part: u8 = 0,
    loc: u32 = 0,
};
/// How the frame is undone, for a debugger.
pub const Unwind = struct {
    /// The instruction before which it is so.
    at: u32,
    op: Op,

    pub const sp = 32;
    pub const Op = union(enum) {
        /// The caller's stack pointer after the return is `reg` + `off`.
        cfa: struct { reg: u8, off: i32 },
        /// The register is there, from that place on.
        saved: struct { reg: u8, off: i32 },
        remember,
        recall,
    };
};

fn E(comptime Sink: type) type {
    return struct {
        const Self = @This();

        l: *L,
        ra: *Ra,
        sink: Sink,
        loc: u32 = 0,
        /// Registers to give back.
        saved: u32 = 0,
        pushed: i32 = 0,
        /// Bytes of the frame.
        size: i32 = 0,
        to: []u32 = &.{},

        fn item(e: *Self, x: Item) !void {
            var i = x;
            i.loc = e.loc;
            try e.sink.item(i);
        }
        fn two(e: *Self, op: as.Op, d: u32, r: u32) !void {
            try e.item(.{ .op = op, .d = @intCast(d), .r = @intCast(r) });
        }
        fn imm(e: *Self, op: as.Op, d: u32, k: i32) !void {
            try e.item(.{ .op = op, .d = @intCast(d), .k = k });
        }
        fn one(e: *Self, op: as.Op, d: u32) !void {
            try e.imm(op, d, 0);
        }

        fn at(e: *const Self, r: R) u32 {
            return if (r < virtual) r else e.ra.got[(r - virtual) / 2] + (r & 1);
        }

        fn run(e: *Self) !void {
            const l = e.l;
            const conf = l.conf;
            const f = l.f;
            var used: u32 = 0;
            for (f.slots[0..f.ns]) |*x| x.used = x.keep;
            for (l.list[0..l.n]) |*i| {
                switch (i.op) {
                    .call, .icall => {
                        const x = l.sets[@intCast(i.k)];
                        used |= x.def | x.clobber;
                    },
                    .ret => if (conf.kind == .naked) return error.Unsupported,
                    .nop => continue,
                    else => {},
                }
                var buf: [4]Use = undefined;
                for (refs(i, &buf)) |x| if (x.def) {
                    used |= @as(u32, 1) << @intCast(e.at(x.r));
                };
                if (i.at == .slot and i.sym != none and (i.op == .fld or i.op == .fst or i.op == .lea)) f.slots[i.sym].used = true;
            }
            const y_bits = @as(u32, 3) << as.y;
            if (l.frame) {
                if (conf.kind == .naked or used & y_bits != 0) return error.Unsupported;
                used |= y_bits;
            }
            e.saved = switch (conf.kind) {
                .normal => used & call_saved,
                .signal, .interrupt => used & ~@as(u32, 3),
                .naked => 0,
            };
            var size = l.out_size + l.spill_size;
            for (0..ir.Slot.ranks) |rank| for (f.slots[0..f.ns]) |*x| if (x.used and x.rank() == rank) {
                // Nothing here has to stand at a multiple of anything; more than C can ask for is meant.
                if (x.log2_align > 3) return error.Unsupported;
                x.off = 1 + size;
                size += x.size;
                if (size > 0x7000) return error.Unsupported;
            };
            e.size = @intCast(size);

            // Blocks that only go on to another one.
            e.to = try l.s.take(u32, l.nb);
            for (l.order[0..l.no]) |b| {
                var x = b;
                var left: u32 = 64;
                while (left != 0 and x != l.order[0] and e.isEmpty(x)) : (left -= 1) x = l.blk[x].succ[0];
                e.to[b] = if (left == 0) b else x;
            }
            // The register pair Y.
            if (l.frame) {
                f.slots_at = .{ .reg = as.y };
                f.frame_at = .{ .reg = as.y };
            }
            try e.enter();
            for (l.order[0..l.no], 0..) |b, k| {
                if (e.to[b] != b) continue;
                try e.sink.label(b);
                var next: u32 = none;
                for (l.order[k + 1 .. l.no]) |q| if (e.to[q] == q) {
                    next = q;
                    break;
                };
                try e.block(b, next);
            }
        }
        fn isEmpty(e: *const Self, b: u32) bool {
            const x = &e.l.blk[b];
            if (x.end == x.first or e.l.list[x.end - 1].op != .jmp) return false;
            for (e.l.list[x.first .. x.end - 1]) |*i| switch (i.op) {
                .nop => {},
                .mov => if (e.at(i.d) != e.at(i.r)) return false,
                else => return false,
            };
            return true;
        }

        fn returnSize(e: *const Self) i32 {
            return if (e.l.conf.long_pc) 3 else 2;
        }
        fn push(e: *Self, g: u32) !void {
            try e.one(.push, g);
            e.pushed += 1;
            try e.sink.frame(.{ .cfa = .{ .reg = Unwind.sp, .off = e.returnSize() + e.pushed } });
            try e.sink.frame(.{ .saved = .{ .reg = @intCast(g), .off = 1 - e.returnSize() - e.pushed } });
        }
        fn enter(e: *Self) !void {
            const kind = e.l.conf.kind;
            // Two bytes of the return address are what everybody expects.
            if (e.l.conf.long_pc) try e.sink.frame(.{ .cfa = .{ .reg = Unwind.sp, .off = e.returnSize() } });
            if (kind == .interrupt) try e.two(.bset, 0, as.flag.i);
            if (kind == .signal or kind == .interrupt) {
                try e.push(zero_reg);
                try e.push(0);
                try e.imm(.in, 0, as.io.sreg);
                // The status, under the name of no register.
                try e.one(.push, 0);
                e.pushed += 1;
                if (e.l.conf.rampz) {
                    try e.imm(.in, 0, as.io.rampz);
                    try e.one(.push, 0);
                    e.pushed += 1;
                }
                try e.sink.frame(.{ .cfa = .{ .reg = Unwind.sp, .off = e.returnSize() + e.pushed } });
                try e.two(.eor, zero_reg, zero_reg);
            }
            for (0..virtual) |g| if ((e.saved >> @intCast(g)) & 1 != 0) try e.push(@intCast(g));
            if (!e.l.frame) return;
            try e.imm(.in, as.y, as.io.spl);
            try e.imm(.in, as.y + 1, as.io.sph);
            try e.addWord(as.y, -e.size);
            if (e.size != 0) try e.setStack();
            try e.sink.frame(.{ .cfa = .{ .reg = as.y, .off = e.size + e.pushed + e.returnSize() } });
        }
        /// SP <- Y, with no interrupt between the halves.
        fn setStack(e: *Self) !void {
            try e.imm(.in, 0, as.io.sreg);
            try e.two(.bclr, 0, as.flag.i);
            try e.imm(.out, as.y + 1, as.io.sph);
            try e.imm(.out, 0, as.io.sreg);
            try e.imm(.out, as.y, as.io.spl);
        }
        fn leave(e: *Self) !void {
            const kind = e.l.conf.kind;
            try e.sink.frame(.remember);
            if (e.l.frame and e.size != 0) {
                try e.addWord(as.y, e.size);
                try e.setStack();
            }
            if (e.l.frame) try e.sink.frame(.{ .cfa = .{ .reg = Unwind.sp, .off = e.pushed + e.returnSize() } });
            var g: u32 = virtual;
            while (g > 0) {
                g -= 1;
                if ((e.saved >> @intCast(g)) & 1 != 0) try e.one(.pop, g);
            }
            if (kind == .signal or kind == .interrupt) {
                if (e.l.conf.rampz) {
                    try e.one(.pop, 0);
                    try e.imm(.out, 0, as.io.rampz);
                }
                try e.one(.pop, 0);
                try e.imm(.out, 0, as.io.sreg);
                try e.one(.pop, 0);
                try e.one(.pop, zero_reg);
                try e.one(.reti, 0);
            } else try e.one(.ret, 0);
            try e.sink.frame(.recall);
        }

        /// The pair at `d` += k. Loses the flags.
        fn addWord(e: *Self, d: u32, k: i32) !void {
            if (k == 0) return;
            if (d >= 24 and k >= -63 and k <= 63) return e.imm(if (k > 0) .adiw else .sbiw, d, if (k > 0) k else -k);
            const m: u16 = @truncate(@as(u32, @bitCast(-k)));
            try e.small(.subi, d, m & 0xff);
            try e.small(.sbci, d + 1, m >> 8);
        }
        /// An operation with a constant, on any register. Keeps the flags that it does not make itself.
        fn small(e: *Self, op: X, d: u32, k: i32) !void {
            // With the constant, and with a register.
            const both: [2]as.Op = switch (op) {
                .ldi => .{ .ldi, .mov },
                .subi => .{ .subi, .sub },
                .sbci => .{ .sbci, .sbc },
                .andi => .{ .andi, .@"and" },
                .ori => .{ .ori, .@"or" },
                else => .{ .cpi, .cp },
            };
            if (d >= 16) return e.imm(both[0], d, k & 0xff);
            if (k & 0xff == 0) return e.two(both[1], d, zero_reg);
            const other = 31;
            try e.two(.mov, 0, other);
            try e.imm(.ldi, other, k & 0xff);
            try e.two(both[1], d, other);
            try e.two(.mov, other, 0);
        }

        fn block(e: *Self, b: u32, next: u32) !void {
            const l = e.l;
            const x = l.blk[b];
            var n = x.first;
            while (n < x.end) {
                const i = &l.list[n];
                if (i.loc != 0) e.loc = i.loc;
                switch (i.op) {
                    .ld, .st => n = try e.through(n, x.end),
                    .fld, .fst => n = try e.framed(n, x.end),
                    .mov => n = try e.move(n, x.end),
                    else => {
                        try e.inst(i, x.succ, next);
                        n += 1;
                    },
                }
            }
        }
        fn move(e: *Self, n: u32, end: u32) !u32 {
            const list = e.l.list;
            const d = e.at(list[n].d);
            const r = e.at(list[n].r);
            if (d == r) return n + 1;
            if (e.l.conf.movw and d & 1 == r & 1) {
                var k = n + 1;
                while (k < end and (list[k].op == .nop or (list[k].op == .mov and e.at(list[k].d) == e.at(list[k].r)))) k += 1;
                if (k < end and list[k].op == .mov and e.at(list[k].d) == d ^ 1 and e.at(list[k].r) == r ^ 1) {
                    try e.two(.movw, d & ~@as(u32, 1), r & ~@as(u32, 1));
                    return k + 1;
                }
            }
            try e.two(.mov, d, r);
            return n + 1;
        }
        /// Loads and stores through one address: it moves along where a distance does not reach,
        /// and comes back if somebody still needs it.
        fn through(e: *Self, n: u32, limit: u32) !u32 {
            const l = e.l;
            const first = &l.list[n];
            const p = e.at(first.r);
            var last = n;
            while (last + 1 < limit and (l.list[last + 1].op == .ld or l.list[last + 1].op == .st) and l.list[last + 1].r == first.r) last += 1;
            var moved: i32 = 0;
            for (n..last + 1) |k| {
                const i = &l.list[k];
                const store = i.op == .st;
                var g = e.at(i.d);
                const far = if (p == as.x) i.k != moved else i.k - moved < 0 or i.k - moved > 63;
                if (store and g & ~@as(u32, 1) == p and (far or moved != 0)) {
                    // The address itself, as it was.
                    try e.addWord(p, -moved);
                    moved = 0;
                    try e.two(.mov, 0, g);
                    g = 0;
                }
                if (p == as.x) {
                    try e.addWord(p, i.k - moved);
                    moved = i.k;
                    if (k < last and l.list[k + 1].k == i.k + 1 and g & ~@as(u32, 1) != p) {
                        try e.two(if (store) .st_inc else .ld_inc, g, p);
                        moved += 1;
                    } else try e.two(if (store) .st_x else .ld_x, g, p);
                    continue;
                }
                if (i.k - moved < 0 or i.k - moved > 63) {
                    try e.addWord(p, i.k - moved);
                    moved = i.k;
                }
                try e.item(.{ .op = if (store) .std else .ldd, .d = @intCast(g), .r = @intCast(p), .k = i.k - moved });
            }
            const z = &l.list[last];
            const gone = z.op == .ld and e.at(z.d) & ~@as(u32, 1) == p;
            if (!gone and (e.isAlive(p, last) or e.isAlive(p + 1, last))) try e.addWord(p, -moved);
            return last + 1;
        }
        /// Behind the instruction `n`.
        fn isAlive(e: *const Self, g: u32, n: u32) bool {
            return e.ra.isTaken(g, 2 * n + 1, 2 * n + 2);
        }

        fn distance(e: *const Self, i: *const I) i32 {
            const l = e.l;
            // Behind the frame, the saved registers and the free byte that SP points to.
            const above = e.size + e.pushed;
            return i.k + switch (i.at) {
                .out => 1,
                .spill => 1 + @as(i32, @intCast(l.out_size)),
                .slot => @as(i32, @intCast(l.f.slots[i.sym].off)),
                .in => above + e.returnSize() + 1,
                // The upper byte first.
                .ret => above + e.returnSize() - 2 * i.k,
                .frame => 0,
            };
        }
        fn framed(e: *Self, n: u32, limit: u32) !u32 {
            const l = e.l;
            var last = n;
            var far = false;
            var keep = false;
            var k = n;
            while (k < limit and (l.list[k].op == .fld or l.list[k].op == .fst)) : (k += 1) {
                last = k;
                if (e.distance(&l.list[k]) > 63) far = true;
                if (l.list[k].at == .spill) keep = true;
            }
            if (far and keep) {
                try e.one(.push, 0);
                try e.imm(.in, 0, as.io.sreg);
                try e.one(.push, 0);
            }
            var moved: i32 = 0;
            for (n..last + 1) |j| {
                const i = &l.list[j];
                const off = e.distance(i);
                if (off - moved < 0 or off - moved > 63) {
                    try e.addWord(as.y, off - moved);
                    moved = off;
                }
                try e.item(.{ .op = if (i.op == .fst) .std else .ldd, .d = @intCast(e.at(i.d)), .r = as.y, .k = off - moved });
            }
            try e.addWord(as.y, -moved);
            if (far and keep) {
                try e.one(.pop, 0);
                try e.imm(.out, 0, as.io.sreg);
                try e.one(.pop, 0);
            }
            return last + 1;
        }

        fn jumpTo(e: *Self, b: u32) !void {
            try e.item(.{ .kind = .jump, .op = .rjmp, .sym = b });
        }
        fn inst(e: *Self, i: *const I, succ: [2]u32, next: u32) !void {
            const d = if (i.d == none) 0 else e.at(i.d);
            const r = if (i.r == none) 0 else e.at(i.r);
            switch (i.op) {
                .nop, .dead => {},
                .add => try e.two(.add, d, r),
                .adc => try e.two(.adc, d, r),
                .sub => try e.two(.sub, d, r),
                .sbc => try e.two(.sbc, d, r),
                .@"and" => try e.two(.@"and", d, r),
                .@"or" => try e.two(.@"or", d, r),
                .eor => try e.two(.eor, d, r),
                .cp => try e.two(.cp, d, r),
                .cpc => try e.two(.cpc, d, r),
                .mul => try e.two(.mul, d, r),
                .fill => try e.two(.sbc, d, d),
                .clr1 => try e.two(.eor, zero_reg, zero_reg),
                .com => try e.one(.com, d),
                .neg => try e.one(.neg, d),
                .swap => try e.one(.swap, d),
                .inc => try e.one(.inc, d),
                .dec => try e.one(.dec, d),
                .asr => try e.one(.asr, d),
                .lsr => try e.one(.lsr, d),
                .ror => try e.one(.ror, d),
                .subi, .sbci, .andi, .ori, .cpi => try e.small(i.op, d, i.k),
                .ldi => {
                    if (i.sym == none) return e.small(.ldi, d, i.k);
                    var x: Item = .{ .kind = .sym, .op = .ldi, .d = @intCast(d), .sym = i.sym, .k = i.k, .part = i.part };
                    if (d >= 16) return e.item(x);
                    x.d = 31;
                    try e.two(.mov, 0, 31);
                    try e.item(x);
                    try e.two(.mov, d, 31);
                    try e.two(.mov, 31, 0);
                },
                .addw => try e.addWord(d, i.k),
                .lds, .sts => {
                    const op: as.Op = if (i.op == .lds) .lds else .sts;
                    try e.item(.{ .kind = if (i.sym == none) .plain else .sym, .op = op, .d = @intCast(d), .sym = i.sym, .k = i.k });
                },
                .in => try e.imm(.in, d, i.k),
                .out => try e.imm(.out, d, i.k),
                .cli => try e.two(.bclr, 0, as.flag.i),
                .lea => {
                    if (e.l.conf.movw) try e.two(.movw, d, as.y) else {
                        try e.two(.mov, d, as.y);
                        try e.two(.mov, d + 1, as.y + 1);
                    }
                    try e.addWord(d, e.distance(i));
                },
                .call => try e.item(.{ .kind = .call, .op = .call, .sym = i.sym }),
                .icall => if (e.l.conf.long_pc) {
                    try e.imm(.out, zero_reg, as.io.eind);
                    try e.one(.eicall, 0);
                } else try e.one(.icall, 0),
                .jmp => if (e.to[succ[0]] != next) try e.jumpTo(e.to[succ[0]]),
                .brcc, .brbit => {
                    const s0 = e.to[succ[0]];
                    const s1 = e.to[succ[1]];
                    if (s0 == s1) {
                        if (s0 != next) try e.jumpTo(s0);
                        return;
                    }
                    const turned = s0 == next;
                    const target = if (turned) s1 else s0;
                    if (i.op == .brcc) {
                        const c = if (turned) i.cc.invert() else i.cc;
                        try e.item(.{ .kind = .jump, .op = if (c.isSet()) .brbs else .brbc, .r = c.bit(), .sym = target });
                    } else {
                        // Over the jump, if it is not so.
                        const set = (i.part != 0) != turned;
                        try e.two(if (set) .sbrc else .sbrs, d, @intCast(i.k));
                        try e.jumpTo(target);
                    }
                    if (!turned and s1 != next) try e.jumpTo(s1);
                },
                .ret => try e.leave(),
                .trap => {
                    try e.two(.bclr, 0, as.flag.i);
                    try e.one(.@"break", 0);
                    try e.imm(.rjmp, 0, -1);
                },
                .mov, .ld, .st, .fld, .fst => return error.Unsupported, // `block` has them
            }
        }
    };
}

/// A sink that makes machine code. Symbols and jumps too far for `rjmp` are left to the caller:
/// `refs` says where they are.
pub const Code = struct {
    m: []Item,
    n: u32 = 0,
    /// Where each item begins, and the end; as long as `m` and one more.
    at: []u32,
    /// Bytes of each item.
    size: []u16,
    /// Of each block its first item; `none` at first.
    labels: []u32,
    bytes: []u8,
    len: u32 = 0,
    refs: []Ref,
    nr: usize = 0,
    /// The processor has jmp and call.
    far: bool = true,
    /// Bytes that a call of each symbol takes, for as many as there are; 0xffff: a call of the
    /// processor.
    each_call: []const u16 = &.{},
    /// Room for what `Unwind` says; empty: nobody asks.
    unwind: []Unwind = &.{},
    nu: usize = 0,

    /// `m`: `kind` is `.sym`, `.call` or `.jump`: of jmp then, whose second word is the place `to`.
    pub const Ref = struct { at: u32, size: u16, m: Item, to: u32 = 0 };

    pub fn frame(p: *Code, op: Unwind.Op) Error!void {
        if (p.unwind.len == 0) return;
        if (p.nu == p.unwind.len) return error.NoSpace;
        p.unwind[p.nu] = .{ .at = p.n, .op = op };
        p.nu += 1;
    }
    pub fn label(p: *Code, b: u32) Error!void {
        if (b >= p.labels.len) return error.NoSpace;
        p.labels[b] = p.n;
    }
    pub fn item(p: *Code, m: Item) Error!void {
        if (p.n == p.m.len) return error.NoSpace;
        p.m[p.n] = m;
        p.n += 1;
    }

    fn target(p: *const Code, m: *const Item) Error!u32 {
        const to = p.labels[m.sym];
        if (to > p.n) return error.Unsupported; // a block that was never printed
        return p.at[to];
    }
    /// Words from behind an instruction that ends at `end`.
    fn distance(to: u32, end: u32) i32 {
        return @divExact(@as(i32, @intCast(to)) - @as(i32, @intCast(end)), 2);
    }
    /// The size a jump needs at its present place.
    fn needed(p: *const Code, k: usize) Error!u16 {
        const m = &p.m[k];
        const to = try p.target(m);
        const from = p.at[k];
        const plain = m.op == .rjmp;
        const words = distance(to, from + 2);
        if (as.fits(words, if (plain) 12 else 7)) return 2;
        if (!plain and as.fits(distance(to, from + 4), 12)) return 4;
        if (!p.far) return error.Unsupported; // more than the processor's whole memory
        return if (plain) 4 else 6;
    }
    pub fn finish(p: *Code) Error!void {
        const list = p.m[0..p.n];
        if (p.at.len <= list.len or p.size.len < list.len) return error.NoSpace;
        for (list, p.size[0..p.n]) |*m, *size| size.* = switch (m.kind) {
            .plain, .sym => if (m.op.isLong()) 4 else 2,
            .jump => 2,
            .call => size: {
                const own: u16 = if (m.sym < p.each_call.len) p.each_call[m.sym] else none16;
                break :size if (own != none16) own else if (p.far) 4 else 2;
            },
        };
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
            for (list, 0..) |*m, k| if (m.kind == .jump) {
                const size = try p.needed(k);
                if (size <= p.size[k]) continue;
                p.size[k] = size;
                again = true;
            };
        }
        if (p.at[p.n] > p.bytes.len) return error.NoSpace;
        p.len = 0;
        for (list, 0..) |*m, k| {
            const size = p.size[k];
            const from = p.at[k];
            switch (m.kind) {
                .plain => try p.word(.{ .op = m.op, .d = m.d, .r = m.r, .k = m.k }),
                .sym => {
                    try p.ref(.{ .at = from, .size = size, .m = m.* });
                    try p.word(.{ .op = m.op, .d = m.d });
                },
                .call => {
                    try p.ref(.{ .at = from, .size = size, .m = m.* });
                    @memset(p.bytes[p.len..][0..size], 0);
                    p.len += size;
                },
                .jump => {
                    const to = try p.target(m);
                    const plain = m.op == .rjmp;
                    if (!plain and size > 2) try p.word(.{ .op = if (m.op == .brbs) .brbc else .brbs, .r = m.r, .k = (size - 2) / 2 });
                    if (!plain and size == 2) {
                        try p.word(.{ .op = m.op, .r = m.r, .k = distance(to, from + 2) });
                    } else if (size == @as(u16, if (plain) 2 else 4)) {
                        try p.word(.{ .op = .rjmp, .k = distance(to, from + size) });
                    } else {
                        try p.ref(.{ .at = p.len, .size = 4, .m = m.*, .to = to });
                        try p.word(.{ .op = .jmp });
                    }
                },
            }
        }
    }
    const none16 = 0xffff;
    fn ref(p: *Code, r: Ref) Error!void {
        if (p.nr == p.refs.len) return error.NoSpace;
        p.refs[p.nr] = r;
        p.nr += 1;
    }
    fn word(p: *Code, m: as.M) Error!void {
        const w = as.encode(m) catch return error.Unsupported;
        for (w.slice()) |x| {
            std.mem.writeInt(u16, p.bytes[p.len..][0..2], x, .little);
            p.len += 2;
        }
    }
};

test "AVR: branches reach" {
    const S = struct {
        var m: [6000]Item = undefined;
        var at: [6001]u32 = undefined;
        var size: [6000]u16 = undefined;
        var bytes: [16000]u8 = undefined;
    };
    var room: [8]Code.Ref = undefined;
    for ([_]u32{ 1, 61, 62, 63, 64, 2040, 2045, 2046, 2047, 2048, 5000 }) |n| {
        var labels = @as([3]u32, @splat(none));
        var p: Code = .{ .m = &S.m, .at = &S.at, .size = &S.size, .labels = &labels, .bytes = &S.bytes, .refs = &room };
        try p.label(0);
        try p.item(.{ .kind = .jump, .op = .brbs, .r = as.flag.z, .sym = 2 });
        for (0..n) |_| try p.item(.{ .op = .add, .d = 4, .r = 5 });
        try p.item(.{ .kind = .jump, .op = .rjmp, .sym = 0 });
        try p.label(2);
        try p.item(.{ .op = .ret });
        try p.finish();
        try std.testing.expectEqual(p.at[p.n], p.len);
        // The branch or what stands for it ends where the loop goes on.
        const word = struct {
            fn at(k: usize) as.M {
                return as.decode(&.{ std.mem.readInt(u16, S.bytes[2 * k ..][0..2], .little), 0 }).?;
            }
        };
        const first = word.at(0);
        switch (p.size[0]) {
            2 => {
                try std.testing.expectEqual(as.Op.brbs, first.op);
                try std.testing.expectEqual(@as(i32, @intCast((p.at[p.n - 1] - 2) / 2)), first.k);
            },
            4 => {
                try std.testing.expectEqual(as.Op.brbc, first.op);
                try std.testing.expectEqual(@as(i32, 1), first.k);
                try std.testing.expectEqual(@as(i32, @intCast((p.at[p.n - 1] - 4) / 2)), word.at(1).k);
            },
            else => {
                try std.testing.expectEqual(@as(i32, 2), first.k);
                try std.testing.expectEqual(as.Op.jmp, word.at(1).op);
                try std.testing.expectEqual(p.at[p.n - 1], room[0].to);
            },
        }
        try std.testing.expectEqual(n <= 62, p.size[0] == 2);
    }
}
