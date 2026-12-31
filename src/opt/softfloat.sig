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
    /// Where registers are bytes, a number of 64 bits is elsewhere: the operand of a conversion, and
    /// the result of one.
    wide: ?struct { arg: u32, ret: u32 } = null,
    /// What a comparison gives back; its place is `ret` if this has none.
    order: struct { ty: Ty = .i32, ret: u32 = none } = .{},
    /// All arguments are on the stack, in words of 32 bits (x86).
    stack: bool = false,
    /// Where registers have 32 bits: those for arguments, of which a number of 64 bits takes two.
    pairs: ?[6]u32 = null,
    /// With `pairs`: bytes at the lower end of the stack that the caller leaves free for the first
    /// arguments, although those are in registers (MIPS). The later ones of `pairs` are behind them.
    room: u32 = 0,
    /// Such a number begins at an even one.
    even: bool = false,
    /// The caller makes numbers of 32 bits with a sign those of a whole register of 64.
    extend: bool = false,
    /// The processor computes with f32 itself, so only f64 is to go: where a function takes an f32
    /// and gives one back.
    single: ?struct {
        arg: u32,
        ret: u32,
        /// It makes them from integers of 64 bits, and those from them.
        long: bool = true,
    } = null,
    /// The float registers that a function may change then.
    sse_clobber: u32 = 0,

    /// Where the arguments go; gives back their bytes on the stack.
    fn places(c: *const Conv, f: *Func, v: V) u32 {
        const ar = f.args(v);
        var at: u32 = 0;
        for (0..ar.len / 2) |k| {
            const long = f.typeOf(ar[2 * k]).size() == 8;
            const words: u32 = if (long) 2 else 1;
            if (c.stack) {
                ar[2 * k + 1] = ir.Loc.stack(4 * at);
                at += words;
            } else if (c.pairs) |regs| {
                if (c.even and long) at = std.mem.alignForward(u32, at, 2);
                // Three numbers of 64 bits are the most.
                ar[2 * k + 1] = regs[at];
                at += words;
            } else ar[2 * k + 1] = if (c.wide != null and long) c.wide.?.arg else c.args[k];
        }
        return if (c.stack) 4 * at else if (c.room != 0) std.mem.alignForward(u32, @max(c.room, 4 * at), 8) else 0;
    }
};

/// Whether a value of `f` is a float or a vector: something for a register that only those have.
pub fn hasFloats(f: *const Func) bool {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .nop) continue;
            if (i.ty.isSse() or i.from.isSse()) return true;
            const pairs = switch (i.op) {
                .param => if (isVector(i.aux)) return true else continue,
                .call => c: {
                    const c = f.call(v);
                    for (0..ir.Call.max_results) |r| if (isVector(c.place(r))) return true;
                    break :c f.args(v);
                },
                .ret => f.rets(v),
                else => continue,
            };
            var k: usize = 1;
            while (k < pairs.len) : (k += 2) if (isVector(pairs[k])) return true;
        }
    }
    return false;
}
fn isVector(loc: u32) bool {
    return loc != none and @as(ir.Loc, @bitCast(loc)).kind == .sse;
}

/// `popcnt` with additions, for a processor that only counts bits in vector registers.
pub fn countBits(f: *Func) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = f.insts[v];
            if (i.op != .popcnt) continue;
            if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
            const T = struct {
                fn op(g: *Func, at: V, o: ir.Op, x: V, y: V, imm: i64) Error!V {
                    const ty = g.insts[at].ty;
                    return g.before(at, .{ .op = o, .ty = ty, .a = x, .b = y, .imm = ir.signExtend(imm, ty.bits()) });
                }
            };
            // Sums of 2, 4 and 8 bits next to each other, then all bytes at once.
            const twos = try T.op(f, v, .@"and", try T.op(f, v, .shr, i.a, none, 1), none, 0x5555_5555_5555_5555);
            const pairs = try T.op(f, v, .sub, i.a, twos, 0);
            const high = try T.op(f, v, .@"and", try T.op(f, v, .shr, pairs, none, 2), none, 0x3333_3333_3333_3333);
            const fours = try T.op(f, v, .add, try T.op(f, v, .@"and", pairs, none, 0x3333_3333_3333_3333), high, 0);
            const eights = try T.op(f, v, .add, fours, try T.op(f, v, .shr, fours, none, 4), 0);
            const all = try T.op(f, v, .mul, try T.op(f, v, .@"and", eights, none, 0x0f0f_0f0f_0f0f_0f0f), none, 0x0101_0101_0101_0101);
            const j = &f.insts[v];
            j.op = .shr;
            j.a = all;
            j.imm = i.ty.bits() - 8;
        }
    }
}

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
            if (conv.single != null and i.ty != .f64 and i.from != .f64) continue;
            if (i.op == .iconst and i.ty == .f32) i.imm = ir.signExtend(i.imm, 32);
            if (conv.single == null or i.ty == .f64) i.ty = bitsOf(i.ty);
            if (conv.single == null or i.from == .f64) i.from = bitsOf(i.from);
            if (i.op == .bitcast and i.ty == i.from) i.op = .copy;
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
    const ret = if (ty == .i64 and conv.wide != null) conv.wide.?.ret else conv.ret;
    f.call(v).* = .{ .gp_clobber = conv.gp_clobber, .sse_clobber = conv.sse_clobber, .ret = .{ ret, none }, .stack_size = 0, .noreturn_ = 0, .nargs = n };
    for (args, 0..) |x, k| f.args(v)[2 * k] = x;
    f.call(v).stack_size = conv.places(f, v);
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
    try call(f, c, conv, try libs.symbol(try l.of(ty)), conv.order.ty, &.{ a, b });
    if (conv.order.ret != none) f.call(c).ret[0] = conv.order.ret;
    return c;
}

fn one(f: *Func, v: V, conv: Conv, libs: anytype) !void {
    const i = f.insts[v];
    if (conv.single) |own| {
        // What it does itself, and the two functions that have an f32 on one side.
        if (i.op == .fpext) {
            const x = if (isVector(own.arg)) i.a else try f.before(v, .{ .op = .bitcast, .ty = .i32, .from = .f32, .a = i.a });
            try call(f, v, conv, try libs.symbol(.__extendsfdf2), .f64, &.{x});
            f.args(v)[1] = own.arg;
            return;
        }
        if (i.op == .fptosi and i.ty == .i64 and i.from == .f32 and !own.long) {
            const x = if (isVector(own.arg)) i.a else try f.before(v, .{ .op = .bitcast, .ty = .i32, .from = .f32, .a = i.a });
            try call(f, v, conv, try libs.symbol(.__fixsfdi), .i64, &.{x});
            f.args(v)[1] = own.arg;
            return;
        }
        if (i.op == .fptrunc or (i.op == .sitofp and i.ty == .f32 and i.from == .i64 and !own.long)) {
            const direct = isVector(own.ret);
            const c = if (direct) v else try f.before(v, .{});
            try call(f, c, conv, try libs.symbol(if (i.op == .fptrunc) .__truncdfsf2 else .__floatdisf), if (direct) .f32 else .i32, &.{i.a});
            f.call(c).ret[0] = own.ret;
            if (direct) return;
            const j = &f.insts[v];
            j.op = .bitcast;
            j.from = .i32;
            j.a = c;
            return;
        }
        if (i.ty != .f64 and i.from != .f64) return;
    }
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
        // With signs changed, which only a processor's own instruction does at once.
        .fma => if (i.imm != 0) return error.Unsupported else try call(f, v, conv, try libs.symbol(try Lib.fmaf.of(i.ty)), i.ty, &.{ i.a, i.b, i.c }),
        .fmin, .fmax => {
            // The second operand when either is not a number, as the IR says.
            const b = try second(f, v);
            const c = try compare(f, v, conv, libs, i.ty, if (i.op == .fmin) .__ltsf2 else .__gtsf2, i.a, b);
            const t = try f.before(v, .{ .op = .icmp, .ty = conv.order.ty, .cc = if (i.op == .fmin) .slt else .sgt, .a = c });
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
            j.ty = conv.order.ty;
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
            const x = if (conv.extend and i.from == .i32) try f.before(v, .{ .op = .sext, .ty = .i64, .from = .i32, .a = i.a }) else i.a;
            try call(f, v, conv, try libs.symbol(try l.of(i.ty)), i.ty, &.{x});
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

test "registers of one byte" {
    // int f(long long x, float y) { return (float)x < y; }, as avr-gcc calls the library.
    const Loc = ir.Loc;
    const Libs = struct {
        pub fn symbol(_: @This(), l: Lib) Error!u32 {
            return @backingInt(l);
        }
    };
    var mem: [1 << 16]u8 align(16) = undefined;
    var s: ir.Scratch = .{ .mem = &mem };
    var f: Func = try .init(&s, .{ .insts = 100, .blocks = 4, .extra = 100, .slots = 4 });
    f.ptr = .i16;
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = Loc.gp(18) });
    const y = try f.append(b, .{ .op = .param, .ty = .f32, .aux = Loc.gp(14) });
    const z = try f.append(b, .{ .op = .sitofp, .ty = .f32, .from = .i64, .a = x });
    const less = try f.append(b, .{ .op = .fcmp, .ty = .f32, .cc = .ult, .a = z, .b = y });
    const at = try f.newExtra(3);
    f.extra[at..][0..3].* = .{ 1, less, Loc.gp(24) };
    _ = try f.append(b, .{ .op = .ret, .aux = at });
    try @import("cfg.sig").analyze(&f, &s);
    try run(&f, .{
        .args = .{ Loc.gp(22), Loc.gp(18), Loc.gp(14) },
        .ret = Loc.gp(22),
        .gp_clobber = 0xcffc_0001,
        .wide = .{ .arg = Loc.gp(18), .ret = Loc.gp(18) },
        .order = .{ .ty = .i8, .ret = Loc.gp(24) },
    }, Libs{});
    const testing = std.testing;
    try testing.expectEqual(ir.Op.call, f.insts[z].op);
    try testing.expectEqual(@as(u32, @backingInt(Lib.__floatdisf)), f.insts[z].aux);
    try testing.expectEqual(Loc.gp(18), f.args(z)[1]);
    try testing.expectEqual(Loc.gp(22), f.call(z).ret[0]);
    const c = f.insts[less].a;
    try testing.expectEqual(ir.Op.icmp, f.insts[less].op);
    try testing.expectEqual(Ty.i8, f.insts[less].ty);
    try testing.expectEqual(ir.Cc.slt, f.insts[less].cc);
    try testing.expectEqual(@as(u32, @backingInt(Lib.__ltsf2)), f.insts[c].aux);
    try testing.expectEqual(Loc.gp(24), f.call(c).ret[0]);
    try testing.expectEqual(Loc.gp(18), f.args(c)[3]);
}

test "integers that fill a register" {
    // double f(int x) { return x; }, as on z/Architecture.
    const Loc = ir.Loc;
    const Libs = struct {
        pub fn symbol(_: @This(), l: Lib) Error!u32 {
            return @backingInt(l);
        }
    };
    const testing = std.testing;
    var mem: [1 << 16]u8 align(16) = undefined;
    var s: ir.Scratch = .{ .mem = &mem };
    var f: Func = try .init(&s, .{ .insts = 100, .blocks = 4, .extra = 100, .slots = 4 });
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(2) });
    const y = try f.append(b, .{ .op = .sitofp, .ty = .f64, .from = .i32, .a = x });
    const at = try f.newExtra(3);
    f.extra[at..][0..3].* = .{ 1, y, Loc.gp(2) };
    _ = try f.append(b, .{ .op = .ret, .aux = at });
    try @import("cfg.sig").analyze(&f, &s);
    try run(&f, .{ .args = .{ Loc.gp(2), Loc.gp(3), Loc.gp(4) }, .ret = Loc.gp(2), .gp_clobber = 0x403f, .extend = true }, Libs{});
    try testing.expectEqual(@as(u32, @backingInt(Lib.__floatsidf)), f.insts[y].aux);
    const z = f.args(y)[0];
    try testing.expectEqual(ir.Op.sext, f.insts[z].op);
    try testing.expectEqual(Ty.i64, f.insts[z].ty);
    try testing.expectEqual(x, f.insts[z].a);
}

test "a processor with registers for f32 alone" {
    // double f(float x, double y) { return x * x + y; } and (float) of it, on RISC-V with F.
    const Loc = ir.Loc;
    const Libs = struct {
        pub fn symbol(_: @This(), l: Lib) Error!u32 {
            return @backingInt(l);
        }
    };
    const testing = std.testing;
    // With f32 in registers of their own (lp64f) and without (lp64).
    for ([_]u32{ Loc.sse(10), Loc.gp(10) }) |own| {
        var mem: [1 << 16]u8 align(16) = undefined;
        var s: ir.Scratch = .{ .mem = &mem };
        var f: Func = try .init(&s, .{ .insts = 100, .blocks = 4, .extra = 100, .slots = 4 });
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .f32, .aux = Loc.sse(10) });
        const y = try f.append(b, .{ .op = .param, .ty = .f64, .aux = Loc.gp(11) });
        const square = try f.append(b, .{ .op = .fmul, .ty = .f32, .a = x, .b = x });
        const long = try f.append(b, .{ .op = .fpext, .ty = .f64, .from = .f32, .a = square });
        const sum = try f.append(b, .{ .op = .fadd, .ty = .f64, .a = long, .b = y });
        const short = try f.append(b, .{ .op = .fptrunc, .ty = .f32, .from = .f64, .a = sum });
        const whole = try f.append(b, .{ .op = .fptosi, .ty = .i64, .from = .f32, .a = short });
        const back = try f.append(b, .{ .op = .sitofp, .ty = .f32, .from = .i64, .a = whole });
        const at = try f.newExtra(3);
        f.extra[at..][0..3].* = .{ 1, back, Loc.sse(10) };
        _ = try f.append(b, .{ .op = .ret, .aux = at });
        try @import("cfg.sig").analyze(&f, &s);
        try run(&f, .{
            .args = .{ Loc.gp(10), Loc.gp(11), Loc.gp(12) },
            .ret = Loc.gp(10),
            .gp_clobber = 0xf003_fce2,
            .sse_clobber = 0xffff_ffff,
            .single = .{ .arg = own, .ret = own, .long = false },
        }, Libs{});
        try testing.expectEqual(ir.Op.fmul, f.insts[square].op);
        try testing.expectEqual(Ty.f32, f.insts[square].ty);
        try testing.expectEqual(Ty.i64, f.insts[y].ty);
        try testing.expectEqual(@as(u32, @backingInt(Lib.__extendsfdf2)), f.insts[long].aux);
        try testing.expectEqual(Ty.i64, f.insts[long].ty);
        try testing.expectEqual(own, f.args(long)[1]);
        try testing.expectEqual(@as(u32, @backingInt(Lib.__adddf3)), f.insts[sum].aux);
        const c = if (isVector(own)) short else f.insts[short].a;
        try testing.expectEqual(ir.Op.call, f.insts[c].op);
        try testing.expectEqual(own, f.call(c).ret[0]);
        try testing.expectEqual(Loc.gp(10), f.args(c)[1]);
        try testing.expectEqual(Ty.f32, f.insts[short].ty);
        try testing.expectEqual(@as(u32, 0xffff_ffff), f.call(c).sse_clobber);
        try testing.expectEqual(@as(u32, @backingInt(Lib.__fixsfdi)), f.insts[whole].aux);
        try testing.expectEqual(own, f.args(whole)[1]);
        const d = if (isVector(own)) back else f.insts[back].a;
        try testing.expectEqual(@as(u32, @backingInt(Lib.__floatdisf)), f.insts[d].aux);
        try testing.expectEqual(Loc.gp(10), f.args(d)[1]);
    }
}
