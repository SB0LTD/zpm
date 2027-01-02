//! @zpm/cxx: a function from its checked tree to the optimizer's IR (src/opt). gen_expr.sig has
//! the expressions, gen_object.sig how objects are made, copied and destroyed and the functions
//! nobody wrote, gen_stmt.sig the statements, arith.sig numbers. Here: instructions, memory, how
//! values are passed, calls, and what has to be destroyed when.
//!
//! Every variable starts as a stack slot; the optimizer makes values of those whose address
//! nobody takes. Integers of up to 64 bits, pointers, float and double are values; 128-bit
//! integers are two; everything else (classes, arrays, long double, pointers to member functions)
//! is handled by its address. Much of this is the same code as for C (cfront/Lower.sig in Sig).
//!
//! Classes: one that cannot be copied bit by bit is passed by the address of a temporary of the
//! caller, who destroys it, and returned in memory of the caller. The others are passed as C does.
//!
//! What a statement leaves to be destroyed is on one stack, `Module.cleanups`: variables until
//! their block ends, temporaries until the whole expression ends. What is made only on some ways
//! through an expression has a flag. What an exception does with that stack is in gen_unwind.sig.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const classes = @import("class.sig");
const parser = @import("parser.sig");
const mangle = @import("mangle.sig");
const module = @import("module.sig");
const cpu_ = @import("cpu.sig");
const numbers = @import("arith.sig");
const gen_expr = @import("gen_expr.sig");
const gen_object = @import("gen_object.sig");
const gen_stmt = @import("gen_stmt.sig");
const gen_virtual = @import("gen_virtual.sig");
const gen_unwind = @import("gen_unwind.sig");
const ubsan = @import("ubsan.sig");
const registers = @import("registers.sig");
const interrupts = @import("interrupts.sig");
const gen_block = @import("gen_block.sig");
const gen_arc = @import("gen_arc.sig");
const objc = @import("objc.sig");
const blocks = @import("blocks.sig");
const gen_coroutine = @import("gen_coroutine.sig");
const variadic_ = @import("variadic.sig");
const x86_vectors = @import("x86_vectors.sig");
const atomics = @import("atomics.sig");
const more_calls = @import("more_calls.sig");
const vector_calls = @import("vector_calls.sig");
const twin = @import("twin.sig");
const wasm_calls = @import("wasm_calls.sig");
const inline_ = @import("inline.sig");
const ms_member = @import("ms_member.sig");
const ms_gen = @import("ms_gen.sig");
const ms_eh = @import("ms_eh.sig");
const landing = @import("landing.sig");
const recipes = @import("recipes.sig");
const mem_calls = @import("mem_calls.sig");
const sve_ = @import("sve.sig");

const ir = opt.ir;
const cabi = opt.cabi;
const V = ir.V;
const B = ir.B;
const Ty = ir.Ty;
const Cc = ir.Cc;
const Loc = ir.Loc;
const none = base.none;
const Type = types.Type;
const Module = module.Module;
const Global = module.Global;
pub const Error = module.Error;

pub const Int = struct { ty: Ty, bits: u16, signed: bool };
/// How a value of a type is kept.
pub const Rep = union(enum) {
    none,
    int: Int,
    /// 65 to 128 bits.
    wide: Int,
    flt: Ty,
    x87,
    /// IEEE binary128
    quad,
    /// PowerPC: two of `double`. See twin.sig.
    twin,
    /// _Float16 and __fp16, in 16 bits of a general register: see half.sig. __bf16: only moved around.
    half,
    mem,

    pub fn isMem(r: Rep) bool {
        return switch (r) {
            .x87, .quad, .twin, .mem => true,
            else => false,
        };
    }
};
/// `loose`: nothing larger than so many bytes is aligned there; 0: whatever it is, it is aligned.
pub const Ref = struct { p: V, off: i64 = 0, loose: u32 = 0 };
pub const Value = union(enum) {
    none,
    v: V,
    pair: [2]V,
    at: Ref,
};
/// Where an object is, or a bit-field.
pub const LVal = struct {
    ref: Ref,
    ty: Type,
    bits: ?Bits = null,
    /// registers.sig: the variable, which is in no memory; `ref` says nothing then.
    register: u32 = none,

    /// `unit`: the integer around the field at ref; .void: it needs single bytes.
    pub const Bits = struct { shift: u32, width: u32, unit: Ty };
};

pub const u64_int: Int = .{ .ty = .i64, .bits = 64, .signed = false };
pub const i32_rep: Rep = .{ .int = .{ .ty = .i32, .bits = 32, .signed = true } };
pub const i64_rep: Rep = .{ .int = .{ .ty = .i64, .bits = 64, .signed = true } };
pub const u64_rep: Rep = .{ .int = u64_int };

/// A variable of the function.
pub const Local = struct {
    decl: u32,
    where: Where,
    /// For debuggers: the block it is in, of `Module.blocks`.
    block: u32 = 0,
    /// Of a coroutine: where its slot is in the frame; none: it stays on the stack, or nobody uses it.
    framed: u32 = none,

    pub const Where = union(enum) {
        slot: u32,
        /// The slot holds its address: references, and parameters passed that way.
        pointer: u32,
        /// Where the caller put it, from the frame pointer.
        caller: i64,
    };
};

/// For debuggers: a statement with variables of its own. The first of a function is the function.
pub const Block = struct { parent: u32 };
/// Where an instruction comes from, when debuggers ask: `ir.Inst.loc` is one more than the number of
/// one of these. Otherwise it is the position itself.
pub const Spot = struct { loc: u32, block: u32 };

/// An object to be destroyed, or something else to be done when control leaves.
pub const Cleanup = struct {
    kind: Kind = .object,
    slot: u32 = none,
    /// The slot holds its address: a variable in the place of the result (result.sig).
    behind: bool = false,
    ty: Type = .basic(.void),
    /// A slot that says whether it was made; none: it was.
    flag: u32 = none,
    /// A temporary that lives as long as the variable it is bound to.
    extended: bool = false,
    /// Of a variable; the statement it stands in and which of its parts that is.
    decl: u32 = none,
    scope: u32 = none,
    child: u32 = 0,
    /// Where it is: a value, and so many bytes behind it.
    /// Of `object`: when `slot` is none.
    p: V = none,
    off: i64 = 0,
    /// Of `place`: which destructor, and `Lower.part` for it. Of `try_` and `memory`: the number in
    /// `Module.tries`, the operator delete.
    variant: mangle.Variant = .complete,
    n: u32 = 0,
    /// Of `memory`.
    bytes: V = none,
    array: bool = false,
    alignment: u32 = 0,
    /// Of `end_catch`: destroying the exception may throw.
    noisy: bool = false,
    /// Of `end_catch`: a handler of Objective-C.
    objc: bool = false,
    /// The code that undoes this and all below it when an exception passes.
    way: B = none,

    pub const Kind = enum {
        object,
        /// A handler ends.
        end_catch,
        /// A `__block` variable in its record in `slot`.
        byref,
        /// Statement `n` of the tree `at_exit`; `noisy`: when an exception passes too.
        run,
        /// The stack pointer goes back to what it was before the array `decl` of variable length: that
        /// is in `slot`.
        stack,
        /// The length of such an array: nothing to do, but no jump may pass it by.
        length,
        // The others but `frame` do nothing on ordinary ways.
        try_,
        /// Part of an object that is not complete yet.
        place,
        /// Elements of an array that is not.
        range,
        /// The memory of a coroutine: `n` is its number in `Unit.coroutines`.
        frame,
        /// The same while the coroutine is started.
        new_frame,
        /// ThreadSanitizer hears that the function is left.
        exit,
        /// Memory of `new` whose object is being made.
        memory,
        /// A static variable that is being made.
        guard,
        /// An exception object that is being made.
        exception,
        dead,

        pub fn isExceptional(k: Kind) bool {
            return switch (k) {
                .place, .range, .new_frame, .exit, .memory, .guard, .exception => true,
                else => false,
            };
        }
    };
};

/// The numbers as their type has them, extended to 128 bits.
pub const Case = struct { lo: i128, hi: i128, block: B };
pub const Exit = struct { block: B, depth: u32 };
/// The switch around: its cases from `first` on in `Module.cases`.
pub const Switch = struct { int: Int, first: u32, default: B = none, depth: u32 };

/// A whole expression, after which its temporaries are over.
pub const Full = struct {
    mark: u32 = 0,
    /// Where it begins: flags are set to 0 there.
    block: B = 0,
    after: V = none,
    /// Inside of `&&`, `||` and `?:`.
    conditional: u32 = 0,
};

/// Temporaries that outlive their expression, by their trees.
pub const Extended = struct {
    items: [32]u32 = undefined,
    len: u32 = 0,
    /// The static variable they belong to: then they are static too.
    static: u32 = none,

    pub fn find(x: *const Extended, tree: u32) ?u32 {
        for (x.items[0..x.len], 0..) |t, i| if (t == tree) return @intCast(i);
        return null;
    }
};

/// `throws`: an exception may leave it.
pub const Blob = struct {
    gp: u32 = 0,
    sse: u32 = 0,
    ret: [2]Out = .{ .{}, .{} },
    noreturn_: bool = false,
    throws: bool = false,
    stack: u32 = 0,
    pop: u32 = 0,
    /// The results behind the first two, and where their values go.
    more: []const Out = &.{},
    got: []V = &.{},
};
pub const Out = struct { ty: Ty = .void, loc: u32 = none };
pub const Target = union(enum) { sym: u32, ptr: V };
/// `ty`: for the sign of what is widened; null: signed.
/// `begins`: it is the first element of this vector, whose elements follow: vector_calls.sig.
/// `block`: the argument is at `place` of it already.
pub const Arg = struct { x: Value, ty: ?Type = null, t: cabi.Type, named: bool = true, begins: ?*const cabi.Type = null, block: ?ms_member.Block = null, place: u32 = 0 };
/// What a function gives back. `by_address`: an object made in memory of the caller.
/// `hidden`: see ms_member.sig.
pub const Result = struct { rep: Rep, t: cabi.Type, by_address: bool = false, hidden: ms_member.Hidden = .usual };

pub fn at(r: Ref, off: i64) Ref {
    return .{ .p = r.p, .off = r.off + off, .loose = r.loose };
}

pub fn partType(size: u32, sse: bool) Ty {
    if (sse) return if (size <= 4) .f32 else if (size <= 8) .f64 else if (size <= 16) .v2i64 else .v4i64;
    return if (size <= 1) .i8 else if (size <= 2) .i16 else if (size <= 4) .i32 else .i64;
}

pub fn clobbers(abi: cabi.Abi) struct { gp: u32, sse: u32 } {
    return switch (abi) {
        .sysv => .{ .gp = 0x0fc7, .sse = 0xffff },
        .win64 => .{ .gp = 0x0f07, .sse = 0x003f },
        else => .{ .gp = 0x4007_ffff, .sse = 0xffff_00ff },
    };
}

// ---- questions about types and declarations ----

/// Whether something happens at the end of the life of an object of this type.
pub fn needsDestroying(u: *const unit.Unit, ty: Type) bool {
    return objc.isManaged(u, ty) or hasDestructor(u, ty);
}
/// The same without the variables whose objects ARC counts: static ones keep them to the end.
pub fn hasDestructor(u: *const unit.Unit, ty: Type) bool {
    const c = u.classType(u.types.cvOf(ty)) orelse return false;
    if (u.classOf(c).block) {
        // Its captures are destroyed one by one.
        for (u.fieldsOf(c)[blocks.head_fields..]) |f| if (!u.types.isRef(u.decl(f).ty) and needsDestroying(u, u.decl(f).ty)) return true;
        return false;
    }
    // Which member of an unnamed union is there only the program knows: it destroys that itself.
    if (isUnnamedUnion(u, c)) return false;
    return !u.classOf(c).trivial_destructor;
}
/// `union { ... };` as a member or variable without a name.
pub fn isUnnamedUnion(u: *const unit.Unit, c: u32) bool {
    return u.decl(c).flags.anonymous and u.classOf(c).key == .@"union";
}

/// A variable or parameter that every call of a function has anew.
pub fn isAutomatic(u: *const unit.Unit, d: u32) bool {
    const x = u.decl(d);
    if (x.kind == .parameter) return true;
    if (x.kind != .variable or x.flags.static or x.flags.@"extern" or x.flags.thread_local or x.scope == none) return false;
    return switch (u.scope(x.scope).kind) {
        .block, .function, .params => true,
        else => false,
    };
}

/// Whether `f` works on an object.
pub fn hasThis(u: *const unit.Unit, f: u32) bool {
    return u.memberOf(f) != null and !u.decl(f).flags.static;
}

/// Not a bit-field without a name, which only takes room.
pub fn isMember(u: *const unit.Unit, d: u32) bool {
    return !(u.fieldOf(d).is_bits and u.decl(d).name == none);
}

/// How far a `to` is from the start of a `from` that has it as a base, or the other way round.
pub fn baseOffset(u: *unit.Unit, from: u32, to: u32, loc: u32) Error!i64 {
    if (from == to) return 0;
    const virtual_ = "this conversion is not possible: there is a virtual base on the way, or several ways";
    if (try layout.findBase(u, from, to)) |q| {
        if (q.through != none or q.ambiguous) return u.fail(loc, virtual_, none);
        return @intCast(q.offset);
    }
    if (try layout.findBase(u, to, from)) |q| {
        if (q.through != none or q.ambiguous) return u.fail(loc, virtual_, none);
        return -@as(i64, @intCast(q.offset));
    }
    return u.fail(loc, "these classes have nothing to do with each other", none);
}

// ---- a whole function ----

/// Makes the function `g` and gives it to the backend.
pub fn compile(m: *Module, g: *Global, backend: anytype) Error!void {
    if (g.what == .function and registers.isNaked(m.u, g.decl)) return registers.writeNaked(m, g);
    if (g.what == .function) if (try interrupts.before(m, g)) |body| {
        const own = g.*;
        g.link = body;
        g.binding = .local;
        try writeFunction(m, g, backend);
        g.link = own.link;
        g.binding = own.binding;
        return interrupts.after(m, g, body);
    };
    if (g.body.len != 0) {
        g.link = g.body;
        // Only this file calls the code itself. What every file may have, it has once like the entry.
        if (g.binding != .once) g.binding = .local;
        defer {
            g.link = g.entry;
            g.binding = g.own_binding;
        }
        try writeFunction(m, g, backend);
    }
    if (g.body.len != 0) return sve_.writeEntry(m, g);
    return writeFunction(m, g, backend);
}
fn writeFunction(m: *Module, g: *Global, backend: anytype) Error!void {
    // First, since what a failed attempt has written is taken back.
    if (g.what == .function) try gen_coroutine.prepare(m, g, backend);
    const loc = if (g.decl != none) m.u.decl(g.decl).loc else 0;
    var text = if (m.out) |w| w.end else 0;
    var insts: u32 = 32_000;
    while (insts > 4000 and sizeFor(insts) > m.mem.len) insts /= 2;
    var full = m.o.optimize and !isExact(m, g);
    m.inl.alone = false;
    while (true) {
        attempt(m, g, insts, full, backend) catch |e| {
            if (m.out) |w| w.end = text;
            defer m.why = null;
            switch (e) {
                error.Again => {
                    try inline_.summarize(m);
                    if (m.out) |w| text = w.end;
                },
                error.Invalid => return error.Invalid,
                error.NoSpace => {
                    if (insts >= 1 << 24 or sizeFor(2 * insts) > m.mem.len) return error.NoSpace;
                    insts *= 2;
                },
                error.Unsupported => {
                    if (!m.o.optimize and m.inl.isOn() and !m.inl.alone) {
                        m.inl.alone = true;
                    } else if (!full) return if (m.why) |why| m.fail(loc, why, none) else m.fail(loc, "the code generator cannot compile '{s}' yet", nameOf(m, g));
                    // An optimization led to something the last step cannot write.
                    full = false;
                },
            }
            continue;
        };
        return;
    }
}
/// Whether its results may depend on the state of the floating-point unit.
fn isExact(m: *const Module, g: *const Global) bool {
    if (g.what != .function and g.what != .coroutine) return false;
    return if (m.u.linkageOf(g.decl)) |k| k.exact_math else false;
}
fn sizeFor(insts: u32) usize {
    return @as(usize, insts) * 260 + (1 << 16);
}
fn nameOf(m: *Module, g: *const Global) base.Sym {
    return if (g.decl != none) m.u.decl(g.decl).name else m.u.symbols.find(g.link) orelse none;
}

/// Lowers `g` only to see whether its callers want a copy.
pub fn keepFunction(m: *Module, g: *Global) Error!void {
    var insts: u32 = 16_000;
    while (insts > 4000 and sizeFor(insts) > m.mem.len) insts /= 2;
    attempt(m, g, insts, true, null) catch |e| switch (e) {
        error.Again => unreachable,
        else => |x| return x,
    };
}

/// `backend` null: for `inline_.keep`. `Again`: there are functions to look at first.
fn attempt(m: *Module, g: *Global, insts: u32, full: bool, backend: anytype) (Error || error{Again})!void {
    const keeping = @TypeOf(backend) == @TypeOf(null);
    // Without optimizing only what has to be copied is.
    const inlines = (full or (!m.o.optimize and !m.inl.alone)) and m.inl.isOn() and g.what != .coroutine;
    const later = m.inl.later;
    m.inl.later = inlines;
    defer m.inl.later = later;
    m.inl.throwing.len = 0;
    m.blobs.len = 0;
    m.work.pos = 0;
    m.cleanups.len = 0;
    m.labels.len = 0;
    m.cases.len = 0;
    m.resumes.len = 0;
    m.tries.len = 0;
    m.catches.len = 0;
    m.filters.len = 0;
    m.actions.len = 0;
    m.chain.len = 0;
    m.spots.len = 0;
    m.blocks.len = 0;
    _ = try m.blocks.add(.{ .parent = none });
    // The newest first: then the places of the older ones are as they were.
    while (m.local_list.len != 0) {
        m.local_list.len -= 1;
        m.locals.remove(m.local_list.items[m.local_list.len].decl);
    }
    const features = m.features;
    defer {
        m.features = features;
        m.x86 = m.x86_all;
    }
    switch (g.what) {
        .function, .coroutine, .coroutine_end => if (try x86_vectors.setOf(m, g.decl)) |x| {
            m.x86 = x;
            m.features = x.generator();
        },
        else => {},
    }
    var s: ir.Scratch = .{ .mem = m.mem };
    var f: ir.Func = try .init(&s, .{ .insts = insts, .blocks = insts / 4, .extra = insts, .slots = insts / 4 });
    var l: Lower = .{
        .m = m,
        .p = m.p,
        .u = m.u,
        .f = &f,
        .ptr = .int(m.wordSize()),
        .g = g,
        .abi = m.abi,
        .loc = if (g.decl != none) m.u.decl(g.decl).loc else 0,
        .keeping = keeping,
    };
    const asked = ubsan.asked(m.u, if (g.what == .function or g.what == .coroutine or g.what == .coroutine_end) g.decl else none);
    l.san = ubsan.options(m, &asked);
    l.no_coverage = asked.no_coverage;
    f.ptr = l.ptr;
    f.apart = false;
    f.big = m.u.target.isBig();
    f.strict = m.o.strict_align;
    f.tables = m.knowsTables();
    var halves: ir.Halves = .{};
    // A division takes as long as an addition there, and a multiplication for it more instructions.
    f.cheap_div = m.arch.isBpf();
    if (l.ptr != .i64 and !l.hasEights()) {
        const c = m.cpu orelse return error.Unsupported;
        halves = try c.halves(c.ctx, m);
        f.halves = &halves;
    }
    l.cur = try f.newBlock();
    switch (g.what) {
        .function => {
            l.quiet = gen_unwind.on(&l) and try gen_unwind.isQuiet(&l, g.decl, .basic(.void));
            try gen_unwind.keepExit(&l);
            try l.wholeFunction(g.decl, g.variant);
        },
        .initializer => try gen_object.initializer(&l, g.decl),
        .destroyer => try gen_object.destroyer(&l, g.decl, g.n, g.ty),
        .start => try gen_object.start(&l),
        .at_exit => try gen_object.registerEnd(&l, g.decl),
        // The objects it is given cannot be passed on: it is the lambda's body once more.
        .invoker => if (try ms_member.anyInPlace(&l, m.u.paramsOf(g.decl))) {
            l.quiet = gen_unwind.on(&l) and try gen_unwind.isQuiet(&l, g.decl, .basic(.void));
            try gen_unwind.keepExit(&l);
            try l.wholeFunction(g.decl, .plain);
        } else try gen_object.invoker(&l, g.decl),
        // Nobody can pass on arguments whose number is not known: such a thunk is the function once more.
        .thunk => if (m.u.target.msvc()) try ms_gen.thunk(&l) else if (m.u.types.node(m.u.decl(g.decl).ty).flags.variadic) {
            l.quiet = gen_unwind.on(&l) and try gen_unwind.isQuiet(&l, g.decl, .basic(.void));
            try l.wholeFunction(g.decl, g.variant);
        } else try gen_virtual.thunk(&l),
        .thread_wrapper => try gen_object.threadWrapper(&l, g.decl),
        .thread_init => try gen_object.threadInit(&l, g.decl),
        .thread_start => try gen_object.threadStart(&l),
        .coroutine => try gen_coroutine.body(&l, g.decl),
        .coroutine_end => try gen_coroutine.ending(&l, g.decl),
        .noop => try gen_coroutine.nothing(&l),
        .block_copy => try gen_block.helper(&l, g.decl, true),
        .block_destroy => try gen_block.helper(&l, g.decl, false),
        .byref_copy => try gen_block.variableHelper(&l, g.decl, true),
        .byref_destroy => try gen_block.variableHelper(&l, g.decl, false),
        else => return error.Unsupported,
    }
    try wasm_calls.define(&l);
    _ = try l.add(.{ .op = .unreach });
    if (l.goto_block != none) try gen_stmt.computedGotos(&l, g.decl);
    if (l.trap_block != none) {
        l.cur = l.trap_block;
        _ = try l.add(.{ .op = .trap });
    }
    try l.closeBlocks();
    // Nor is it copied, or anything into it.
    l.volatile_locals = l.volatile_locals or l.twice;
    if (l.twice) for (f.insts[0..f.n]) |*i| if (i.op == .load or i.op == .store) {
        i.flags.@"volatile" = true;
    };
    var last: u32 = none;
    const moves = l.dynamic or landing.inList(&l);
    if (moves) if (m.cpu) |c| if (c.has_base) {
        last = try l.endStacks(c.end_stack);
    };
    var canary: ir.Canary = undefined;
    if (m.protect) |*x| if (g.what != .function or !(if (m.u.linkageOf(g.decl)) |k| k.unprotected else false)) {
        canary = try x.canary(m);
        canary.dynamic = moves;
        canary.last = last;
        // An exception that finds nobody in this function leaves it without a return.
        canary.noreturn_ = gen_unwind.on(&l);
        f.canary = &canary;
    };
    if (g.what == .coroutine) try gen_coroutine.move(&l, &s);
    // Copies of a function do not name its variables.
    if (!keeping) if (m.debug) |*d| d.follow(&l);
    var threads: ir.Threads = undefined;
    const cover = m.o.coverage;
    const outside = if (m.o.tsan or cover.places()) try opt.coverage.callsOf(&l, l.newState(false), l.changed().gp, l.changed().sse) else null;
    if (m.o.tsan) {
        const x = &outside.?;
        threads = try opt.sanitize.libraryOf(m, &x.out, x.numbers, x.ret, m.arch != .x86_64 and m.arch != .aarch64);
        threads.accesses = !asked.no_tsan;
        f.threads = &threads;
    }
    if (m.o.builtins and !m.arch.isWasm()) f.copiers = try m.copiers();
    if (keeping) {
        // Its variables count in the frame they end up in, and the caller announces what it does.
        f.canary = null;
        f.threads = null;
        return inline_.keep(&l, &s);
    }
    if (inlines) {
        if (try inline_.isMissing(&l)) return error.Again;
        if (!l.volatile_locals) try inline_.run(&l, &s);
    }
    if (full) {
        // The lanes of ARM64's vectors stand in another order in memory then.
        const lanes = m.arch == .aarch64 and !f.big;
        if (x86_vectors.on(&l)) try opt.x86_lower.elements(&f, &s, m.x86, m.arch == .x86_64);
        try opt.optimize(&f, &s, .{
            .bytes = if (f.big or m.o.small or m.o.general_only or !m.o.vectorize or m.cpu != null) 0 else if (m.features.avx2) 32 else 16,
            .mul32 = !m.o.general_only and (lanes or m.features.sse41),
            .small = !m.o.general_only and (lanes or m.features.avx2),
            .tables = m.knowsTables(),
            .masks = m.cpu == null and !m.o.general_only and !f.big,
            .cmp64 = lanes or m.features.sse42,
            .unaligned = m.cpu == null and !m.o.strict_align,
            .widen = m.cpu == null,
            .dot = m.arch == .x86_64 and !m.o.general_only,
            .off = m.o.off,
        });
    } else {
        try opt.cfg.analyze(&f, &s);
        if (opt.cfg.tidy(&f)) try opt.cfg.analyze(&f, &s);
        if (m.o.optimize or !m.o.debug_lines) try opt.mem2reg.run(&f, &s);
        _ = try opt.simplify.dce(&f, &s);
        if (m.o.tsan) _ = try opt.sanitize.run(&f, &s, &threads);
        if (f.canary) |c| _ = try opt.protect.run(&f, &s, c);
    }
    if (inlines) try inline_.needLeft(&l);
    if (!l.no_coverage and cover.places()) {
        const once = g.selectany and m.format == .elf;
        const n = try opt.coverage.run(&l, &s, cover, .{ .macho = m.format == .macho, .sigil = m.sigil(), .group = if (once) try m.quoted(g.link) else null }, &outside.?.out);
        m.counted = m.counted or n != 0;
    }
    try backend.function(&l, &s);
}

/// Whether x86-64 gives back a value of type `ty` through a pointer that comes first.
pub fn returnsInMemory(m: *Module, ty: Type) Error!bool {
    // Nothing is made: only the types are looked at.
    var l: Lower = .{ .m = m, .p = m.p, .u = m.u, .f = undefined, .ptr = .int(m.wordSize()), .g = undefined, .abi = m.abi };
    const r = try l.resultOf(ty);
    var s = l.newState(false);
    return s.ret(r.t).kind == .pointer;
}

pub const Lower = struct {
    m: *Module,
    p: *parser.Parser,
    u: *unit.Unit,
    f: *ir.Func,
    /// A number as large as an address.
    ptr: Ty,
    g: *const Global,
    abi: cabi.Abi,
    /// How this function itself is called, when that is the way of another system; `abi` is how the
    /// ones are that it calls.
    foreign: ?cabi.Abi = null,
    cur: B = 0,
    loc: u32 = 0,

    ret: cabi.Pass = .{ .kind = .ignore },
    /// Bytes of its arguments that the function takes off the stack.
    pops: u32 = 0,
    result: Result = .{ .rep = .none, .t = .{ .size = 0, .alignment = 1, .leaves = &.{} } },
    ret_ty: Type = .basic(.void),
    ret_slot: u32 = none,
    this_slot: u32 = none,
    /// Of a constructor or destructor of a base with virtual bases: the VTT it was given. `part`: the
    /// first word of what the next base is given.
    vtt_slot: u32 = none,
    part: u32 = 0,
    /// PowerPC and z/Architecture: parameters in vector registers, which are stored when all others are.
    vrs: [12]more_calls.Vr = undefined,
    nvrs: u32 = 0,
    late: [8]vector_calls.Late = undefined,
    nlate: u32 = 0,
    /// Of a destructor: what `return` goes to.
    epilogue: B = none,

    break_: ?Exit = null,
    continue_: ?Exit = null,
    switch_: ?*Switch = null,
    /// The statement being made, and which of its parts.
    scope: u32 = none,
    child: u32 = 0,
    debug_block: u32 = 0,
    /// The first of `Module.labels` by the lowest bits of its declaration.
    labels: [256]u32 = @splat(none),
    /// Where all computed gotos meet, and what they were given.
    goto_block: B = none,
    goto_slot: u32 = none,
    body: u32 = none,
    /// The `({ ... })` that are being made, the inner ones last, and the cleanups that were there before.
    inside: [64]struct { tree: u32, depth: u32 } = undefined,
    ninside: u32 = 0,

    full: Full = .{},
    extended: Extended = .{},
    /// Variables that get a result when the call at hand is over: gen_arc.sig.
    backs: [16]gen_arc.Back = undefined,
    nbacks: u32 = 0,

    /// Of a variadic function: what its named parameters use, and where the registers are saved.
    va: struct { on: bool = false, gp: u32 = 0, sse: u32 = 0, stack: i64 = 0, area: u32 = none } = .{},
    volatile_locals: bool = false,
    dynamic: bool = false,
    /// Calls with a `ms_member.Block` whose arguments are being computed, and a variable with the stack
    /// pointer from before the outermost of them, or 0.
    blocks_open: u32 = 0,
    pending: u32 = none,
    /// The function is only made for `inline_.keep`, and never runs as it is.
    keeping: bool = false,
    /// Registers that blobs and calls with another convention write.
    touched_gp: u32 = 0,
    touched_sse: u32 = 0,
    trap_block: B = none,
    // ubsan.sig
    /// -fsanitize=undefined: the checks of this function.
    san: opt.ubsan.Options = .{},
    /// The type of the arithmetic that is being done for an expression of the program; null: for
    /// something else, which needs no checks.
    site: ?Type = null,
    /// The sum being made is used as an address at once; the element named next is only named.
    used: bool = false,
    edge: bool = false,
    /// It calls setjmp: values must be in memory when that returns again.
    twice: bool = false,
    /// `no_sanitize("coverage")`
    no_coverage: bool = false,
    co: gen_coroutine.State = .{},
    /// Scalable vectors: sve.sig.
    sve: sve_.State = .{},

    // gen_unwind.sig
    /// This function must not throw.
    quiet: bool = false,
    /// It may end the program by not saying what an exception does in it.
    strict: bool = false,
    /// In a destructor whose body is a `try`: handlers find the parts destroyed, whatever `quiet` says.
    guarded: bool = false,
    /// In a handler of such a constructor: `return` is not possible.
    in_handler: bool = false,
    /// The next call does not throw.
    nothrow: bool = false,
    /// In which way the next function is called; `usual`: that of C.
    how: types.Convention = .usual,
    /// Visual C++: of a constructor, whether the object is not part of a larger one; of a destructor in
    /// a table, what it has to do besides. A slot, 4 bytes.
    order_slot: u32 = none,
    /// An exception passes while this code runs: another one ends the program.
    unwinding: bool = false,
    /// Entries of `Module.cleanups`, from the first of these to before the second, that are being
    /// undone on an ordinary way: an exception finds only what is below, and what was added since.
    hole: [2]u32 = .{ 0, 0 },
    /// Calls with a landing pad.
    guards: u32 = 0,
    exception_slot: u32 = none,
    selector_slot: u32 = none,
    pad_symbol: u32 = none,
    /// WebAssembly: the name of the table that landing.sig writes for this function.
    exception_table: []const u8 = "",
    resume_block: B = none,
    stop_block: B = none,

    pub const SanType = Type;
    pub const Operand = struct { x: Value, rep: Rep };
    pub const sanPlace = ubsan.place;
    pub const sanType = ubsan.typeOf;
    /// Whether coverage wants to hear of these.
    pub fn traces(l: *const Lower, comptime what: enum { compare, divide, indirect }) bool {
        return @field(l.m.o.coverage, @tagName(what)) and !l.no_coverage;
    }

    // arith.sig
    pub const toInt = numbers.toInt;
    pub const resize = numbers.resize;
    pub const wrap = numbers.wrap;
    pub const wrapWide = numbers.wrapWide;
    pub const toWide = numbers.toWide;
    pub const floatToU64 = numbers.floatToU64;
    pub const u64ToFloat = numbers.u64ToFloat;
    pub const convert = numbers.convert;
    pub const x87 = numbers.x87;
    pub const x87ToInt = numbers.x87ToInt;
    pub const truth = numbers.truth;
    pub const arith = numbers.arith;
    pub const sourceArith = numbers.sourceArith;
    pub const intArith = numbers.intArith;
    pub const overflows = numbers.overflows;
    pub const wideArith = numbers.wideArith;
    pub const compare = numbers.compare;
    pub const negate = numbers.negate;
    // gen_expr.sig
    pub const expr = gen_expr.expr;
    pub const place = gen_expr.place;
    pub const address = gen_expr.address;
    pub const discard = gen_expr.discard;
    pub const cond = gen_expr.cond;
    pub const field = gen_expr.field;
    // gen_object.sig
    pub const make = gen_object.make;
    pub const initialize = gen_object.initialize;
    pub const destroy = gen_object.destroy;
    // gen_stmt.sig
    pub const stmt = gen_stmt.stmt;

    pub fn fail(l: *Lower, message: []const u8) error{Invalid} {
        return l.m.fail(l.loc, message, none);
    }
    /// An error at tree `i`.
    pub fn no(l: *Lower, i: u32, message: []const u8) error{Invalid} {
        const loc = l.u.tree(i).loc;
        return l.m.fail(if (loc != 0) loc else l.loc, message, none);
    }
    /// Text that lives until the statement ends.
    pub fn format(l: *Lower, comptime f: []const u8, args: anytype) Error![]const u8 {
        const w = &l.m.work;
        const s = std.fmt.bufPrint(w.mem[w.pos..], f, args) catch return error.NoSpace;
        w.pos += s.len;
        return s;
    }

    fn wholeFunction(l: *Lower, d: u32, v: mangle.Variant) Error!void {
        const u = l.u;
        const x = u.funcOf(d).*;
        // The whole destructor of Visual C++ only calls that of the class and those of its virtual bases.
        const elsewhere = u.target.msvc() and x.role == .destructor and v == .complete;
        const written = !elsewhere and (!x.synthesized or (x.role == .constructor and (u.decl(d).a != none or !classes.isCopyLike(u, d))));
        if (x.role == .destructor and v == .vector_deleting) {
            try l.parameters(d);
            return ms_gen.deleting(l, d);
        }
        if (x.role == .destructor and v == .deleting) {
            try l.parameters(d);
            return gen_object.deleting(l, d);
        }
        if (written) try l.m.readBody(d);
        if (u.funcOf(d).co != none) {
            if (u.options.arc) return l.fail("coroutines are not supported yet with ARC");
            return gen_coroutine.start(l, d);
        }
        if (l.g.what == .invoker) {
            try l.parametersOf(d, false);
            l.this_slot = try l.newSlot(8, 8);
            try l.store(l.ptr, try l.slotRef(l.this_slot), try l.addr(try l.temp(1, 1)), false);
        } else try l.parameters(d);
        if (l.g.what == .thunk and !u.target.msvc()) try gen_virtual.moveThis(l);
        if (u.target.msvc()) try ms_gen.ownParameters(l, d);
        try gen_arc.parameters(l, d);
        const y = u.funcOf(d).*;
        l.body = y.body;
        switch (y.role) {
            .constructor => if (written) try gen_object.constructor(l, d, v) else try gen_object.copier(l, d, v),
            .destructor => return gen_object.destructor(l, d, v, written),
            else => {
                if (!written) return gen_object.copier(l, d, v);
                try l.stmt(y.body);
            },
        }
        // The end of the body.
        if (l.nbacks != 0) return l.fail("the address of a variable is given for a result where that is not supported yet");
        try l.leave(0);
        if (l.returnsThis(d, v)) return l.returnValue(.{ .v = try l.this() });
        if (l.result.rep == .none and !l.result.by_address and l.ret.kind == .ignore) return l.returnValue(.none);
        if (isMain(u, d)) return l.returnValue(.{ .v = try l.con(l.intRep().int.ty, 0) });
        // In C only the caller may not look at the result then.
        if (u.options.c and !u.decl(d).flags.noreturn) return l.returnUnsaid();
        // Without a value nothing may get here.
        return ubsan.end(l);
    }
    /// The end of a function of C that has a result and does not say which: zeros.
    pub fn returnUnsaid(l: *Lower) Error!void {
        if (l.ret.kind != .parts and l.ret.kind != .x87) return l.returnValue(.none);
        const z = try l.measure(l.ret_ty);
        const t = try l.temp(z.size, @max(8, z.alignment));
        try l.clear(t, z.size);
        return l.returnValue(.{ .at = t });
    }
    fn isMain(u: *const unit.Unit, d: u32) bool {
        const x = u.decl(d);
        return u.memberOf(d) == null and x.scope != none and u.scope(x.scope).kind == .global and std.mem.eql(u8, u.text(x.name), "main");
    }

    /// An empty block that is not reached still needs an end.
    fn closeBlocks(l: *Lower) Error!void {
        for (0..l.f.nb) |b| {
            const t = l.f.blocks[b].last;
            if (t != none and l.f.insts[t].op.isTerm()) continue;
            l.cur = @intCast(b);
            _ = try l.add(.{ .op = .unreach });
        }
    }

    /// `alloca` moved the stack pointer: every return puts it back first.
    fn endStacks(l: *Lower, text: []const u8) Error!u32 {
        const sym = try l.m.blob(text);
        for (0..l.f.nb) |b| {
            const t = l.f.blocks[b].last;
            if (t == none or l.f.insts[t].op != .ret) continue;
            const info = try l.f.newExtra(ir.Call.words);
            l.f.extra[info..][0..ir.Call.words].* = .{ 0, 0, none, none, 0, 0, 0, none, none, none, none, none, none, 0 };
            _ = try l.f.before(t, .{ .op = .call, .aux = sym, .info = info, .loc = l.f.insts[t].loc });
        }
        return sym;
    }

    // ---- addresses ----

    /// `size_t`.
    pub fn ptrInt(l: *const Lower) Int {
        return .{ .ty = l.ptr, .bits = @intCast(l.ptr.bits()), .signed = false };
    }
    pub fn ptrRep(l: *const Lower) Rep {
        return .{ .int = l.ptrInt() };
    }
    /// `ptrdiff_t`.
    pub fn ptrDiff(l: *const Lower) Int {
        return .{ .ty = l.ptr, .bits = @intCast(l.ptr.bits()), .signed = true };
    }
    /// C's `int`, which AVR has with 16 bits.
    pub fn intRep(l: *const Lower) Rep {
        return if (l.m.arch == .avr) .{ .int = .{ .ty = .i16, .bits = 16, .signed = true } } else i32_rep;
    }
    /// Bytes of an address.
    pub fn word(l: *const Lower) u32 {
        return l.ptr.size();
    }
    /// The `n`th word behind `r`.
    pub fn wordAt(l: *const Lower, r: Ref, n: i64) Ref {
        return at(r, n * l.word());
    }
    pub fn isBig(l: *const Lower) bool {
        return l.u.target.isBig();
    }
    /// There are integers of 64 bits, whatever an address has.
    pub fn hasEights(l: *const Lower) bool {
        return l.ptr == .i64 or l.m.arch.isWasm();
    }
    /// The first register for arguments of functions and of instructions as text; on x86 eax.
    pub fn reg(l: *const Lower, k: u32) u32 {
        return Loc.gp((if (l.m.cpu) |c| c.first else 0) + k);
    }
    /// What a called function may change.
    pub fn changed(l: *const Lower) cpu_.Clobbers {
        if (l.m.cpu) |c| return c.clobbers;
        const c = clobbers(l.abi);
        return .{ .gp = c.gp, .sse = if (l.m.o.general_only) 0 else c.sse };
    }

    // ---- instructions ----

    fn spot(l: *Lower) Error!u32 {
        const m = l.m;
        if (m.debug == null or l.loc == 0) return l.loc;
        const n = m.spots.len;
        if (n != 0) {
            const last = m.spots.at(n - 1);
            if (last.loc == l.loc and last.block == l.debug_block) return n;
        }
        return try m.spots.add(.{ .loc = l.loc, .block = l.debug_block }) + 1;
    }
    /// What follows belongs to a block of its own; the caller puts `debug_block` back.
    pub fn openBlock(l: *Lower) Error!void {
        if (l.m.debug == null) return;
        l.debug_block = try l.m.blocks.add(.{ .parent = l.debug_block });
    }
    pub fn add(l: *Lower, inst: ir.Inst) Error!V {
        var i = inst;
        i.loc = try l.spot();
        if (i.op == .param) {
            // All of them stand first.
            const v = try l.f.make(i);
            var x = l.f.blocks[0].first;
            while (x != none and l.f.insts[x].op == .param) x = l.f.insts[x].next;
            if (x == none) l.f.linkLast(0, v) else l.f.linkBefore(x, v);
            return v;
        }
        return l.f.append(l.cur, i);
    }
    pub fn con(l: *Lower, ty: Ty, x: i64) Error!V {
        return l.add(.{ .op = .iconst, .ty = ty, .imm = ir.signExtend(x, ty.bits()) });
    }
    pub fn bin(l: *Lower, op: ir.Op, ty: Ty, a: V, b: V) Error!V {
        return l.add(.{ .op = op, .ty = ty, .a = a, .b = b });
    }
    /// With a constant on the right.
    pub fn binc(l: *Lower, op: ir.Op, ty: Ty, a: V, x: i64) Error!V {
        return l.add(.{ .op = op, .ty = ty, .a = a, .imm = ir.signExtend(x, ty.bits()) });
    }
    pub fn un(l: *Lower, op: ir.Op, ty: Ty, a: V) Error!V {
        return l.add(.{ .op = op, .ty = ty, .a = a });
    }
    pub fn conv(l: *Lower, op: ir.Op, ty: Ty, from: Ty, a: V) Error!V {
        return l.add(.{ .op = op, .ty = ty, .from = from, .a = a });
    }
    pub fn cmp(l: *Lower, cc: Cc, ty: Ty, a: V, b: V) Error!V {
        return l.add(.{ .op = if (ty.isFloat()) .fcmp else .icmp, .cc = cc, .ty = ty, .a = a, .b = b });
    }
    pub fn cmpc(l: *Lower, cc: Cc, ty: Ty, a: V, x: i64) Error!V {
        return l.add(.{ .op = .icmp, .cc = cc, .ty = ty, .a = a, .imm = ir.signExtend(x, ty.bits()) });
    }
    pub fn sel(l: *Lower, ty: Ty, c: V, x: V, y: V) Error!V {
        return l.add(.{ .op = .select, .ty = ty, .a = c, .b = x, .c = y });
    }

    pub fn newBlock(l: *Lower) Error!B {
        return l.f.newBlock();
    }
    /// Ends the block; what follows is reached only by a label.
    pub fn goto(l: *Lower, b: B) Error!void {
        _ = try l.add(.{ .op = .br });
        l.f.blocks[l.cur].succ = .{ b, none };
        l.cur = try l.newBlock();
    }
    /// Goes on in `b`.
    pub fn enter(l: *Lower, b: B) Error!void {
        _ = try l.add(.{ .op = .br });
        l.f.blocks[l.cur].succ = .{ b, none };
        l.cur = b;
    }
    /// `hint`: 1 if `t` is rare, 2 if it is usual.
    pub fn branch(l: *Lower, c: V, t: B, e: B, hint: u8) Error!void {
        if (t == e) {
            _ = try l.add(.{ .op = .br });
            l.f.blocks[l.cur].succ = .{ t, none };
        } else {
            _ = try l.add(.{ .op = .cbr, .a = c });
            l.f.blocks[l.cur].succ = .{ t, e };
            l.f.blocks[l.cur].hint = hint;
        }
    }
    pub fn stop(l: *Lower, op: ir.Op) Error!void {
        _ = try l.add(.{ .op = op });
        l.cur = try l.newBlock();
    }

    /// For -fsanitize-trap=undefined: stops the program when `c` holds.
    pub fn check(l: *Lower, c: V) Error!void {
        if (l.trap_block == none) l.trap_block = try l.newBlock();
        const ok = try l.newBlock();
        try l.branch(c, l.trap_block, ok, 1);
        l.cur = ok;
    }

    // ---- memory ----

    pub fn newSlot(l: *Lower, size: u64, alignment: u32) Error!u32 {
        const n = std.math.cast(u32, @max(1, size)) orelse return error.Unsupported;
        if (n >= 1 << 30) return error.Unsupported;
        // Where the stack itself has less, nothing in here needs more.
        const most = if (l.m.cpu) |c| c.stack_align else 16;
        return l.f.newSlot(n, std.math.log2_int(u32, if (alignment <= 16) @min(alignment, most) else @min(alignment, 128)));
    }
    /// Whether a frame has no place that is certain to have this alignment: then `alignedSlot`.
    pub fn isLoose(l: *const Lower, alignment: u32) bool {
        if (alignment > 128) return true;
        const c = l.m.cpu orelse return false;
        // Nothing but a number of 16 bytes asks for more on BPF, and there it needs none.
        return alignment > c.stack_align and alignment <= 16 and !l.m.arch.isBpf();
    }
    /// The address of an aligned object of `size` bytes in a larger place, computed where the function
    /// begins: a jump into a block passes by its declarations. Gives the slot that has the address.
    pub fn alignedSlot(l: *Lower, size: u64, alignment: u32, ty: Type) Error!u32 {
        const room = try l.marked(try l.newSlot(size + alignment - 1, 1), ty);
        const slot = try l.newSlot(8, 8);
        const p = try l.atEntry(.{ .op = .slot, .ty = l.ptr, .aux = room });
        const q = try l.atEntry(.{ .op = .add, .ty = l.ptr, .a = p, .imm = alignment - 1 });
        const r = try l.atEntry(.{ .op = .@"and", .ty = l.ptr, .a = q, .imm = -@as(i64, alignment) });
        const to = try l.atEntry(.{ .op = .slot, .ty = l.ptr, .aux = slot });
        _ = try l.atEntry(.{ .op = .store, .ty = l.ptr, .a = to, .c = r });
        return slot;
    }
    /// At the end of the block a function begins with.
    /// A word in memory that is 0 when the function begins.
    pub fn zeroedSlot(l: *Lower) Error!u32 {
        const slot = try l.newSlot(8, 8);
        const zero = try l.atEntry(.{ .op = .iconst, .ty = l.ptr });
        const to = try l.atEntry(.{ .op = .slot, .ty = l.ptr, .aux = slot });
        _ = try l.atEntry(.{ .op = .store, .ty = l.ptr, .a = to, .c = zero });
        return slot;
    }
    fn atEntry(l: *Lower, inst: ir.Inst) Error!V {
        if (l.cur == 0) return l.add(inst);
        const end = l.f.blocks[0].last;
        if (end == none) return error.Unsupported;
        return l.f.before(end, inst);
    }
    /// For the stack protector: what of this type a program may run over the end of.
    pub fn marked(l: *Lower, slot: u32, ty: Type) Error!u32 {
        if (l.m.protect) |*x| l.f.slots[slot].holds = try l.holds(x, ty);
        return slot;
    }
    fn holds(l: *Lower, x: *const opt.protect.Source, ty: Type) Error!opt.protect.Holds {
        const u = l.u;
        switch (u.types.kind(ty)) {
            .array => {
                // The last member may have as many as there is memory.
                const size = if (u.types.node(ty).flags.unknown) 0 else (try l.measure(ty)).size;
                return x.array(size, switch (u.types.kind(u.types.node(ty).a)) {
                    .char, .schar, .uchar, .char8 => true,
                    else => false,
                });
            },
            .record => {
                const class = u.classType(ty) orelse return .value;
                var all: opt.protect.Holds = .value;
                for (u.basesOf(class)) |b| all = opt.protect.worse(all, try l.holds(x, b.ty));
                for (u.fieldsOf(class)) |d| all = opt.protect.worse(all, try l.holds(x, u.decl(d).ty));
                return all;
            },
            else => return .value,
        }
    }
    pub fn slotRef(l: *Lower, slot: u32) Error!Ref {
        std.debug.assert(slot != none);
        return .{ .p = try l.add(.{ .op = .slot, .ty = l.ptr, .aux = slot }) };
    }
    pub fn temp(l: *Lower, size: u64, alignment: u32) Error!Ref {
        return l.slotRef(try l.newSlot(size, @max(8, alignment)));
    }
    pub fn tempFor(l: *Lower, ty: Type) Error!Ref {
        if (sve_.of(&l.u.types, ty)) |s| return sve_.temp(l, s);
        const z = try l.measure(ty);
        return l.slotRef(try l.marked(try l.newSlot(z.size, @max(8, z.alignment)), ty));
    }
    pub fn addr(l: *Lower, r: Ref) Error!V {
        if (r.off == 0) return r.p;
        return l.binc(.add, l.ptr, r.p, r.off);
    }
    pub fn load(l: *Lower, ty: Ty, r: Ref, vol: bool) Error!V {
        // Offsets of more than 2 GB fit no instruction.
        const p = if (r.off == @as(i32, @truncate(r.off))) r else Ref{ .p = try l.bin(.add, l.ptr, r.p, try l.con(l.ptr, r.off)), .loose = r.loose };
        if (l.isTorn(ty, p)) {
            const t = try l.temp(ty.size(), ty.size());
            try l.copy(t, p, ty.size());
            return l.load(ty, t, false);
        }
        if (l.pieces(ty, p)) |n| {
            const t: Ty = .int(ty.size());
            if (n == t.size()) return l.conv(.bitcast, ty, t, try l.load(t, .{ .p = p.p, .off = p.off }, vol));
            var x = try l.con(t, 0);
            var k: u32 = 0;
            while (k < t.size()) : (k += n) {
                const y = try l.conv(.zext, t, .int(n), try l.load(.int(n), .{ .p = p.p, .off = p.off + k }, vol));
                const up = if (l.isBig()) t.size() - n - k else k;
                const z = if (up == 0) y else try l.binc(.shl, t, y, 8 * up);
                x = if (k == 0) z else try l.bin(.@"or", t, x, z);
            }
            return if (ty == t) x else l.conv(.bitcast, ty, t, x);
        }
        return l.add(.{ .op = .load, .ty = ty, .a = p.p, .imm = p.off, .flags = .{ .@"volatile" = vol or l.volatile_locals } });
    }
    pub fn store(l: *Lower, ty: Ty, r: Ref, x: V, vol: bool) Error!void {
        const p = if (r.off == @as(i32, @truncate(r.off))) r else Ref{ .p = try l.bin(.add, l.ptr, r.p, try l.con(l.ptr, r.off)), .loose = r.loose };
        if (l.isTorn(ty, p)) {
            const t = try l.temp(ty.size(), ty.size());
            try l.store(ty, t, x, false);
            return l.copy(p, t, ty.size());
        }
        if (l.pieces(ty, p)) |n| {
            const t: Ty = .int(ty.size());
            const y = if (ty == t) x else try l.conv(.bitcast, t, ty, x);
            if (n == t.size()) return l.store(t, .{ .p = p.p, .off = p.off }, y, vol);
            var k: u32 = 0;
            while (k < t.size()) : (k += n) {
                const up = if (l.isBig()) t.size() - n - k else k;
                const z = if (up == 0) y else try l.binc(.shr, t, y, 8 * up);
                try l.store(.int(n), .{ .p = p.p, .off = p.off + k }, try l.conv(.trunc, .int(n), t, z), vol);
            }
            return;
        }
        _ = try l.add(.{ .op = .store, .ty = ty, .a = p.p, .imm = p.off, .c = x, .flags = .{ .@"volatile" = vol or l.volatile_locals } });
    }
    /// A vector where the processor cannot load or store one: it goes through an aligned place.
    fn isTorn(l: *const Lower, ty: Ty, r: Ref) bool {
        return l.m.o.strict_align and r.loose != 0 and ty.isVec();
    }
    /// How many bytes at once an access of this type may take at `r`, if not all as they are: where
    /// every access has to be aligned, and for the floats of ARM, whose registers cannot be loaded
    /// from a place that is no multiple of 4 (then as many as an integer has).
    fn pieces(l: *const Lower, ty: Ty, r: Ref) ?u32 {
        if (r.loose == 0 or ty.isVec() or ty.size() <= r.loose) return null;
        if (l.m.o.strict_align) return r.loose;
        if (l.m.arch.isArm() and ty.isFloat() and r.loose < 4) return ty.size();
        return null;
    }
    /// The place of an object with this alignment, of a type that wants more or that has no other.
    pub fn placed(l: *const Lower, r: Ref, alignment: u32) Ref {
        if (!l.m.o.strict_align and !l.m.arch.isArm()) return r;
        var x = r;
        if (alignment < 8 and (r.loose == 0 or r.loose > alignment)) x.loose = @max(1, alignment);
        return x;
    }
    /// The object of type `ty` at `r`, which is copied or cleared as memory.
    pub fn objectAt(l: *Lower, ty: Type, r: Ref) Error!Ref {
        if (!l.m.o.strict_align) return r;
        return l.placed(r, (try l.measure(ty)).alignment);
    }

    /// The program is one for BPF that the kernel runs, which has no functions of a library.
    pub fn inKernel(l: *const Lower) bool {
        return if (l.m.cpu) |c| c.kernel else false;
    }
    fn copyFar(l: *Lower, to: Ref, from: Ref, size: u64) Error!void {
        const p = l.ptrRep();
        _ = try l.callNamed("memcpy", .none, &.{ .{ .v = try l.addr(to) }, .{ .v = try l.addr(from) }, .{ .v = try l.con(l.ptr, @intCast(size)) } }, &.{ p, p, p });
    }
    pub fn copy(l: *Lower, to: Ref, from: Ref, size: u64) Error!void {
        const most: u64 = if (l.m.o.strict_align) @min(@as(u64, if (to.loose == 0) 8 else to.loose), @as(u64, if (from.loose == 0) 8 else from.loose)) else 8;
        // One after the other: what is read and not yet written would fill the small stack.
        if (size > 64 or size > 20 * most) return if (l.inKernel()) mem_calls.copyParts(l, to, from, size, most) else l.copyFar(to, from, size);
        // All reads first: the two may be the same object.
        var vals: [20]struct { ty: Ty, off: i64, v: V } = undefined;
        var n: usize = 0;
        var off: u64 = 0;
        while (off < size) : (n += 1) {
            const left = @min(size - off, most);
            const w: u32 = if (left >= 8 and l.hasEights()) 8 else if (left >= 4) 4 else if (left >= 2) 2 else 1;
            vals[n] = .{ .ty = .int(w), .off = @intCast(off), .v = try l.load(.int(w), at(from, @intCast(off)), false) };
            off += w;
        }
        for (vals[0..n]) |x| try l.store(x.ty, at(to, x.off), x.v, false);
    }
    pub fn clear(l: *Lower, to: Ref, size: u64) Error!void {
        if (l.inKernel()) try mem_calls.inPlace(l, size, "clearing");
        if (size > 128 and !l.inKernel()) {
            _ = try l.callNamed("memset", .none, &.{ .{ .v = try l.addr(to) }, .{ .v = try l.con(l.intRep().int.ty, 0) }, .{ .v = try l.con(l.ptr, @intCast(size)) } }, &.{ l.ptrRep(), l.intRep(), l.ptrRep() });
            return;
        }
        const most: u64 = if (l.m.o.strict_align and to.loose != 0) to.loose else 8;
        var off: u64 = 0;
        while (off < size) {
            const left = @min(size - off, most);
            const w: u32 = if (left >= 8 and l.hasEights()) 8 else if (left >= 4) 4 else if (left >= 2) 2 else 1;
            try l.store(.int(w), at(to, @intCast(off)), try l.con(.int(w), 0), false);
            off += w;
        }
    }
    // ---- types ----

    pub fn repOf(l: *const Lower, ty: Type) Rep {
        const t = &l.u.types;
        return switch (t.kind(ty)) {
            .void => .none,
            .bool => .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } },
            .nullptr, .pointer, .lref, .rref, .func => l.ptrRep(),
            .other_pointer => .{ .int = .{ .ty = if (l.ptr == .i64) .i32 else .i64, .bits = if (l.ptr == .i64) 32 else 64, .signed = !t.node(ty).flags.unsigned } },
            .member_ptr => if (l.u.target.msvc()) ms_member.repOf(l, ty) else if (t.kind(t.node(ty).a) == .func) .mem else .{ .int = l.ptrDiff() },
            .enum_ => l.repOf(l.m.valueType(ty)),
            .bf16, .fp16, .float16 => .half,
            .float => .{ .flt = .f32 },
            .double => .{ .flt = if (l.u.target.doubleSize() == 4) .f32 else .f64 },
            .ldouble => switch (l.u.target.longDoubleBits()) {
                32 => .{ .flt = .f32 },
                64 => .{ .flt = .f64 },
                80 => .x87,
                else => if (l.u.target.twoDoubles()) .twin else .quad,
            },
            .float128 => .quad,
            .atomic => l.repOf(t.node(ty).a),
            else => blk: {
                const bits = t.intBits(ty);
                if (!t.isInteger(ty) or bits == 0 or bits > 128) break :blk .mem;
                const n: Int = .{ .ty = if (bits <= 8) .i8 else if (bits <= 16) .i16 else if (bits <= 32) .i32 else .i64, .bits = @intCast(bits), .signed = t.isSigned(ty) };
                break :blk if (bits > 64) .{ .wide = n } else .{ .int = n };
            },
        };
    }
    pub fn isSigned(l: *const Lower, ty: Type) bool {
        return switch (l.repOf(ty)) {
            .int, .wide => |i| i.signed,
            else => true,
        };
    }
    /// Classes, arrays and what else is handled by its address.
    pub fn isObject(l: *const Lower, ty: Type) bool {
        return switch (l.u.types.kind(ty)) {
            .record, .array => true,
            .atomic => l.isObject(l.u.types.node(ty).a),
            else => false,
        };
    }
    pub fn measure(l: *Lower, ty: Type) Error!types.Types.Size {
        if (l.u.types.isRef(ty)) return .{ .size = l.word(), .alignment = l.word() };
        // The room it takes here; its size has no number.
        if (sve_.of(&l.u.types, ty)) |s| return sve_.measure(s);
        return layout.sizeOf(l.u, ty, l.loc);
    }
    pub fn sizeOf(l: *Lower, ty: Type) Error!u64 {
        if (sve_.of(&l.u.types, ty) != null) return (try layout.sizeOf(l.u, ty, l.loc)).size;
        return (try l.measure(ty)).size;
    }
    pub fn isEmpty(l: *Lower, ty: Type) Error!bool {
        const c = l.u.classType(ty) orelse return false;
        _ = try l.measure(ty);
        return l.u.classOf(c).empty;
    }

    /// Reads a value of type `ty`; what is not a value stays where it is.
    pub fn read(l: *Lower, ty: Type, at_: Ref) Error!Value {
        const r = if (ty.loose == .none) at_ else l.placed(at_, ty.loose.bytes());
        return l.readRep(l.repOf(ty), r, ty.is_volatile);
    }
    pub fn write(l: *Lower, ty: Type, to: Ref, x: Value) Error!void {
        const r = if (ty.loose == .none) to else l.placed(to, ty.loose.bytes());
        const rep = l.repOf(ty);
        if (sve_.of(&l.u.types, ty)) |s| return if (x == .at) sve_.copy(l, s, r, x.at) else error.Unsupported;
        if (rep == .mem and x == .at and try recipes.copy(l, ty, r, x.at, try l.sizeOf(ty))) return;
        if (rep == .mem and x == .at and l.m.o.strict_align) return l.copy(try l.objectAt(ty, r), try l.objectAt(ty, x.at), try l.sizeOf(ty));
        return l.writeRep(rep, r, x, ty.is_volatile, if (rep.isMem()) try l.sizeOf(ty) else 0);
    }
    pub fn readRep(l: *Lower, rep: Rep, r: Ref, vol: bool) Error!Value {
        return switch (rep) {
            .none => .none,
            .int => |i| .{ .v = try l.load(i.ty, r, vol) },
            .flt => |t| .{ .v = try l.load(t, r, vol) },
            .half => .{ .v = try l.load(.i16, r, vol) },
            .wide => .{ .pair = .{ try l.load(.i64, at(r, if (l.isBig()) 8 else 0), vol), try l.load(.i64, at(r, if (l.isBig()) 0 else 8), vol) } },
            .x87, .quad, .twin, .mem => .{ .at = r },
        };
    }
    pub fn writeRep(l: *Lower, rep: Rep, r: Ref, x: Value, vol: bool, size: u64) Error!void {
        switch (rep) {
            .none => {},
            .int => |i| try l.store(i.ty, r, x.v, vol),
            .flt => |t| try l.store(t, r, x.v, vol),
            .half => try l.store(.i16, r, x.v, vol),
            .wide => {
                try l.store(.i64, at(r, if (l.isBig()) 8 else 0), x.pair[0], vol);
                try l.store(.i64, at(r, if (l.isBig()) 0 else 8), x.pair[1], vol);
            },
            .x87, .quad, .twin, .mem => try l.copy(r, x.at, size),
        }
    }
    /// The address of the value, in memory of its own where it is not in memory yet.
    pub fn inMemory(l: *Lower, ty: Type, x: Value) Error!Ref {
        if (x == .at) return x.at;
        const t = try l.tempFor(ty);
        try l.write(ty.bare(), t, x);
        return t;
    }

    pub fn get(l: *Lower, x: LVal) Error!Value {
        if (x.register != none) return registers.read(l, x);
        if (objc.isWeak(l.u, x.ty)) return gen_arc.loadWeak(l, x);
        if (l.u.types.kind(x.ty) == .atomic) return atomics.read(l, x.ref, x.ty, null);
        const rep = l.repOf(x.ty);
        const b = x.bits orelse return l.read(x.ty, x.ref);
        const vol = x.ty.is_volatile;
        const i = if (rep == .int) rep.int else return error.Unsupported;
        if (b.unit != .void) {
            const n = b.unit.bits();
            const v = try l.load(b.unit, x.ref, vol);
            // To the top, and down again with the sign or zeros.
            const wide: Int = .{ .ty = b.unit, .bits = @intCast(n), .signed = i.signed };
            const up = if (b.shift + b.width == n) v else try l.binc(.shl, b.unit, v, n - b.shift - b.width);
            const r = if (b.width == n) up else try l.binc(if (i.signed) .sar else .shr, b.unit, up, n - b.width);
            return .{ .v = try l.resize(r, wide, i.ty) };
        }
        // Packed over nine bytes or up to the end of the record: byte by byte.
        var r = try l.con(.i64, 0);
        const bytes = (b.shift + b.width + 7) / 8;
        for (0..bytes) |k| {
            const nth: i64 = @intCast(if (l.isBig()) bytes - 1 - k else k);
            const v = try l.conv(.zext, .i64, .i8, try l.load(.i8, at(x.ref, nth), vol));
            const to = @as(i64, @intCast(8 * k)) - b.shift;
            r = try l.bin(.@"or", .i64, r, if (to == 0) v else if (to > 0) try l.binc(.shl, .i64, v, to) else try l.binc(.shr, .i64, v, -to));
        }
        const spare = 64 - b.width;
        if (spare != 0) r = try l.binc(if (i.signed) .sar else .shr, .i64, try l.binc(.shl, .i64, r, spare), spare);
        return .{ .v = try l.resize(r, .{ .ty = .i64, .bits = 64, .signed = i.signed }, i.ty) };
    }

    /// Stores; the result is the value the object has then.
    pub fn set(l: *Lower, x: LVal, v: Value) Error!Value {
        if (x.register != none) {
            try registers.write(l, x, v);
            return v;
        }
        if (l.u.types.kind(x.ty) == .atomic) {
            try atomics.write(l, x.ref, x.ty, v);
            return v;
        }
        const rep = l.repOf(x.ty);
        const b = x.bits orelse {
            try l.write(x.ty, x.ref, v);
            return if (rep.isMem()) .{ .at = x.ref } else v;
        };
        const vol = x.ty.is_volatile;
        const i = if (rep == .int) rep.int else return error.Unsupported;
        if (b.unit != .void) {
            const u = b.unit;
            const n = u.bits();
            const mask: i64 = if (b.width >= 64) -1 else (@as(i64, 1) << @intCast(b.width)) -% 1;
            const nv = try l.resize(v.v, i, u);
            if (b.width == n) {
                try l.store(u, x.ref, nv, vol);
            } else {
                const old = try l.load(u, x.ref, vol);
                const keep = try l.bin(.@"and", u, old, try l.con(u, ~(mask << @intCast(b.shift))));
                const put = try l.binc(.shl, u, try l.bin(.@"and", u, nv, try l.con(u, mask)), b.shift);
                try l.store(u, x.ref, try l.bin(.@"or", u, keep, put), vol);
            }
        } else {
            const w = try l.resize(v.v, i, .i64);
            const bytes = (b.shift + b.width + 7) / 8;
            for (0..bytes) |k| {
                const from = @as(i64, @intCast(8 * k)) - b.shift;
                const part = if (from >= 0) try l.binc(.shr, .i64, w, from) else try l.binc(.shl, .i64, w, -from);
                const p = try l.conv(.trunc, .i8, .i64, part);
                const lo: u32 = if (k == 0) b.shift else 0;
                const hi: u32 = @min(8, b.shift + b.width - 8 * @as(u32, @intCast(k)));
                const mask = ((@as(u32, 1) << @intCast(hi)) - 1) & ~((@as(u32, 1) << @intCast(lo)) - 1);
                const r = at(x.ref, @intCast(if (l.isBig()) bytes - 1 - k else k));
                if (mask == 0xff) {
                    try l.store(.i8, r, p, vol);
                } else {
                    const keep = try l.binc(.@"and", .i8, try l.load(.i8, r, vol), ~@as(i64, mask));
                    try l.store(.i8, r, try l.bin(.@"or", .i8, keep, try l.binc(.@"and", .i8, p, mask)), vol);
                }
            }
        }
        // What was cut off is gone from the value too.
        const spare = i.ty.bits() - b.width;
        if (spare == 0) return v;
        return .{ .v = try l.binc(if (i.signed) .sar else .shr, i.ty, try l.binc(.shl, i.ty, v.v, spare), spare) };
    }
    pub fn floatCon(l: *Lower, t: Ty, bits: u64) Error!V {
        const x: i64 = @bitCast(bits);
        return l.add(.{ .op = .iconst, .ty = t, .imm = if (t == .f32) @as(i32, @truncate(x)) else x });
    }
    // ---- how types are passed ----

    /// Whether an object of this type is passed by its address: it cannot be copied bit by bit.
    pub fn byAddress(l: *Lower, ty: Type) Error!bool {
        const u = l.u;
        if (u.target.msvc()) return ms_member.byAddress(l, ty);
        const c = u.classType(ty) orelse return false;
        if (!u.classOf(c).trivial_destructor) return true;
        var some = false;
        for ([_]classes.Which{ .copy_constructor, .move_constructor }) |w| {
            const f = try classes.special(l.p, c, w);
            if (f == none or u.funcOf(f).deleted) continue;
            if (!u.funcOf(f).trivial) return true;
            some = true;
        }
        return !some;
    }

    pub fn abiType(l: *Lower, ty: Type, is_result: bool) Error!cabi.Type {
        const rep = l.repOf(ty);
        if (rep != .mem) return l.abiRep(rep, 0);
        const z = try l.measure(ty);
        if (l.m.arch.isWasm()) {
            if (wasm_calls.isNothing(l, ty)) return l.abiRep(.none, 0);
        } else if (try l.isEmpty(ty)) switch (l.abi) {
            .sysv, .apple_arm64 => return l.abiRep(.none, 0),
            // Others have a byte for it, which nobody reads.
            .aapcs64 => return l.abiRep(if (is_result) .none else .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } }, 0),
            .win64, .win_arm64, .sparcv8 => {},
            else => return l.abiRep(if (is_result or l.abi.isX86()) .none else .{ .int = .{ .ty = .i8, .bits = 8, .signed = false } }, 0),
        };
        var t: cabi.Type = .{
            .size = std.math.cast(u32, z.size) orelse return error.Unsupported,
            .alignment = z.alignment,
            .aggregate = true,
            .complex = l.u.types.kind(ty) == .complex,
            .has_union = l.hasUnion(ty),
            .leaves = &.{},
        };
        // Integers and floats of 128 bits have rules of their own there.
        if (t.complex and l.abi == .sparcv8 and l.repOf(l.u.types.node(ty).a) != .flt) return l.fail("complex numbers other than of float and double as arguments or results are not supported on this processor");
        if (l.u.types.kind(ty) == .vector) {
            if (sve_.passed(&l.u.types, ty) != null) return l.fail("a vector of SVE with a size is not supported as an argument or result here");
            t.aggregate = false;
            const leaf = try l.m.work.take(cabi.Leaf, 1);
            const wide = if (l.m.cpu) |c| c.vectors or (l.m.arch == .x86 and l.m.features.avx) else l.m.arch != .x86_64 or l.m.features.avx;
            return more_calls.vector(l, ty, t.size, t.alignment, is_result, wide, leaf[0..1]);
        }
        // A struct around a vector is passed as that.
        if (l.m.arch == .s390x and !is_result and t.size <= 16 and l.m.cpu.?.vectors) if (try l.onlyVector(ty, t.size)) |q| {
            const x = try l.abiType(q, false);
            if (x.vector != .none) return x;
        };
        var list: base.List(cabi.Leaf) = try .init(&l.m.work, 128);
        // Large ones go through memory whatever is in them.
        if (t.size <= 64 and !(l.abi == .win_arm64 and l.u.target.msvc() and !try ms_member.isUniform(l, ty))) try l.leaves(&list, &t.unaligned, 0, ty, false);
        if (list.len == 0) _ = try list.add(.{ .off = 0, .size = @min(t.size, 8), .kind = .int });
        t.leaves = list.slice();
        t.single = (l.m.arch == .s390x or l.abi == .elfv1) and try l.isSingle(ty, t.size);
        if (l.abi == .elfv1 and t.complex and t.size == 32 and l.repOf(l.u.types.node(ty).a) == .wide) return l.fail("complex numbers of integers of 128 bits as arguments or results are not supported on this processor");
        if (l.m.arch.isWasm()) if (try wasm_calls.onlyScalar(l, ty)) |q| {
            if (l.u.types.kind(q) == .vector) return l.fail("a class with a vector as an argument or result is not supported yet on this processor");
            t.leaves = (try l.abiRep(l.repOf(q), 0)).leaves;
            t.single = true;
        };
        return t;
    }
    /// The vector that is all of a class, also of one inside it.
    fn onlyVector(l: *Lower, ty: Type, size: u64) Error!?Type {
        if (try l.sizeOf(ty) != size) return null;
        return switch (l.u.types.kind(ty)) {
            .vector => ty.bare(),
            .record => l.onlyVector(try l.onlyMember(ty) orelse return null, size),
            .array => if (l.u.types.arrayLen(ty) == 1) l.onlyVector(l.u.types.node(ty).a.bare(), size) else null,
            else => null,
        };
    }
    /// A class whose only member, or only base, is a float or such a class, of the same size.
    fn isSingle(l: *Lower, ty: Type, size: u64) Error!bool {
        const u = l.u;
        switch (u.types.kind(ty)) {
            .float, .double => return try l.sizeOf(ty) == size,
            .ldouble, .float128 => return l.abi == .elfv1 and try l.sizeOf(ty) == size,
            .vector => return l.abi == .elfv1 and size == 16 and try l.sizeOf(ty) == size,
            .array => return l.abi == .elfv1 and u.types.arrayLen(ty) == 1 and try l.isSingle(u.types.node(ty).a, size),
            .record => {},
            else => return false,
        }
        if (try l.sizeOf(ty) != size) return false;
        return l.isSingle(try l.onlyMember(ty) orelse return false, size);
    }
    /// The type of the only member or base of class `ty` that is not empty.
    fn onlyMember(l: *Lower, ty: Type) Error!?Type {
        const u = l.u;
        const c = u.classType(ty).?;
        if (u.classOf(c).key == .@"union") return null;
        var only: ?Type = null;
        for (u.basesOf(c)) |b| {
            if (try l.isEmpty(b.ty)) continue;
            if (only != null) return null;
            only = b.ty;
        }
        for (u.fieldsOf(c)) |d| {
            if (!isMember(u, d) or try l.isEmpty(u.decl(d).ty)) continue;
            if (only != null or u.fieldOf(d).is_bits) return null;
            only = u.decl(d).ty;
        }
        return if (only) |x| x.bare() else null;
    }
    fn hasUnion(l: *const Lower, ty: Type) bool {
        const u = l.u;
        switch (u.types.kind(ty)) {
            .array => return l.hasUnion(u.types.node(ty).a),
            .record => {
                const c = u.classType(ty).?;
                if (u.classOf(c).key == .@"union") return true;
                for (u.basesOf(c)) |b| if (l.hasUnion(b.ty)) return true;
                for (u.fieldsOf(c)) |d| if (l.hasUnion(u.decl(d).ty)) return true;
                return false;
            },
            else => return false,
        }
    }
    /// `deep`: see `cabi.Leaf`.
    fn leaves(l: *Lower, list: *base.List(cabi.Leaf), unaligned: *bool, off: u32, ty: Type, deep: bool) Error!void {
        const u = l.u;
        // SPARC: floats in arrays and unions travel as other bytes do.
        if (l.abi == .sparcv9) switch (u.types.kind(ty)) {
            .array, .record => if (u.types.kind(ty) == .array or u.classOf(u.classType(ty).?).key == .@"union") {
                const size: u32 = @intCast(try l.sizeOf(ty));
                if (size != 0) try addLeaf(list, .{ .off = off, .size = size, .kind = .int, .deep = deep });
                return;
            },
            else => {},
        };
        switch (u.types.kind(ty)) {
            .array => {
                const of = u.types.node(ty).a;
                const size: u32 = @intCast(try l.sizeOf(of));
                if (size == 0) return;
                for (0..@intCast(u.types.arrayLen(ty))) |i| try l.leaves(list, unaligned, off + @as(u32, @intCast(i)) * size, of, true);
            },
            .record => {
                const c = u.classType(ty).?;
                if (try l.isEmpty(ty)) return;
                for (u.basesOf(c)) |b| {
                    if (b.virtual) return l.fail("a class with virtual bases is not supported here yet");
                    try l.leaves(list, unaligned, off + @as(u32, @intCast(b.offset)), b.ty, true);
                }
                for (u.fieldsOf(c)) |d| {
                    if (!isMember(u, d)) continue;
                    const x = u.fieldOf(d).*;
                    if (x.is_bits) {
                        if (x.bits == 0) continue;
                        const first: u32 = @intCast(x.offset + x.bit / 8);
                        const last: u32 = @intCast(x.offset + (x.bit + x.bits - 1) / 8);
                        try addLeaf(list, .{ .off = off + first, .size = last - first + 1, .kind = .int, .deep = deep });
                        continue;
                    }
                    const o = off + @as(u32, @intCast(x.offset));
                    const z = try l.measure(u.decl(d).ty);
                    if (o % @max(1, @min(16, z.alignment)) != 0) unaligned.* = true;
                    const inner = switch (u.types.kind(u.decl(d).ty)) {
                        .record, .array, .complex => true,
                        else => deep or u.classOf(c).key == .@"union",
                    };
                    try l.leaves(list, unaligned, o, u.decl(d).ty, inner);
                }
            },
            .atomic => return l.leaves(list, unaligned, off, u.types.node(ty).a, deep),
            // Not a class of register that Clang knows: all of it is in memory. (_Float16 is one.)
            .fp16 => {
                if (l.abi == .sysv) unaligned.* = true;
                try addLeaf(list, .{ .off = off, .size = 2, .kind = .float, .deep = deep });
            },
            .vector => {
                if (sve_.passed(&u.types, ty) != null) return l.fail("a structure with vectors of SVE as an argument or result is not supported");
                const size: u32 = @intCast(try l.sizeOf(ty));
                try addLeaf(list, .{ .off = off, .size = size, .kind = if (size <= 4) .int else .vector, .deep = deep });
            },
            .complex => {
                const of = u.types.node(ty).a;
                try l.leaves(list, unaligned, off, of, deep);
                try l.leaves(list, unaligned, off + @as(u32, @intCast(try l.sizeOf(of))), of, deep);
            },
            .member_ptr => {
                const w = l.word();
                if (l.u.target.msvc()) return addLeaf(list, .{ .off = off, .size = @intCast(try l.sizeOf(ty)), .kind = .int });
                try addLeaf(list, .{ .off = off, .size = w, .kind = .int });
                if (l.repOf(ty) == .mem) try addLeaf(list, .{ .off = off + w, .size = w, .kind = .int });
            },
            else => {
                const t = try l.abiRep(l.repOf(ty), try l.sizeOf(ty));
                for (t.leaves) |x| try addLeaf(list, .{ .off = off + x.off, .size = x.size, .kind = x.kind, .deep = deep });
            },
        }
    }
    /// The members of a union repeat each other.
    fn addLeaf(list: *base.List(cabi.Leaf), x: cabi.Leaf) Error!void {
        for (list.slice()) |y| if (y.off == x.off and y.size == x.size and y.kind == x.kind) return;
        _ = list.add(x) catch return error.Unsupported;
    }
    /// The 68881 has the same numbers, but not the same text: see opt/m68k_long.sig.
    pub fn needX87(l: *Lower) Error!void {
        const x86 = l.m.arch == .x86_64 or l.m.arch == .x86;
        if (x86 and l.m.o.general_only) return l.fail("arithmetic with a long double of 80 bits needs the registers of the x87, and the target or the options allow only general ones");
        if (x86) return;
        return l.fail("long double of 80 bits as an argument or result, or arithmetic with it, is not supported yet on this processor");
    }
    pub fn abiRep(l: *Lower, rep: Rep, size: u64) Error!cabi.Type {
        if (rep == .quad and l.m.arch.isPpc() and l.word() == 8 and !l.m.cpu.?.vectors) return l.fail("a number of 128 bits as an argument or result needs AltiVec, which the target or the options do not allow");
        // Where only general registers are used it travels in those, or in memory.
        if (rep == .x87 and l.m.arch != .m68k and !l.m.o.general_only) try l.needX87();
        if (rep == .half) switch (l.m.arch) {
            .sparc, .sparc64, .m68k, .wasm32, .wasm64, .avr, .bpfel, .bpfeb => return l.fail("_Float16 as an argument or result is not supported on this processor"),
            else => {},
        };
        if (rep == .twin) {
            const both = try l.m.work.take(cabi.Leaf, 2);
            both[0] = .{ .off = 0, .size = 8, .kind = .float };
            both[1] = .{ .off = 8, .size = 8, .kind = .float };
            return .{ .size = 16, .alignment = 16, .leaves = both };
        }
        const leaf = try l.m.work.take(cabi.Leaf, 1);
        // A long double of 80 bits: 12 bytes with an alignment of 4 where registers have 32 bits.
        const long: u32 = if (l.ptr == .i64) 16 else 12;
        const n: u32, const kind: cabi.Leaf.Kind = switch (rep) {
            .none => return .{ .size = 0, .alignment = 1, .leaves = &.{} },
            .int => |i| .{ i.ty.size(), .int },
            .wide => .{ 16, .int },
            .flt => |t| .{ t.size(), .float },
            .half => .{ 2, .float },
            .x87 => .{ long, .x87 },
            // A vector register has it there.
            .quad => .{ 16, if (l.m.arch.isPpc() and l.word() == 8) .vector else .float },
            .twin => unreachable, // above
            .mem => .{ @intCast(size), .int },
        };
        leaf[0] = .{ .off = 0, .size = if (rep == .x87) 10 else n, .kind = kind };
        return .{ .size = n, .alignment = if (rep == .x87 and l.ptr == .i32) 4 else n, .leaves = leaf };
    }
    /// What a call of a function with result type `ty` gives.
    pub fn resultOf(l: *Lower, ty: Type) Error!Result {
        return l.resultFor(ty, false);
    }
    /// `is_method`: the function works on an object.
    pub fn resultFor(l: *Lower, ty: Type, is_method: bool) Error!Result {
        // Not by the usual ways.
        if (sve_.passed(&l.u.types, ty) != null) return .{ .rep = .mem, .t = try l.abiRep(.none, 0) };
        if (l.u.target.msvc()) {
            if (try ms_member.hiddenResult(l, ty, is_method)) |r| return r;
            return .{ .rep = l.repOf(ty), .t = try l.abiType(ty, true) };
        }
        if (try l.byAddress(ty)) {
            // Large enough to go through memory everywhere.
            const leaf = try l.m.work.take(cabi.Leaf, 1);
            leaf[0] = .{ .off = 0, .size = 8, .kind = .int };
            return .{ .rep = .mem, .t = .{ .size = 4096, .alignment = 8, .aggregate = true, .leaves = leaf }, .by_address = true };
        }
        return .{ .rep = l.repOf(ty), .t = try l.abiType(ty, true) };
    }
    /// How a parameter of type `ty` is passed.
    pub fn paramType(l: *Lower, ty: Type) Error!cabi.Type {
        if (try l.byAddress(ty)) return l.abiRep(l.ptrRep(), 0);
        return l.abiType(ty, false);
    }
    /// Apple's ARM64, ARM of 32 bits and WebAssembly: constructors and destructors give the object's
    /// address back.
    pub fn returnsThis(l: *const Lower, f: u32, v: mangle.Variant) bool {
        if (l.u.target.msvc()) return l.u.funcOf(f).role == .constructor or (l.u.funcOf(f).role == .destructor and v == .vector_deleting);
        const wasm = l.m.arch.isWasm();
        if (l.abi != .apple_arm64 and !l.u.target.eabi() and !wasm) return false;
        const r = l.u.funcOf(f).role;
        // Of a deleting destructor nobody expects it, and here a caller has to know.
        if (wasm and r == .destructor and v == .deleting) return false;
        return r == .constructor or r == .destructor;
    }

    /// The result, `this` and the parameters of function `d` as the caller passed them.
    pub fn parameters(l: *Lower, d: u32) Error!void {
        return l.parametersOf(d, hasThis(l.u, d));
    }
    /// `with_this`: false for a lambda's call operator without its object.
    pub fn parametersOf(l: *Lower, d: u32, with_this: bool) Error!void {
        const u = l.u;
        const ty = u.decl(d).ty;
        const variadic = u.types.node(ty).flags.variadic;
        try l.convention(ty, with_this);
        // A lambda as a pointer: there may be more than one way to call that.
        if (l.g.what == .invoker and l.g.n != 0) l.how = @fromBackingInt(@as(u8, @intCast(l.g.n)));
        try sve_.enter(l, ty, variadic);
        if (l.how.isForeign()) l.foreign = ms_member.abiFor(l.abi, l.how);
        var s = l.newState(variadic);
        l.how = .usual;
        l.ret_ty = u.types.node(ty).a;
        if (u.funcOf(d).role == .constructor or u.funcOf(d).role == .destructor) l.ret_ty = .basic(.void);
        l.result = if (l.returnsThis(d, l.g.variant)) .{ .rep = l.ptrRep(), .t = try l.abiRep(l.ptrRep(), 0) } else try l.resultFor(l.ret_ty, with_this);
        // Its parts are used until the function ends.
        if (l.result.hidden != .second) try l.takeResult(&s);
        try sve_.takeResult(l);
        if (with_this) {
            l.this_slot = try l.pointerParameter(&s);
            if (l.result.hidden == .second) try l.takeResult(&s);
            if (u.target.msvc() and l.g.what == .function) try ms_gen.enter(l, &s, d, variadic);
            if (l.g.what == .function and try gen_virtual.takesVtt(l, d, l.g.variant)) {
                l.vtt_slot = try l.pointerParameter(&s);
            }
        }
        for (u.paramsOf(d)) |x| try l.parameter(&s, x);
        try more_calls.moveVectorsPpc(l, l.vrs[0..l.nvrs], true);
        l.nvrs = 0;
        try vector_calls.finish(l);
        if (u.target.msvc() and (l.g.what == .function or l.g.what == .thunk) and !variadic) try ms_gen.enterLast(l, &s, d);
        l.pops = s.pops();
        if (s.stack != 0 and l.hasArea()) {
            var v = l.f.blocks[0].first;
            while (v != none and l.f.insts[v].op == .param) : (v = l.f.insts[v].next) l.f.insts[v].aux = inArea(l.f.insts[v].aux);
        }
        if (variadic) try variadic_.save(l, &s);
    }
    /// The next `newState` is for a function of type `ty`; reset it afterwards.
    pub fn convention(l: *Lower, ty: Type, is_method: bool) Error!void {
        if (!l.u.target.msvc() and !l.u.types.target.hasConventions() and l.u.types.node(ty).convention == .usual) return;
        try ms_member.checkConvention(l, ty, is_method);
        l.how = l.u.types.conventionOf(ty, is_method);
    }
    /// How arguments go to a function, or come from its caller.
    pub fn newState(l: *const Lower, variadic: bool) cabi.State {
        if (l.how != .usual) {
            var x: cabi.State = .init(ms_member.abiFor(l.abi, l.how), variadic);
            x.avx = l.how.isForeign() and l.m.features.avx;
            x.soft = l.m.o.soft;
            x.regparm = switch (l.how) {
                .regparm1 => 1,
                .regparm2 => 2,
                .regparm3 => 3,
                else => 0,
            };
            return x;
        }
        if (l.m.arch != .loongarch64 and l.m.arch != .loongarch32) {
            var x: cabi.State = .init(l.abi, variadic);
            x.big = l.isBig();
            x.avx = l.m.features.avx;
            x.soft = l.m.o.soft;
            return x;
        }
        var s: cabi.State = .loongarch(l.abi);
        s.variadic = variadic;
        s.soft = l.m.o.soft;
        return s;
    }
    /// The next parameter, an address, in a slot of its own.
    pub fn pointerParameter(l: *Lower, s: *cabi.State) Error!u32 {
        const pass = s.arg(try l.abiRep(l.ptrRep(), 0), true);
        const slot = try l.newSlot(8, 8);
        // Where all arguments are on the stack, it stays there; a copy is as good.
        const v = if (pass.kind == .stack and !l.keeping) blk: {
            const off = variadic_.stackArguments(l, s.variadic) + @as(i64, @as(Loc, @bitCast(pass.parts[0].loc)).n);
            break :blk try l.load(l.ptr, .{ .p = try l.incoming(), .off = off }, false);
        } else try l.add(.{ .op = .param, .ty = l.ptr, .aux = placeOf(s, pass.parts[0].loc) });
        try l.store(l.ptr, try l.slotRef(slot), v, false);
        return slot;
    }
    /// Where the frame of the caller is: what `stackArguments` counts from.
    pub fn incoming(l: *Lower) Error!V {
        return l.add(.{ .op = .frame, .ty = l.ptr, .imm = if (l.m.arch == .avr) 2 else 1 });
    }
    /// BPF, for `Cpu.area`: the fifth argument is the first one in memory.
    fn inArea(loc: u32) u32 {
        const x: Loc = @bitCast(loc);
        if (x.kind == .stack) return Loc.stack(x.n + 8);
        return if (loc == Loc.gp(5)) Loc.stack(0) else loc;
    }
    fn hasArea(l: *const Lower) bool {
        return if (l.m.cpu) |c| c.area else false;
    }
    /// Where a parameter is, for `param`: Windows on ARM64 saves the registers of a variadic function
    /// below those on the stack. WebAssembly counts all parameters together.
    pub fn placeOf(s: *const cabi.State, loc: u32) u32 {
        const x: Loc = @bitCast(loc);
        if (s.abi == .wasm32 or s.abi == .wasm64) return Loc.gp(x.n);
        return if (x.kind == .stack and s.abi == .win_arm64 and s.variadic) Loc.stack(x.n + 64) else loc;
    }
    pub fn takeResult(l: *Lower, s: *cabi.State) Error!void {
        if (l.result.hidden != .usual) {
            l.ret = .{ .kind = .pointer };
            l.ret_slot = try l.pointerParameter(s);
            return;
        }
        l.ret = s.ret(l.result.t);
        if (l.ret.kind != .pointer) return;
        l.ret_slot = try l.newSlot(8, 8);
        const v = try l.add(.{ .op = .param, .ty = l.ptr, .aux = l.ret.parts[0].loc });
        try l.store(l.ptr, try l.slotRef(l.ret_slot), v, false);
    }
    fn parameter(l: *Lower, s: *cabi.State, d: u32) Error!void {
        const ty = l.u.decl(d).ty;
        if (try sve_.parameter(l, s, d)) return;
        const mark = l.m.work.pos;
        defer l.m.work.pos = mark;
        const t = try l.paramType(ty);
        if (t.lane != 0 or t.vector == .split) return vector_calls.parameter(l, s, d, ty, &t);
        const pass = s.arg(t, true);
        const by_address = l.u.types.isRef(ty) or try l.byAddress(ty);
        const where: Local.Where = switch (pass.kind) {
            .ignore, .x87 => .{ .slot = try l.newSlot(1, 1) },
            .pointer => blk: {
                const slot = try l.newSlot(8, 8);
                const v = try l.add(.{ .op = .param, .ty = l.ptr, .aux = placeOf(s, pass.parts[0].loc) });
                try l.store(l.ptr, try l.slotRef(slot), v, false);
                break :blk .{ .pointer = slot };
            },
            .stack => blk: {
                const off = variadic_.stackArguments(l, s.variadic) + @as(i64, @as(Loc, @bitCast(pass.parts[0].loc)).n) + if (l.isBig()) cabi.State.inset(l.abi, t) else 0;
                if (!by_address) {
                    if (l.keeping) if (try l.numberOnStack(ty, t, @as(Loc, @bitCast(pass.parts[0].loc)).n)) |slot| break :blk .{ .slot = slot };
                    break :blk .{ .caller = off };
                }
                const slot = try l.newSlot(8, 8);
                if (l.keeping) {
                    const v = try l.add(.{ .op = .param, .ty = l.ptr, .aux = pass.parts[0].loc });
                    try l.store(l.ptr, try l.slotRef(slot), v, false);
                    break :blk .{ .pointer = slot };
                }
                const fp = try l.incoming();
                try l.store(l.ptr, try l.slotRef(slot), try l.load(l.ptr, .{ .p = fp, .off = off }, false), false);
                break :blk .{ .pointer = slot };
            },
            .parts => blk: {
                const slot = try l.newSlot(@max(16, t.size + 7), @max(8, t.alignment));
                if (!by_address) _ = try l.marked(slot, ty);
                try l.partsIn(s, &pass, slot, 0);
                break :blk if (by_address) .{ .pointer = slot } else .{ .slot = slot };
            },
        };
        try l.setLocal(d, where);
    }
    /// The parts of a parameter to `base_` bytes behind the beginning of `slot`.
    pub fn partsIn(l: *Lower, s: *const cabi.State, pass: *const cabi.Pass, slot: u32, base_: u32) Error!void {
        for (pass.slice()) |part| {
            const x: Loc = @bitCast(part.loc);
            const word_ = l.word();
            if (more_calls.vrOf(l, part.loc)) |n| {
                l.vrs[l.nvrs] = .{ .from = at(try l.slotRef(slot), base_ + part.off), .n = n };
                l.nvrs += 1;
                continue;
            }
            if (x.kind == .stack and part.size > word_) {
                // The rest of an object that began in registers.
                var o: u32 = 0;
                while (o < part.size) : (o += word_) {
                    const v = try l.add(.{ .op = .param, .ty = l.ptr, .aux = placeOf(s, Loc.stack(x.n + o)) });
                    try l.store(l.ptr, at(try l.slotRef(slot), base_ + part.off + o), v, false);
                }
                continue;
            }
            const how = l.wordOf(part);
            const w = if (how == .plain) partType(part.size, x.kind == .sse) else l.ptr;
            // High byte first, a narrow one is at the end of its word on the stack, and the
            // processors load words.
            const narrow = l.isBig() and !l.widens() and x.kind == .stack and !part.image and w.size() < word_;
            var v = try l.add(.{ .op = .param, .ty = if (narrow) l.ptr else w, .aux = placeOf(s, part.loc) });
            if (narrow) v = try l.conv(.trunc, w, l.ptr, v);
            if (how == .low) v = try l.binc(.shl, w, v, 8 * (word_ - part.size));
            // A few bytes too many of an odd size stay inside the slot.
            v = try l.unboxed(part, v);
            try l.store(l.f.typeOf(v), at(try l.slotRef(slot), base_ + part.off), v, false);
        }
    }

    /// A copy has no arguments on the stack: what `call` would store there takes the place of the
    /// parameter. null: this one is not a single number for `call`.
    fn numberOnStack(l: *Lower, ty: Type, t: cabi.Type, off: u32) Error!?u32 {
        const n: Ty = switch (l.repOf(ty)) {
            .int => |x| x.ty,
            .flt => |x| x,
            else => return null,
        };
        // As wide as `call` makes it.
        const wide = if (l.m.cpu) |c| c.extends else false;
        const size: u32 = if (!n.isInt() or n.size() > 4 or l.m.arch == .avr or l.abi == .apple_arm64) n.size() else if (wide) 8 else 4;
        const word_only = l.bitsOnStack(n);
        const back = if (l.isBig() and !word_only) insetOf(l.abi, t, size) else 0;
        const slot = try l.marked(try l.newSlot(8, @max(8, t.alignment)), ty);
        var v = try l.add(.{ .op = .param, .ty = if (word_only) .i32 else n, .aux = Loc.stack(off + back) });
        if (word_only) v = try l.conv(.bitcast, n, .i32, v);
        try l.store(n, try l.slotRef(slot), v, false);
        return slot;
    }

    /// RISC-V with the highest byte first: a float of 32 bits goes over the stack as the integer with
    /// its bits, for which a word has one place, whether the processor has floats or not.
    fn bitsOnStack(l: *const Lower, ty: Ty) bool {
        return ty == .f32 and l.isBig() and l.abi.isRisc();
    }
    /// High byte first: a _Float16 out of its float register is at the lower end of what that has, on
    /// z/Architecture at the upper one.
    fn unboxed(l: *Lower, part: cabi.Part, v: V) Error!V {
        if (!l.isBig() or part.size != 2 or l.f.typeOf(v) != .f32) return v;
        return l.halfOf(v);
    }
    fn halfOf(l: *Lower, v: V) Error!V {
        const b = try l.conv(.bitcast, .i32, .f32, v);
        return l.conv(.trunc, .i16, .i32, if (l.m.arch == .s390x) try l.binc(.shr, .i32, b, 16) else b);
    }
    /// The optimizer stores and loads every number on the stack as a whole word: its place is that of
    /// the word.
    fn widens(l: *const Lower) bool {
        return l.abi == .s390x or l.abi == .sparcv9 or l.abi == .bpf or l.abi.isRisc();
    }
    /// How a part is in its register or word on the stack.
    const Word = enum {
        /// As a number of its size.
        plain,
        /// High byte first: as memory has it, and the bytes behind it.
        image,
        /// High byte first, and an odd number of bytes: at the lower end.
        low,
    };
    fn wordOf(l: *const Lower, part: cabi.Part) Word {
        const loc: Loc = @bitCast(part.loc);
        if (!l.isBig() or loc.kind == .sse or part.size >= l.word()) return .plain;
        if (part.image) return .image;
        return switch (part.size) {
            1, 2, 4 => .plain,
            else => .low,
        };
    }
    /// By how much a number of `size` bytes, which may be wider than the argument `t` it is made of, stands
    /// behind the beginning of its word on the stack.
    fn insetOf(abi: cabi.Abi, t: cabi.Type, size: u32) u32 {
        return if (cabi.State.inset(abi, t) == 0) 0 else abi.word() -| size;
    }
    fn shifted(loc: u32, by: u32) u32 {
        const x: Loc = @bitCast(loc);
        return if (x.kind == .stack and by != 0) Loc.stack(x.n + by) else loc;
    }

    /// Leaves the function. An object the caller made room for is there already.
    pub fn returnValue(l: *Lower, x0: Value) Error!void {
        const lanes = l.result.t.lane != 0 and l.ret.kind == .parts and x0 == .at;
        const x: Value = if (lanes) .{ .at = try vector_calls.lanes(l, &l.result.t, x0.at) } else x0;
        var parts: [cabi.max_parts][2]u32 = undefined;
        var np: u32 = 0;
        switch (l.ret.kind) {
            .ignore, .stack => {},
            .pointer => {
                const p = try l.load(l.ptr, try l.slotRef(l.ret_slot), false);
                if (sve_.passed(&l.u.types, l.ret_ty)) |s| {
                    if (x == .at) try sve_.copy(l, s, .{ .p = p }, x.at);
                } else if (x != .none) try l.writeRep(l.result.rep, .{ .p = p }, x, false, try vector_calls.filled(l, l.ret_ty, l.result.t.size));
                // x86-64 and Windows give the address back.
                const back: ?u32 = switch (l.m.arch) {
                    .x86_64, .x86, .m68k => 0,
                    .aarch64 => if (l.abi == .win_arm64) 0 else null,
                    .mips, .mipsel, .mips64, .mips64el => 2,
                    .powerpc, .powerpc64, .powerpc64le => 3,
                    .sparc64, .sparc => 8,
                    .avr => 24,
                    else => null,
                };
                if (back) |x_| {
                    parts[0] = .{ p, Loc.gp(x_) };
                    np = 1;
                    // Whoever takes the function for one that returns a pointer looks in %a0.
                    if (l.m.arch == .m68k) {
                        parts[1] = .{ p, Loc.gp(8) };
                        np = 2;
                    }
                }
            },
            .x87 => if (l.m.arch == .m68k) try opt.m68k_long.give(l, x.at) else {
                const r = try l.addr(x.at);
                _ = try l.blob(if (l.ret.n == 2) "\tfldt 16(%rcx)\n\tfldt (%rcx)\n" else "\tfldt (%rcx)\n", &.{.{ r, Loc.gp(1) }}, .{});
            },
            .parts => if (more_calls.vrOf(l, l.ret.parts[0].loc) != null) {
                if (x == .at) for (l.ret.slice()) |part| {
                    try more_calls.moveVectorsPpc(l, &.{.{ .from = at(x.at, part.off), .n = more_calls.vrOf(l, part.loc).? }}, false);
                };
            } else {
                np = l.ret.n;
                if (l.thirdOf(&l.ret)) |part| {
                    if (x == .at) _ = try l.blob("\tfldl (%rcx)\n", &.{.{ try l.addr(at(x.at, part.off)), Loc.gp(1) }}, .{});
                    np = 2;
                }
                const ty: ?Type = if (l.u.types.kind(l.ret_ty) == .void) null else l.ret_ty;
                for (l.ret.parts[0..np], 0..) |part, i| parts[i] = .{ try l.partOf(x, ty, part, l.result.t.size, i), if (l.m.arch.isWasm()) Loc.gp(0) else part.loc };
                // A pointer comes back in %d0 and in %a0: compilers do not agree on where to look.
                if (l.m.arch == .m68k and np == 1 and ty != null) switch (l.u.types.kind(ty.?)) {
                    .pointer, .lref, .rref, .nullptr => {
                        parts[1] = .{ parts[0][0], Loc.gp(8) };
                        np = 2;
                    },
                    else => {},
                };
            },
        }
        try x86_vectors.leave(l);
        const e = try l.f.newExtra(1 + 2 * np);
        l.f.extra[e] = np;
        for (parts[0..np], 0..) |p, i| l.f.extra[e + 1 + 2 * i ..][0..2].* = p;
        _ = try l.add(.{ .op = .ret, .aux = e });
        l.cur = try l.newBlock();
    }

    /// x86-64: a vector of three doubles comes back in xmm0, xmm1 and on the x87's stack.
    fn thirdOf(l: *const Lower, r: *const cabi.Pass) ?cabi.Part {
        if (l.m.arch != .x86_64 or r.kind != .parts or r.n != 3) return null;
        return if (r.parts[2].loc == cabi.State.third_double) r.parts[2] else null;
    }
    /// The bytes of `part` as one value. A narrow integer is extended: callers and callees of other
    /// compilers may rely on 32 good bits.
    pub fn partOf(l: *Lower, x: Value, ty_: ?Type, part: cabi.Part, size: u32, index: usize) Error!V {
        const loc: Loc = @bitCast(part.loc);
        switch (x) {
            .none => return error.Unsupported,
            .v => |v| {
                const ty = l.f.typeOf(v);
                if (loc.kind == .sse) {
                    if (ty.isSse()) return v;
                    if (ty != .i16) return error.Unsupported;
                    return l.boxed(v);
                }
                if (part.size < ty.size() and l.m.cpu != null) {
                    // One word of two.
                    const whole = if (ty.isSse()) try l.conv(.bitcast, .i64, ty, v) else v;
                    const up = if (l.isBig()) ty.size() - part.off - part.size else part.off;
                    return l.conv(.trunc, .int(part.size), .i64, if (up == 0) whole else try l.binc(.shr, .i64, whole, 8 * @as(i64, up)));
                }
                const signed = if (ty_) |q| l.isSigned(q) else true;
                return l.widened(if (ty.isSse()) try l.conv(.bitcast, .int(ty.size()), ty, v) else v, signed);
            },
            .pair => |p| {
                if (part.size == 16) {
                    const t = try l.temp(16, 16);
                    try l.store(.i64, at(t, if (l.isBig()) 8 else 0), p[0], false);
                    try l.store(.i64, at(t, if (l.isBig()) 0 else 8), p[1], false);
                    return l.load(.v2i64, t, false);
                }
                if (part.size != 8) {
                    const t = try l.temp(16, 16);
                    try l.writeRep(.{ .wide = u64_int }, t, x, false, 16);
                    return l.load(.int(part.size), at(t, part.off), false);
                }
                return p[if (l.isBig()) 1 - index else index];
            },
            .at => |r| {
                const from = at(r, part.off);
                const ty = partType(part.size, loc.kind != .gp and part.size > 1);
                if (loc.kind == .sse) return if (part.size == 2 and (l.m.cpu != null or l.isBig())) l.boxed(try l.load(.i16, from, false)) else l.load(ty, from, false);
                const how = l.wordOf(part);
                if (how != .image) switch (part.size) {
                    1, 2, 4, 8 => return l.load(.int(part.size), from, false),
                    else => {},
                };
                // An odd number of bytes: nothing behind them may be read.
                const whole: Ty = if (l.m.arch == .avr) partType(part.size, false) else l.ptr;
                const t = try l.temp(8, 8);
                try l.store(whole, t, try l.con(whole, 0), false);
                try l.copy(t, from, @min(part.size, size - part.off));
                const v = try l.load(whole, t, false);
                return if (how == .low) l.binc(.shr, l.ptr, v, 8 * (l.word() - part.size)) else v;
            },
        }
    }
    /// A _Float16 in a float register: on RISC-V and LoongArch with ones above it.
    fn boxed(l: *Lower, half: V) Error!V {
        const b = try l.conv(.zext, .i32, .i16, half);
        if (l.m.arch == .s390x) return l.conv(.bitcast, .f32, .i32, try l.binc(.shl, .i32, b, 16));
        const ones = switch (l.m.arch) {
            .riscv64, .riscv32, .loongarch64, .loongarch32 => true,
            else => false,
        };
        return l.conv(.bitcast, .f32, .i32, if (ones) try l.binc(.@"or", .i32, b, -0x1_0000) else b);
    }
    /// An integer as wide as calls want it.
    pub fn widened(l: *Lower, v: V, signed: bool) Error!V {
        const ty = l.f.typeOf(v);
        // Nothing is promised about the register above a byte on AVR.
        if (!ty.isInt() or ty.size() > 4 or l.m.arch == .avr) return v;
        const w = if (ty.size() < 4) try l.conv(if (signed) .sext else .zext, .i32, ty, v) else v;
        const c = l.m.cpu orelse return w;
        if (!c.extends) return w;
        // RISC-V, LoongArch and MIPS keep numbers without a sign that way too.
        return l.conv(if (signed or !c.extends_zero) .sext else .zext, .i64, .i32, w);
    }

    // ---- calls ----

    /// Instructions as text, with its operands in fixed registers.
    pub fn blob(l: *Lower, text: []const u8, args: []const [2]u32, o: Blob) Error![2]V {
        for (args) |a| l.touch(a[1]);
        for (o.ret) |r| if (r.loc != none) l.touch(r.loc);
        l.touched_gp |= o.gp;
        l.touched_sse |= o.sse;
        const sym = try l.m.blob(text);
        if (l.m.arch == .x86) {
            // The same registers have their names of 32 bits there.
            const s = l.m.syms.at(sym);
            const own = l.m.blobs.items[l.m.blobs.len - text.len ..][0..text.len];
            for (own, 0..) |*c, i| if (c.* == 'r' and i > 0 and own[i - 1] == '%') {
                c.* = 'e';
            };
            s.text = own;
        }
        return l.rawCall(sym, none, args, o);
    }
    /// The bit of a float register: ARM's single ones are halves of the others.
    fn floatBit(loc: Loc) u32 {
        const n = if (loc.n >= 32) (loc.n - 32) / 2 else loc.n;
        return @as(u32, 1) << @intCast(n);
    }
    pub fn touch(l: *Lower, loc: u32) void {
        const x: Loc = @bitCast(loc);
        // Those are no registers but numbers without an end.
        if (l.m.arch.isWasm()) return;
        switch (x.kind) {
            .gp => l.touched_gp |= @as(u32, 1) << @intCast(x.n),
            .sse => l.touched_sse |= floatBit(x),
            .stack => {},
        }
    }
    pub fn rawCall(l: *Lower, sym: u32, target: V, args: []const [2]u32, o: Blob) Error![2]V {
        const guard = if (o.throws) try gen_unwind.guard(l) else null;
        if (o.throws and guard == null) inline_.throws(l, sym);
        const n: u32 = @intCast(args.len);
        const info = try l.f.newExtra(ir.Call.words + 2 * n);
        var gp = o.gp;
        var sse = o.sse;
        // A result's register is written too. WebAssembly has none, and the number of a type there.
        const both = [2][]const Out{ &o.ret, o.more };
        if (!l.m.arch.isWasm()) for (both) |list| for (list) |r| if (r.loc != none) {
            const x: Loc = @bitCast(r.loc);
            if (x.kind == .gp) {
                gp |= @as(u32, 1) << @intCast(x.n);
                // As many registers as bytes.
                if (l.m.arch == .avr) for (0..r.ty.size()) |k| {
                    if (x.n + k < 32) gp |= @as(u32, 1) << @intCast(x.n + k);
                };
                // The upper half of 64 bits: in edx or in the next one.
                if (l.ptr == .i32 and r.ty.size() == 8) gp |= @as(u32, 1) << @intCast(if (l.m.arch == .x86) 2 else x.n + 1);
            } else sse |= floatBit(x);
        };
        var more: [ir.Call.max_results - 2]u32 = @splat(none);
        for (o.more, more[0..o.more.len]) |r, *m| m.* = r.loc;
        l.f.extra[info..][0..ir.Call.words].* = .{ gp, sse, o.ret[0].loc, o.ret[1].loc, o.stack, @intFromBool(o.noreturn_ and guard == null), o.pop, more[0], more[1], more[2], more[3], more[4], more[5], n };
        for (args, 0..) |a, i| l.f.extra[info + ir.Call.words + 2 * i ..][0..2].* = a;
        l.f.has_call = true;
        const v = try l.add(.{ .op = .call, .ty = o.ret[0].ty, .a = target, .aux = sym, .info = info });
        var r: [2]V = .{ v, none };
        if (o.ret[1].loc != none) r[1] = try l.add(.{ .op = .callres, .ty = o.ret[1].ty, .a = v });
        for (o.more, o.got, 1..) |x, *y, i| y.* = try l.add(.{ .op = .callres, .ty = x.ty, .a = v, .imm = @intCast(i) });
        if (guard) |x| {
            _ = try l.add(.{ .op = .invoke, .aux = x.action });
            const next = try l.newBlock();
            l.f.blocks[l.cur].succ = .{ next, x.pad };
            l.cur = next;
        }
        // Windows finds a function by the address behind the call: that has to be in it.
        if (o.noreturn_) try l.stop(if (l.m.format == .coff and gen_unwind.on(l)) .trap else .unreach);
        return r;
    }

    /// `vararg`: of a variadic function. `into`: where a result in memory goes; else a temporary.
    pub fn call(l: *Lower, target: Target, vararg: bool, rep: Rep, rt: cabi.Type, args_: []const Arg, noreturn_: bool, into: ?Ref) Error!Value {
        if (l.m.arch.isWasm()) return wasm_calls.call(l, target, vararg, rep, rt, args_, noreturn_, into);
        if (rt.lane != 0) {
            const image = try l.temp(rt.size, 16);
            var lanes = rt;
            lanes.lane = 0;
            _ = try l.call(target, vararg, rep, lanes, args_, noreturn_, image);
            const to = into orelse try l.temp(rt.whole, 16);
            try vector_calls.narrow(l, &rt, image, to);
            return .{ .at = to };
        }
        const args = try vector_calls.spread(l, args_);
        const throws = !l.nothrow and gen_unwind.on(l);
        l.nothrow = false;
        var scalable: sve_.Passing = .{ .next = l.sve.next };
        l.sve.next = .{};
        if (scalable.next.on and vararg) return l.fail("a call of a function with '...' that has scalable vectors is not supported");
        var s = l.newState(vararg);
        // The next one may be another; what an exception runs is called in between.
        l.how = .usual;
        const r = s.ret(rt);
        const w = l.word();
        // Two registers for each part at most, and a word for each of the stack.
        var room: usize = 5;
        for (args) |a| {
            if (a.begins) |t| if (s.isOther(t.*)) return vector_calls.foreign(l);
            // One number, an element of a vector perhaps, has two words at most.
            const number = a.t.vector == .none and a.t.size <= 8 and l.m.arch != .avr;
            room += if (number) 12 else 2 * cabi.max_parts + a.t.size / w + 4;
        }
        var list: base.List([2]u32) = try .init(&l.m.work, room);
        var dst: Ref = undefined;
        const in_mem = r.kind == .pointer or r.kind == .x87 or (r.kind == .parts and !(rep == .int or rep == .flt or rep == .half or (rep == .wide and r.n == 2)));
        if (in_mem) dst = into orelse try l.temp(@max(16, rt.size), @min(16, rt.alignment));
        if (scalable.next.result) |x| dst = into orelse try sve_.temp(l, x);
        if (r.kind == .pointer) _ = try list.add(.{ try l.addr(dst), r.parts[0].loc });
        var vrs: [12]more_calls.Vr = undefined;
        var nvrs: usize = 0;
        var inside: ?ms_member.Block = null;
        for (args) |a0| {
            var a = a0;
            if (a.begins) |t| s.begin(t.*);
            if (a.block) |b| {
                inside = b;
                const p = s.arg(a.t, a.named);
                if (p.kind != .stack or @as(Loc, @bitCast(p.parts[0].loc)).n != a.place) return l.fail("an object by value as an argument of such a function is not supported");
                continue;
            }
            switch (try scalable.add(l, &s, &a)) {
                .no => {},
                .done => continue,
                .by => a = .{ .x = .{ .v = try l.addr(a.x.at) }, .t = try l.abiRep(l.ptrRep(), 0) },
            }
            const p = s.arg(a.t, a.named);
            switch (p.kind) {
                .ignore, .x87 => {},
                .parts => {
                    for (p.slice(), 0..) |part, i| {
                        const loc: Loc = @bitCast(part.loc);
                        if (more_calls.vrOf(l, part.loc)) |n| {
                            if (a.x == .none) continue;
                            if (a.x != .at) return error.Unsupported;
                            vrs[nvrs] = .{ .from = at(a.x.at, part.off), .n = n };
                            nvrs += 1;
                            continue;
                        }
                        if (loc.kind == .stack and part.size > w) {
                            const from: Ref = switch (a.x) {
                                .at => |x| x,
                                else => return error.Unsupported,
                            };
                            try l.pushMemory(&list, at(from, part.off), part.size, loc.n);
                            continue;
                        }
                        var v = try l.partOf(a.x, a.ty, part, a.t.size, i);
                        // A whole word on the stack: nobody shares it on these systems.
                        if (loc.kind == .stack and l.f.typeOf(v).isInt() and l.f.typeOf(v).size() < 4 and l.m.arch != .avr) v = try l.conv(.zext, .i32, l.f.typeOf(v), v);
                        const size = l.f.typeOf(v).size();
                        const back = if (l.isBig() and !l.widens() and loc.kind == .stack and !part.image and size < w) w - size else 0;
                        _ = try list.add(.{ v, shifted(part.loc, back) });
                        if (p.also != none) {
                            const ty = l.f.typeOf(v);
                            _ = try list.add(.{ try l.conv(.bitcast, .int(ty.size()), ty, v), p.also });
                        }
                    }
                },
                .pointer => {
                    // Of a vector the function loads a register at once.
                    const c = if (a.t.win) try l.temp(@max(16, a.t.size), @max(16, a.t.alignment)) else try l.temp(a.t.size, @min(16, a.t.alignment));
                    switch (a.x) {
                        .at => |from| try l.copy(c, from, a.t.size),
                        .pair => try l.writeRep(.{ .wide = u64_int }, c, a.x, false, 16),
                        .v => |x| try l.store(l.f.typeOf(x), c, x, false),
                        .none => {},
                    }
                    _ = try list.add(.{ try l.addr(c), p.parts[0].loc });
                },
                .stack => {
                    const off = @as(Loc, @bitCast(p.parts[0].loc)).n;
                    switch (a.x) {
                        .none => {},
                        .v => |x0| {
                            const x = if (l.bitsOnStack(l.f.typeOf(x0))) try l.conv(.bitcast, .i32, .f32, x0) else x0;
                            // Apple packs small arguments: exactly their bytes. Elsewhere all of the word is ours.
                            const v = if (l.abi != .apple_arm64) try l.widened(x, a.ty == null or l.isSigned(a.ty.?)) else x;
                            _ = try list.add(.{ v, Loc.stack(off + if (l.isBig()) insetOf(l.abi, a.t, l.f.typeOf(v).size()) else 0) });
                        },
                        .pair => |x| {
                            const big = l.isBig();
                            _ = try list.add(.{ x[@intFromBool(big)], Loc.stack(off) });
                            _ = try list.add(.{ x[@intFromBool(!big)], Loc.stack(off + 8) });
                        },
                        .at => |from| try l.pushMemory(&list, from, if (a.t.leaves.len == 1 and a.t.leaves[0].kind == .x87 and l.m.arch != .m68k) 10 else a.t.size, off + if (l.isBig()) cabi.State.inset(l.abi, a.t) else 0),
                    }
                },
            }
        }
        // The number of vector registers in use, for the callee's `va_start`.
        if (s.abi == .sysv and vararg) _ = try list.add(.{ try l.con(.i32, s.sse), Loc.gp(0) });

        // What it keeps is the matter of its own convention.
        const theirs = clobbers(s.abi);
        const c: cpu_.Clobbers = if (l.m.cpu != null) l.changed() else .{ .gp = theirs.gp, .sse = if (l.m.o.general_only) 0 else theirs.sse };
        var o: Blob = .{ .gp = c.gp, .sse = c.sse, .throws = throws, .stack = std.mem.alignForward(u32, s.stack, s.abi.stackAlign()), .pop = s.pops() };
        if (s.stack != 0 and l.hasArea()) {
            for (list.slice()) |*x| x[1] = inArea(x[1]);
            o.stack += 8;
        }
        l.touched_gp |= c.gp;
        l.touched_sse |= c.sse & ~(if (l.m.cpu) |x| x.halves_kept else 0);
        var tgt: V = none;
        var sym: u32 = none;
        switch (target) {
            .sym => |x| sym = x,
            .ptr => |x| tgt = x,
        }
        // The callee stores its float registers, or not.
        if (l.m.arch == .powerpc and vararg) _ = try l.blob(if (s.sse != 0) "\tcrset 6\n" else "\tcrclr 6\n", &.{}, .{});
        const general = r.kind == .parts and @as(Loc, @bitCast(r.parts[0].loc)).kind == .gp;
        if (r.kind == .parts and !general and (l.m.arch.isPpc() or l.m.arch == .s390x) and (r.n > 2 or more_calls.vrOf(l, r.parts[0].loc) != null)) return more_calls.floatsPpc(l, sym, tgt, &r, list.slice(), o, dst, vrs[0..nvrs]);
        if (r.kind == .parts and r.n > 2 and scalable.next.on) return l.fail("a call with scalable vectors that gives back more than two floats is not supported");
        // As results of the call: the elements of a vector, or 16 bytes of it in each register.
        const many = l.m.arch == .x86_64 or l.m.arch == .x86 or (general and (l.m.arch == .aarch64 or l.m.arch == .s390x or l.m.arch.isArm() or l.m.arch.isPpc()));
        if (r.kind == .parts and r.n > 2 and !many) return l.callManyFloats(sym, tgt, &r, rt, list.slice(), o, dst);
        const third = l.thirdOf(&r);
        const ret = r.parts[0..if (third != null) 2 else if (r.kind == .parts) r.n else 0];
        var outs: [ir.Call.max_results]Out = @splat(.{});
        for (ret, outs[0..ret.len]) |part, *out| {
            const loc: Loc = @bitCast(part.loc);
            out.* = .{ .loc = part.loc, .ty = switch (rep) {
                .int => |x| x.ty,
                // The processor may have floats of its own though none are passed in their registers.
                .flt => |x| if (loc.kind == .gp and l.abi.isRisc()) Ty.int(x.size()) else x,
                else => if (l.wordOf(part) == .plain) partType(part.size, loc.kind == .sse) else l.ptr,
            } };
        }
        o.ret = outs[0..2].*;
        var v: [ir.Call.max_results]V = @splat(none);
        if (ret.len > 2) {
            o.more = outs[2..ret.len];
            o.got = v[2..ret.len];
        }
        o.noreturn_ = noreturn_;
        if (sym != none and l.m.syms.at(sym).kind == .indirect) {
            tgt = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym });
            sym = none;
        }
        if (scalable.next.on) {
            _ = try list.add(.{ try scalable.list(l, if (scalable.next.result != null) dst else null), Loc.gp(9) });
            if (!scalable.next.inside) {
                if (tgt != none) _ = try list.add(.{ tgt, Loc.gp(15) });
                if (scalable.next.result != null) {
                    // The callee gives x19 back; nothing else may be in it.
                    o.gp |= 1 << 19;
                    l.touched_gp |= 1 << 19;
                    _ = try list.add(.{ try l.addr(dst), Loc.gp(19) });
                }
                sym = try scalable.text(l, if (sym != none) l.m.syms.at(sym).text else null);
                tgt = none;
            }
        }
        if (inside) |*b| {
            sym = try ms_member.callIn(l, b, &list, sym, tgt);
            tgt = none;
            o.gp |= (1 << 7) | (1 << 3);
            l.touched_gp |= (1 << 7) | (1 << 3);
            o.stack = 0;
            o.pop = 0;
        }
        const two = if (nvrs != 0) try more_calls.vectorsPpc(l, sym, tgt, list.slice(), o, vrs[0..nvrs]) else try l.rawCall(sym, tgt, list.slice(), o);
        v[0..2].* = two;
        if (inside) |*b| try ms_member.endBlock(l, b);
        if (third) |part| _ = try l.blob("\tfstpl (%rcx)\n", &.{.{ try l.addr(at(dst, part.off)), Loc.gp(1) }}, .{});
        if (scalable.next.result != null) return .{ .at = dst };
        switch (r.kind) {
            .ignore, .stack => return .none,
            // A number whose callee wanted memory for it: __int128 on z/Architecture.
            .pointer => return switch (rep) {
                .int, .flt, .half, .wide => l.readRep(rep, dst, false),
                else => .{ .at = dst },
            },
            .x87 => {
                if (l.m.arch == .m68k) try opt.m68k_long.take(l, dst) else _ = try l.blob(if (r.n == 2) "\tfstpt (%rcx)\n\tfstpt 16(%rcx)\n" else "\tfstpt (%rcx)\n", &.{.{ try l.addr(dst), Loc.gp(1) }}, .{});
                return .{ .at = dst };
            },
            .parts => {},
        }
        switch (rep) {
            .none => return .none,
            .int => return .{ .v = v[0] },
            .flt => |x| return .{ .v = if (l.f.typeOf(v[0]) == x) v[0] else try l.conv(.bitcast, x, l.f.typeOf(v[0]), v[0]) },
            .half => return .{ .v = if (l.f.typeOf(v[0]).isSse()) try l.halfOf(v[0]) else try l.conv(.trunc, .i16, .i32, try l.resize(v[0], .{ .ty = l.f.typeOf(v[0]), .bits = 16, .signed = false }, .i32)) },
            .wide => if (r.n == 2) return .{ .pair = if (l.isBig()) .{ v[1], v[0] } else .{ v[0], v[1] } },
            else => {},
        }
        for (ret, 0..) |part, i| {
            v[i] = try l.unboxed(part, v[i]);
            const ty = l.f.typeOf(v[i]);
            if (l.wordOf(part) == .low) v[i] = try l.binc(.shl, ty, v[i], 8 * (w - part.size));
            if (ty.size() <= part.size or into == null) {
                // Memory of our own is large enough for a whole register.
                try l.store(ty, at(dst, part.off), v[i], false);
            } else {
                const t = try l.temp(16, 16);
                try l.store(ty, t, v[i], false);
                try l.copy(at(dst, part.off), t, part.size);
            }
        }
        if (rep == .wide) return l.readRep(rep, dst, false);
        return .{ .at = dst };
    }

    /// `size` bytes at `from` as arguments on the stack.
    fn pushMemory(l: *Lower, list: *base.List([2]u32), from: Ref, size: u32, off: u32) Error!void {
        var o: u32 = 0;
        const w = l.word();
        // Their backends store whole registers, so what is left over is one too.
        const words = (l.widens() or l.m.arch.isMips()) and off % w == 0;
        while (o < size) {
            const left = size - o;
            if (words and left < w) {
                const t = try l.temp(8, 8);
                try l.store(l.ptr, t, try l.con(l.ptr, 0), false);
                try l.copy(t, at(from, o), left);
                _ = try list.add(.{ try l.load(l.ptr, t, false), Loc.stack(off + o) });
                return;
            }
            const n: u32 = if (left >= 8 and l.ptr == .i64) 8 else if (left >= 4) 4 else if (left >= 2) 2 else 1;
            _ = try list.add(.{ try l.load(.int(n), at(from, o), false), Loc.stack(off + o) });
            o += n;
        }
    }

    /// ARM64: three or four floats come back in as many registers, two of which the IR can name.
    /// They are joined right behind the call.
    pub fn callManyFloats(l: *Lower, sym: u32, tgt: V, r: *const cabi.Pass, rt: cabi.Type, args: []const [2]u32, o0: Blob, dst: Ref) Error!Value {
        const size = r.parts[0].size;
        if (l.m.arch.isArm()) return l.callManyArm(sym, tgt, r, rt, args, o0, dst);
        if (l.m.arch == .sparc64 or l.m.arch == .sparc) return more_calls.manySparc(l, sym, tgt, r, rt.size, args, o0, dst);
        if (l.m.arch.isMips()) return more_calls.wordsMips(l, sym, tgt, r, rt.size, args, o0, dst);
        if (l.m.arch != .aarch64) return l.fail("not supported yet: a call that returns more than two floats on this processor");
        var list: base.List([2]u32) = try .init(&l.m.work, args.len + 2);
        _ = try list.addAll(args);
        const jump = if (sym != none and l.m.syms.at(sym).kind == .direct) try l.format("\tbl {s}\n", .{try more_calls.nameIn(l, sym)}) else blk: {
            const p = if (sym != none) try l.add(.{ .op = .sym, .ty = .i64, .aux = sym }) else tgt;
            _ = try list.add(.{ p, Loc.gp(15) });
            break :blk "\tblr x15\n";
        };
        var o = o0;
        o.ret[0] = .{ .ty = .v2i64, .loc = Loc.sse(0) };
        const join = switch (size) {
            // The first one is at the end of the register that is the beginning of the memory.
            4 => if (l.isBig()) "\tins v0.s[3], v0.s[0]\n\tins v0.s[2], v1.s[0]\n\tins v0.s[1], v2.s[0]\n\tins v0.s[0], v3.s[0]\n" else "\tins v0.s[1], v1.s[0]\n\tins v0.s[2], v2.s[0]\n\tins v0.s[3], v3.s[0]\n",
            8 => blk: {
                o.ret[1] = .{ .ty = .v2i64, .loc = Loc.sse(1) };
                if (l.isBig()) break :blk "\tins v0.d[1], v0.d[0]\n\tins v0.d[0], v1.d[0]\n\tins v2.d[1], v2.d[0]\n\tins v2.d[0], v3.d[0]\n\tmov v1.16b, v2.16b\n";
                break :blk "\tins v0.d[1], v1.d[0]\n\tins v2.d[1], v3.d[0]\n\tmov v1.16b, v2.16b\n";
            },
            // Another function gives x19 back; nothing else may be in it.
            16 => {
                const all = try l.temp(64, 16);
                o.ret[0] = .{};
                o.gp |= 1 << 19;
                _ = try list.add(.{ try l.addr(all), Loc.gp(19) });
                const stores = if (r.n == 3) "\tstp q0, q1, [x19]\n\tstr q2, [x19, #32]\n" else "\tstp q0, q1, [x19]\n\tstp q2, q3, [x19, #32]\n";
                _ = try l.blob(try l.format("{s}{s}", .{ jump, stores }), list.slice(), o);
                for (0..r.n) |i| try l.store(.v16i8, at(dst, @intCast(16 * i)), try l.load(.v16i8, at(all, @intCast(16 * i)), false), false);
                return .{ .at = dst };
            },
            else => return error.Unsupported,
        };
        const v = try l.blob(try l.format("{s}{s}", .{ jump, join }), list.slice(), o);
        const t = try l.temp(32, 16);
        try l.store(.v2i64, t, v[0], false);
        if (size == 8) try l.store(.v2i64, at(t, 16), v[1], false);
        try l.copy(dst, t, rt.size);
        return .{ .at = dst };
    }

    /// ARM of 32 bits: up to four of them, or eight halves of vectors, stored right behind the call.
    fn callManyArm(l: *Lower, sym: u32, tgt: V, r: *const cabi.Pass, rt: cabi.Type, args: []const [2]u32, o0: Blob, dst: Ref) Error!Value {
        var list: base.List([2]u32) = try .init(&l.m.work, args.len + 2);
        _ = try list.addAll(args);
        const jump = if (sym != none and l.m.syms.at(sym).kind == .direct) try l.format("\tbl {s}\n", .{try more_calls.nameIn(l, sym)}) else blk: {
            const p = if (sym != none) try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) else tgt;
            _ = try list.add(.{ p, Loc.gp(5) });
            break :blk "\tblx r5\n";
        };
        var o = o0;
        const t = try l.temp(@max(32, rt.size), 16);
        // Another function gives r4 back; nothing else may be in it.
        o.gp |= 1 << 4;
        _ = try list.add(.{ try l.addr(t), Loc.gp(4) });
        if (@as(Loc, @bitCast(r.parts[0].loc)).kind == .gp) {
            // The elements of a vector.
            var text: []const u8 = jump;
            for (r.slice()) |part| text = try l.format("{s}\t{s} r{d}, [r4, #{d}]\n", .{ text, if (part.size == 1) "strb" else if (part.size == 2) "strh" else "str", @as(Loc, @bitCast(part.loc)).n, part.off });
            _ = try l.blob(text, list.slice(), o);
            try l.copy(dst, t, rt.size);
            return .{ .at = dst };
        }
        // Two of them in one double register would change places.
        if (l.isBig() and r.parts[0].size == 4) {
            _ = try l.blob(try l.format("{s}\tvstmia r4, {{s0-s{d}}}\n", .{ jump, rt.size / 4 - 1 }), list.slice(), o);
        } else _ = try l.blob(try l.format("{s}\tvstmia r4, {{d0-d{d}}}\n", .{ jump, (rt.size + 7) / 8 - 1 }), list.slice(), o);
        try l.copy(dst, t, rt.size);
        return .{ .at = dst };
    }

    /// A function of the C library or of compiler-rt.
    pub fn callNamed(l: *Lower, name: []const u8, rep: Rep, xs: []const Value, reps: []const Rep) Error!Value {
        if (l.m.arch.isPpc()) if (try twin.callQuad(l, name, rep, xs, reps)) |v| return v;
        if (l.m.arch == .sparc64) if (more_calls.sparc_quad.get(name)) |own| return more_calls.quadSparc(l, own, rep, xs, reps);
        // Every call has to know that they give the address back.
        if (rep == .none and l.m.arch.isWasm()) for ([_][]const u8{ "memcpy", "memmove", "memset" }) |x| if (std.mem.eql(u8, name, x)) {
            return l.callNamed(name, l.ptrRep(), xs, reps);
        };
        var args: [6]Arg = undefined;
        // A float of 128 bits is a struct of two integers to compiler_rt then, which nothing aligns to 16.
        const loose = l.m.o.soft and l.m.arch == .x86;
        for (xs, reps, 0..) |x, r, i| args[i] = .{ .x = x, .ty = null, .t = if (loose and r == .quad) try l.abiRep(.mem, 16) else try l.abiRep(r, 0) };
        l.nothrow = !gen_unwind.libraryThrows(name);
        return l.call(.{ .sym = try l.m.library(name) }, false, rep, try l.abiRep(rep, 0), args[0..xs.len], false, null);
    }
    /// Calls constructor or destructor `f` on the object at `this_`; more arguments follow it.
    pub fn callMember(l: *Lower, f: u32, v: mangle.Variant, this_: V, rest: []const Arg) Error!void {
        const g = try l.m.functionOf(f, v);
        if (l.u.target.msvc()) return ms_gen.callMember(l, g, f, v, this_, rest);
        const with_vtt = try gen_virtual.takesVtt(l, f, v);
        const first: usize = if (with_vtt) 2 else 1;
        const args = try l.m.work.take(Arg, rest.len + first);
        args[0] = .{ .x = .{ .v = this_ }, .t = try l.abiRep(l.ptrRep(), 0) };
        if (with_vtt) args[1] = .{ .x = .{ .v = try gen_virtual.vttFor(l) }, .t = try l.abiRep(l.ptrRep(), 0) };
        @memcpy(args[first..], rest);
        const gives = l.returnsThis(f, v);
        const rep: Rep = if (gives) l.ptrRep() else .none;
        l.nothrow = try gen_unwind.isQuiet(l, f, .basic(.void));
        try l.convention(l.u.decl(f).ty, true);
        _ = try l.call(.{ .sym = try l.m.calleeOf(g) }, l.u.types.node(l.u.decl(f).ty).flags.variadic, rep, try l.abiRep(rep, 0), args, g.noreturn_, null);
    }

    // ---- variables ----

    pub fn setLocal(l: *Lower, d: u32, where: Local.Where) Error!void {
        const m = l.m;
        // In a body that is made twice, or in a loop, it is the same one again.
        if (m.locals.get(d)) |i| {
            m.local_list.at(i).where = where;
            return;
        }
        try m.locals.put(d, try m.local_list.add(.{ .decl = d, .where = where, .block = l.debug_block }));
    }
    /// Where variable `d` of this function is; null if it has none. A reference is what it refers to.
    pub fn localRef(l: *Lower, d: u32) Error!?Ref {
        const i = l.m.locals.get(d) orelse return null;
        switch (l.m.local_list.at(i).where) {
            .slot => |s| return try l.slotRef(s),
            .pointer => |s| return .{ .p = try l.load(l.ptr, try l.slotRef(s), false) },
            .caller => |off| return .{ .p = try l.incoming(), .off = off },
        }
    }
    /// The address of the object the function works on.
    pub fn this(l: *Lower) Error!V {
        if (l.this_slot == none) return l.fail("'this' has no meaning here");
        return l.load(l.ptr, try l.slotRef(l.this_slot), false);
    }
    /// The address of a function or static object.
    pub fn global(l: *Lower, g: *Global) Error!Ref {
        // Data of a DLL: the linker has a word with its address.
        if (l.m.isImported(g)) return .{ .p = try l.load(l.ptr, .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.symNamed(try l.m.importOf(g), false) }) }, false) };
        if (g.thread_local and l.m.hasThreads()) return .{ .p = try l.threadLocal(g) };
        if (l.m.mayBeImported(g)) return .{ .p = try l.load(l.ptr, .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.pointerTo(g) }) }, false) };
        return .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.symOf(g) }) };
    }
    /// Static variable `d` as the program sees it: it has begun, and a reference is what it refers to.
    pub fn variable(l: *Lower, d: u32) Error!Ref {
        if (l.u.target.msvc()) {
            if (try l.m.beginsInThread(d)) try ms_gen.beginThread(l);
        } else if (try l.m.wrapperOf(d)) |w| {
            const r = try l.call(.{ .sym = try l.m.calleeOf(w) }, false, l.ptrRep(), try l.abiRep(l.ptrRep(), 0), &.{}, false, null);
            return .{ .p = r.v };
        }
        const r = try l.global(try l.m.variableOf(d));
        return if (l.u.types.isRef(l.u.decl(d).ty)) .{ .p = try l.load(l.ptr, r, false) } else r;
    }
    /// The address of a variable of the running thread.
    pub fn threadLocal(l: *Lower, g: *module.Global) Error!V {
        const m = l.m;
        try m.need(g);
        if (m.o.emulated_tls) {
            const about = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try m.symOf(g) });
            return (try l.callNamed("__emutls_get_address", l.ptrRep(), &.{.{ .v = about }}, &.{l.ptrRep()})).v;
        }
        const asked: ?cpu_.Model = if (g.what == .variable) (if (m.u.linkageOf(g.decl)) |k| k.tls_model else null) else null;
        return l.threadAddress(g.link, g.defined, asked);
    }
    /// `link`: its name; `defined`: it is in this file; `asked`: the model the program says.
    pub fn threadAddress(l: *Lower, link: []const u8, defined: bool, asked: ?cpu_.Model) Error!V {
        const m = l.m;
        const model: cpu_.Model = asked orelse (m.o.tls_model orelse @as(cpu_.Model, if (m.o.pic and !m.o.pie) .dynamic else if (defined) .local_exec else .initial_exec));
        const name = try m.quoted(link);
        if (m.cpu) |c| {
            const x = try c.threadLocal(c.ctx, m, name, model);
            return (try l.blob(x.text, &.{}, .{ .gp = x.changed.gp, .sse = x.changed.sse, .stack = x.stack, .ret = .{ .{ .ty = l.ptr, .loc = l.reg(0) }, .{} } }))[0];
        }
        const all = clobbers(m.abi);
        const x86 = m.arch == .x86_64;
        var text: []const u8 = undefined;
        var o: Blob = .{ .ret = .{ .{ .ty = .i64, .loc = Loc.gp(0) }, .{} } };
        switch (m.format) {
            .macho => {
                o.gp = all.gp;
                o.sse = all.sse;
                text = if (x86)
                    try l.format("\tmovq {s}@TLVP(%rip), %rdi\n\tcall *(%rdi)\n", .{name})
                else
                    try l.format("\tadrp x0, {s}@TLVPPAGE\n\tldr x0, [x0, {s}@TLVPPAGEOFF]\n\tldr x1, [x0]\n\tblr x1\n", .{ name, name });
            },
            .coff => if (x86) {
                o.gp = 2;
                text = try l.format("\tmovl _tls_index(%rip), %ecx\n\tmovq %gs:88, %rax\n\tmovq (%rax,%rcx,8), %rax\n\tleaq {s}@SECREL32(%rax), %rax\n", .{name});
            } else {
                o.gp = 2;
                text = try l.format("\tadrp x1, _tls_index\n\tldr w1, [x1, :lo12:_tls_index]\n\tldr x0, [x18, #88]\n\tldr x0, [x0, x1, lsl #3]\n\tadd x0, x0, :secrel_hi12:{s}\n\tadd x0, x0, :secrel_lo12:{s}\n", .{ name, name });
            },
            .elf => {
                switch (model) {
                    .local_exec => text = if (x86)
                        try l.format("\tmovq %fs:0, %rax\n\tleaq {s}@TPOFF(%rax), %rax\n", .{name})
                    else
                        try l.format("\tmrs x0, tpidr_el0\n\tadd x0, x0, :tprel_hi12:{s}, lsl #12\n\tadd x0, x0, :tprel_lo12_nc:{s}\n", .{ name, name }),
                    .initial_exec => {
                        if (!x86) o.gp = 2;
                        text = if (x86)
                            try l.format("\tmovq %fs:0, %rax\n\taddq {s}@GOTTPOFF(%rip), %rax\n", .{name})
                        else
                            try l.format("\tmrs x0, tpidr_el0\n\tadrp x1, :gottprel:{s}\n\tldr x1, [x1, :gottprel_lo12:{s}]\n\tadd x0, x0, x1\n", .{ name, name });
                    },
                    .dynamic => {
                        o.gp = all.gp;
                        o.sse = all.sse;
                        // The prefixes make room for what the linker may put here instead.
                        text = if (x86)
                            try l.format("\t.byte 0x66\n\tleaq {s}@TLSGD(%rip), %rdi\n\t.byte 0x66, 0x66, 0x48\n\tcall __tls_get_addr@PLT\n", .{name})
                        else
                            try l.format("\tadrp x0, :tlsdesc:{s}\n\tldr x1, [x0, :tlsdesc_lo12:{s}]\n\tadd x0, x0, :tlsdesc_lo12:{s}\n\t.tlsdesccall {s}\n\tblr x1\n\tmrs x1, tpidr_el0\n\tadd x0, x0, x1\n", .{ name, name, name, name });
                    },
                }
            },
        }
        return (try l.blob(text, &.{}, o))[0];
    }
    /// BPF: a frame does not grow, and nobody can name its end.
    fn fixedFrame(l: *Lower) Error!void {
        if (l.m.arch.isBpf()) return l.fail("alloca and arrays of variable length are not supported on this processor, whose frames do not grow");
    }
    pub fn stackPointer(l: *Lower) Error!V {
        try l.fixedFrame();
        l.dynamic = true;
        if (l.m.cpu) |c| return (try l.blob(c.get_stack, &.{}, .{ .ret = .{ .{ .ty = l.ptr, .loc = l.reg(0) }, .{} } }))[0];
        const x86 = l.m.arch == .x86_64;
        return (try l.blob(if (x86) "\tmovq %rsp, %rax\n" else "\tmov x0, sp\n", &.{}, .{ .ret = .{ .{ .ty = .i64, .loc = Loc.gp(0) }, .{} } }))[0];
    }

    /// `p` is what `stackPointer` gave.
    pub fn setStack(l: *Lower, p: V) Error!void {
        const text = if (l.m.cpu) |c| c.set_stack else if (l.m.arch == .x86_64) "\tmovq %rax, %rsp\n" else "\tmov sp, x0\n";
        _ = try l.blob(text, &.{.{ p, l.reg(0) }}, .{});
    }

    /// `alloca`. The arguments of later calls lie below, so the memory starts above them: the text
    /// says `@OUT@` for their size, which is known only when the function is written.
    pub fn allocate(l: *Lower, size: V, alignment: u32) Error!V {
        try l.fixedFrame();
        l.dynamic = true;
        if (l.m.cpu) |c| {
            const unit_: i64 = c.stack_align;
            const more: i64 = @max(unit_, alignment);
            const n = try l.binc(.@"and", l.ptr, try l.binc(.add, l.ptr, size, unit_ - 1 + more), -unit_);
            const p = (try l.blob(c.allocate, &.{.{ n, l.reg(0) }}, .{ .ret = .{ .{ .ty = l.ptr, .loc = l.reg(0) }, .{} } }))[0];
            return l.binc(.@"and", l.ptr, try l.binc(.add, l.ptr, p, more - 1), -more);
        }
        const al: i64 = @max(16, alignment);
        const n = try l.binc(.@"and", .i64, try l.binc(.add, .i64, size, 15 + al), -16);
        const probe = l.m.o.probe or l.abi == .win_arm64;
        const text: []const u8 = if (l.m.arch == .x86_64)
            // Every page in order: Windows gives the stack out that way, and elsewhere a guard page may be there.
            "1:\tcmpq $4096, %rax\n\tjb 2f\n\tsubq $4096, %rsp\n\torq $0, (%rsp)\n\tsubq $4096, %rax\n\tjmp 1b\n2:\tsubq %rax, %rsp\n\tleaq @OUT@(%rsp), %rax\n"
        else if (probe)
            "1:\tcmp x0, #4096\n\tb.lo 2f\n\tsub sp, sp, #4096\n\tldr xzr, [sp]\n\tsub x0, x0, #4096\n\tb 1b\n2:\tsub sp, sp, x0\n\tadd x0, sp, #@OUT@\n"
        else
            "\tsub sp, sp, x0\n\tadd x0, sp, #@OUT@\n";
        const p = (try l.blob(text, &.{.{ n, Loc.gp(0) }}, .{ .ret = .{ .{ .ty = .i64, .loc = Loc.gp(0) }, .{} } }))[0];
        return l.binc(.@"and", .i64, try l.binc(.add, .i64, p, al - 1), -al);
    }
    // ---- what is over at the end ----

    /// Begins a whole expression; `endFull` with the result ends it.
    pub fn beginFull(l: *Lower) Full {
        const old = l.full;
        sve_.begin(l);
        l.full = .{ .mark = l.m.cleanups.len, .block = l.cur, .after = l.f.blocks[l.cur].last };
        return old;
    }
    pub fn endFull(l: *Lower, old: Full) Error!void {
        const list = &l.m.cleanups;
        const mark = l.full.mark;
        const hole = l.hole;
        const end = list.len;
        var i = end;
        while (i > mark) {
            i -= 1;
            l.hole = .{ i, end };
            if (!list.at(i).extended) try l.clean(list.at(i));
        }
        l.hole = hole;
        l.keepExtended(mark);
        l.full = old;
        sve_.end(l);
    }
    /// Temporaries that live on are the block's now.
    pub fn keepExtended(l: *Lower, mark: u32) void {
        const list = &l.m.cleanups;
        var n = mark;
        for (mark..list.len) |k| {
            var c = list.items[k];
            if (!c.extended) continue;
            c.extended = false;
            c.scope = l.scope;
            c.child = l.child;
            // The code for it may undo others that are over now.
            c.way = none;
            list.items[n] = c;
            n += 1;
        }
        list.len = n;
    }

    /// The object of type `ty` in `slot` has been made: it is destroyed when the expression ends.
    pub fn later(l: *Lower, slot: u32, ty: Type, extended: bool) Error!void {
        if (!needsDestroying(l.u, ty)) return;
        _ = try l.m.cleanups.add(.{ .slot = slot, .ty = ty, .extended = extended, .flag = if (l.full.conditional != 0) try l.newFlag() else none });
    }
    /// The variable `d` in `slot` has been made: it is destroyed when its block ends.
    pub fn atEnd(l: *Lower, slot: u32, ty: Type, d: u32) Error!void {
        if (!needsDestroying(l.u, ty)) return;
        _ = try l.m.cleanups.add(.{ .slot = slot, .ty = ty, .decl = d, .scope = l.scope, .child = l.child });
    }

    /// A slot that is 0 from the start of the whole expression on, and 1 from here on.
    fn newFlag(l: *Lower) Error!u32 {
        const s = try l.newSlot(1, 1);
        const p = try l.early(.{ .op = .slot, .ty = l.ptr, .aux = s });
        const z = try l.early(.{ .op = .iconst, .ty = .i8 });
        _ = try l.early(.{ .op = .store, .ty = .i8, .a = p, .c = z });
        try l.store(.i8, try l.slotRef(s), try l.con(.i8, 1), false);
        return s;
    }
    fn early(l: *Lower, inst: ir.Inst) Error!V {
        var i = inst;
        i.loc = try l.spot();
        const v = try l.f.make(i);
        if (l.full.after == none) l.f.linkFirst(l.full.block, v) else l.f.linkAfter(l.full.after, v);
        l.full.after = v;
        return v;
    }

    /// What an ordinary way has to do for `c`.
    pub fn clean(l: *Lower, c: *const Cleanup) Error!void {
        switch (c.kind) {
            .object => {},
            .frame => return gen_coroutine.release(l, c),
            .byref => return gen_block.release(l, c),
            .run => return l.stmt(c.n),
            .stack => return l.setStack(try l.load(l.ptr, try l.slotRef(c.slot), false)),
            .end_catch => {
                l.nothrow = !c.noisy;
                _ = try l.call(.{ .sym = try l.m.library(if (c.objc) "objc_end_catch" else try ms_eh.nameOf(l, "__cxa_end_catch")) }, false, .none, try l.abiRep(.none, 0), &.{}, false, null);
                return;
            },
            else => return,
        }
        const r: Ref = if (c.behind) .{ .p = try l.load(l.ptr, try l.slotRef(c.slot), false) } else if (c.slot == none) .{ .p = c.p, .off = c.off } else try l.slotRef(c.slot);
        if (c.behind or c.flag == none) return l.destroy(r, c.ty);
        const yes = try l.newBlock();
        const end = try l.newBlock();
        const on = try l.load(.i8, try l.slotRef(c.flag), false);
        try l.branch(try l.cmpc(.ne, .i8, on, 0), yes, end, 0);
        l.cur = yes;
        try l.destroy(if (c.slot == none) r else try l.slotRef(c.slot), c.ty);
        try l.enter(end);
    }
    /// Destroys what was made since `depth`, on a way that leaves; the others still have it.
    pub fn unwind(l: *Lower, depth: u32) Error!void {
        const hole = l.hole;
        defer l.hole = hole;
        const end = l.m.cleanups.len;
        var i = end;
        while (i > depth) {
            i -= 1;
            l.hole = .{ i, end };
            if (l.m.cleanups.at(i).kind == .run) try l.runStatement(i, end) else try l.clean(l.m.cleanups.at(i));
        }
    }
    /// The statement of cleanup `i`, which is anything: blocks inside of it end as well, and still
    /// what is above `i` is over for exceptions.
    fn runStatement(l: *Lower, i: u32, end: u32) Error!void {
        var kinds: [256]Cleanup.Kind = undefined;
        const list = l.m.cleanups.items[i..end];
        if (list.len > kinds.len) return error.NoSpace;
        const n = list[0].n;
        for (list, kinds[0..list.len]) |*c, *k| {
            k.* = c.kind;
            c.kind = .dead;
        }
        defer for (l.m.cleanups.items[i..end], kinds[0 .. end - i]) |*c, k| {
            c.kind = k;
        };
        const saved = .{ l.scope, l.child };
        defer {
            l.scope = saved[0];
            l.child = saved[1];
        }
        return l.stmt(n);
    }
    /// The end of a block.
    pub fn leave(l: *Lower, depth: u32) Error!void {
        try l.unwind(depth);
        l.m.cleanups.len = depth;
    }
};

