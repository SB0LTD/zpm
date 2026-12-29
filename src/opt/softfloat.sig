//! For processors without floating point: every f32 and f64 becomes the integer of its bits,
//! and every operation on one a call of compiler_rt's function for it. Runs after the
//! machine-independent passes, which still see the operations for what they are.

const std = @import("std");
const ir = @import("ir.sig");
const Func = ir.Func;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const none = ir.none;

/// The functions, by the names compiler_rt gives them.
pub const Lib = enum(u8) {
    __addsf3,
    __adddf3,
    __subsf3,
    __subdf3,
    __mulsf3,
    __muldf3,
    __divsf3,
    __divdf3,
    // negative, 0 or positive as the first is less, equal or greater; never the answer asked
    // for if one is not a number
    __eqsf2,
    __eqdf2,
    __nesf2,
    __nedf2,
    __ltsf2,
    __ltdf2,
    __lesf2,
    __ledf2,
    __gtsf2,
    __gtdf2,
    __gesf2,
    __gedf2,
    __floatsisf,
    __floatsidf,
    __floatdisf,
    __floatdidf,
    __fixsfsi,
    __fixdfsi,
    __fixsfdi,
    __fixdfdi,
    __extendsfdf2,
    __truncdfsf2,
    sqrtf,
    sqrt,
    floorf,
    floor,
    ceilf,
    ceil,
    truncf,
    trunc,
    fmaf,
    fma,

    pub fn name(l: Lib) [:0]const u8 {
        return @tagName(l);
    }
    /// The second of a pair is the one for f64.
    fn of(l: Lib, ty: Ty) Error!Lib {
        return switch (ty) {
            .f32 => l,
            .f64 => @fromBackingInt(@backingInt(l) + 1),
            else => error.Unsupported,
        };
    }
};

/// How such a function is called: integers in order, one per register.
pub const Conv = struct {
    args: [3]u32,
    ret: u32,
    gp_clobber: u32,
};

/// `libs.symbol(Lib)` gives the number of the function's symbol, or an error.
pub fn run(f: *Func, conv: Conv, libs: anytype) !void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            try one(f, v, conv, libs);
            v = nx;
        }
    }
    // The values are bits from here on. A comparison is known by its operation, not by its type.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.ty.isVec() or i.from.isVec()) return error.Unsupported;
            if (i.op == .iconst and i.ty == .f32) i.imm = ir.signExtend(i.imm, 32);
            i.ty = bitsOf(i.ty);
            i.from = bitsOf(i.from);
        }
    }
}
fn bitsOf(ty: Ty) Ty {
    return switch (ty) {
        .f32 => .i32,
        .f64 => .i64,
        else => ty,
    };
}

/// `v` becomes a call.
fn call(f: *Func, v: V, conv: Conv, sym: u32, ty: Ty, args: []const V) Error!void {
    const n: u32 = @intCast(args.len);
    const at = try f.newExtra(ir.Call.words + 2 * n);
    const old = f.insts[v];
    f.insts[v] = .{ .op = .call, .ty = ty, .aux = sym, .info = at, .loc = old.loc, .block = old.block, .prev = old.prev, .next = old.next };
    f.call(v).* = .{ .gp_clobber = conv.gp_clobber, .sse_clobber = 0, .ret = .{ conv.ret, none }, .stack_size = 0, .noreturn_ = 0, .nargs = n };
    for (args, 0..) |x, k| {
        f.args(v)[2 * k] = x;
        f.args(v)[2 * k + 1] = conv.args[k];
    }
    f.has_call = true;
}
/// The second operand, which may be a constant of the instruction.
fn second(f: *Func, v: V) Error!V {
    const i = f.insts[v];
    if (i.b != none) return i.b;
    return f.before(v, .{ .op = .iconst, .ty = i.ty, .imm = i.imm });
}
/// The call that compares `a` with `b`, in front of `v`; its result against 0 is `cc`.
fn compare(f: *Func, v: V, conv: Conv, libs: anytype, ty: Ty, l: Lib, a: V, b: V) !V {
    const c = try f.before(v, .{});
    try call(f, c, conv, try libs.symbol(try l.of(ty)), .i32, &.{ a, b });
    return c;
}

fn one(f: *Func, v: V, conv: Conv, libs: anytype) !void {
    const i = f.insts[v];
    switch (i.op) {
        .fadd, .fsub, .fmul, .fdiv => {
            const l: Lib = switch (i.op) {
                .fadd => .__addsf3,
                .fsub => .__subsf3,
                .fmul => .__mulsf3,
                else => .__divsf3,
            };
            const b = try second(f, v);
            try call(f, v, conv, try libs.symbol(try l.of(i.ty)), i.ty, &.{ i.a, b });
        },
        .fsqrt, .fround => {
            const l: Lib = if (i.op == .fsqrt) .sqrtf else switch (i.imm) {
                1 => .floorf,
                2 => .ceilf,
                3 => .truncf,
                else => return error.Unsupported,
            };
            try call(f, v, conv, try libs.symbol(try l.of(i.ty)), i.ty, &.{i.a});
        },
        .fma => try call(f, v, conv, try libs.symbol(try Lib.fmaf.of(i.ty)), i.ty, &.{ i.a, i.b, i.c }),
        .fmin, .fmax => {
            // The second operand when either is not a number, as the IR says.
            const b = try second(f, v);
            const c = try compare(f, v, conv, libs, i.ty, if (i.op == .fmin) .__ltsf2 else .__gtsf2, i.a, b);
            const t = try f.before(v, .{ .op = .icmp, .ty = .i32, .cc = if (i.op == .fmin) .slt else .sgt, .a = c });
            const j = &f.insts[v];
            j.op = .select;
            j.a = t;
            j.b = i.a;
            j.c = b;
            j.imm = 0;
            j.flags = .{};
        },
        .fcmp => {
            const l: Lib, const cc: ir.Cc = switch (i.cc) {
                .eq => .{ .__eqsf2, .eq },
                .ne => .{ .__nesf2, .ne },
                .ult => .{ .__ltsf2, .slt },
                .ule => .{ .__lesf2, .sle },
                .ugt => .{ .__gtsf2, .sgt },
                .uge => .{ .__gesf2, .sge },
                else => return error.Unsupported,
            };
            const b = try second(f, v);
            const c = try compare(f, v, conv, libs, i.ty, l, i.a, b);
            const j = &f.insts[v];
            j.op = .icmp;
            j.ty = .i32;
            j.cc = cc;
            j.a = c;
            j.b = none;
            j.imm = 0;
        },
        .fneg, .fabs => {
            const top: i64 = if (i.ty == .f32) std.math.minInt(i32) else if (i.ty == .f64) std.math.minInt(i64) else return error.Unsupported;
            const j = &f.insts[v];
            j.op = if (i.op == .fneg) .xor else .@"and";
            j.imm = if (i.op == .fneg) top else ~top;
            j.b = none;
        },
        .sitofp => {
            const l: Lib = switch (i.from) {
                .i32 => .__floatsisf,
                .i64 => .__floatdisf,
                else => return error.Unsupported,
            };
            try call(f, v, conv, try libs.symbol(try l.of(i.ty)), i.ty, &.{i.a});
        },
        .fptosi => {
            const l: Lib = switch (i.ty) {
                .i32 => .__fixsfsi,
                .i64 => .__fixsfdi,
                else => return error.Unsupported,
            };
            try call(f, v, conv, try libs.symbol(try l.of(i.from)), i.ty, &.{i.a});
        },
        .fpext => try call(f, v, conv, try libs.symbol(.__extendsfdf2), i.ty, &.{i.a}),
        .fptrunc => try call(f, v, conv, try libs.symbol(.__truncdfsf2), i.ty, &.{i.a}),
        .splat, .extract, .hadd => return error.Unsupported,
        else => {},
    }
}
