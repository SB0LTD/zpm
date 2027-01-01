//! The last step: machine instructions, in order, handed to the caller's `sink`. The caller
//! encodes them (or turns them into its own form); jumps name blocks, symbols name the
//! caller's `aux` numbers.

const std = @import("std");
const ir = @import("ir.sig");
const ra = @import("regalloc.sig");
const select = @import("select.sig");
const variables = @import("variables.sig");
const x86_vector = @import("x86_vector.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const none = ir.none;
const placement = @import("placement.sig");

pub const Op = enum(u8) {
    // general: d <- b, or d <- d op b; ty is the width
    mov, // reg <- reg, imm or mem; mem <- reg or imm (store)
    store, // mem b <- reg a, or imm
    lea,
    lea_sym, // aux: symbol, imm: offset (0)
    movzx, // from: the narrow type
    movsx,
    add,
    sub,
    @"and",
    @"or",
    xor,
    imul,
    imul3, // d <- b * imm
    cmp, // a, b
    @"test",
    shl, // d <- d shl b (imm or cl)
    shr,
    sar,
    ror, // d <- d turned right by b (imm or cl)
    shlx, // d <- a shl b
    shrx,
    sarx,
    neg,
    not,
    bswap,
    mul_hi, // rdx:rax <- rax * a
    imul_hi,
    cdq, // rdx <- sign of rax
    div,
    idiv,
    lzcnt,
    tzcnt,
    popcnt,
    setcc,
    cmov,
    xchg, // a, d
    xchg_mem, // d <-> b
    xadd_mem, // d <- b, b <- b + d
    cas_mem, // b <- a if b is rax; rax <- b
    mfence,
    // control
    jmp, // aux: block
    jcc,
    call_sym,
    call_reg,
    ret, // the epilogue; imm 1: then a jump to the symbol aux, 2: to the address in a
    ud2,
    endbr, // a target of indirect branches
    /// A jump to the instruction `jump_entry` number a (all 64 bits) of those that follow, imm in
    /// all. They are in no other's way: control never runs into one.
    jump_table,
    jump_entry, // aux: block
    // vector registers; ty is the shape
    fmov, // reg <- reg
    fload,
    fstore, // mem b <- a
    gp_to_sse, // ty: the general type
    sse_to_gp,
    fadd, // d <- a op b (without AVX a is d)
    fsub,
    fmul,
    fdiv,
    fmin,
    fmax,
    fand,
    fxor,
    fsqrt,
    fround, // imm: mode
    fma213, // d <- d * a + b; imm 1: -(d * a) + b, 2: d * a - b, 3: -(d * a) - b
    fcmp, // ucomis a, b
    cvt_int_float, // from: general type
    cvt_float_int, // from: float type
    cvt_float, // from: float type
    vadd, // integer lanes
    vsub,
    vmul,
    vand,
    vor,
    vxor,
    vshl,
    vshr,
    vsar,
    vmins,
    vmaxs,
    vminu,
    vmaxu,
    vcmpeq, // d <- all bits of each lane where a op b, else none
    vcmpgt,
    vcmp, // the same for floats; imm: 0 equal, 1 less, 2 less or equal
    vandn, // d <- ~a & b
    vblend, // d <- b where the register imm is set, else a (AVX)
    vbits, // general register d <- the top bit of each lane of a, whose type is `from`: never of 16 bits
    vpack, // d <- the 8 lanes of 16 bits of a, then those of b, as 8 bits with a sign
    splat, // d <- lowest lane of a
    extract_half, // d <- upper 16 bytes of a
    shuffle, // d <- a shuffled by imm (pshufd)
    lengthen, // d <- the lowest lanes of b, of type `from`, made as long as those of ty; imm 1: with the sign
    unpack, // d <- a's and b's lower lanes in turns (16 bytes)
    zero,
    vpairs, // d <- the sums of two neighbours of the products of the 16-bit lanes of a and b (pmaddwd)
    bytes, // instructions as `M.bytes`, which is there only during the call; aux names them (x86_vector.Which)
};

pub const Mem = struct { base: u8 = ra.no_reg, index: u8 = ra.no_reg, scale: u8 = 0, disp: i32 = 0 };
pub const Arg = union(enum) { none, reg: u8, imm: i64, mem: Mem };

pub const M = struct {
    op: Op,
    ty: Ty = .i64,
    from: Ty = .void,
    cc: ir.Cc = .eq,
    /// cc is about floats: equality needs the parity flag too.
    float: bool = false,
    d: u8 = ra.no_reg,
    a: u8 = ra.no_reg,
    b: Arg = .none,
    imm: i64 = 0,
    aux: u32 = none,
    loc: u32 = 0,
    bytes: ?*const x86_vector.Bytes = null,
};

pub const Frame = struct {
    size: u32,
    /// Alignment to force on the stack pointer; 0: it is right already.
    realign: u32,
    saved_gp: u32,
    /// `size` when nothing but the return address and the saved registers is above, without the
    /// frame pointer that `size` counts with.
    bare: u32 = 0,
};

/// Something of the caller's stack is found from the frame pointer, or the program asks for it.
pub fn namesFrame(f: *const Func) bool {
    for (f.blocks[0..f.nb]) |*b| {
        var v = b.first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            switch (i.op) {
                .frame => return true,
                .param => if (@as(ir.Loc, @bitCast(i.aux)).kind == .stack) return true,
                .ret => {
                    const to = f.rets(v);
                    var k: usize = 1;
                    while (k < to.len) : (k += 2) if (@as(ir.Loc, @bitCast(to[k])).kind == .stack) return true;
                },
                else => {},
            }
        }
    }
    return false;
}
/// The stack pointer has to be right for something that is called.
pub fn hasCall(f: *const Func) bool {
    for (f.insts[0..f.n]) |*i| switch (i.op) {
        .call, .memcpy, .memmove, .memset => return true,
        else => {},
    };
    return false;
}

pub const Config = struct {
    regs: ra.Config,
    feat: select.Features,
    /// Alignment of the stack pointer where this function is called, and what its calls need.
    in_align: u32,
    call_align: u32,
    /// The function moves the stack pointer itself (alloca, arrays of variable length): its slots
    /// are found from the frame pointer. overalign.sig sees to those that ask for more than `in_align`.
    dynamic: bool = false,
    /// Bytes the sink reserves between the saved registers and the frame, a multiple of 16.
    extra: u32 = 0,
    /// Landing pads begin with `endbr`, and so does what follows a call if it may return again
    /// (`twice`). The sink writes the one at the function's beginning, and its jump tables need none.
    landing: bool = false,
    twice: bool = false,
};

pub const Place = union(enum) { reg: u8, mem: Mem, imm: i64, addr: Mem };
pub const Move = struct { d: Place, s: Place, ty: Ty, done: bool = false };

fn E(comptime Sink: type) type {
    return struct {
        const Self = @This();
        f: *Func,
        r: *const ra.Result,
        conf: Config,
        sink: Sink,
        moves: []Move,
        nm: usize = 0,
        loc: u32 = 0,
        frame: Frame,
        cursor: variables.Cursor = .{},

        pub fn point(e: *Self, n: u32, less: bool) !void {
            if (comptime variables.knowsPoints(Sink)) try e.sink.point(n, less);
        }
        fn out(e: *Self, m0: M) !void {
            try e.cursor.out(e);
            var m = m0;
            m.loc = e.loc;
            try e.sink.inst(m);
        }
        fn reg(e: *Self, v: V) Error!u8 {
            if (v == none) return ra.no_reg;
            const g = e.r.reg[v];
            if (g == ra.no_reg) return error.Unsupported;
            return g;
        }
        fn slotMem(e: *Self, slot: u32, off: i64) Mem {
            if (e.conf.dynamic) {
                const below = @as(i64, e.frame.size) + e.conf.extra + 8 * @as(i64, @popCount(e.frame.saved_gp));
                return .{ .base = ra.rbp, .disp = @intCast(@as(i64, e.f.slots[slot].off) + off - below) };
            }
            return .{ .base = ra.rsp, .disp = @intCast(@as(i64, e.f.slots[slot].off) + off) };
        }
        /// [a + (b << scale) + imm]
        fn address(e: *Self, a: V, b: V, scale: u8, imm: i64) Error!Mem {
            const d = &e.f.insts[a];
            var m: Mem = undefined;
            if (d.op == .slot) {
                m = e.slotMem(d.aux, d.imm + imm);
            } else m = .{ .base = try e.reg(a), .disp = std.math.cast(i32, imm) orelse return error.Unsupported };
            if (b != none) {
                m.index = try e.reg(b);
                m.scale = scale;
            }
            return m;
        }
        /// Operand b of a two-operand instruction.
        fn right(e: *Self, i: *const ir.Inst) Error!Arg {
            if (i.flags.mem) return .{ .mem = try e.address(i.b, i.c, i.scale, i.imm) };
            if (i.b == none) return .{ .imm = i.imm };
            return .{ .reg = try e.reg(i.b) };
        }
        fn w32(ty: Ty) Ty {
            return if (ty == .i64) .i64 else .i32;
        }
        fn copy(e: *Self, ty: Ty, d: u8, s: u8) !void {
            if (d == s) return;
            if (d >= 16) return e.out(.{ .op = .fmov, .ty = ty, .d = d, .b = .{ .reg = s } });
            try e.out(.{ .op = .mov, .ty = w32(ty), .d = d, .b = .{ .reg = s } });
        }

        // Parallel copies.
        fn move(e: *Self, d: Place, v: V, ty: Ty) Error!void {
            const i = &e.f.insts[v];
            var s: Place = undefined;
            if (i.op == .slot) {
                s = .{ .addr = e.slotMem(i.aux, i.imm) };
            } else if (e.r.reg[v] != ra.no_reg) {
                s = .{ .reg = e.r.reg[v] };
            } else if (e.r.slot[v] != none) {
                s = .{ .mem = e.slotMem(e.r.slot[v], 0) };
            } else if (i.op == .iconst) {
                s = .{ .imm = i.imm };
            } else return error.Unsupported;
            try e.push(d, s, ty);
        }
        fn push(e: *Self, d: Place, s: Place, ty: Ty) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = ty };
            e.nm += 1;
        }
        fn one(e: *Self, m: Move) !void {
            switch (m.d) {
                .reg => |d| switch (m.s) {
                    .reg => |s| try e.copy(m.ty, d, s),
                    .imm => |x| if (d >= 16)
                        try e.out(.{ .op = .zero, .ty = m.ty, .d = d })
                    else if (x == 0)
                        // Copies are never made between flags and their user.
                        try e.out(.{ .op = .xor, .ty = .i32, .d = d, .b = .{ .reg = d } })
                    else
                        try e.out(.{ .op = .mov, .ty = m.ty, .d = d, .b = .{ .imm = x } }),
                    .mem => |x| if (d >= 16)
                        try e.out(.{ .op = .fload, .ty = m.ty, .d = d, .b = .{ .mem = x } })
                    else if (m.ty.size() < 4)
                        try e.out(.{ .op = .movzx, .ty = .i32, .from = m.ty, .d = d, .b = .{ .mem = x } })
                    else
                        try e.out(.{ .op = .mov, .ty = m.ty, .d = d, .b = .{ .mem = x } }),
                    .addr => |x| try e.out(.{ .op = .lea, .ty = .i64, .d = d, .b = .{ .mem = x } }),
                },
                .mem => |d| switch (m.s) {
                    .reg => |s| try e.out(.{ .op = if (s >= 16) .fstore else .store, .ty = m.ty, .a = s, .b = .{ .mem = d } }),
                    .imm => |x| try e.out(.{ .op = .store, .ty = m.ty, .b = .{ .mem = d }, .imm = x }),
                    .mem => |x| {
                        if (m.ty.size() < 4) {
                            // Exactly its bytes: a stack argument has neighbours.
                            try e.out(.{ .op = .movzx, .ty = .i32, .from = m.ty, .d = ra.scratch_gp, .b = .{ .mem = x } });
                            return e.out(.{ .op = .store, .ty = m.ty, .a = ra.scratch_gp, .b = .{ .mem = d } });
                        }
                        if (e.conf.regs.general) {
                            const it = w32(m.ty);
                            try e.out(.{ .op = .mov, .ty = it, .d = ra.scratch_two, .b = .{ .mem = x } });
                            return e.out(.{ .op = .store, .ty = it, .a = ra.scratch_two, .b = .{ .mem = d } });
                        }
                        const ty: Ty = if (m.ty.isVec()) m.ty else if (m.ty.size() == 8) .f64 else .f32;
                        try e.out(.{ .op = .fload, .ty = ty, .d = ra.scratch_mem, .b = .{ .mem = x } });
                        try e.out(.{ .op = .fstore, .ty = ty, .a = ra.scratch_mem, .b = .{ .mem = d } });
                    },
                    .addr => |x| {
                        try e.out(.{ .op = .lea, .ty = .i64, .d = ra.scratch_gp, .b = .{ .mem = x } });
                        try e.out(.{ .op = .store, .ty = .i64, .a = ra.scratch_gp, .b = .{ .mem = d } });
                    },
                },
                else => return error.Unsupported,
            }
        }
        fn flush(e: *Self) !void {
            return parallel(e, 16);
        }
        fn temp(_: *Self, sse: bool) u8 {
            return if (sse) ra.scratch_sse else ra.scratch_gp;
        }
        fn exchange(e: *Self, x: u8, y: u8) !bool {
            try e.out(.{ .op = .xchg, .ty = .i64, .d = x, .a = y });
            return true;
        }
        /// Exchanges two places of which one or both are in memory, where no vector register may help.
        pub fn swap(e: *Self, x: Place, y: Place, ty: Ty) !bool {
            if (!e.conf.regs.general or ty.size() < 4) return false;
            const it = w32(ty);
            if (x == .mem and y == .mem) {
                try e.out(.{ .op = .mov, .ty = it, .d = ra.scratch_two, .b = .{ .mem = x.mem } });
                try e.out(.{ .op = .xchg_mem, .ty = it, .d = ra.scratch_two, .b = .{ .mem = y.mem } });
                try e.out(.{ .op = .store, .ty = it, .a = ra.scratch_two, .b = .{ .mem = x.mem } });
                return true;
            }
            const g = if (x == .reg) x.reg else if (y == .reg) y.reg else return false;
            const m = if (x == .mem) x.mem else if (y == .mem) y.mem else return false;
            try e.out(.{ .op = .xchg_mem, .ty = it, .d = g, .b = .{ .mem = m } });
            return true;
        }
        fn place(e: *Self, v: V) ?Place {
            if (e.r.reg[v] != ra.no_reg) return .{ .reg = e.r.reg[v] };
            if (e.r.slot[v] != none) return .{ .mem = e.slotMem(e.r.slot[v], 0) };
            return null;
        }

        /// Brings (value, location) pairs to their places; the last step is left to `flush`. Those
        /// in memory first: a copy to memory may need the register of an indirect call's target.
        fn places(e: *Self, pairs: []const u32, base: u8, off: i32) !void {
            for (0..2) |regs| {
                var k: usize = 0;
                while (k < pairs.len) : (k += 2) {
                    const loc: ir.Loc = @bitCast(pairs[k + 1]);
                    if ((loc.kind == .stack) != (regs == 0)) continue;
                    const ty = e.f.insts[pairs[k]].ty;
                    if (regs == 0)
                        try e.move(.{ .mem = .{ .base = base, .disp = off + @as(i32, @intCast(loc.n)) } }, pairs[k], ty)
                    else
                        try e.move(.{ .reg = ra.locReg(pairs[k + 1]) }, pairs[k], spillTy(ty));
                }
                if (regs == 0) try e.flush();
            }
        }

        /// The copies that phis of `t` want on the edge from `b`.
        fn edge(e: *Self, b: B, t: B) Error!void {
            const f = e.f;
            var k: usize = 0;
            for (f.preds(t), 0..) |q, j| if (q == b) {
                k = j;
            };
            var v = f.blocks[t].first;
            while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                try e.move(p, f.inputs(v)[k], spillTy(f.insts[v].ty));
            }
        }

        fn binary(e: *Self, op: Op, i: *const ir.Inst, d: u8) !void {
            const ty = w32(i.ty);
            var a = try e.reg(i.a);
            var b = try e.right(i);
            if (b == .reg and b.reg == d and d != a) {
                if (!i.op.commutes()) return error.Unsupported;
                b = .{ .reg = a };
                a = d;
            }
            try e.copy(ty, d, a);
            try e.out(.{ .op = op, .ty = ty, .d = d, .b = b });
        }
        fn fbinary(e: *Self, op: Op, i: *const ir.Inst, d: u8) !void {
            var a = try e.reg(i.a);
            var b = try e.right(i);
            if (b == .imm) return error.Unsupported;
            if (!e.conf.feat.avx) {
                if (b == .reg and b.reg == d and d != a) {
                    if (!i.op.commutes()) return error.Unsupported;
                    b = .{ .reg = a };
                    a = d;
                }
                try e.copy(i.ty, d, a);
                a = d;
            }
            try e.out(.{ .op = op, .ty = i.ty, .d = d, .a = a, .b = b });
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot => {},
                .iconst => {
                    if (d == ra.no_reg) return;
                    if (!i.ty.isSse()) {
                        const flags = i.next != none and switch (f.insts[i.next].op) {
                            .setcc, .selcc, .brcc, .iconst, .copy, .reload => true,
                            else => false,
                        };
                        if (i.imm == 0 and !flags) return e.out(.{ .op = .xor, .ty = .i32, .d = d, .b = .{ .reg = d } });
                        return e.out(.{ .op = .mov, .ty = i.ty, .d = d, .b = .{ .imm = i.imm } });
                    }
                    if (i.imm == 0) return e.out(.{ .op = .zero, .ty = i.ty, .d = d });
                    if (i.ty.isVec()) return error.Unsupported;
                    const it = Ty.int(i.ty.size());
                    try e.out(.{ .op = .mov, .ty = it, .d = ra.scratch_gp, .b = .{ .imm = i.imm } });
                    try e.out(.{ .op = .gp_to_sse, .ty = it, .d = d, .b = .{ .reg = ra.scratch_gp } });
                },
                .sym => {
                    try e.out(.{ .op = .lea_sym, .ty = .i64, .d = d, .aux = i.aux });
                    if (i.imm != 0) try e.out(.{ .op = .add, .ty = .i64, .d = d, .b = .{ .imm = i.imm } });
                },
                .add => {
                    if (i.ty.isVec()) return e.fbinary(.vadd, i, d);
                    const a = try e.reg(i.a);
                    if (d != a and !i.flags.mem and (i.ty == .i32 or i.ty == .i64)) {
                        if (i.b == none) return e.out(.{ .op = .lea, .ty = i.ty, .d = d, .b = .{ .mem = .{ .base = a, .disp = @intCast(i.imm) } } });
                        const x = try e.reg(i.b);
                        if (x != d) return e.out(.{ .op = .lea, .ty = i.ty, .d = d, .b = .{ .mem = .{ .base = a, .index = x } } });
                    }
                    try e.binary(.add, i, d);
                },
                .sub => if (i.ty.isVec()) try e.fbinary(.vsub, i, d) else try e.binary(.sub, i, d),
                .@"and" => if (i.ty.isVec()) try e.fbinary(.vand, i, d) else try e.binary(.@"and", i, d),
                .@"or" => if (i.ty.isVec()) try e.fbinary(.vor, i, d) else try e.binary(.@"or", i, d),
                .xor => if (i.ty.isVec()) try e.fbinary(.vxor, i, d) else try e.binary(.xor, i, d),
                .mul => {
                    if (i.ty.isVec()) return e.fbinary(.vmul, i, d);
                    if (i.b == none) {
                        const a = try e.reg(i.a);
                        const ty = w32(i.ty);
                        switch (i.imm) {
                            3, 5, 9 => return e.out(.{ .op = .lea, .ty = ty, .d = d, .b = .{ .mem = .{ .base = a, .index = a, .scale = @intCast(@ctz(@as(u64, @intCast(i.imm - 1)))) } } }),
                            else => {},
                        }
                        return e.out(.{ .op = .imul3, .ty = ty, .d = d, .b = .{ .reg = a }, .imm = i.imm });
                    }
                    try e.binary(.imul, i, d);
                },
                .shl, .shr, .sar => {
                    if (i.ty.isVec()) {
                        if (i.b != none) return error.Unsupported;
                        const a = try e.reg(i.a);
                        if (!e.conf.feat.avx) try e.copy(i.ty, d, a);
                        return e.out(.{ .op = switch (i.op) {
                            .shl => .vshl,
                            .shr => .vshr,
                            else => .vsar,
                        }, .ty = i.ty, .d = d, .a = if (e.conf.feat.avx) a else d, .b = .{ .imm = i.imm } });
                    }
                    const ty = w32(i.ty);
                    const op: Op = switch (i.op) {
                        .shl => .shl,
                        .shr => .shr,
                        else => .sar,
                    };
                    if (i.b == none) {
                        try e.copy(ty, d, try e.reg(i.a));
                        return e.out(.{ .op = op, .ty = ty, .d = d, .b = .{ .imm = i.imm } });
                    }
                    if (e.conf.regs.bmi2) return e.out(.{ .op = switch (i.op) {
                        .shl => .shlx,
                        .shr => .shrx,
                        else => .sarx,
                    }, .ty = ty, .d = d, .a = try e.reg(i.a), .b = .{ .reg = try e.reg(i.b) } });
                    try e.push(.{ .reg = d }, .{ .reg = try e.reg(i.a) }, ty);
                    try e.push(.{ .reg = ra.rcx }, .{ .reg = try e.reg(i.b) }, .i32);
                    try e.flush();
                    try e.out(.{ .op = op, .ty = ty, .d = d, .b = .{ .reg = ra.rcx } });
                },
                .extr => if (i.b != none) {
                    try e.push(.{ .reg = d }, .{ .reg = try e.reg(i.a) }, i.ty);
                    try e.push(.{ .reg = ra.rcx }, .{ .reg = try e.reg(i.b) }, .i32);
                    try e.flush();
                    try e.out(.{ .op = .ror, .ty = i.ty, .d = d, .b = .{ .reg = ra.rcx } });
                } else {
                    try e.copy(i.ty, d, try e.reg(i.a));
                    try e.out(.{ .op = .ror, .ty = i.ty, .d = d, .b = .{ .imm = i.imm } });
                },
                .mulhu, .mulhs => {
                    try e.copy(i.ty, ra.rax, try e.reg(i.a));
                    const x = if (i.b == none) blk: {
                        try e.out(.{ .op = .mov, .ty = i.ty, .d = ra.scratch_gp, .b = .{ .imm = i.imm } });
                        break :blk ra.scratch_gp;
                    } else try e.reg(i.b);
                    try e.out(.{ .op = if (i.op == .mulhu) .mul_hi else .imul_hi, .ty = i.ty, .a = x });
                    try e.copy(i.ty, d, ra.rdx);
                },
                .udiv, .sdiv, .urem, .srem => {
                    const signed = i.op == .sdiv or i.op == .srem;
                    const x = if (i.b == none) blk: {
                        try e.out(.{ .op = .mov, .ty = i.ty, .d = ra.scratch_gp, .b = .{ .imm = i.imm } });
                        break :blk ra.scratch_gp;
                    } else try e.reg(i.b);
                    try e.copy(i.ty, ra.rax, try e.reg(i.a));
                    if (signed) try e.out(.{ .op = .cdq, .ty = i.ty }) else try e.out(.{ .op = .xor, .ty = .i32, .d = ra.rdx, .b = .{ .reg = ra.rdx } });
                    try e.out(.{ .op = if (signed) .idiv else .div, .ty = i.ty, .a = x });
                    try e.copy(i.ty, d, if (i.op == .udiv or i.op == .sdiv) ra.rax else ra.rdx);
                },
                .neg, .not, .bswap => {
                    if (i.ty.isVec() or (i.op == .bswap and i.ty != .i32 and i.ty != .i64)) return error.Unsupported;
                    try e.copy(w32(i.ty), d, try e.reg(i.a));
                    try e.out(.{ .op = switch (i.op) {
                        .neg => .neg,
                        .not => .not,
                        else => .bswap,
                    }, .ty = w32(i.ty), .d = d });
                },
                .clz, .ctz, .popcnt => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    try e.out(.{ .op = switch (i.op) {
                        .clz => .lzcnt,
                        .ctz => .tzcnt,
                        else => .popcnt,
                    }, .ty = i.ty, .d = d, .b = .{ .reg = try e.reg(i.a) } });
                },
                .fadd => try e.fbinary(.fadd, i, d),
                .fsub => try e.fbinary(.fsub, i, d),
                .fmul => try e.fbinary(.fmul, i, d),
                .fdiv => try e.fbinary(.fdiv, i, d),
                .fmin => try e.fbinary(.fmin, i, d),
                .fmax => try e.fbinary(.fmax, i, d),
                .smin => try e.fbinary(.vmins, i, d),
                .pairs => try e.fbinary(.vpairs, i, d),
                .smax => try e.fbinary(.vmaxs, i, d),
                .umin => try e.fbinary(.vminu, i, d),
                .umax => try e.fbinary(.vmaxu, i, d),
                .mask => {
                    const float = i.ty.isFloat();
                    const op: Op = if (float) .vcmp else if (i.cc == .eq) .vcmpeq else .vcmpgt;
                    const k: i64 = switch (i.cc) {
                        .eq => 0,
                        .ult => if (float) 1 else return error.Unsupported,
                        .ule => if (float) 2 else return error.Unsupported,
                        .sgt => if (float) return error.Unsupported else 0,
                        else => return error.Unsupported,
                    };
                    var a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (!e.conf.feat.avx) {
                        if (b == d and d != a) return error.Unsupported;
                        try e.copy(i.ty, d, a);
                        a = d;
                    }
                    try e.out(.{ .op = op, .ty = i.ty, .d = d, .a = a, .b = .{ .reg = b }, .imm = k });
                },
                .blend => {
                    const m = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    const c = try e.reg(i.c);
                    if (e.conf.feat.avx) return e.out(.{ .op = .vblend, .ty = i.ty, .d = d, .a = c, .b = .{ .reg = b }, .imm = m });
                    if (d == m) return error.Unsupported;
                    const t = ra.scratch_mem;
                    try e.copy(i.ty, t, m);
                    try e.out(.{ .op = .vandn, .ty = i.ty, .d = t, .a = t, .b = .{ .reg = c } });
                    try e.copy(i.ty, d, b);
                    try e.out(.{ .op = .vand, .ty = i.ty, .d = d, .a = d, .b = .{ .reg = m } });
                    try e.out(.{ .op = .vor, .ty = i.ty, .d = d, .a = d, .b = .{ .reg = t } });
                },
                .bits => {
                    if (i.imm != 0) return error.Unsupported;
                    const a = try e.reg(i.a);
                    if (i.from.elem() != .i16) return e.out(.{ .op = .vbits, .ty = .i32, .from = i.from, .d = d, .a = a });
                    // There is none for lanes of 16 bits: as bytes.
                    const t = ra.scratch_mem;
                    if (i.from == .v16i16) {
                        try e.out(.{ .op = .extract_half, .ty = i.from, .d = t, .a = a });
                        try e.out(.{ .op = .vpack, .ty = .v8i16, .d = t, .a = a, .b = .{ .reg = t } });
                        return e.out(.{ .op = .vbits, .ty = .i32, .from = .v16i8, .d = d, .a = t });
                    }
                    if (!e.conf.feat.avx) try e.copy(.v8i16, t, a);
                    try e.out(.{ .op = .vpack, .ty = .v8i16, .d = t, .a = if (e.conf.feat.avx) a else t, .b = .{ .reg = if (e.conf.feat.avx) a else t } });
                    try e.out(.{ .op = .vbits, .ty = .i32, .from = .v16i8, .d = d, .a = t });
                    try e.out(.{ .op = .movzx, .ty = .i32, .from = .i8, .d = d, .b = .{ .reg = d } });
                },
                .fma => {
                    try e.copy(i.ty, d, try e.reg(i.a));
                    try e.out(.{ .op = .fma213, .ty = i.ty, .d = d, .a = try e.reg(i.b), .b = .{ .reg = try e.reg(i.c) }, .imm = i.imm });
                },
                .fneg, .fabs => {
                    if (i.ty.isVec()) return error.Unsupported;
                    const it = Ty.int(i.ty.size());
                    const sign = i.op == .fneg;
                    const mask: i64 = if (it == .i32) (if (sign) std.math.minInt(i32) else std.math.maxInt(i32)) else if (sign) std.math.minInt(i64) else std.math.maxInt(i64);
                    try e.out(.{ .op = .mov, .ty = it, .d = ra.scratch_gp, .b = .{ .imm = mask } });
                    try e.out(.{ .op = .gp_to_sse, .ty = it, .d = ra.scratch_mem, .b = .{ .reg = ra.scratch_gp } });
                    var a = try e.reg(i.a);
                    if (!e.conf.feat.avx) {
                        try e.copy(i.ty, d, a);
                        a = d;
                    }
                    try e.out(.{ .op = if (sign) .fxor else .fand, .ty = i.ty, .d = d, .a = a, .b = .{ .reg = ra.scratch_mem } });
                },
                .fsqrt => try e.out(.{ .op = .fsqrt, .ty = i.ty, .d = d, .b = .{ .reg = try e.reg(i.a) } }),
                .fround => try e.out(.{ .op = .fround, .ty = i.ty, .d = d, .b = .{ .reg = try e.reg(i.a) }, .imm = 8 | i.imm }),
                .cmpf => try e.out(.{ .op = .cmp, .ty = i.ty, .a = try e.reg(i.a), .b = try e.right(i) }),
                .testf => try e.out(.{ .op = .@"test", .ty = i.ty, .a = try e.reg(i.a), .b = try e.right(i) }),
                .fcmpf => try e.out(.{ .op = .fcmp, .ty = i.ty, .a = try e.reg(i.a), .b = try e.right(i) }),
                .setcc => try e.out(.{ .op = .setcc, .ty = .i8, .cc = i.cc, .float = i.from != .void, .d = d }),
                .selcc => {
                    const ty = w32(i.ty);
                    try e.copy(ty, d, try e.reg(i.c));
                    try e.out(.{ .op = .cmov, .ty = ty, .cc = i.cc, .float = i.from != .void, .d = d, .b = .{ .reg = try e.reg(i.b) } });
                },
                .copy => try e.copy(i.ty, d, try e.reg(i.a)),
                .trunc => try e.copy(.i32, d, try e.reg(i.a)),
                .zext => {
                    const a = try e.reg(i.a);
                    // A 32-bit move clears the upper half, also onto itself.
                    if (i.from == .i32 and a == d and clearsTop(f, i.a)) return;
                    if (i.from == .i32) return e.out(.{ .op = .mov, .ty = .i32, .d = d, .b = .{ .reg = a } });
                    try e.out(.{ .op = .movzx, .ty = .i32, .from = i.from, .d = d, .b = .{ .reg = a } });
                },
                .sext => try e.out(.{ .op = .movsx, .ty = w32(i.ty), .from = i.from, .d = d, .b = .{ .reg = try e.reg(i.a) } }),
                .bitcast => {
                    const a = try e.reg(i.a);
                    if (i.ty.isSse() == i.from.isSse()) return e.copy(i.ty, d, a);
                    if (i.ty.isVec() or i.from.isVec() or i.ty.size() < 4) return error.Unsupported;
                    if (i.ty.isSse())
                        try e.out(.{ .op = .gp_to_sse, .ty = i.from, .d = d, .b = .{ .reg = a } })
                    else
                        try e.out(.{ .op = .sse_to_gp, .ty = i.ty, .d = d, .a = a });
                },
                .sitofp => {
                    try e.out(.{ .op = .zero, .ty = i.ty, .d = d });
                    try e.out(.{ .op = .cvt_int_float, .ty = i.ty, .from = i.from, .d = d, .b = .{ .reg = try e.reg(i.a) } });
                },
                .fptosi => try e.out(.{ .op = .cvt_float_int, .ty = w32(i.ty), .from = i.from, .d = d, .b = .{ .reg = try e.reg(i.a) } }),
                .fpext, .fptrunc => {
                    const a = try e.reg(i.a);
                    // F16C: an f16 is an `.i16`, and an f32 on the other side.
                    if (i.from == .i16) {
                        try e.out(.{ .op = .gp_to_sse, .ty = .i32, .d = d, .b = .{ .reg = a } });
                        return e.out(.{ .op = .cvt_float, .ty = i.ty, .from = .i16, .d = d, .b = .{ .reg = d } });
                    }
                    const t = if (i.ty == .i16) ra.scratch_mem else d;
                    try e.out(.{ .op = .cvt_float, .ty = i.ty, .from = i.from, .d = t, .b = .{ .reg = a } });
                    if (i.ty == .i16) try e.out(.{ .op = .sse_to_gp, .ty = .i32, .d = d, .a = t });
                },
                .splat => {
                    const a = try e.reg(i.a);
                    if (a < 16) {
                        const it: Ty = if (i.from == .i64) .i64 else .i32;
                        try e.out(.{ .op = .gp_to_sse, .ty = it, .d = ra.scratch_mem, .b = .{ .reg = a } });
                    }
                    try e.out(.{ .op = .splat, .ty = i.ty, .d = d, .b = .{ .reg = if (a < 16) ra.scratch_mem else a } });
                },
                .lengthen => {
                    const a = try e.reg(i.a);
                    if (e.conf.feat.avx or e.conf.feat.sse41) return e.out(.{ .op = .lengthen, .ty = i.ty, .from = i.from, .d = d, .b = .{ .reg = a }, .imm = i.imm });
                    if (i.ty.size() != 16) return error.Unsupported;
                    // Twice as long each time: what is above comes from a register of zeros or signs.
                    const t = ra.scratch_mem;
                    try e.copy(.v4i32, d, a);
                    var n = i.from.size();
                    while (n < i.ty.elem().size()) : (n *= 2) {
                        const ty = Ty.vec(Ty.int(n), 16);
                        try e.out(.{ .op = .zero, .ty = .v4i32, .d = t });
                        if (i.imm != 0) try e.out(.{ .op = .vcmpgt, .ty = ty, .d = t, .a = t, .b = .{ .reg = d } });
                        try e.out(.{ .op = .unpack, .ty = ty, .d = d, .a = d, .b = .{ .reg = t } });
                    }
                },
                .extract => {
                    var a = try e.reg(i.a);
                    const per: i64 = 16 / i.from.elem().size();
                    var lane = i.imm;
                    if (i.ty != .f32 and i.ty != .f64 and i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    if (lane >= per) {
                        try e.out(.{ .op = .extract_half, .ty = i.from, .d = ra.scratch_mem, .a = a });
                        a = ra.scratch_mem;
                        lane -= per;
                    }
                    const wide = i.ty.size() == 8;
                    if (lane != 0) {
                        const im: i64 = if (wide) 0xee else lane * 0x55;
                        const t = if (d >= 16) d else ra.scratch_mem;
                        try e.out(.{ .op = .shuffle, .ty = .v4i32, .d = t, .b = .{ .reg = a }, .imm = im });
                        a = t;
                    }
                    if (d >= 16) try e.copy(i.ty, d, a) else try e.out(.{ .op = .sse_to_gp, .ty = i.ty, .d = d, .a = a });
                },
                .load => {
                    const m: Arg = .{ .mem = try e.address(i.a, i.b, i.scale, i.imm) };
                    if (i.ty.isSse()) return e.out(.{ .op = .fload, .ty = i.ty, .d = d, .b = m });
                    const from = if (i.from == .void) i.ty else i.from;
                    if (i.from != .void and i.flags.nsw) return e.out(.{ .op = .movsx, .ty = w32(i.ty), .from = from, .d = d, .b = m });
                    if (from == .i8 or from == .i16) return e.out(.{ .op = .movzx, .ty = .i32, .from = from, .d = d, .b = m });
                    try e.out(.{ .op = .mov, .ty = from, .d = d, .b = m });
                },
                .store => {
                    const m: Arg = .{ .mem = try e.address(i.a, i.b, i.scale, i.imm) };
                    if (ra.isDirect(f, v, 2)) {
                        if (f.insts[i.c].op == .slot) return error.Unsupported;
                        return e.out(.{ .op = .store, .ty = i.ty, .b = m, .imm = f.insts[i.c].imm });
                    }
                    try e.out(.{ .op = if (i.ty.isSse()) .fstore else .store, .ty = i.ty, .a = try e.reg(i.c), .b = m });
                },
                .lea => try e.out(.{ .op = .lea, .ty = i.ty, .d = d, .b = .{ .mem = try e.address(i.a, i.b, i.scale, i.imm) } }),
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = spillTy(i.ty) }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = spillTy(i.ty) }),
                .call => {
                    const c = f.call(v);
                    try e.places(f.args(v), ra.rsp, 0);
                    if (i.a != none) try e.move(.{ .reg = ra.scratch_gp }, i.a, .i64);
                    try e.flush();
                    if (i.a != none) try e.out(.{ .op = .call_reg, .a = ra.scratch_gp }) else try e.out(.{ .op = .call_sym, .aux = i.aux });
                    if (e.conf.landing and e.conf.twice) try e.out(.{ .op = .endbr });
                    if (e.place(v)) |p| try e.push(p, .{ .reg = ra.locReg(c.ret[0]) }, spillTy(i.ty));
                    var other = i.next;
                    while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                        if (e.place(other)) |p| try e.push(p, .{ .reg = ra.locReg(c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) }, spillTy(f.insts[other].ty));
                    }
                    try e.flush();
                },
                .swap, .fetchadd => {
                    const m: Arg = .{ .mem = try e.address(i.a, none, 0, 0) };
                    try e.copy(i.ty, d, try e.reg(i.c));
                    try e.out(.{ .op = if (i.op == .swap) .xchg_mem else .xadd_mem, .ty = i.ty, .d = d, .b = m });
                },
                .cas => {
                    const m: Arg = .{ .mem = try e.address(i.a, none, 0, 0) };
                    const x = try e.reg(i.b);
                    try e.copy(i.ty, ra.rax, try e.reg(i.c));
                    try e.out(.{ .op = .cas_mem, .ty = i.ty, .a = x, .b = m });
                    try e.copy(i.ty, d, ra.rax);
                },
                .fence => if (i.imm != 0) try e.out(.{ .op = .mfence }),
                .frame => switch (i.imm) {
                    0 => try e.out(.{ .op = .mov, .ty = .i64, .d = d, .b = .{ .mem = .{ .base = ra.rbp, .disp = 8 } } }),
                    1 => try e.copy(.i64, d, ra.rbp),
                    else => return error.Unsupported,
                },
                .br, .invoke => {},
                .ret => {
                    // The results, or the arguments of a tail call: on the stack, where ours came.
                    try e.places(f.rets(v), ra.rbp, 16);
                    try e.flush();
                    try e.out(.{ .op = .ret, .imm = i.imm, .aux = if (i.imm == 1) i.info else none, .a = if (i.imm == 2) ra.scratch_gp else ra.no_reg });
                },
                .x86 => {
                    var o: x86_vector.Bytes = .{};
                    const r: x86_vector.Regs = .{ .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b), .c = try e.reg(i.c) };
                    try x86_vector.write(&o, .of(i.aux), i.imm, r, .{ .vex = e.conf.feat.avx, .long = true, .s1 = ra.scratch_sse, .s2 = ra.scratch_mem });
                    if (o.n != 0) try e.out(.{ .op = .bytes, .ty = i.ty, .d = d, .aux = i.aux, .bytes = &o });
                },
                .unreach => {},
                .trap => try e.out(.{ .op = .ud2 }),
                .brcc, .table => {},
                else => return error.Unsupported,
            }
        }
    };
}
/// Makes the copies of `e.moves` as if all at once. `vec`: the first vector register.
pub fn parallel(e: anytype, comptime vec: u8) !void {
    const list = e.moves[0..e.nm];
    e.nm = 0;
    var left = list.len;
    while (left > 0) {
        var progress = false;
        next: for (list) |*m| {
            if (m.done) continue;
            for (list) |*o| if (!o.done and o != m and std.meta.eql(o.s, m.d)) continue :next;
            try e.one(m.*);
            m.done = true;
            left -= 1;
            progress = true;
        }
        if (progress) continue;
        // Cycles only.
        for (list) |*m| {
            if (m.done) continue;
            const swapped = if (m.d == .reg and m.s == .reg)
                m.d.reg < vec and try e.exchange(m.d.reg, m.s.reg)
            else if (comptime @hasDecl(@TypeOf(e.*), "swap"))
                try e.swap(m.d, m.s, m.ty)
            else
                false;
            if (swapped) {
                // After the exchange, whoever read m.d finds it in m.s.
                const d = m.d;
                const s = m.s;
                m.done = true;
                left -= 1;
                for (list) |*o| if (!o.done) {
                    if (std.meta.eql(o.s, d)) o.s = s else if (std.meta.eql(o.s, s)) o.s = d;
                    if (std.meta.eql(o.s, o.d)) {
                        o.done = true;
                        left -= 1;
                    }
                };
            } else {
                const sse = (m.s == .reg and m.s.reg >= vec) or (m.s == .mem and m.ty.isSse());
                const t: Place = .{ .reg = e.temp(sse) };
                try e.one(.{ .d = t, .s = m.s, .ty = m.ty });
                const s = m.s;
                for (list) |*o| if (!o.done and std.meta.eql(o.s, s)) {
                    o.s = t;
                };
            }
            break;
        }
    }
}

/// The instruction behind `v` writes a 32-bit register, which clears the upper half.
pub fn clearsTop(f: *const Func, v: V) bool {
    const i = &f.insts[v];
    if (i.ty != .i32) return false;
    return switch (i.op) {
        .add, .sub, .mul, .@"and", .@"or", .xor, .shl, .shr, .sar, .neg, .not, .bswap, .clz, .ctz, .popcnt, .lea, .load, .reload, .selcc, .zext, .sext, .fptosi, .extr => true,
        .bitcast => i.from == .f32,
        else => false,
    };
}
/// Narrow integers travel in whole registers.
pub fn spillTy(ty: Ty) Ty {
    return if (ty == .i8 or ty == .i16) .i32 else ty;
}

/// Where a number of type `ty` is in the bytes of `spillTy(ty)`.
pub fn inSpill(f: *const Func, ty: Ty) i32 {
    return if (f.big) @intCast(spillTy(ty).size() - ty.size()) else 0;
}

pub const Layout = struct {
    /// Bytes from the stack pointer up: outgoing arguments, then the slots in use.
    size: u32,
    /// Alignment the slots want.
    need: u32,
    has_call: bool,
    max_moves: usize,
};
pub fn layout(f: *Func, r: *const ra.Result) Error!Layout {
    var need: u32 = 1;
    var has_call = false;
    // What a call returns moves as well.
    var max_moves: usize = ir.Call.max_results;
    for (f.rpo[0..f.nr]) |b| {
        var np: usize = 0;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) if (p.* != none and f.insts[p.*].op == .slot) {
                f.slots[f.insts[p.*].aux].used = true;
            };
            if (r.slot[v] != none) f.slots[r.slot[v]].used = true;
            switch (f.insts[v].op) {
                .spill => f.slots[r.slot[f.insts[v].aux]].used = true,
                .call => {
                    has_call = true;
                    f.out_args = @max(f.out_args, f.call(v).stack_size);
                    max_moves = @max(max_moves, f.args(v).len / 2 + 2);
                },
                .phi, .param => np += 1,
                .ret => max_moves = @max(max_moves, f.rets(v).len / 2),
                else => {},
            }
        }
        max_moves = @max(max_moves, np);
    }
    var size: u32 = std.mem.alignForward(u32, f.out_args, 8);
    for (0..ir.Slot.ranks) |rank| {
        var lg: u8 = 8;
        while (lg > 0) {
            lg -= 1;
            for (f.slots[0..f.ns]) |*x| if (x.used and x.rank() == rank and (x.log2_align == lg or (lg == 7 and x.log2_align > 7))) {
                if (x.log2_align > 7) return error.Unsupported;
                const al = @as(u32, 1) << @intCast(lg);
                need = @max(need, al);
                size = std.mem.alignForward(u32, size, al);
                x.off = size;
                size += x.size;
            };
        }
    }
    return .{ .size = size, .need = need, .has_call = has_call, .max_moves = max_moves };
}

/// Tells the sink that a call begins which an exception may leave: only sinks that write the tables
/// for the unwinder know that.
pub fn guardBegin(sink: anytype) !void {
    if (comptime knowsGuards(@TypeOf(sink))) return sink.guardBegin();
    return error.Unsupported;
}
/// The call has been written. `action` and `pad`: `aux` and successor 1 of the `invoke`.
pub fn guardEnd(sink: anytype, action: u32, pad: B) !void {
    if (comptime knowsGuards(@TypeOf(sink))) return sink.guardEnd(action, pad);
    return error.Unsupported;
}
fn knowsGuards(comptime S: type) bool {
    return @hasDecl(switch (@typeInfo(S)) {
        .pointer => |p| p.child,
        else => S,
    }, "guardBegin");
}

/// Which blocks the unwinder jumps to.
pub fn landingPads(f: *const Func, s: *Scratch) Error![]const bool {
    const pads = try s.take(bool, f.nb);
    @memset(pads, false);
    for (f.rpo[0..f.nr]) |b| {
        const t = f.term(b);
        if (t != none and f.insts[t].op == .invoke) pads[f.blocks[b].succ[1]] = true;
    }
    return pads;
}

/// Where a jump to each block really goes: past blocks that turned out empty.
/// `e.edge` collects the copies of an edge, `e.nm` counts them.
pub fn forward(f: *const Func, s: *Scratch, e: anytype) Error![]B {
    const fwd = try s.take(B, f.nb);
    var ri = f.nr;
    while (ri > 0) {
        ri -= 1;
        const b = f.rpo[ri];
        fwd[b] = b;
        const t = f.blocks[b].succ[0];
        if (b == 0 or f.blocks[b].first != f.blocks[b].last or f.insts[f.blocks[b].last].op != .br or t == b) continue;
        try e.edge(b, t);
        // A block further up is not decided yet: the next loop follows it.
        if (e.nm == 0) fwd[b] = if (f.blocks[t].order > f.blocks[b].order) fwd[t] else t;
        e.nm = 0;
    }
    for (f.rpo[0..f.nr]) |b| {
        var t = fwd[b];
        for (0..8) |_| t = fwd[t];
        // Still moving: a round of empty blocks, which must stay somewhere.
        fwd[b] = if (fwd[t] == t) t else b;
    }
    return fwd;
}

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !Frame {
    const placed = try placement.order(f, s);
    variables.locate(ra.X86, f, s, r, placed);
    const mark = s.pos;
    defer s.pos = mark;
    // Vectors that wait on the stack are read and written wherever they lie.
    if (conf.dynamic) for (r.slot[0..f.n]) |x| if (x != none) {
        f.slots[x].log2_align = @min(f.slots[x].log2_align, 4);
    };
    const lay = try layout(f, r);
    const size = lay.size;
    const has_call = lay.has_call;
    var need = @max(8, lay.need);
    if (has_call) need = @max(need, conf.call_align);
    const saved = r.used_gp & conf.regs.saved_gp;
    var frame: Frame = .{ .size = size, .realign = 0, .saved_gp = saved };
    if (size > 0 or has_call) {
        if (need > conf.in_align) {
            if (conf.dynamic) return error.Unsupported;
            frame.realign = need;
            frame.size = std.mem.alignForward(u32, size, need);
        } else {
            const above = 16 + 8 * @as(u32, @popCount(saved));
            frame.size = std.mem.alignForward(u32, above + size, need) - above;
            frame.bare = std.mem.alignForward(u32, above - 8 + size, need) - (above - 8);
        }
    }
    try sink.begin(frame);

    var e: E(@TypeOf(sink)) = .{ .f = f, .r = r, .conf = conf, .sink = sink, .moves = try s.take(Move, lay.max_moves), .frame = frame };
    // rbp and rsp in DWARF.
    f.slots_at = if (conf.dynamic) .{ .reg = 6, .off = -(@as(i64, frame.size) + conf.extra + 8 * @as(i64, @popCount(frame.saved_gp))) } else .{ .reg = 7 };
    f.frame_at = .{ .reg = 6 };
    const pushed = 8 * @as(u32, @popCount(frame.saved_gp));
    f.built = .{ .size = 8 + pushed + conf.extra + frame.size, .saved = pushed };
    const fwd = try forward(f, s, &e);
    const pads: []const bool = if (conf.landing) try landingPads(f, s) else &.{};
    for (placed, 0..) |b, i| {
        if (fwd[b] != b) continue;
        try sink.label(b);
        if (conf.landing and pads[b]) try e.out(.{ .op = .endbr });
        if (b == 0) {
            var v = f.blocks[0].first;
            while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                const ty = f.insts[v].ty;
                const loc: ir.Loc = @bitCast(f.insts[v].aux);
                if (loc.kind == .stack) {
                    try e.push(p, .{ .mem = .{ .base = ra.rbp, .disp = 16 + @as(i32, @intCast(loc.n)) } }, ty);
                } else try e.push(p, .{ .reg = ra.locReg(f.insts[v].aux) }, spillTy(ty));
            }
            try e.flush();
        }
        const guarded = f.guarded(b);
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const loc = f.placeOf(f.insts[v].loc);
            if (loc != 0) e.loc = loc;
            try e.cursor.begin(&e, v);
            if (v == guarded) try guardBegin(sink);
            try e.inst(v);
            if (v == guarded) try guardEnd(sink, f.insts[f.term(b)].aux, f.blocks[b].succ[1]);
        }
        const t = &f.insts[f.term(b)];
        if (t.op == .table) {
            const to = f.succs(b);
            for (to) |q| {
                const p = f.blocks[q].first;
                if (p != none and f.insts[p].op == .phi) return error.Unsupported;
            }
            if (t.ty != .i64) return error.Unsupported;
            const list = f.entries(f.term(b));
            const a = try e.reg(t.a);
            try e.out(.{ .op = .cmp, .ty = .i64, .a = a, .b = .{ .imm = @intCast(list.len) } });
            try e.out(.{ .op = .jcc, .cc = .uge, .aux = fwd[to[0]] });
            try e.out(.{ .op = .jump_table, .a = a, .imm = @intCast(list.len) });
            for (list) |x| try e.out(.{ .op = .jump_entry, .aux = fwd[to[x]] });
            continue;
        }
        if (t.op == .invoke) {
            const p = f.blocks[f.blocks[b].succ[1]].first;
            if (guarded == none or (p != none and f.insts[p].op == .phi)) return error.Unsupported;
        } else if (t.op != .br and t.op != .brcc) continue;
        var next: B = none;
        for (placed[i + 1 ..]) |n| if (fwd[n] == n) {
            next = n;
            break;
        };
        const s0 = fwd[f.blocks[b].succ[0]];
        if (t.op == .br or t.op == .invoke) {
            try e.edge(b, f.blocks[b].succ[0]);
            try e.flush();
            if (s0 != next) try e.out(.{ .op = .jmp, .aux = s0 });
            continue;
        }
        const s1 = fwd[f.blocks[b].succ[1]];
        for (f.blocks[b].succ) |q| {
            const p = f.blocks[q].first;
            if (p != none and f.insts[p].op == .phi) return error.Unsupported; // no place for its move
        }
        const float = t.from != .void;
        if (s0 == next) {
            try e.out(.{ .op = .jcc, .cc = t.cc.invert(), .float = float, .aux = s1 });
        } else {
            try e.out(.{ .op = .jcc, .cc = t.cc, .float = float, .aux = s0 });
            if (s1 != next) try e.out(.{ .op = .jmp, .aux = s1 });
        }
    }
    try e.cursor.finish(&e);
    return frame;
}
