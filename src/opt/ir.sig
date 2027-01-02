//! @zpm/opt IR: the code optimizer's form of one function.
//!
//! A control-flow graph of blocks, each a linked list of instructions. An
//! instruction is its own value (`V` is its index), so the form is SSA once
//! mem2reg.sig has turned the local variables (stack slots) into values.
//!
//! No allocator: every array of a `Func` is carved from memory the caller
//! owns, and a function that does not fit is `error.NoSpace`; the caller then
//! compiles it another way.
//!
//! Integers: a value of type i8..i64 has that many meaningful bits, and what
//! sits above them in a register is garbage. A front end with odd widths
//! (u6, i29) keeps such a value extended to the type's width.
//!
//!   op               a         b        c        other
//!   param            -         -        -        aux: location
//!   iconst           -         -        -        imm: the value (sign-extended); floats: the bits
//!   sym              -         -        -        aux: the caller's symbol, imm: byte offset
//!   slot             -         -        -        aux: stack slot, imm: byte offset
//!   add..fdiv        x         y        -        y may be `none`: imm is the operand
//!   icmp fcmp        x         y        -        cc; the result is i8 0 or 1; ty: the operands' type
//!   select           cond      x        y        cond != 0 ? x : y
//!   zext sext trunc  x         -        -        from: the operand's type
//!   load             base      index    -        address: base + (index << scale) + imm
//!   store            base      index    value    ty: the value's type
//!   lea              base      index    -        the address itself
//!   swap fetchadd    address   -        value    in one step for all threads; the result is what was there
//!   cas              address   new      expected writes `new` if `expected` is there; what was there
//!   fence            -         -        -        no memory access moves across; imm != 0: in the processor too
//!   frame            -         -        -        imm 0: the return address, 1: the frame's own
//!                                                2: the array of argument registers that a function with
//!                                                variable arguments has stored right below those on the
//!                                                stack (where the processor's `Config.varargs` asks for it)
//!   call             target    -        -        extra (see Call); aux: symbol when target is none
//!   callres          call      -        -        the call's second result; imm 1, 2..: the third, the fourth..,
//!                                                in their order right behind the call
//!   phi              -         -        -        aux: extra index of the inputs, one per predecessor
//!   br               -         -        -        successor 0 of the block
//!   cbr              cond      -        -        successor 0 when cond != 0, else successor 1
//!   invoke           -         -        -        the last call of the block may be left by an exception:
//!                                                successor 0 when it returns, successor 1 (the landing pad)
//!                                                when an exception passes that `aux`, a number of the front
//!                                                end, wants to see. Nothing but `callres` stands between
//!                                                the two when the front end makes them. A landing pad has
//!                                                no other predecessor, and so has successor 0: what a pass
//!                                                puts at the end of a predecessor must not be seen by the
//!                                                landing pad. The pad begins with a call that has no code
//!                                                and whose results are the registers the unwinder fills
//!                                                (WebAssembly: its only one is the exception).
//!                                                x86-64 and ARM64 only, where the sink of the code knows
//!                                                `guardBegin()` and `guardEnd(aux, landing pad)`
//!   table            index     -        -        a branch with any number of successors, which are not in
//!                                                `Block.succ` (`Func.succs` has those of every block). ty: the
//!                                                index's type, i64 or i32, a whole register. aux: extra index:
//!                                                how many successors, how many entries, the successors, the
//!                                                entries. An index below the number of entries goes to the
//!                                                successor its entry numbers, any other one to successor 0.
//!                                                `optimize` turns it into comparisons (switches.sig) unless
//!                                                `Options.tables` says that the processor knows it
//!   smin..umax       x         y        -        the smaller or greater of each pair of lanes
//!   mask             x         y        -        in each lane all bits, or none, as `x cc y` holds. ty: the
//!                                                operands' vector type. cc: .eq and .sgt for integers; .eq, .ult
//!                                                and .ule for floats, none of which holds for a NaN
//!   blend            mask      x        y        in each lane x where the mask is set, else y. The mask may
//!                                                come from lanes of another type of the same size
//!                                                These six are for vectors only, and only for processors with
//!                                                `Options.masks`
//!   bits             mask      -        -        what each lane of a mask says, as a number; from: the mask's
//!                                                type. imm 0: a bit for each lane, lane 0 the lowest, in an i32.
//!                                                imm 1: four bits for each byte, in an i64 (ARM64, where that
//!                                                is shorter and enough to know whether any or all are set)
//!   lengthen         x         -        -        the lowest lanes of x, integers of type `from`, each longer:
//!                                                as many as `ty` has. imm: 0 with zeros above, 1 with the sign.
//!                                                x is an f32, an f64 or a vector of 16 bytes: just that many
//!                                                bytes. Only `vector.run` makes it, with `Options.widen`
//!   pairs            x         y        -        x and y are vectors of i16 of the size of `ty`, whose elements are
//!                                                i32: each is the sum of two products of neighbours, as numbers with
//!                                                a sign. Only `vector.run` makes it, with `Options.dot`
//!   machine          x         y        z        one instruction of the processor that no other operation
//!                                                means, mostly on vectors. imm: which one, an index of the
//!                                                processor's table (ARM64: arm64_vector.sig); scale: the
//!                                                number it carries (a lane, a shift). It reads its operands
//!                                                and gives `ty`, nothing else: no memory, no flags. Vectors
//!                                                of 8 bytes are f64, those of 16 v16i8, single elements f32
//!                                                or f64. Front ends make it, mostly by machine.sig
//!   x86              x         y        z        one machine instruction of an x86 with operands in registers,
//!                                                some of which may be absent. aux: which (x86_vector.sig), imm: its
//!                                                immediate, ty: of the result, and the only thing the passes know
//!   ret              -         -        -        aux: extra index: count, then (value, location) pairs
//!                                                imm != 0: a tail call. After everything a return does the
//!                                                processor jumps instead: 1: to the symbol `info`, 2: to the
//!                                                address in the last pair, whose register is the one the
//!                                                processor keeps for that. The pairs are the arguments; those
//!                                                on the stack go where this function's own ones came. Only
//!                                                for processors that say they know it (docs/OPT.md)
//!
//! Processors of 32 bits: `Func.ptr` is `.i32`. Then `sym`, `slot`, `frame`, `lea`, the bases,
//! indexes and lengths of memory operations and all arithmetic on addresses are `.i32`, and an
//! address is taken modulo 2^32. Integers of 64 bits stay ordinary values through every pass;
//! split64.sig then makes two halves of each, with these, where `b` may be `imm` as above:
//!
//!   adc sbb          x         y        carry    x + y + carry, x - y - borrow; the third is i8 0 or 1
//!   icmpc            x         y        borrow   the upper halves' comparison: slt, sge, ult or uge;
//!                                                the result is i8 (`ty`), from: the operands' type
//!   pack             low       high     -        an f64 from two halves; from: i32 or f32
//!   unpack           f64       -        -        imm: 0 the lower half, 1 the upper one; ty: i32 or f32

const std = @import("std");
const variables = @import("variables.sig");

pub const Error = error{ NoSpace, Unsupported };

/// A value: the index of the instruction that makes it.
pub const V = u32;
pub const B = u32;
pub const none: u32 = 0xffff_ffff;

pub const Ty = enum(u8) {
    void,
    i8,
    i16,
    i32,
    i64,
    f32,
    f64,
    // 16 bytes
    v16i8,
    v8i16,
    v4i32,
    v2i64,
    v4f32,
    v2f64,
    // 32 bytes
    v32i8,
    v16i16,
    v8i32,
    v4i64,
    v8f32,
    v4f64,

    pub fn size(t: Ty) u32 {
        return switch (t) {
            .void => 0,
            .i8 => 1,
            .i16 => 2,
            .i32, .f32 => 4,
            .i64, .f64 => 8,
            .v16i8, .v8i16, .v4i32, .v2i64, .v4f32, .v2f64 => 16,
            .v32i8, .v16i16, .v8i32, .v4i64, .v8f32, .v4f64 => 32,
        };
    }
    pub fn bits(t: Ty) u32 {
        return t.size() * 8;
    }
    pub fn isInt(t: Ty) bool {
        return switch (t) {
            .i8, .i16, .i32, .i64 => true,
            else => false,
        };
    }
    pub fn isVec(t: Ty) bool {
        return t.size() >= 16;
    }
    pub fn elem(t: Ty) Ty {
        return switch (t) {
            .v16i8, .v32i8 => .i8,
            .v8i16, .v16i16 => .i16,
            .v4i32, .v8i32 => .i32,
            .v2i64, .v4i64 => .i64,
            .v4f32, .v8f32 => .f32,
            .v2f64, .v4f64 => .f64,
            else => t,
        };
    }
    pub fn lanes(t: Ty) u32 {
        return if (t == .void) 0 else t.size() / t.elem().size();
    }
    pub fn isFloat(t: Ty) bool {
        const e = t.elem();
        return e == .f32 or e == .f64;
    }
    /// Lives in a vector register.
    pub fn isSse(t: Ty) bool {
        return t.isVec() or t == .f32 or t == .f64;
    }
    pub fn int(byte_size: u32) Ty {
        return switch (byte_size) {
            1 => .i8,
            2 => .i16,
            4 => .i32,
            8 => .i64,
            else => .void,
        };
    }
    /// The vector of `byte_size` bytes with elements `e`.
    pub fn vec(e: Ty, byte_size: u32) Ty {
        const wide = byte_size == 32;
        if (byte_size != 16 and !wide) return .void;
        return switch (e) {
            .i8 => if (wide) .v32i8 else .v16i8,
            .i16 => if (wide) .v16i16 else .v8i16,
            .i32 => if (wide) .v8i32 else .v4i32,
            .i64 => if (wide) .v4i64 else .v2i64,
            .f32 => if (wide) .v8f32 else .v4f32,
            .f64 => if (wide) .v4f64 else .v2f64,
            else => .void,
        };
    }
};

pub const Op = enum(u8) {
    nop,
    param,
    iconst,
    sym,
    slot,
    // integers and bits; vectors too, per lane
    add,
    sub,
    mul,
    @"and",
    @"or",
    xor,
    shl,
    shr,
    sar,
    mulhu,
    mulhs,
    udiv,
    sdiv,
    urem,
    srem,
    neg,
    not,
    clz,
    ctz,
    popcnt,
    bswap,
    // floats
    fadd,
    fsub,
    fmul,
    fdiv,
    fmin, // x86 minps: b when either is NaN
    fmax,
    fma, // a * b + c, one rounding. x86-64, ARM64: imm 1: -(a * b) + c, 2: a * b - c, 3: both
    fneg,
    fabs,
    fsqrt,
    fround, // cc's number: 1 floor, 2 ceil, 3 trunc
    // comparison and selection
    icmp,
    fcmp,
    select,
    // conversions
    zext,
    sext,
    trunc,
    bitcast,
    sitofp,
    fptosi,
    fpext,
    fptrunc,
    // vectors
    splat,
    extract, // imm: lane
    hadd, // the sum of all lanes, in lane order for integers; pairwise halves for floats
    // halves of 64-bit integers, and of an f64 (split64.sig)
    adc,
    sbb,
    icmpc,
    pack,
    unpack,
    // memory
    load,
    store,
    lea,
    memcpy, // a: to, b: from, c: length (none: imm)
    memmove,
    memset, // a: to, b: byte value, c: length (none: imm)
    swap,
    fetchadd,
    cas,
    fence,
    frame,
    // calls
    call,
    callres,
    // control
    phi,
    br,
    cbr,
    ret,
    unreach,
    trap,
    // after selection (select.sig): flags are set by the instruction just before their user
    cmpf, // icmp's flags
    testf, // a & b's flags
    fcmpf,
    setcc,
    selcc, // b if cc else c
    brcc,
    reload, // aux: the spilled value
    spill, // a: the value, aux: the spilled value
    copy,
    madd, // c + a * b (ARM64)
    extr, // the bits of a:b from imm up (ARM64); x86-64: a turned right by imm bits, or by b where there is one. ARM64: imm -1: a turned right by b
    msub, // c - a * b
    // carries between halves (ARM32): the next adc or sbb without operand c takes the flags
    addf, // add, and the flags
    subf, // sub, and the flags
    sbcf, // the flags of a - b - borrow
    // control
    table,
    // vectors, per lane
    smin,
    smax,
    umin,
    umax,
    mask,
    blend,
    machine,
    bits,
    // control
    invoke,
    // vectors
    lengthen,
    pairs,
    // one instruction of an x86 (x86_vector.sig)
    x86,

    pub fn isTerm(op: Op) bool {
        return switch (op) {
            .br, .cbr, .ret, .unreach, .trap, .brcc, .table, .invoke => true,
            else => false,
        };
    }
    pub fn commutes(op: Op) bool {
        return switch (op) {
            .add, .mul, .@"and", .@"or", .xor, .mulhu, .mulhs, .fadd, .fmul, .smin, .smax, .umin, .umax, .pairs => true,
            else => false,
        };
    }
    /// Reads or writes nothing but its operands, and never fails.
    pub fn isPure(op: Op) bool {
        return switch (op) {
            .nop, .param, .load, .store, .memcpy, .memmove, .memset, .call, .callres, .phi => false,
            .swap, .fetchadd, .cas, .fence => false,
            .udiv, .sdiv, .urem, .srem => false, // may trap; see Func.isSafe
            .cmpf, .testf, .fcmpf, .setcc, .selcc, .reload, .spill, .copy => false,
            .addf, .subf, .sbcf => false,
            else => !op.isTerm(),
        };
    }
    pub fn hasEffect(op: Op) bool {
        return switch (op) {
            .store, .memcpy, .memmove, .memset, .call, .spill, .cmpf, .testf, .fcmpf => true,
            .addf, .subf, .sbcf => true,
            else => op.isTerm() or op.isAtomic(),
        };
    }
    /// Other threads may change any memory they can reach at this point.
    pub fn isAtomic(op: Op) bool {
        return switch (op) {
            .swap, .fetchadd, .cas, .fence => true,
            else => false,
        };
    }
};

pub const Cc = enum(u8) {
    eq,
    ne,
    slt,
    sle,
    sgt,
    sge,
    ult,
    ule,
    ugt,
    uge,

    pub fn invert(c: Cc) Cc {
        return switch (c) {
            .eq => .ne,
            .ne => .eq,
            .slt => .sge,
            .sle => .sgt,
            .sgt => .sle,
            .sge => .slt,
            .ult => .uge,
            .ule => .ugt,
            .ugt => .ule,
            .uge => .ult,
        };
    }
    pub fn swap(c: Cc) Cc {
        return switch (c) {
            .eq, .ne => c,
            .slt => .sgt,
            .sle => .sge,
            .sgt => .slt,
            .sge => .sle,
            .ult => .ugt,
            .ule => .uge,
            .ugt => .ult,
            .uge => .ule,
        };
    }
    pub fn isSigned(c: Cc) bool {
        return switch (c) {
            .slt, .sle, .sgt, .sge => true,
            else => false,
        };
    }
    /// `a <c> b` for integers of `bits` bits. Floats use the unsigned names (see fcmp).
    pub fn eval(c: Cc, a: i64, b: i64, bits: u32) bool {
        const sa = signExtend(a, bits);
        const sb = signExtend(b, bits);
        const ua: u64 = @bitCast(zeroExtend(a, bits));
        const ub: u64 = @bitCast(zeroExtend(b, bits));
        return switch (c) {
            .eq => ua == ub,
            .ne => ua != ub,
            .slt => sa < sb,
            .sle => sa <= sb,
            .sgt => sa > sb,
            .sge => sa >= sb,
            .ult => ua < ub,
            .ule => ua <= ub,
            .ugt => ua > ub,
            .uge => ua >= ub,
        };
    }
};

pub fn signExtend(x: i64, bits: u32) i64 {
    if (bits >= 64) return x;
    const s: u6 = @intCast(64 - bits);
    return (x << s) >> s;
}
pub fn zeroExtend(x: i64, bits: u32) i64 {
    if (bits >= 64) return x;
    const s: u6 = @intCast(64 - bits);
    return @bitCast((@as(u64, @bitCast(x)) << s) >> s);
}

pub const Flags = packed struct(u8) {
    /// Memory access that must stay as written.
    @"volatile": bool = false,
    /// After selection: operand b (and index c) is a memory operand: [b + (c << scale) + imm].
    mem: bool = false,
    /// The integer operation never wraps, as unsigned / signed.
    nuw: bool = false,
    nsw: bool = false,
    /// Float operation may be reassociated and contracted (`@setFloatMode(.optimized)`).
    fast: bool = false,
    /// The memory read never changes while the function runs. Of a store: ThreadSanitizer has been
    /// told already.
    constant: bool = false,
    mark: bool = false,
    /// Other threads see a load before everything after it, a store after everything before it.
    /// (x86-64 does so anyway; the front end puts a fence of 0 there for the passes.)
    /// swap, fetchadd and cas do both. Without the flag only their own memory is in step.
    ordered: bool = false,
};

pub const Inst = struct {
    op: Op = .nop,
    ty: Ty = .void,
    cc: Cc = .eq,
    scale: u8 = 0,
    flags: Flags = .{},
    /// zext, sext, trunc, conversions: the operand's type.
    from: Ty = .void,
    a: V = none,
    b: V = none,
    c: V = none,
    aux: u32 = none,
    /// call: extra index of the description.
    info: u32 = none,
    imm: i64 = 0,
    /// Where it is from: a number for the front end that the passes only carry along, 0 for none.
    /// A front end that inlines makes it one more than an index into `Func.places`. While
    /// `Func.vars.on` it is another number; `Func.placeOf` gives this one.
    loc: u32 = 0,
    block: B = none,
    prev: V = none,
    next: V = none,
};

/// A place in the source.
pub const Place = struct {
    line: u32,
    column: u32,
    /// The copy of a function it is in: one more than an index into `Func.scopes`; 0: the
    /// function itself.
    scope: u32 = 0,
};
/// A copy of a function that was put in place of a call. It comes after the one around it.
pub const Scope = struct {
    /// The scope the call is in.
    parent: u32,
    /// The place of the call.
    loc: u32,
    /// The front end's name for the function.
    func: u32,
};

pub const Block = struct {
    first: V = none,
    last: V = none,
    succ: [2]B = .{ none, none },
    /// Chance of successor 0: 0 unknown, 1 rare, 2 usual.
    hint: u8 = 0,
    preds: u32 = 0, // extra index
    npreds: u32 = 0,
    // cfg.sig
    idom: B = none,
    order: u32 = none, // reverse postorder; none: unreachable
    depth: u16 = 0, // loops around it
    header: B = none, // innermost loop's header (itself if it is one)
    parent: B = none, // of a header: the header of the loop around it
};

pub const Slot = struct {
    size: u32,
    log2_align: u8,
    /// regalloc.sig, frame layout: offset from the stack pointer.
    off: u32 = 0,
    used: bool = false,
    /// Someone else looks at it (a debugger): it stays in memory, with everything stored there.
    keep: bool = false,
    /// It lies above the slots without this, next to the saved registers: what runs over the end
    /// of another one reaches it first.
    top: bool = false,
    /// The variable of the source it holds, a number of the front end that is not 0, if `Func.vars`
    /// is to say where that is in optimized code.
    name: u32 = 0,
    /// Some of its bytes are values now: what is in memory there says nothing.
    apart: bool = false,
    /// What the front end put there: something that a program may run over the end of. `buffer`: one
    /// of characters that is large enough for the oldest kind of stack protector to care.
    holds: enum(u8) { value, array, buffer } = .value,
    /// overalign.sig: it lies somewhere in this one, and the slot `at` has the address. none: it does not.
    at: u32 = none,
    /// protect.sig: how close to the `top` ones it lies.
    near: u8 = 0,

    /// Slots with a greater one lie above those with a smaller one.
    pub fn rank(x: *const Slot) u8 {
        return if (x.top) ranks - 1 else x.near;
    }
    pub const ranks = 5;
};

/// Where a parameter, argument or result lives, as `u32`.
pub const Loc = packed struct(u32) {
    n: u24,
    kind: enum(u8) { gp, sse, stack },

    pub fn gp(n: u32) u32 {
        return @bitCast(Loc{ .n = @intCast(n), .kind = .gp });
    }
    pub fn sse(n: u32) u32 {
        return @bitCast(Loc{ .n = @intCast(n), .kind = .sse });
    }
    pub fn stack(off: u32) u32 {
        return @bitCast(Loc{ .n = @intCast(off), .kind = .stack });
    }
};

/// A call's description in `extra`, at the call's `info`; its (value, location) pairs follow.
pub const Call = struct {
    /// Registers the callee may change.
    gp_clobber: u32,
    sse_clobber: u32,
    ret: [2]u32, // locations; none
    stack_size: u32, // bytes of stack arguments
    noreturn_: u32,
    /// Bytes of stack arguments that the callee takes off (32-bit x86). PowerPC of 32 bits:
    /// what a function with variable arguments is told, 1: no float is in a register, 2: some are.
    /// SPARC of 32 bits: the size of the result in memory, which stands behind the call.
    pop: u32 = 0,
    /// Where the third result and those behind it are: equal floats of a structure, or the elements of
    /// a vector. None of them is an integer of 64 bits where registers have 32.
    more: [max_results - 2]u32 = @splat(none),
    /// The last word: `args` looks for it there.
    nargs: u32,

    pub const max_results = 8;
    pub const words = 8 + max_results - 2;

    /// Where result `r` is.
    pub fn place(c: *const Call, r: usize) u32 {
        return if (r < 2) c.ret[r] else c.more[r - 2];
    }
};

/// What a 32-bit processor's front end offers for integers of 64 bits (split64.sig).
pub const Halves = struct {
    /// The processor moves between an f64 and two halves; else that goes through the stack.
    pack: bool = false,
    /// Where the upper half of a result returned in the first general register goes; none: the next one.
    ret_hi: u32 = none,
    /// Registers a library function may change.
    gp_clobber: u32 = 0,
    sse_clobber: u32 = 0,
    // x.lo, x.hi, y.lo, y.hi
    udiv: Helper = .{},
    sdiv: Helper = .{},
    urem: Helper = .{},
    srem: Helper = .{},
    /// A float to an i64: the float.
    from_f32: Helper = .{},
    from_f64: Helper = .{},
    // In one step for all threads. `order` is the C number, always 5.
    load: Helper = .{}, // address, order
    store: Helper = .{}, // address, lo, hi, order
    swap: Helper = .{}, // address, lo, hi, order
    fetchadd: Helper = .{}, // address, lo, hi, order
    /// address, address of what is expected (what was there is written to it), new lo, new hi, order, order
    cas: Helper = .{},

    pub const Helper = struct {
        /// The caller's symbol; none: there is no such function.
        sym: u32 = none,
        args: [6]u32 = @splat(none), // locations
        ret: [2]u32 = @splat(none), // of the halves
        /// Bytes of stack arguments.
        stack: u32 = 0,
    };
};

/// What ThreadSanitizer's library offers (sanitize.sig): the caller's symbols.
pub const Threads = struct {
    /// For 1, 2, 4, 8 and 16 bytes, at any address: the address.
    read: [5]u32,
    write: [5]u32,
    /// The address, how many bytes.
    read_range: u32,
    write_range: u32,
    /// Where the function was called from.
    entry: u32,
    exit: u32,
    /// Where the two arguments go.
    args: [2]u32,
    /// Registers these functions may change.
    gp_clobber: u32,
    sse_clobber: u32,
    /// Bytes of stack they want.
    stack: u32 = 0,
    /// Not set: only atomic operations are announced, and where the function begins and ends.
    accesses: bool = true,
    /// Null: what is atomic is a call of the library already.
    atomic: ?Atomic = null,

    /// The operations for 1, 2, 4 and 8 bytes. All of them are as strict as can be.
    pub const Atomic = struct {
        /// address, order
        load: [4]u32,
        /// address, value, order
        store: [4]u32,
        exchange: [4]u32,
        fetch_add: [4]u32,
        /// address, what is expected, the new value, order, order where it fails; what was there
        compare_exchange_val: [4]u32,
        /// order
        thread_fence: u32,
        /// Where numbers go, and where one comes back.
        args: [5]u32,
        ret: u32,
        /// Numbers of 32 bits have copies of their sign above them in a register.
        extends: bool,
    };
};

/// Which functions get a value between their variables and what the caller needs again, and how they
/// look whether it is still there before they return (protect.sig).
pub const Canary = struct {
    which: enum {
        /// Those with a `buffer`, or with memory from the stack whose size only the program knows.
        buffers,
        /// Those with any array, or a variable whose address goes anywhere.
        strong,
        all,
    },
    /// The function moves its stack pointer.
    dynamic: bool = false,
    /// Where the value comes from.
    from: union(enum) {
        /// The caller's symbol: a variable of the program.
        variable: u32,
        /// The caller's symbol: called, it leaves the value in the register `ret`, and changes only
        /// what is in `gp_clobber`.
        code: struct { sym: u32, ret: u32, gp_clobber: u32 },
    },
    /// The value in the frame is mixed with the frame's address.
    mixed: bool = false,
    /// The function that ends the program.
    fail: struct {
        sym: u32,
        argument: enum {
            none,
            /// What was in the frame, without the frame's address.
            value,
            /// The address of an empty text.
            text,
        } = .none,
        /// Where the argument goes.
        loc: u32 = none,
        /// Bytes of stack for arguments, and how many of them the function takes off.
        stack: u32 = 0,
        pop: u32 = 0,
        gp_clobber: u32,
        sse_clobber: u32,
    },
    /// Calls that do not return, but through which an exception may leave the function, look too.
    noreturn_: bool = false,
    /// The caller's symbol of code in front of returns that gives the frame back: the look comes
    /// before it.
    last: u32 = none,
};

/// Memory carved front to back; `mark` and `reset` give it back.
pub const Scratch = struct {
    mem: []align(16) u8,
    pos: usize = 0,

    pub fn take(s: *Scratch, comptime T: type, n: usize) Error![]T {
        const start = std.mem.alignForward(usize, s.pos, @alignOf(T));
        const len = std.math.mul(usize, n, @sizeOf(T)) catch return error.NoSpace;
        if (start > s.mem.len or len > s.mem.len - start) return error.NoSpace;
        s.pos = start + len;
        const p: [*]T = @ptrCast(@alignCast(s.mem.ptr + start));
        return p[0..n];
    }
    pub fn fill(s: *Scratch, comptime T: type, n: usize, x: T) Error![]T {
        const r = try s.take(T, n);
        @memset(r, x);
        return r;
    }
};

/// Bytes the prologue takes from the stack below the return address or where that was, and those of
/// them for registers that are given back. Only of processors Windows runs on.
pub const Built = struct { size: u32, saved: u32 };

/// The front end's symbols of `memcpy` and `memmove`, and of `memset`.
pub const Copiers = struct {
    copy: [4]u32 = @splat(none),
    fill: [2]u32 = @splat(none),

    pub fn any(x: *const Copiers) bool {
        for (x.copy ++ x.fill) |s| if (s != none) return true;
        return false;
    }
};

pub const Caps = struct { insts: u32, blocks: u32, extra: u32, slots: u32 };

/// A place in the frame that stays from the end of the prologue to the way out: a register by
/// DWARF's number, or on WebAssembly the number of a local, plus `off`.
pub const Anchor = struct { reg: u32 = none, off: i64 = 0 };

pub const Func = struct {
    insts: []Inst,
    n: u32 = 0,
    blocks: []Block,
    nb: u32 = 0,
    extra: []u32,
    ne: u32 = 0,
    slots: []Slot,
    ns: u32 = 0,
    /// Reachable blocks in reverse postorder (cfg.sig).
    rpo: []B,
    nr: u32 = 0,
    /// Bytes at the bottom of the frame for stack arguments of calls.
    out_args: u32 = 0,
    has_call: bool = false,
    /// The type of an address: i32 on a 32-bit processor.
    ptr: Ty = .i64,
    /// Big-endian: the upper bytes of a number come first in memory, and the upper half of an i64
    /// first in a pair of registers.
    big: bool = false,
    /// A load or store of an address that is no multiple of its size fails: the front end makes
    /// none, and no pass may.
    strict: bool = false,
    /// The processor knows `table`, as `Options.tables`.
    tables: bool = false,
    /// For split64.sig.
    halves: ?*const Halves = null,
    /// Every access to memory is announced to this library.
    threads: ?*const Threads = null,
    /// `optimize` protects the function with it.
    canary: ?*const Canary = null,
    /// For copies.sig.
    copiers: Copiers = .{},
    /// A division costs what a multiplication costs: leave it one.
    cheap_div: bool = false,
    /// Calls and traps from different places of the source stay two, for whoever reads a trace. Not for
    /// front ends that know the places only with debug information: the code would depend on it.
    apart: bool = true,
    /// For the lines of debug information; both may stay empty. When they are full, code just
    /// looks as if it stood at the call around it.
    places: []Place = &.{},
    np: u32 = 0,
    scopes: []Scope = &.{},
    nsc: u32 = 0,
    /// For debug information, set when the code is written: `Slot.off` counts from here in the
    /// slots that are `used`, and this is what `frame` with the number 1 gives.
    slots_at: Anchor = .{},
    frame_at: Anchor = .{},
    built: ?Built = null,
    vars: variables.Vars = .{},

    pub fn init(s: *Scratch, caps: Caps) Error!Func {
        return .{
            .insts = try s.take(Inst, caps.insts),
            .blocks = try s.take(Block, caps.blocks),
            .extra = try s.take(u32, caps.extra),
            .slots = try s.take(Slot, caps.slots),
            .rpo = try s.take(B, caps.blocks),
        };
    }

    pub fn newBlock(f: *Func) Error!B {
        if (f.nb == f.blocks.len) return error.NoSpace;
        f.blocks[f.nb] = .{};
        f.nb += 1;
        return f.nb - 1;
    }
    pub fn newSlot(f: *Func, size: u32, log2_align: u8) Error!u32 {
        if (f.ns == f.slots.len) return error.NoSpace;
        f.slots[f.ns] = .{ .size = size, .log2_align = log2_align };
        f.ns += 1;
        return f.ns - 1;
    }
    pub fn newExtra(f: *Func, n: u32) Error!u32 {
        if (f.extra.len - f.ne < n) return error.NoSpace;
        const at = f.ne;
        f.ne += n;
        return at;
    }
    /// A value for `Inst.loc`. null: no room.
    pub fn newPlace(f: *Func, p: Place) ?u32 {
        if (f.np == f.places.len) return null;
        f.places[f.np] = p;
        f.np += 1;
        return f.np;
    }
    pub fn newScope(f: *Func, x: Scope) ?u32 {
        if (x.loc == 0 or f.nsc == f.scopes.len) return null;
        f.scopes[f.nsc] = x;
        f.nsc += 1;
        return f.nsc;
    }
    /// The next scope on the way from `at` to `to`, which differ: one inside `at` (a greater
    /// number), or the one around it.
    pub fn nextScope(f: *const Func, at: u32, to: u32) u32 {
        var x = to;
        while (x > at) {
            const up = f.scopes[x - 1].parent;
            if (up == at) return x;
            x = up;
        }
        return f.scopes[at - 1].parent;
    }
    /// An instruction in no block yet.
    pub fn make(f: *Func, i: Inst) Error!V {
        if (f.n == f.insts.len) return error.NoSpace;
        f.insts[f.n] = i;
        f.n += 1;
        return f.n - 1;
    }
    pub fn append(f: *Func, b: B, i: Inst) Error!V {
        const v = try f.make(i);
        f.linkLast(b, v);
        return v;
    }
    pub fn linkLast(f: *Func, b: B, v: V) void {
        const blk = &f.blocks[b];
        const i = &f.insts[v];
        i.block = b;
        i.prev = blk.last;
        i.next = none;
        if (blk.last != none) f.insts[blk.last].next = v else blk.first = v;
        blk.last = v;
    }
    pub fn linkFirst(f: *Func, b: B, v: V) void {
        if (f.blocks[b].first == none) return f.linkLast(b, v);
        f.linkBefore(f.blocks[b].first, v);
    }
    pub fn linkBefore(f: *Func, at: V, v: V) void {
        const b = f.insts[at].block;
        const p = f.insts[at].prev;
        const i = &f.insts[v];
        i.block = b;
        i.prev = p;
        i.next = at;
        f.insts[at].prev = v;
        if (p != none) f.insts[p].next = v else f.blocks[b].first = v;
    }
    pub fn linkAfter(f: *Func, at: V, v: V) void {
        const nx = f.insts[at].next;
        if (nx == none) return f.linkLast(f.insts[at].block, v);
        f.linkBefore(nx, v);
    }
    pub fn before(f: *Func, at: V, i: Inst) Error!V {
        const v = try f.make(i);
        f.linkBefore(at, v);
        f.insts[v].loc = f.insts[at].loc;
        return v;
    }
    pub fn unlink(f: *Func, v: V) void {
        const i = &f.insts[v];
        const b = &f.blocks[i.block];
        if (i.prev != none) f.insts[i.prev].next = i.next else b.first = i.next;
        if (i.next != none) f.insts[i.next].prev = i.prev else b.last = i.prev;
        i.prev = none;
        i.next = none;
        i.block = none;
    }
    pub fn remove(f: *Func, v: V) void {
        f.unlink(v);
        // variables.sig may still want to know what it was.
        f.insts[v].scale = @backingInt(f.insts[v].op);
        f.insts[v].op = .nop;
    }
    /// `x` takes the place of `v` everywhere.
    pub fn replaced(f: *Func, v: V, x: V) void {
        if (v < f.vars.became.len) f.vars.became[v] = x;
    }
    /// The front end's place of an instruction with this `loc`.
    pub fn placeOf(f: *const Func, loc: u32) u32 {
        return if (loc == 0 or !f.vars.on) loc else f.vars.places[loc - 1];
    }

    pub fn call(f: *const Func, v: V) *align(4) Call {
        return @ptrCast(&f.extra[f.insts[v].info]);
    }
    /// The (value, location) pairs of a call's arguments.
    pub fn args(f: *const Func, v: V) []u32 {
        const at = f.insts[v].info;
        return f.extra[at + Call.words ..][0 .. 2 * f.extra[at + Call.words - 1]];
    }
    /// The (value, location) pairs of a ret.
    pub fn rets(f: *const Func, v: V) []u32 {
        const at = f.insts[v].aux;
        return f.extra[at + 1 ..][0 .. 2 * f.extra[at]];
    }
    pub fn inputs(f: *const Func, v: V) []u32 {
        const i = &f.insts[v];
        return f.extra[i.aux..][0..f.blocks[i.block].npreds];
    }
    pub fn preds(f: *const Func, b: B) []u32 {
        const blk = &f.blocks[b];
        return f.extra[blk.preds..][0..blk.npreds];
    }

    /// Operand `k` of `v`, or null past the last. A `none` operand is given too.
    pub fn operand(f: *const Func, v: V, k: u32) ?*V {
        const i = &f.insts[v];
        switch (i.op) {
            .phi => {
                const in = f.inputs(v);
                return if (k < in.len) &in[k] else null;
            },
            .call => {
                if (k == 0) return &i.a;
                const ar = f.args(v);
                return if (2 * (k - 1) < ar.len) &ar[2 * (k - 1)] else null;
            },
            .ret => {
                const r = f.rets(v);
                return if (2 * k < r.len) &r[2 * k] else null;
            },
            else => return switch (k) {
                0 => &i.a,
                1 => &i.b,
                2 => &i.c,
                else => null,
            },
        }
    }

    pub fn iconst(f: *Func, at: V, ty: Ty, x: i64) Error!V {
        return f.before(at, .{ .op = .iconst, .ty = ty, .imm = signExtend(x, ty.bits()) });
    }
    /// The type of the value `v`; a comparison's `ty` is its operands'.
    pub fn typeOf(f: *const Func, v: V) Ty {
        const i = &f.insts[v];
        return if (i.op == .icmp or i.op == .fcmp) .i8 else i.ty;
    }
    pub fn constOf(f: *const Func, v: V) ?i64 {
        if (v == none) return null;
        const i = &f.insts[v];
        return if (i.op == .iconst and i.ty.isInt()) i.imm else null;
    }
    pub fn term(f: *const Func, b: B) V {
        return f.blocks[b].last;
    }
    /// The successors of `b`; the same block may be there twice.
    pub fn succs(f: *const Func, b: B) []B {
        const blk = &f.blocks[b];
        if (blk.last != none and f.insts[blk.last].op == .table) {
            const at = f.insts[blk.last].aux;
            return f.extra[at + 2 ..][0..f.extra[at]];
        }
        return blk.succ[0..if (blk.succ[0] == none) 0 else if (blk.succ[1] == none) 1 else 2];
    }
    /// The entries of the `table` `v`: which successor each index goes to.
    pub fn entries(f: *const Func, v: V) []u32 {
        const at = f.insts[v].aux;
        return f.extra[at + 2 + f.extra[at] ..][0..f.extra[at + 1]];
    }
    /// The call that the `invoke` at the end of `b` guards; none: there is no `invoke`.
    pub fn guarded(f: *const Func, b: B) V {
        const last = f.term(b);
        if (last == none or f.insts[last].op != .invoke) return none;
        var v = f.insts[last].prev;
        while (v != none and f.insts[v].op != .call) v = f.insts[v].prev;
        return v;
    }
    pub fn nsucc(f: *const Func, b: B) u32 {
        return @intCast(f.succs(b).len);
    }
    pub fn dominates(f: *const Func, a: B, b: B) bool {
        var x = b;
        const oa = f.blocks[a].order;
        while (f.blocks[x].order > oa) x = f.blocks[x].idom;
        return x == a;
    }
};

test "types and conditions" {
    try std.testing.expectEqual(@as(u32, 8), Ty.v8f32.lanes());
    try std.testing.expectEqual(Ty.v4i64, Ty.vec(.i64, 32));
    try std.testing.expect(Cc.slt.eval(0xff, 1, 8));
    try std.testing.expect(!Cc.ult.eval(0xff, 1, 8));
    for (std.enums.values(Cc)) |c| for ([_]i64{ 0, 1, -1, 127, -128 }) |a| for ([_]i64{ 0, 1, -1, 127, -128 }) |b| {
        try std.testing.expect(c.eval(a, b, 8) != c.invert().eval(a, b, 8));
        try std.testing.expect(c.eval(a, b, 8) == c.swap().eval(b, a, 8));
    };
}
