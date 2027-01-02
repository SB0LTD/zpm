//! The optimizer for a 32-bit processor, tested as testing.sig does it: random functions with
//! addresses of 32 bits, run as written, after every pass, and after their 64-bit integers
//! have become halves (split64.sig).

const std = @import("std");
const opt = @import("opt.sig");
const testing = @import("testing.sig");
const ir = opt.ir;
const Ty = ir.Ty;
const Loc = ir.Loc;
const V = ir.V;
const none = ir.none;
const Mem = testing.Mem;
const Inputs = testing.Inputs;
const Outcome = testing.Outcome;

/// The library's functions, by symbol number.
pub const Sym = enum(u32) {
    udiv = 100,
    sdiv,
    urem,
    srem,
    from_f32,
    from_f64,
    load,
    store,
    swap,
    fetchadd,
    cas,
    // of 32 bits, for a processor that does not divide
    udiv32 = 150,
    sdiv32,
    udivmod32,
    sdivmod32,
    // `arm32.Sync`: exchange, addition, comparison, each of 1, 2 and 4 bytes
    sync = 160,
    // from here on softfloat32.sig's `Fn`
    soft = 200,
    _,
};
const Soft = opt.softfloat32.Fn;
fn number(s: Sym) u32 {
    return @backingInt(s);
}
fn wide(args: []const u32, k: usize) u64 {
    return args[k] | (@as(u64, args[k + 1]) << 32);
}
fn eight(x: u64) testing.Val {
    return .{ x, 0, 0, 0 };
}

/// What the interpreter does for a library call; null: it is none.
pub fn library(m: *Mem, sym: u32, args: []const u32) testing.Failure!?u64 {
    if (sym < number(.udiv)) return null;
    const at: i64 = args[0];
    switch (@as(Sym, @fromBackingInt(sym))) {
        .udiv, .sdiv, .urem, .srem => |op| return try testing.laneOp(switch (op) {
            .udiv => .udiv,
            .sdiv => .sdiv,
            .urem => .urem,
            else => .srem,
        }, .i64, wide(args, 0), wide(args, 2), 0),
        .from_f32 => return testing.toInt(.i64, testing.toF(.f32, args[0]), true),
        .from_f64 => return testing.toInt(.i64, testing.toF(.f64, wide(args, 0)), true),
        .load => return (try m.load(at, .i64))[0],
        .store => {
            try m.store(at, .i64, eight(wide(args, 1)));
            return 0;
        },
        .swap, .fetchadd => |op| {
            const old = (try m.load(at, .i64))[0];
            const x = wide(args, 1);
            try m.store(at, .i64, eight(if (op == .swap) x else x +% old));
            return old;
        },
        .cas => {
            const old = (try m.load(at, .i64))[0];
            const same = old == (try m.load(args[1], .i64))[0];
            if (same) try m.store(at, .i64, eight(wide(args, 2))) else try m.store(args[1], .i64, eight(old));
            return @intFromBool(same);
        },
        // The remainder comes in the second register.
        .udiv32, .sdiv32, .udivmod32, .sdivmod32 => |op| {
            const signed = op == .sdiv32 or op == .sdivmod32;
            const q = try testing.laneOp(if (signed) .sdiv else .udiv, .i32, args[0], args[1], 0);
            const r = try testing.laneOp(if (signed) .srem else .urem, .i32, args[0], args[1], 0);
            return (q & 0xffff_ffff) | (r << 32);
        },
        else => {
            if (sym >= number(.sync) and sym < number(.sync) + 9) {
                const k = sym - number(.sync);
                const ty = ([3]Ty{ .i8, .i16, .i32 })[k % 3];
                const old = (try m.load(at, ty))[0];
                const x: u64 = switch (k / 3) {
                    0 => args[1],
                    1 => old +% args[1],
                    else => if (old == args[1]) args[2] else old,
                };
                try m.store(at, ty, eight(x));
                return old;
            }
            const k = sym - number(.soft);
            if (sym < number(.soft) or k >= Soft.count) return error.Unsupported;
            return try softly(@fromBackingInt(@intCast(k)), args);
        },
    }
}
fn softly(what: Soft, args: []const u32) testing.Failure!u64 {
    const S = struct {
        fn alu(op: ir.Op, ty: Ty, a: []const u32) testing.Failure!u64 {
            const two = op != .fneg and op != .fabs and op != .fsqrt;
            const x = if (ty == .f32) a[0] else wide(a, 0);
            const y = if (!two) 0 else if (ty == .f32) a[1] else wide(a, 2);
            return (try testing.alu(op, ty, eight(x), eight(y), testing.zero))[0];
        }
        fn compare(cc: ir.Cc, ty: Ty, a: []const u32) u64 {
            const x = if (ty == .f32) a[0] else wide(a, 0);
            const y = if (ty == .f32) a[1] else wide(a, 2);
            return @intFromBool(testing.fcompare(cc, testing.toF(ty, x), testing.toF(ty, y)));
        }
        fn from(ty: Ty, x: i64) u64 {
            return if (ty == .f32) @as(u32, @bitCast(@as(f32, @floatFromInt(x)))) else @bitCast(@as(f64, @floatFromInt(x)));
        }
    };
    const a32: i64 = ir.signExtend(args[0], 32);
    return switch (what) {
        .fadd => S.alu(.fadd, .f32, args),
        .fsub => S.alu(.fsub, .f32, args),
        .fmul => S.alu(.fmul, .f32, args),
        .fdiv => S.alu(.fdiv, .f32, args),
        .fsqrt => S.alu(.fsqrt, .f32, args),
        .fneg => S.alu(.fneg, .f32, args),
        .fabs => S.alu(.fabs, .f32, args),
        .fmin => S.alu(.fmin, .f32, args),
        .fmax => S.alu(.fmax, .f32, args),
        .dadd => S.alu(.fadd, .f64, args),
        .dsub => S.alu(.fsub, .f64, args),
        .dmul => S.alu(.fmul, .f64, args),
        .ddiv => S.alu(.fdiv, .f64, args),
        .dsqrt => S.alu(.fsqrt, .f64, args),
        .dneg => S.alu(.fneg, .f64, args),
        .dabs => S.alu(.fabs, .f64, args),
        .dmin => S.alu(.fmin, .f64, args),
        .dmax => S.alu(.fmax, .f64, args),
        .fcmpeq => S.compare(.eq, .f32, args),
        .fcmplt => S.compare(.ult, .f32, args),
        .fcmple => S.compare(.ule, .f32, args),
        .fcmpgt => S.compare(.ugt, .f32, args),
        .fcmpge => S.compare(.uge, .f32, args),
        .dcmpeq => S.compare(.eq, .f64, args),
        .dcmplt => S.compare(.ult, .f64, args),
        .dcmple => S.compare(.ule, .f64, args),
        .dcmpgt => S.compare(.ugt, .f64, args),
        .dcmpge => S.compare(.uge, .f64, args),
        .f2iz => testing.toInt(.i32, testing.toF(.f32, args[0]), true),
        .f2lz => testing.toInt(.i64, testing.toF(.f32, args[0]), true),
        .d2iz => testing.toInt(.i32, testing.toF(.f64, wide(args, 0)), true),
        .d2lz => testing.toInt(.i64, testing.toF(.f64, wide(args, 0)), true),
        .f2d => testing.fromF(.f64, testing.toF(.f32, args[0])),
        .d2f => testing.fromF(.f32, testing.toF(.f64, wide(args, 0))),
        .i2f => S.from(.f32, a32),
        .i2d => S.from(.f64, a32),
        .l2f => S.from(.f32, @bitCast(wide(args, 0))),
        .l2d => S.from(.f64, @bitCast(wide(args, 0))),
    };
}

const back = [2]u32{ Loc.gp(0), Loc.gp(1) };
const four = [6]u32{ Loc.gp(0), Loc.gp(1), Loc.gp(2), Loc.gp(3), none, none };
const value = [6]u32{ Loc.gp(0), Loc.gp(2), Loc.gp(3), Loc.stack(0), none, none };
/// The base standard of ARM: four registers, then the stack, eight bytes at even places.
pub const halves: ir.Halves = .{
    .pack = true,
    .gp_clobber = 0x500f,
    .sse_clobber = 0x00ff,
    .udiv = .{ .sym = number(.udiv), .args = four, .ret = back },
    .sdiv = .{ .sym = number(.sdiv), .args = four, .ret = back },
    .urem = .{ .sym = number(.urem), .args = four, .ret = .{ Loc.gp(2), Loc.gp(3) } },
    .srem = .{ .sym = number(.srem), .args = four, .ret = .{ Loc.gp(2), Loc.gp(3) } },
    .from_f32 = .{ .sym = number(.from_f32), .args = four, .ret = back },
    .from_f64 = .{ .sym = number(.from_f64), .args = four, .ret = back },
    .load = .{ .sym = number(.load), .args = four, .ret = back },
    .store = .{ .sym = number(.store), .args = value, .stack = 8 },
    .swap = .{ .sym = number(.swap), .args = value, .ret = back, .stack = 8 },
    .fetchadd = .{ .sym = number(.fetchadd), .args = value, .ret = back, .stack = 8 },
    .cas = .{ .sym = number(.cas), .args = .{ Loc.gp(0), Loc.gp(1), Loc.gp(2), Loc.gp(3), Loc.stack(0), Loc.stack(4) }, .stack = 8 },
};
const no_pack: ir.Halves = blk: {
    var h = halves;
    h.pack = false;
    break :blk h;
};

/// With NEON, whose registers every call destroys.
const with_neon: ir.Halves = blk: {
    var h = halves;
    h.sse_clobber = 0x00ff00ff;
    break :blk h;
};

/// With the most significant byte first: the upper half is in the first register. What is one number
/// of its own, as a float is, names the first register anyway.
const from_the_top: ir.Halves = blk: {
    const turned = [2]u32{ Loc.gp(1), Loc.gp(0) };
    const pairs = [6]u32{ Loc.gp(1), Loc.gp(0), Loc.gp(3), Loc.gp(2), none, none };
    const words = [6]u32{ Loc.gp(0), Loc.gp(3), Loc.gp(2), Loc.stack(0), none, none };
    var h = halves;
    h.udiv.args = pairs;
    h.udiv.ret = turned;
    h.sdiv.args = pairs;
    h.sdiv.ret = turned;
    h.urem.args = pairs;
    h.urem.ret = .{ Loc.gp(3), Loc.gp(2) };
    h.srem.args = pairs;
    h.srem.ret = .{ Loc.gp(3), Loc.gp(2) };
    h.from_f32.ret = turned;
    h.from_f64.ret = turned;
    h.load.ret = turned;
    h.store.args = words;
    h.swap.args = words;
    h.swap.ret = turned;
    h.fetchadd.args = words;
    h.fetchadd.ret = turned;
    h.cas.args = .{ Loc.gp(0), Loc.gp(1), Loc.gp(3), Loc.gp(2), Loc.stack(0), Loc.stack(4) };
    break :blk h;
};
/// Which arguments of a library function, by their first register, and whether its result are numbers
/// of 64 bits in two registers that `from_the_top` does not name.
fn doubles(sym: u32) struct { args: []const u8, ret: bool } {
    if (sym == number(.from_f64)) return .{ .args = &.{0}, .ret = false };
    if (sym < number(.soft) or sym >= number(.soft) + Soft.count) return .{ .args = &.{}, .ret = false };
    return switch (@as(Soft, @fromBackingInt(@intCast(sym - number(.soft))))) {
        .dadd, .dsub, .dmul, .ddiv, .dmin, .dmax => .{ .args = &.{ 0, 2 }, .ret = true },
        .dsqrt, .dneg, .dabs, .d2lz, .l2d => .{ .args = &.{0}, .ret = true },
        .dcmpeq, .dcmplt, .dcmple, .dcmpgt, .dcmpge => .{ .args = &.{ 0, 2 }, .ret = false },
        .d2iz, .d2f, .l2f => .{ .args = &.{0}, .ret = false },
        .f2lz, .f2d, .i2d => .{ .args = &.{}, .ret = true },
        else => .{ .args = &.{}, .ret = false },
    };
}

/// No value of 64 bits is left that is an integer.
fn noneWide(f: *const ir.Func) !void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.ty == .i64 or i.from == .i64) return error.StillWide;
        }
    }
}

const Case = struct {
    f: *ir.Func,
    s: *ir.Scratch,
    in: [3]Inputs = undefined,
    want: [3]Outcome = undefined,
    stats: *testing.Stats,
    w: ?*std.Io.Writer,

    pub fn after(t: @This(), name: []const u8) !void {
        t.stats.pass = name;
        if (t.w) |w| {
            try w.print("== after {s}\n", .{name});
            try opt.print.write(t.f, w);
            try w.flush();
        }
        for (t.in, t.want) |x, o| {
            const got = try testing.interpretWith(t.f, t.s, x, 8_000_000, true, library);
            if (!std.meta.eql(got, o)) return error.WrongAfterPass;
        }
    }
};

/// One seed: a function, what it does, and the machine-independent passes.
pub fn make(f: *ir.Func, s: *ir.Scratch, seed: u64, stats: *testing.Stats, w: ?*std.Io.Writer) !?Case {
    return makeFor(f, s, false, seed, stats, w);
}
/// The same for a big-endian processor.
pub fn makeFor(f: *ir.Func, s: *ir.Scratch, big: bool, seed: u64, stats: *testing.Stats, w: ?*std.Io.Writer) !?Case {
    return makeWith(f, s, big, seed, .{ .bytes = 0 }, stats, w);
}
fn makeWith(f: *ir.Func, s: *ir.Scratch, big: bool, seed: u64, o: opt.vector.Options, stats: *testing.Stats, w: ?*std.Io.Writer) !?Case {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    f.* = try .init(s, .{ .insts = 200000, .blocks = 2000, .extra = 200000, .slots = 8000 });
    f.ptr = .i32;
    f.big = big;
    f.halves = if (seed % 2 == 0) &halves else &no_pack;
    var g: testing.Gen = .{ .f = f, .r = r, .big = seed % 3 == 0, .arm = true, .ptr = .i32 };
    try g.run();
    try opt.cfg.analyze(f, s);
    var c: Case = .{ .f = f, .s = s, .stats = stats, .w = w };
    for (&c.in, &c.want, 0..) |*x, *want, k| {
        x.* = .{ @bitCast(testing.base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, @floatFromInt(r.int(i8))))), @bitCast(@as(f64, @floatFromInt(r.int(i16))) / 3), r.int(u64), r.int(u32) };
        if (k == 1) x[1] = 3;
        want.* = testing.interpret(f, s, x.*, 400_000, true) catch |e| switch (e) {
            error.TooLong, error.Trap => {
                stats.skipped += 1;
                return null;
            },
            else => return e,
        };
    }
    try opt.optimizeWith(f, s, o, c);
    return c;
}

/// One seed as far as the halves.
pub fn checkSplit(mem: []align(16) u8, seed: u64, stats: *testing.Stats, w: ?*std.Io.Writer) !void {
    try checkSplitFor(mem, false, seed, stats, w);
}
fn checkSplitFor(mem: []align(16) u8, big: bool, seed: u64, stats: *testing.Stats, w: ?*std.Io.Writer) !void {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = undefined;
    const c = try makeFor(&f, &s, big, seed, stats, w) orelse return;
    try opt.split64.run(&f, &s);
    try c.after("split64");
    try noneWide(&f);
    try opt.split64.simple(&f, &s);
    try c.after("split64, simple");
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

test "random functions do the same with 64-bit integers in halves" {
    var st: testing.Stats = .{};
    for (0..300) |seed| checkSplit(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 200);
}

test "and where the upper half comes first" {
    var st: testing.Stats = .{};
    for (0..200) |seed| checkSplitFor(&test_mem, true, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 130);
}

// Every operation on two integers of 64 bits, for values where halves go wrong.
test "each operation on halves" {
    const xs = [_]u64{ 0, 1, 2, 31, 32, 33, 63, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x1_0000_0000, 0x1_ffff_ffff, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_0000_0000, 0xffff_ffff_8000_0000, 0xffff_ffff_ffff_ffff, 0x20_0000_0000_0001, 0x1234_5678_9abc_def0 };
    const ops = [_]ir.Op{ .add, .sub, .mul, .@"and", .@"or", .xor, .shl, .shr, .sar, .mulhu, .mulhs, .udiv, .urem, .sdiv, .srem, .neg, .not, .clz, .ctz, .popcnt, .bswap, .icmp, .sitofp };
    for (ops) |op| for (0..if (op == .icmp) std.enums.values(ir.Cc).len else if (op == .sitofp) 2 else 1) |kind| for (0..xs.len + 1) |constant| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 2, .extra = 400, .slots = 20 });
        f.ptr = .i32;
        f.halves = &halves;
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = Loc.gp(2) });
        const y = if (constant == xs.len) try f.append(b, .{ .op = .param, .ty = .i64, .aux = Loc.stack(0) }) else none;
        const k: i64 = if (constant == xs.len) 0 else @bitCast(xs[constant]);
        const shift = op == .shl or op == .shr or op == .sar;
        // Only counts below 64 mean something.
        if (shift and y == none and (k < 0 or k > 63)) continue;
        const z = switch (op) {
            .neg, .not, .clz, .ctz, .popcnt, .bswap => try f.append(b, .{ .op = op, .ty = .i64, .a = x }),
            .icmp => try f.append(b, .{ .op = .zext, .ty = .i64, .from = .i8, .a = try f.append(b, .{ .op = .icmp, .ty = .i64, .cc = @fromBackingInt(@intCast(kind)), .a = x, .b = y, .imm = k }) }),
            .sitofp => blk: {
                const ty: Ty = if (kind == 0) .f32 else .f64;
                const t = try f.append(b, .{ .op = .sitofp, .ty = ty, .from = .i64, .a = x });
                if (ty == .f64) break :blk try f.append(b, .{ .op = .bitcast, .ty = .i64, .from = ty, .a = t });
                break :blk try f.append(b, .{ .op = .zext, .ty = .i64, .from = .i32, .a = try f.append(b, .{ .op = .bitcast, .ty = .i32, .from = ty, .a = t }) });
            },
            else => try f.append(b, .{ .op = op, .ty = .i64, .a = x, .b = y, .imm = k }),
        };
        const at = try f.newExtra(3);
        f.extra[at..][0..3].* = .{ 1, z, Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = at });
        try opt.cfg.analyze(&f, &s);
        var want: [xs.len * xs.len]?Outcome = undefined;
        for (xs, 0..) |p, i| for (xs, 0..) |q, j| {
            want[i * xs.len + j] = null;
            if (shift and q > 63) continue;
            const in: Inputs = .{ 0, 0, p, 0, 0, 0, q, 0 };
            want[i * xs.len + j] = testing.interpret(&f, &s, in, 100, true) catch |e| switch (e) {
                error.Trap => null,
                else => return e,
            };
        };
        try opt.split64.run(&f, &s);
        for (0..2) |round| {
            try noneWide(&f);
            for (xs, 0..) |p, i| for (xs, 0..) |q, j| {
                const o = want[i * xs.len + j] orelse continue;
                const in: Inputs = .{ 0, 0, p, 0, 0, 0, q, 0 };
                const got = try testing.interpretWith(&f, &s, in, 400, true, library);
                if (got.ret != o.ret) {
                    std.debug.print("{s} {d}: {x} {x} constant {x}: want {x} got {x}\n", .{ @tagName(op), kind, p, q, k, o.ret, got.ret });
                    return error.WrongHalves;
                }
            };
            if (round == 0) try opt.split64.simple(&f, &s);
        }
    };
}

// ARM.

const arm32 = opt.arm32;
const as = arm32.as;

/// Where the tests' floats travel.
const Abi = enum {
    /// Whole d registers.
    whole,
    /// A 32-bit float in the lower, or the upper, half of one.
    lower,
    upper,
    /// No float registers.
    soft,

    fn loc(abi: Abi, p: testing.Param) u32 {
        if (abi == .soft and p.soft != none) return p.soft;
        const l: Loc = @bitCast(p.loc);
        if (p.ty != .f32 or l.kind != .sse or abi == .whole) return p.loc;
        return Loc.sse(32 + 2 * @as(u32, l.n) + @intFromBool(abi == .upper));
    }
};

/// Collects ARM instructions, and their bytes.
pub const Program = struct {
    code: []as.M,
    n: usize = 0,
    labels: []u32,
    words: arm32.Words,
    /// The most significant byte comes first in memory.
    big: bool = false,

    pub fn label(p: *Program, b: ir.B) ir.Error!void {
        p.labels[b] = @intCast(p.n);
        try p.words.label(b);
    }
    pub fn inst(p: *Program, m: as.M) ir.Error!void {
        if (p.n == p.code.len) return error.NoSpace;
        p.code[p.n] = m;
        p.n += 1;
        try p.words.inst(m);
    }
    pub fn settled(p: *Program) ir.Error!bool {
        return p.words.settled();
    }
    pub fn restart(p: *Program) void {
        p.n = 0;
        @memset(p.labels, none);
        p.words.restart();
    }
    pub fn losesLr(p: *const Program) bool {
        return p.words.losesLr();
    }

    fn init(s: *ir.Scratch, isa: as.Isa, blocks: usize, insts: usize, jumps: usize) !Program {
        return .{
            .code = try s.take(as.M, insts),
            .labels = try s.fill(u32, blocks, none),
            .words = .{
                .b = try s.take(u8, 8 * insts),
                .isa = isa,
                .labels = try s.fill(u32, blocks, none),
                .starts = try s.take(u32, insts),
                .jumps = try s.take(arm32.Words.Jump, jumps),
                .refs = try s.take(arm32.Words.Ref, jumps),
                .sym_bytes = if (isa.thumb1) arm32.Words.Reach.absolute else 8,
                .long = try s.fill(u8, jumps, 0),
            },
        };
    }
};

/// Thumb-1: whether every load of a constant reads it, and every jump goes where it should, by the
/// bytes alone.
fn checkPlaces(p: *const Program) !void {
    const w = &p.words;
    const At = struct {
        b: []const u8,
        fn half(x: @This(), at: i64) !u32 {
            if (at < 0 or at + 2 > x.b.len) return error.WrongPlace;
            return std.mem.readInt(u16, x.b[@intCast(at)..][0..2], .little);
        }
        /// Where the unconditional jump at `at` goes.
        fn jump(x: @This(), at: i64) !i64 {
            const h = try x.half(at);
            if (h >> 11 == 0x1c) return at + 4 + 2 * ir.signExtend(h & 0x7ff, 11);
            const l = try x.half(at + 2);
            // b.w or bl
            if (h >> 11 != 0x1e or l >> 15 == 0 or (l >> 12) & 1 == 0) return error.WrongPlace;
            const sign = (h >> 10) & 1;
            const j1 = ((l >> 13) & 1) ^ sign ^ 1;
            const j2 = ((l >> 11) & 1) ^ sign ^ 1;
            const n = (sign << 23) | (j1 << 22) | (j2 << 21) | ((h & 0x3ff) << 11) | (l & 0x7ff);
            return at + 4 + 2 * ir.signExtend(n, 24);
        }
    };
    const x: At = .{ .b = w.b[0..w.n] };
    var nj: usize = 0;
    for (p.code[0..p.n], w.starts[0..p.n]) |m, at| switch (m.op) {
        .lit => {
            const h = try x.half(at);
            const from = ((at + 4) & ~@as(u32, 3)) + 4 * (h & 0xff);
            if (h >> 8 != 0x48 | @as(u32, m.d) or from % 4 != 0) return error.WrongPlace;
            const v = try x.half(from) | (try x.half(from + 2) << 16);
            if (v != @as(u32, @truncate(@as(u64, @bitCast(m.imm))))) return error.WrongPlace;
        },
        .b => {
            const want = try w.target(&w.jumps[nj]);
            nj += 1;
            if (m.cc == .al) {
                if (try x.jump(at) != want) return error.WrongPlace;
                continue;
            }
            const h = try x.half(at);
            if (h >> 12 != 0xd) return error.WrongPlace;
            const to = @as(i64, at) + 4 + 2 * ir.signExtend(h & 0xff, 8);
            if ((h >> 8) & 15 == @backingInt(m.cc)) {
                if (to != want) return error.WrongPlace;
                continue;
            }
            // Around a longer one.
            const size: i64 = if (try x.half(at + 2) >> 11 == 0x1c) 2 else 4;
            if ((h >> 8) & 15 != @backingInt(as.invert(m.cc)) or to != at + 2 + size or try x.jump(at + 2) != want) return error.WrongPlace;
        },
        else => {},
    };
    if (nj != w.nj) return error.WrongPlace;
}

const Cpu = struct {
    r: [16]u32 = undefined,
    d: [16]u64 = undefined,
    /// q8 to q15.
    q: [8]testing.Val = undefined,
    m: Mem = .{},
    /// negative, zero, carry, overflow; null: nobody has set them
    f: ?[4]bool = null,

    fn get(c: *const Cpu, g: u8) testing.Failure!u32 {
        return if (g < 15) c.r[g] else error.BadRegister;
    }
    fn set(c: *Cpu, g: u8, v: u32) testing.Failure!void {
        if (g >= 15) return error.BadRegister;
        c.r[g] = v;
    }
    fn fl(g: u8) testing.Failure!usize {
        return if (g >= 32 and g < 48) g - 32 else error.BadRegister;
    }
    fn float(c: *const Cpu, g: u8, ty: Ty) testing.Failure!u64 {
        const x = c.d[try fl(g)];
        return if (ty == .f64) x else x & 0xffff_ffff;
    }
    fn setFloat(c: *Cpu, g: u8, ty: Ty, v: u64) testing.Failure!void {
        const k = try fl(g);
        c.d[k] = if (ty == .f64) v else (c.d[k] & ~@as(u64, 0xffff_ffff)) | (v & 0xffff_ffff);
    }
    fn is(c: *const Cpu, cc: as.Cond) testing.Failure!bool {
        if (cc == .al) return true;
        const n, const z, const cy, const v = c.f orelse return error.BadFlags;
        return switch (cc) {
            .eq => z,
            .ne => !z,
            .cs => cy,
            .cc => !cy,
            .mi => n,
            .pl => !n,
            .vs => v,
            .vc => !v,
            .hi => cy and !z,
            .ls => !cy or z,
            .ge => n == v,
            .lt => n != v,
            .gt => !z and n == v,
            .le => z or n != v,
            .al => true,
        };
    }
    fn vectorOf(c: *Cpu, g: u8) testing.Failure!*testing.Val {
        return if (g >= as.quad and g < as.quad + 8) &c.q[g - as.quad] else error.BadRegister;
    }
    /// 8 bytes of a register of either file.
    fn eightOf(c: *Cpu, g: u8, upper: bool) testing.Failure!*u64 {
        if (g >= as.quad) return &(try c.vectorOf(g))[@intFromBool(upper)];
        return if (upper) error.BadRegister else &c.d[try fl(g)];
    }
    /// Does `i` if it is one of NEON's.
    fn neon(c: *Cpu, i: *const as.M, conf: arm32.Config) testing.Failure!bool {
        const ty = i.ty;
        switch (i.op) {
            .ldr, .str, .vadd, .vsub, .vmul, .vfma, .vneg, .vabs => if (!ty.isVec()) return false,
            .vand, .vorr, .veor, .vbsl, .vshl, .vshr, .vsar, .vsmin, .vsmax, .vumin, .vumax, .vceq, .vcgt, .vcge, .vzero, .vdup, .vdup_lane, .vget, .vword, .machine => {},
            else => return false,
        }
        if (!conf.neon) return error.Unsupported;
        const real = ty.isFloat();
        switch (i.op) {
            .ldr => (try c.vectorOf(i.d)).* = try c.m.load(try c.get(i.a), ty),
            .str => try c.m.store(try c.get(i.a), ty, (try c.vectorOf(i.d)).*),
            .vzero => (try c.vectorOf(i.d)).* = testing.zero,
            .machine => {
                const what = arm32.vector.describe(i.imm);
                var x: [3][2]u64 = @splat(.{ 0, 0 });
                if (arm32.vector.rowOf(i.imm).form == .zip) {
                    // In place: its operands are there already.
                    for (x[0..2], 0..) |*o, k| o[0] = (try c.vectorOf(i.d))[k];
                } else for (&x, [_]u8{ i.a, i.b, i.c }, what.args) |*o, g, k| {
                    if (k == .none) continue;
                    if (g >= as.quad) o.* = (try c.vectorOf(g))[0..2].* else o[0] = if (g >= as.vec) (try c.eightOf(g, false)).* else try c.get(g);
                }
                if (what.tied and i.a != i.d) return error.BadRegister;
                const y = try testing.machineOp(i.imm, i.shift, x);
                switch (what.result) {
                    .w => try c.set(i.d, @truncate(y[0])),
                    .q => (try c.vectorOf(i.d)).* = .{ y[0], y[1], 0, 0 },
                    // A lane alone is in all lanes of the 8 bytes; only the lowest one counts.
                    else => (try c.eightOf(i.d, false)).* = y[0],
                }
            },
            .vdup => {
                const x = try c.get(i.a);
                const d = try c.vectorOf(i.d);
                d.* = testing.zero;
                for (0..ty.lanes()) |k| testing.put(d, ty.elem(), @intCast(k), x);
            },
            .vdup_lane => {
                const from = (try c.eightOf(i.a, i.imm >= 2)).*;
                const by: u6 = if (i.imm & 1 != 0) 32 else 0;
                const x: u64 = (from >> by) & 0xffff_ffff;
                const twice = x | (x << 32);
                (try c.eightOf(i.d, false)).* = twice;
                if (i.d >= as.quad) (try c.eightOf(i.d, true)).* = twice;
            },
            .vword => {
                const x = (try c.eightOf(i.a, i.imm & 2 != 0)).*;
                (try c.eightOf(i.d, i.imm & 1 != 0)).* = x;
            },
            .vget => try c.set(i.d, @truncate(testing.lane((try c.vectorOf(i.a)).*, i.from.elem(), @intCast(i.imm)))),
            .vceq, .vcgt, .vcge => {
                const cc: ir.Cc = switch (i.op) {
                    .vceq => .eq,
                    .vcgt => if (real) .ugt else .sgt,
                    else => if (real) .uge else .sge,
                };
                const x = testing.maskOf(cc, ty, (try c.vectorOf(i.a)).*, (try c.vectorOf(i.b)).*);
                (try c.vectorOf(i.d)).* = x;
            },
            .vbsl => {
                const d = try c.vectorOf(i.d);
                d.* = testing.blend(d.*, (try c.vectorOf(i.a)).*, (try c.vectorOf(i.b)).*);
            },
            else => {
                const op: ir.Op = switch (i.op) {
                    .vadd => if (real) .fadd else .add,
                    .vsub => if (real) .fsub else .sub,
                    .vmul => if (real) .fmul else .mul,
                    .vfma => .fma,
                    .vneg => .fneg,
                    .vabs => .fabs,
                    .vand => .@"and",
                    .vorr => .@"or",
                    .veor => .xor,
                    .vshl => .shl,
                    .vshr => .shr,
                    .vsar => .sar,
                    .vsmin => .smin,
                    .vsmax => .smax,
                    .vumin => .umin,
                    else => .umax,
                };
                var y = testing.zero;
                if (i.b != as.no) y = (try c.vectorOf(i.b)).* else for (0..ty.lanes()) |k| testing.put(&y, ty.elem(), @intCast(k), @bitCast(i.imm));
                const d = try c.vectorOf(i.d);
                d.* = try testing.alu(op, ty, (try c.vectorOf(i.a)).*, y, if (i.op == .vfma) d.* else testing.zero);
            },
        }
        return true;
    }
    /// a + b + carry, and its flags.
    const Sum = struct { r: u32, f: ?[4]bool };
    fn sum(a: u32, b: u32, carry: bool) Sum {
        const s = @as(u64, a) + b + @intFromBool(carry);
        const r: u32 = @truncate(s);
        return .{ .r = r, .f = .{ r >> 31 != 0, r == 0, s >> 32 != 0, ((a ^ r) & (b ^ r)) >> 31 != 0 } };
    }
    fn shifted(x: u32, sh: as.Shift, n: u32) u32 {
        if (n == 0) return x;
        return switch (sh) {
            .lsl => if (n < 32) x << @intCast(n) else 0,
            .lsr => if (n < 32) x >> @intCast(n) else 0,
            .asr => @bitCast(@as(i32, @bitCast(x)) >> @intCast(@min(n, 31))),
            .ror => std.math.rotr(u32, x, n % 32),
        };
    }
    /// The number in register `g` and the next one.
    fn two(c: *const Cpu, g: usize) u64 {
        return if (c.m.big) (@as(u64, c.r[g]) << 32) | c.r[g + 1] else c.r[g] | (@as(u64, c.r[g + 1]) << 32);
    }
    fn setTwo(c: *Cpu, g: usize, x: u64) void {
        c.r[g] = @truncate(if (c.m.big) x >> 32 else x);
        c.r[g + 1] = @truncate(if (c.m.big) x else x >> 32);
    }
    /// Argument at `loc`, of a function called now.
    fn argument(c: *Cpu, loc: u32, ty: Ty) testing.Failure!u64 {
        const l: Loc = @bitCast(loc);
        return switch (l.kind) {
            .gp => if (ty.size() == 8) c.two(l.n) else c.r[l.n],
            .sse => if (l.n < 32) c.d[l.n] else (c.d[(l.n - 32) / 2] >> if ((l.n & 1) != 0) 32 else 0),
            .stack => (try c.m.load(@as(i64, c.r[13]) + l.n, ty))[0],
        };
    }
};

/// Whether this constant is one the instruction can hold is the encoder's business: every
/// instruction goes through it as well.
pub fn simulate(p: *const Program, s: *ir.Scratch, conf: arm32.Config, abi: Abi, in: Inputs, budget: u32) (testing.Failure || ir.Error)!Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    c.* = .{};
    c.m.big = p.big;
    for (&c.r, 0..) |*x, i| x.* = 0xbeef_0001 *% (@as(u32, @intCast(i)) + 3);
    for (&c.d, 0..) |*x, i| x.* = 0xdead_0000_beef_0001 *% (i + 3);
    for (&c.q, 0..) |*x, i| x.* = .{ 0xdead_beef_0000_0003 *% (i + 5), 0xbeef_0003_dead_0007 *% (i + 7), 0, 0 };
    for (c.m.b[0..testing.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[testing.globals..], 0x55);
    c.r[13] = @intCast(testing.base + testing.mem_size - 1024);
    for (testing.params32, in) |q, x| {
        const l: Loc = @bitCast(abi.loc(q));
        switch (l.kind) {
            .gp => {
                if (q.ty.size() == 8) c.setTwo(l.n, x) else c.r[l.n] = @truncate(x);
            },
            .sse => if (l.n < 32) {
                c.d[l.n] = x;
            } else {
                const half = (l.n - 32) / 2;
                const by: u6 = if ((l.n & 1) != 0) 32 else 0;
                c.d[half] = (c.d[half] & ~(@as(u64, 0xffff_ffff) << by)) | ((x & 0xffff_ffff) << by);
            },
            .stack => try c.m.store(@as(i64, c.r[13]) + l.n, q.ty, eight(x)),
        }
    }
    const entry = c.r;
    const entry_d = c.d;
    var trace: u64 = 1;
    var pc: usize = 0;
    var left = budget;
    // An exclusive read that nothing has disturbed.
    var mine: ?u32 = null;
    var tries: u32 = 0;
    while (true) {
        if (left == 0) return error.TooLong;
        left -= 1;
        const i = &p.code[pc];
        const here = pc;
        pc += 1;
        const ty = i.ty;
        const imm: u32 = @truncate(@as(u64, @bitCast(i.imm)));
        if (!try c.is(i.cc)) continue;
        if (try c.neon(i, conf)) continue;
        switch (i.op) {
            .@"and", .eor, .sub, .rsb, .add, .adc, .sbc, .tst, .teq, .cmp, .cmn, .orr, .mov, .bic, .mvn, .orn => {
                const a = if (i.op == .mov or i.op == .mvn) 0 else try c.get(i.a);
                const b = if (i.b == as.no) imm else Cpu.shifted(try c.get(i.b), i.sh, i.shift);
                const sets = i.s or i.op == .tst or i.op == .teq or i.op == .cmp or i.op == .cmn;
                const y: Cpu.Sum = switch (i.op) {
                    .sub, .cmp => Cpu.sum(a, ~b, true),
                    .rsb => Cpu.sum(b, ~a, true),
                    .add, .cmn => Cpu.sum(a, b, false),
                    .adc, .sbc => blk: {
                        const old = c.f orelse return error.BadFlags;
                        break :blk Cpu.sum(a, if (i.op == .adc) b else ~b, old[2]);
                    },
                    else => .{ .f = null, .r = switch (i.op) {
                        .@"and", .tst => a & b,
                        .eor, .teq => a ^ b,
                        .orr => a | b,
                        .orn => a | ~b,
                        .bic => a & ~b,
                        .mov => b,
                        else => ~b,
                    } },
                };
                const r = y.r;
                switch (i.op) {
                    .tst, .teq, .cmp, .cmn => {},
                    else => try c.set(i.d, r),
                }
                // The carry of a logical operation is nothing to count on, nor its overflow.
                if (sets) c.f = y.f orelse .{ r >> 31 != 0, r == 0, left % 2 == 0, left % 3 == 0 };
            },
            .addw => try c.set(i.d, try c.get(i.a) +% imm),
            .movw => try c.set(i.d, imm),
            .movt => try c.set(i.d, (try c.get(i.d) & 0xffff) | (imm << 16)),
            .shift, .mul => {
                const r = if (i.op == .mul) try c.get(i.a) *% try c.get(i.b) else Cpu.shifted(try c.get(i.a), i.sh, try c.get(i.b) & 0xff);
                try c.set(i.d, r);
                if (i.s) c.f = .{ r >> 31 != 0, r == 0, left % 2 == 0, left % 3 == 0 };
            },
            .lit => try c.set(i.d, imm),
            .mla => try c.set(i.d, try c.get(i.c) +% try c.get(i.a) *% try c.get(i.b)),
            .mls => try c.set(i.d, try c.get(i.c) -% try c.get(i.a) *% try c.get(i.b)),
            .umull, .smull => {
                if (i.d == i.c) return error.BadRegister;
                const a = try c.get(i.a);
                const b = try c.get(i.b);
                const r: u64 = if (i.op == .umull) @as(u64, a) * b else @bitCast(@as(i64, @as(i32, @bitCast(a))) * @as(i32, @bitCast(b)));
                try c.set(i.d, @truncate(r));
                try c.set(i.c, @truncate(r >> 32));
            },
            .udiv, .sdiv => {
                if (!conf.hdiv) return error.Unsupported;
                try c.set(i.d, @truncate(try testing.laneOp(if (i.op == .udiv) .udiv else .sdiv, .i32, try c.get(i.a), try c.get(i.b), 0)));
            },
            .clz => try c.set(i.d, @clz(try c.get(i.a))),
            .rbit => try c.set(i.d, @bitReverse(try c.get(i.a))),
            .rev => try c.set(i.d, @byteSwap(try c.get(i.a))),
            .uxtb => try c.set(i.d, try c.get(i.a) & 0xff),
            .uxth => try c.set(i.d, try c.get(i.a) & 0xffff),
            .sxtb => try c.set(i.d, @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(try c.get(i.a)))))))),
            .sxth => try c.set(i.d, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(try c.get(i.a)))))))),
            .ldr, .ldrs, .str => {
                const at = try c.get(i.a) +% if (i.b == as.no) imm else (try c.get(i.b) << @intCast(i.shift));
                if (ty.isSse() and at % 4 != 0) return error.BadAddress;
                if (i.op == .str) {
                    const x: u64 = if (ty.isSse()) try c.float(i.d, ty) else try c.get(i.d);
                    try c.m.store(at, ty, eight(x));
                } else {
                    const x = (try c.m.load(at, ty))[0];
                    if (ty.isSse()) try c.setFloat(i.d, ty, x) else try c.set(i.d, @truncate(if (i.op == .ldrs) @as(u64, @bitCast(ir.signExtend(@bitCast(x), ty.bits()))) else x));
                }
            },
            .push => {
                c.r[13] -= 4 * @as(u32, @popCount(imm));
                var at: i64 = c.r[13];
                for (0..15) |g| if ((imm >> @intCast(g)) & 1 != 0) {
                    try c.m.store(at, .i32, eight(c.r[g]));
                    at += 4;
                };
            },
            .pop => {
                var at: i64 = c.r[13];
                c.r[13] += 4 * @as(u32, @popCount(imm));
                for (0..16) |g| if ((imm >> @intCast(g)) & 1 != 0) {
                    c.r[g] = @truncate((try c.m.load(at, .i32))[0]);
                    at += 4;
                };
                if ((imm >> 15) & 1 != 0) {
                    if (c.r[15] != entry[14]) return error.BadReturn;
                    return leave(c, conf, &entry, &entry_d, trace);
                }
            },
            .vpush, .vpop => {
                const n = 8 * imm;
                if (i.op == .vpush) c.r[13] -= n;
                for (0..imm) |k| {
                    const at = @as(i64, c.r[13]) + @as(i64, @intCast(8 * k));
                    const g = try Cpu.fl(i.d) + k;
                    if (i.op == .vpush) try c.m.store(at, .f64, eight(c.d[g])) else c.d[g] = (try c.m.load(at, .f64))[0];
                }
                if (i.op == .vpop) c.r[13] += n;
            },
            .ldrex => {
                mine = try c.get(i.a);
                try c.set(i.d, @truncate((try c.m.load(mine.?, ty))[0]));
            },
            .strex => {
                if (i.b == i.d or i.b == i.a) return error.BadRegister;
                // Now and then somebody was in between.
                tries +%= 1;
                const ok = mine != null and mine.? == try c.get(i.a) and tries % 7 != 0;
                if (ok) try c.m.store(try c.get(i.a), ty, eight(try c.get(i.d)));
                try c.set(i.b, @intFromBool(!ok));
                mine = null;
            },
            .dmb => {},
            .mcr_dmb => if (try c.get(i.a) != 0) return error.BadRegister,
            .b => pc = if (i.aux != none) p.labels[i.aux] else @intCast(@as(i64, @intCast(here)) + i.imm),
            // To another function. In the outcome's trace: which, and an argument on the stack.
            .tail => {
                if (c.r[14] != entry[14]) return error.BadReturn;
                return leave(c, conf, &entry, &entry_d, i.aux | ((try c.m.load(@as(i64, entry[13]) + 8, .i32))[0] << 32));
            },
            .bx => {
                if (i.a == 12 and c.r[14] == entry[14]) return leave(c, conf, &entry, &entry_d, c.r[12] | ((try c.m.load(@as(i64, entry[13]) + 8, .i32))[0] << 32));
                if ((i.a != 14 and i.a != 3) or c.r[i.a] != entry[14]) return error.BadReturn;
                return leave(c, conf, &entry, &entry_d, trace);
            },
            .bl, .blx => {
                if (c.r[13] % 8 != 0) return error.BadStack;
                var r: u64 = undefined;
                if (i.op == .bl and i.aux >= number(.udiv)) {
                    var words: [6]u32 = undefined;
                    const locs = libraryArgs(i.aux, p.big);
                    for (&words, locs) |*w, l| w.* = if (l == none) 0 else @truncate(try c.argument(l, .i32));
                    if (p.big) for (doubles(i.aux).args) |k| std.mem.swap(u32, &words[k], &words[k + 1]);
                    if (hardSoft(i.aux, abi)) {
                        words[0] = @truncate(c.d[0]);
                        words[1] = @truncate(c.d[0] >> 32);
                    }
                    r = (try library(&c.m, i.aux, &words)).?;
                } else {
                    var sum: u64 = if (i.op == .bl) i.aux else none;
                    for (0..testing.callee_args) |k| {
                        const q = testing.argument32(k);
                        const x = testing.mask(eight(try c.argument(abi.loc(q), q.ty)), q.ty)[0];
                        sum = testing.mix(sum, x, q.ty.size() == 8);
                    }
                    r = testing.callee(&c.m, &trace, sum);
                }
                for (0..16) |g| if ((@as(u32, 0x500f) >> @intCast(g)) & 1 != 0) {
                    c.r[g] = 0xbad0_bad0 +% @as(u32, @intCast(g));
                };
                for (c.d[0..8], 0..) |*x, g| x.* = 0xbad1_bad1_bad1_bad1 +% g;
                for (&c.q, 0..) |*x, g| x.* = .{ 0xbad2_bad2_bad2_bad2 +% g, 0xbad3_bad3_bad3_bad3 +% g, 0, 0 };
                const hi = i.op == .bl and (i.aux == number(.urem) or i.aux == number(.srem));
                // Those of 32 bits, and two of 32 bits, have the first one in the first register.
                const single = i.op == .bl and i.aux >= number(.udiv32) and !doubles(i.aux).ret;
                if (single) {
                    c.r[0] = @truncate(r);
                    c.r[1] = @truncate(r >> 32);
                } else c.setTwo(if (hi) 2 else 0, r);
                if (i.op == .bl and hardSoft(i.aux, abi)) c.d[0] = r;
                c.f = null;
                mine = null;
            },
            .udf => return error.Trap,
            .sym => try c.set(i.d, @as(u32, @intCast(testing.base)) +% imm),
            .vadd, .vsub, .vmul, .vdiv, .vneg, .vabs, .vsqrt, .vfma => {
                if (conf.fpu == .none or (conf.fpu == .single and ty == .f64)) return error.Unsupported;
                const one = i.op == .vneg or i.op == .vabs or i.op == .vsqrt;
                const r = try testing.alu(switch (i.op) {
                    .vadd => .fadd,
                    .vsub => .fsub,
                    .vmul => .fmul,
                    .vdiv => .fdiv,
                    .vneg => .fneg,
                    .vabs => .fabs,
                    .vsqrt => .fsqrt,
                    else => .fma,
                }, ty, eight(try c.float(i.a, ty)), eight(if (one) 0 else try c.float(i.b, ty)), eight(if (i.op == .vfma) try c.float(i.d, ty) else 0));
                try c.setFloat(i.d, ty, r[0]);
            },
            .vmov => {
                if (conf.fpu == .none or (conf.fpu == .single and ty == .f64)) return error.Unsupported;
                try c.setFloat(i.d, ty, try c.float(i.a, ty));
            },
            .vmov_imm => {
                if (!conf.vfp3) return error.Unsupported;
                try c.setFloat(i.d, ty, floatOf(@intCast(i.imm), ty));
            },
            .vcmp, .vcmp_zero => {
                if (conf.fpu == .single and ty == .f64) return error.Unsupported;
                const a = testing.toF(ty, try c.float(i.a, ty));
                const b = if (i.op == .vcmp_zero) 0 else testing.toF(ty, try c.float(i.b, ty));
                // Kept until `vmrs`, which has to come next.
                if (p.code[pc].op != .vmrs) return error.BadFlags;
                c.f = if (a != a or b != b) .{ false, false, true, true } else .{ a < b, a == b, a >= b, false };
            },
            .vmrs => {},
            .vcvt_from_int => try c.setFloat(i.d, ty, if (ty == .f32) @as(u32, @bitCast(@as(f32, @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(try c.float(i.a, .f32))))))))) else @bitCast(@as(f64, @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(try c.float(i.a, .f32))))))))),
            .vcvt_to_int => try c.setFloat(i.d, .f32, testing.toInt(.i32, testing.toF(i.from, try c.float(i.a, i.from)), true)),
            .vcvt => try c.setFloat(i.d, ty, testing.fromF(ty, testing.toF(i.from, try c.float(i.a, i.from)))),
            .vmov_to => try c.setFloat(i.d, .f32, try c.get(i.a)),
            .vmov_from => try c.set(i.d, @truncate(try c.float(i.a, .f32))),
            .vmov2_to => try c.setFloat(i.d, .f64, try c.get(i.a) | (@as(u64, try c.get(i.b)) << 32)),
            .vmov2_from => {
                if (i.d == i.c) return error.BadRegister;
                const x = try c.float(i.a, .f64);
                try c.set(i.d, @truncate(x));
                try c.set(i.c, @truncate(x >> 32));
            },
            .vhalf => {
                const x = (try c.float(i.a, .f64) >> if (i.imm & 2 != 0) 32 else 0) & 0xffff_ffff;
                const by: u6 = if (i.imm & 1 != 0) 32 else 0;
                try c.setFloat(i.d, .f64, (try c.float(i.d, .f64) & ~(@as(u64, 0xffff_ffff) << by)) | (x << by));
            },
            .vrint, .mrc_tp, .tpoff => return error.Unsupported,
            // Done above.
            .vand, .vorr, .veor, .vbsl, .vshl, .vshr, .vsar, .vsmin, .vsmax, .vumin, .vumax, .vceq, .vcgt, .vcge, .vzero, .vdup, .vdup_lane, .vget, .vword, .machine => unreachable,
        }
    }
}
fn leave(c: *const Cpu, conf: arm32.Config, entry: *const [16]u32, entry_d: *const [16]u64, trace: u64) testing.Failure!Outcome {
    if (c.r[13] != entry[13]) return error.BadReturn;
    for (0..12) |g| if ((conf.saved_gp >> @intCast(g)) & 1 != 0 and c.r[g] != entry[g]) return error.BadReturn;
    for (8..16) |g| if (c.d[g] != entry_d[g]) return error.BadReturn;
    return .{ .ret = c.two(0), .trace = trace, .mem = c.m.b[0..testing.globals].* };
}
/// The number that the 8 bits of a `vmov` stand for.
fn floatOf(k: u8, ty: Ty) u64 {
    // sign, then 2^-3 to 2^4, then four bits of the fraction
    const e: i32 = @as(i32, (k >> 4) & 7) ^ 4;
    const x = std.math.ldexp(1 + @as(f64, @floatFromInt(k & 15)) / 16, e - 3);
    return testing.fromF(ty, if (k & 0x80 != 0) -x else x);
}
/// A C function with a 64-bit float in a register.
fn hardSoft(sym: u32, abi: Abi) bool {
    return abi != .soft and sym == number(.soft) + @backingInt(Soft.dsqrt);
}
fn libraryArgs(sym: u32, big: bool) [6]u32 {
    const h = if (big) &from_the_top else &halves;
    return switch (@as(Sym, @fromBackingInt(sym))) {
        .udiv, .sdiv, .urem, .srem => h.udiv.args,
        .store => h.store.args,
        .swap => h.swap.args,
        .fetchadd => h.fetchadd.args,
        .cas => h.cas.args,
        else => four,
    };
}

/// The floats go where this convention has them.
fn travel(f: *ir.Func, abi: Abi) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => for (testing.params32) |q| if (q.loc == f.insts[v].aux) {
                f.insts[v].aux = abi.loc(q);
                break;
            },
            .call => {
                f.call(v).sse_clobber |= 0x00ff_0000;
                if (f.insts[v].aux < number(.udiv)) for (0..f.args(v).len / 2) |k| {
                    f.args(v)[2 * k + 1] = abi.loc(testing.argument32(k));
                };
            },
            else => {},
        };
    }
}

/// `f`, that nothing but the passes has seen, as machine code with NEON: it does what `want` says.
pub fn checkNeon(f: *ir.Func, s: *ir.Scratch, thumb: bool, in: Inputs, want: Outcome) !void {
    f.halves = &with_neon;
    travel(f, .whole);
    const conf: arm32.Config = .{ .thumb = thumb, .v7 = true, .hdiv = true, .vfp3 = true, .fma = true, .round = true, .fpu = .double, .neon = true };
    var p: Program = try .init(s, .{ .thumb = thumb }, 64, 4000, 64);
    try arm32.generate(f, s, conf, &p);
    try p.words.finish();
    try std.testing.expectEqual(want, try simulate(&p, s, conf, .whole, in, 100_000));
}

/// The machine's half of one seed.
pub fn checkMachine(mem: []align(16) u8, seed: u64, stats: *testing.Stats, w: ?*std.Io.Writer) !void {
    return checkMachineFor(mem, false, seed, stats, w);
}
fn checkMachineFor(mem: []align(16) u8, big: bool, seed: u64, stats: *testing.Stats, w: ?*std.Io.Writer) !void {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = undefined;
    const neon = seed % 3 == 0 and !big;
    // Without `flush` floats take part too: the simulated processor keeps small numbers.
    const o: opt.vector.Options = if (neon) .{ .bytes = 16, .mul32 = true, .small = true, .masks = true, .double = false, .divide = false, .flush = seed % 2 == 0 } else .{ .bytes = 0 };
    const c = try makeWith(&f, &s, big, seed, o, stats, w) orelse return;
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x5eed);
    const r = prng.random();
    f.halves = if (big) &from_the_top else &with_neon;

    const thumb = r.boolean();
    const v7 = thumb or neon or r.boolean();
    const fpu: arm32.Fpu = if (neon) .double else switch (r.uintLessThan(u32, 4)) {
        0 => .none,
        1 => .single,
        else => .double,
    };
    const abi: Abi = if (fpu == .none) .soft else ([_]Abi{ .whole, .lower, .upper, .soft })[r.uintLessThan(usize, 4)];
    var lib: opt.softfloat32.Lib = .{ .gp_clobber = 0x500f, .sse_clobber = 0x00ff00ff, .single = fpu == .single, .hard = fpu != .none and abi != .soft };
    for (&lib.syms, 0..) |*x, k| x.* = number(.soft) + @as(u32, @intCast(k));
    if (r.boolean()) for ([_]Soft{ .fmin, .fmax, .dmin, .dmax }) |k| {
        lib.syms[@backingInt(k)] = none;
    };
    const conf: arm32.Config = .{
        .thumb = thumb,
        .v7 = v7,
        .hdiv = v7 and r.boolean(),
        .vfp3 = r.boolean(),
        .fma = true,
        .fpu = fpu,
        .neon = neon,
        .frame = r.uintLessThan(u32, 4) == 0,
        .udiv = number(.udiv32),
        .sdiv = number(.sdiv32),
        .udivmod = number(.udivmod32),
        .sdivmod = number(.sdivmod32),
        .soft = &lib,
    };
    travel(&f, abi);
    stats.pass = "arm32";
    var p: Program = .{
        .code = try s.take(as.M, 200000),
        .labels = try s.fill(u32, 4000, none),
        .words = .{
            .b = try s.take(u8, 800000),
            .isa = .{ .thumb = thumb },
            .labels = try s.fill(u32, 4000, none),
            .starts = try s.take(u32, 200000),
            .jumps = try s.take(arm32.Words.Jump, 16000),
            .refs = try s.take(arm32.Words.Ref, 16000),
            .sym_bytes = 8,
        },
        .big = big,
    };
    arm32.generate(&f, &s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and w == null) {} else e;
    };
    try p.words.finish();
    for (p.code[0..p.n]) |m| if (m.ty.isVec()) {
        stats.vectors += 1;
        break;
    };
    if (w) |out| {
        try out.print("== {s}, {s}, {s}\n", .{ if (thumb) "Thumb" else if (v7) "ARM" else "ARMv6", @tagName(fpu), @tagName(abi) });
        try opt.print.write(&f, out);
        for (p.code[0..p.n], 0..) |m, k| {
            for (p.labels, 0..) |l, b| if (l == k) try out.print("b{d}:\n", .{b});
            try out.print("  {d}: {s}.{s} {s}{s} d={d} a={d} b={d} c={d} {s} {d} imm={d} aux={d}\n", .{ k, @tagName(m.op), @tagName(m.ty), @tagName(m.cc), if (m.s) " s" else "", m.d, m.a, m.b, m.c, @tagName(m.sh), m.shift, m.imm, @as(i32, @bitCast(m.aux)) });
        }
        try out.flush();
    }
    for (c.in, c.want) |x, want| {
        const got = try simulate(&p, &s, conf, abi, x, 16_000_000);
        if (!std.meta.eql(got, want)) {
            if (w != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ want.ret, want.trace, got.ret, got.trace, std.mem.eql(u8, &want.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

test "random functions do the same on 32-bit ARM, in both instruction sets" {
    var st: testing.Stats = .{};
    for (0..400) |seed| checkMachine(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    // What is refused is rare: a function too large for its registers after many rounds.
    try std.testing.expect(st.ran > 250);
    try std.testing.expect(st.unsupported < 40);
    // Loops that NEON does.
    try std.testing.expect(st.vectors > 10);
}

test "and with the most significant byte first" {
    var st: testing.Stats = .{};
    for (0..300) |seed| checkMachineFor(&test_mem, true, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 180);
}

// Floats in general registers (the convention without float registers, on a processor that has them).
test "floats arrive and leave in general registers" {
    for ([_]arm32.Fpu{ .double, .single, .none }) |fpu| for ([_]bool{ false, true }) |thumb| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 2, .extra = 400, .slots = 20 });
        f.ptr = .i32;
        f.halves = &halves;
        const b = try f.newBlock();
        // As `params32` has them: an f32 in r1, an f64 in r2 and r3.
        const x = try f.append(b, .{ .op = .param, .ty = .f32, .aux = Loc.gp(1) });
        const y = try f.append(b, .{ .op = .param, .ty = .f64, .aux = Loc.gp(2) });
        const z = try f.append(b, .{ .op = .fpext, .ty = .f64, .from = .f32, .a = x });
        const sum = try f.append(b, .{ .op = .fadd, .ty = .f64, .a = y, .b = z });
        const at = try f.newExtra(3);
        f.extra[at..][0..3].* = .{ 1, sum, Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = at });
        try opt.cfg.analyze(&f, &s);
        var lib: opt.softfloat32.Lib = .{ .gp_clobber = 0x500f, .single = fpu == .single };
        for (&lib.syms, 0..) |*l, k| l.* = number(.soft) + @as(u32, @intCast(k));
        const conf: arm32.Config = .{ .thumb = thumb, .fpu = fpu, .soft = &lib };
        var p: Program = .{
            .code = try s.take(as.M, 200),
            .labels = try s.fill(u32, 8, none),
            .words = .{
                .b = try s.take(u8, 2000),
                .isa = .{ .thumb = thumb },
                .labels = try s.fill(u32, 8, none),
                .starts = try s.take(u32, 200),
                .jumps = try s.take(arm32.Words.Jump, 8),
                .refs = try s.take(arm32.Words.Ref, 8),
                .sym_bytes = 8,
            },
        };
        try arm32.generate(&f, &s, conf, &p);
        try p.words.finish();
        const in: Inputs = .{ 0, @as(u32, @bitCast(@as(f32, 1.5))), @bitCast(@as(f64, -4.25)), 0, 0, 0, 0, 0 };
        const got = try simulate(&p, &s, conf, .soft, in, 1000);
        try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -2.75))), got.ret);
    };
}

test "a tail call gives its frame back and jumps" {
    for ([_]bool{ false, true }) |thumb| for ([_]bool{ false, true }) |indirect| for ([_]u32{ 8, 40, 5000, 13000 }) |size| for ([_]u8{ 3, 4 }) |log2_align| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 2, .extra = 400, .slots = 20 });
        f.ptr = .i32;
        f.halves = &halves;
        const b = try f.newBlock();
        const p = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(0) });
        const q = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(1) });
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = Loc.gp(2) });
        const z = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.stack(8) });
        const slot = try f.newSlot(size, log2_align);
        const at = try f.append(b, .{ .op = .slot, .ty = .i32, .aux = slot });
        _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = at, .c = x, .flags = .{ .@"volatile" = true } });
        const pairs = [_]u32{ x, Loc.gp(0), q, Loc.stack(8), z, Loc.gp(2), p, Loc.gp(3), p, arm32.tail };
        const n: usize = if (indirect) 5 else 4;
        const e = try f.newExtra(@intCast(1 + 2 * n));
        f.extra[e] = @intCast(n);
        @memcpy(f.extra[e + 1 ..][0 .. 2 * n], pairs[0 .. 2 * n]);
        _ = try f.append(b, .{ .op = .ret, .aux = e, .imm = if (indirect) 2 else 1, .info = if (indirect) none else 5 });
        try opt.cfg.analyze(&f, &s);
        const conf: arm32.Config = .{ .thumb = thumb, .probe = size > 40 };
        var m: Program = .{
            .code = try s.take(as.M, 200),
            .labels = try s.fill(u32, 8, none),
            .words = .{
                .b = try s.take(u8, 2000),
                .isa = .{ .thumb = thumb },
                .labels = try s.fill(u32, 8, none),
                .starts = try s.take(u32, 200),
                .jumps = try s.take(arm32.Words.Jump, 8),
                .refs = try s.take(arm32.Words.Ref, 8),
                .sym_bytes = 8,
            },
        };
        try arm32.generate(&f, &s, conf, &m);
        try m.words.finish();
        const in: Inputs = .{ 0x4000_0004, 0x1234, 0x8765_4321_9abc_def1, 0, 0, 0, 0, 7 };
        const got = try simulate(&m, &s, conf, .soft, in, 1000);
        try std.testing.expectEqual(0x8765_4321_9abc_def1, got.ret);
        try std.testing.expectEqual(@as(u64, 0x1234_0000_0000) | (if (indirect) @as(u64, 0x4000_0004) else 5), got.trace);
    };
}

test "registers with variable arguments lie below those on the stack" {
    for ([_]bool{ false, true }) |thumb| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 200, .blocks = 2, .extra = 200, .slots = 20 });
        f.ptr = .i32;
        const b = try f.newBlock();
        const at = try f.append(b, .{ .op = .frame, .ty = .i32, .imm = 2 });
        const x = try f.append(b, .{ .op = .load, .ty = .i32, .a = at, .imm = 4 });
        const y = try f.append(b, .{ .op = .load, .ty = .i32, .a = at, .imm = 12 });
        const e = try f.newExtra(5);
        f.extra[e..][0..5].* = .{ 2, x, Loc.gp(0), y, Loc.gp(1) };
        _ = try f.append(b, .{ .op = .ret, .aux = e });
        try opt.cfg.analyze(&f, &s);
        const conf: arm32.Config = .{ .thumb = thumb, .varargs = true };
        var p: Program = .{
            .code = try s.take(as.M, 100),
            .labels = try s.fill(u32, 8, none),
            .words = .{
                .b = try s.take(u8, 1000),
                .isa = .{ .thumb = thumb },
                .labels = try s.fill(u32, 8, none),
                .starts = try s.take(u32, 100),
                .jumps = try s.take(arm32.Words.Jump, 8),
                .refs = try s.take(arm32.Words.Ref, 8),
                .sym_bytes = 8,
            },
        };
        try arm32.generate(&f, &s, conf, &p);
        try p.words.finish();
        // The second is in r1, the third in r2 and r3.
        const in: Inputs = .{ 7, 0x1234, 0x5678_0000_9abc, 0, 0, 0, 0, 0 };
        const got = try simulate(&p, &s, conf, .soft, in, 100);
        try std.testing.expectEqual(@as(u64, 0x5678_0000_1234), got.ret);
    }
}

// Thumb-1.

const sync: arm32.Sync = blk: {
    const n = @backingInt(Sym.sync);
    break :blk .{ .swap = .{ n, n + 1, n + 2 }, .fetchadd = .{ n + 3, n + 4, n + 5 }, .cas = .{ n + 6, n + 7, n + 8 } };
};
/// A Cortex-M0, or a Cortex-M23.
fn small(base8: bool, lib: *const opt.softfloat32.Lib) arm32.Config {
    return .{
        .thumb = true,
        .thumb1 = true,
        .base8 = base8,
        .v7 = false,
        .hdiv = base8,
        .fpu = .none,
        .udiv = number(.udiv32),
        .sdiv = number(.sdiv32),
        .udivmod = number(.udivmod32),
        .sdivmod = number(.sdivmod32),
        .sync = &sync,
        .soft = lib,
    };
}

pub fn checkThumb1(mem: []align(16) u8, seed: u64, stats: *testing.Stats, w: ?*std.Io.Writer) !void {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = undefined;
    const c = try make(&f, &s, seed, stats, w) orelse return;
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x7e57);
    const r = prng.random();
    f.halves = &no_pack;
    var lib: opt.softfloat32.Lib = .{ .gp_clobber = 0x500f };
    for (&lib.syms, 0..) |*x, k| x.* = number(.soft) + @as(u32, @intCast(k));
    var conf = small(r.boolean(), &lib);
    conf.frame = r.boolean();
    travel(&f, .soft);
    stats.pass = "arm32, Thumb-1";
    var p: Program = try .init(&s, .{ .thumb = true, .thumb1 = true, .base8 = conf.base8 }, 4000, 200000, 40000);
    p.words.sym_bytes = 2 * (1 + r.uintLessThan(u32, 3));
    arm32.generate(&f, &s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and w == null) {} else e;
    };
    try p.words.finish();
    if (w) |out| {
        try opt.print.write(&f, out);
        for (p.code[0..p.n], 0..) |m, k| {
            for (p.labels, 0..) |l, b| if (l == k) try out.print("b{d}:\n", .{b});
            try out.print("  {d}: {s}.{s} {s}{s} d={d} a={d} b={d} {s} {d} imm={d} aux={d}\n", .{ k, @tagName(m.op), @tagName(m.ty), @tagName(m.cc), if (m.s) " s" else "", m.d, m.a, m.b, @tagName(m.sh), m.shift, m.imm, @as(i32, @bitCast(m.aux)) });
        }
        try out.flush();
    }
    try checkPlaces(&p);
    for (c.in, c.want) |x, want| {
        const got = try simulate(&p, &s, conf, .soft, x, 32_000_000);
        if (!std.meta.eql(got, want)) {
            if (w != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ want.ret, want.trace, got.ret, got.trace, std.mem.eql(u8, &want.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    // Jumps that one short instruction does not do.
    for (p.words.long[0..p.words.nj]) |x| if (x != 0) {
        stats.vectors += 1;
        break;
    };
    stats.ran += 1;
}

test "random functions do the same in Thumb-1" {
    var st: testing.Stats = .{};
    for (0..400) |seed| checkThumb1(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 250);
    try std.testing.expect(st.unsupported < 40);
    try std.testing.expect(st.vectors > 20);
}

test "each operation on 32 bits in Thumb-1" {
    const xs = [_]u32{ 0, 1, 2, 7, 8, 31, 32, 255, 256, 0xffff, 0x1_0000, 0x12_3456, 0x7fff_ffff, 0x8000_0000, 0xffff_ff00, 0xffff_ffff };
    const ops = [_]ir.Op{ .add, .sub, .mul, .@"and", .@"or", .xor, .shl, .shr, .sar, .mulhu, .mulhs, .udiv, .urem, .sdiv, .srem, .neg, .not, .clz, .ctz, .popcnt, .bswap, .icmp, .select };
    const lib: opt.softfloat32.Lib = .{ .gp_clobber = 0x500f };
    for (ops) |op| for (0..if (op == .icmp or op == .select) std.enums.values(ir.Cc).len else 1) |kind| for (0..xs.len + 1) |constant| for ([_]bool{ false, true }) |base8| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 600, .blocks = 2, .extra = 600, .slots = 20 });
        f.ptr = .i32;
        f.halves = &no_pack;
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(1) });
        const y = if (constant == xs.len) try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.stack(8) }) else none;
        const k: i64 = if (constant == xs.len) 0 else @as(i32, @bitCast(xs[constant]));
        const shift = op == .shl or op == .shr or op == .sar;
        if (shift and y == none and (k < 0 or k > 31)) continue;
        const cc: ir.Cc = @fromBackingInt(@intCast(kind));
        const z = switch (op) {
            .neg, .not, .clz, .ctz, .popcnt, .bswap => try f.append(b, .{ .op = op, .ty = .i32, .a = x }),
            .icmp => try f.append(b, .{ .op = .zext, .ty = .i32, .from = .i8, .a = try f.append(b, .{ .op = .icmp, .ty = .i32, .cc = cc, .a = x, .b = y, .imm = k }) }),
            .select => blk: {
                const t = try f.append(b, .{ .op = .icmp, .ty = .i32, .cc = cc, .a = x, .b = y, .imm = k });
                // Constants of one instruction and of two, and a register.
                const p = try f.append(b, .{ .op = .iconst, .ty = .i32, .imm = if (constant % 2 == 0) 5 else -7 });
                const q = if (constant % 3 == 0) x else try f.append(b, .{ .op = .iconst, .ty = .i32, .imm = 256 - @as(i64, @intCast(constant)) });
                break :blk try f.append(b, .{ .op = .select, .ty = .i32, .a = t, .b = p, .c = q });
            },
            else => try f.append(b, .{ .op = op, .ty = .i32, .a = x, .b = y, .imm = k }),
        };
        const at = try f.newExtra(3);
        f.extra[at..][0..3].* = .{ 1, z, Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = at });
        try opt.cfg.analyze(&f, &s);
        var want: [xs.len * xs.len]?u32 = undefined;
        for (xs, 0..) |p, i| for (xs, 0..) |q, j| {
            want[i * xs.len + j] = null;
            if (shift and q > 31) continue;
            const o = testing.interpret(&f, &s, .{ 0, p, 0, 0, 0, 0, 0, q }, 100, true) catch |e| switch (e) {
                error.Trap => continue,
                else => return e,
            };
            want[i * xs.len + j] = @truncate(o.ret);
        };
        const conf = small(base8, &lib);
        var p: Program = try .init(&s, .{ .thumb = true, .thumb1 = true, .base8 = base8 }, 8, 400, 40);
        try arm32.generate(&f, &s, conf, &p);
        try p.words.finish();
        try checkPlaces(&p);
        for (xs, 0..) |a, i| for (xs, 0..) |q, j| {
            const o = want[i * xs.len + j] orelse continue;
            const got = try simulate(&p, &s, conf, .soft, .{ 0, a, 0, 0, 0, 0, 0, q }, 1000);
            if (@as(u32, @truncate(got.ret)) != o) {
                std.debug.print("{s} {d}: {x} {x} constant {x}: want {x} got {x}\n", .{ @tagName(op), kind, a, q, k, o, got.ret });
                return error.WrongMachineCode;
            }
        };
    };
}

test "Thumb-1: tail calls, large frames, alignment, variable arguments" {
    const lib: opt.softfloat32.Lib = .{ .gp_clobber = 0x500f };
    for ([_]bool{ false, true }) |indirect| for ([_]u32{ 16, 40, 600, 2000, 5000, 13000 }) |size| for ([_]u8{ 3, 4, 6 }) |log2_align| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 2, .extra = 400, .slots = 20 });
        f.ptr = .i32;
        f.halves = &no_pack;
        const b = try f.newBlock();
        const p = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(0) });
        const q = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(1) });
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = Loc.gp(2) });
        const z = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.stack(8) });
        const slot = try f.newSlot(size, log2_align);
        const at = try f.append(b, .{ .op = .slot, .ty = .i32, .aux = slot });
        // At its far end, and a byte.
        _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = at, .c = x, .imm = size - 8, .flags = .{ .@"volatile" = true } });
        _ = try f.append(b, .{ .op = .store, .ty = .i8, .a = at, .c = try f.append(b, .{ .op = .trunc, .ty = .i8, .from = .i32, .a = q }), .imm = size - 9, .flags = .{ .@"volatile" = true } });
        const back_ = try f.append(b, .{ .op = .load, .ty = .i64, .a = at, .imm = size - 8, .flags = .{ .@"volatile" = true } });
        const pairs = [_]u32{ back_, Loc.gp(0), q, Loc.stack(8), z, Loc.gp(2), p, Loc.gp(3), p, arm32.tail };
        const n: usize = if (indirect) 5 else 4;
        const e = try f.newExtra(@intCast(1 + 2 * n));
        f.extra[e] = @intCast(n);
        @memcpy(f.extra[e + 1 ..][0 .. 2 * n], pairs[0 .. 2 * n]);
        _ = try f.append(b, .{ .op = .ret, .aux = e, .imm = if (indirect) 2 else 1, .info = if (indirect) none else 5 });
        try opt.cfg.analyze(&f, &s);
        var conf = small(false, &lib);
        conf.probe = size > 40;
        var m: Program = try .init(&s, .{ .thumb = true, .thumb1 = true }, 8, 400, 16);
        try arm32.generate(&f, &s, conf, &m);
        try m.words.finish();
        try checkPlaces(&m);
        const got = try simulate(&m, &s, conf, .soft, .{ 0x4000_0004, 0x1234, 0x8765_4321_9abc_def1, 0, 0, 0, 0, 7 }, 1000);
        try std.testing.expectEqual(0x8765_4321_9abc_def1, got.ret);
        // The simulated processor has all symbols at the start of the memory.
        try std.testing.expectEqual(@as(u64, 0x1234_0000_0000) | (if (indirect) @as(u64, 0x4000_0004) else @as(u64, @intCast(testing.base))), got.trace);
    };

    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 200, .blocks = 2, .extra = 200, .slots = 20 });
    f.ptr = .i32;
    const b = try f.newBlock();
    const at = try f.append(b, .{ .op = .frame, .ty = .i32, .imm = 2 });
    const x = try f.append(b, .{ .op = .load, .ty = .i32, .a = at, .imm = 4 });
    const y = try f.append(b, .{ .op = .load, .ty = .i32, .a = at, .imm = 12 });
    const e = try f.newExtra(5);
    f.extra[e..][0..5].* = .{ 2, x, Loc.gp(0), y, Loc.gp(1) };
    _ = try f.append(b, .{ .op = .ret, .aux = e });
    try opt.cfg.analyze(&f, &s);
    var conf = small(false, &lib);
    conf.varargs = true;
    var p: Program = try .init(&s, .{ .thumb = true, .thumb1 = true }, 8, 100, 16);
    try arm32.generate(&f, &s, conf, &p);
    try p.words.finish();
    // The second is in r1, the third in r2 and r3.
    const got = try simulate(&p, &s, conf, .soft, .{ 7, 0x1234, 0x5678_0000_9abc, 0, 0, 0, 0, 0 }, 100);
    try std.testing.expectEqual(@as(u64, 0x5678_0000_1234), got.ret);
}

test "atomic operations of 8 and 16 bits on a processor without them" {
    const lib: opt.softfloat32.Lib = .{ .gp_clobber = 0x500f };
    for (0..3) |processor| for ([_]ir.Op{ .swap, .fetchadd, .cas }) |op| for ([_]Ty{ .i8, .i16, .i32 }) |ty| for ([_]u32{ 0x7a55_300b, 0x5555 }) |expected| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 200, .blocks = 2, .extra = 200, .slots = 20 });
        f.ptr = .i32;
        f.halves = &no_pack;
        const b = try f.newBlock();
        const at = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(0) });
        const x = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(1) });
        const z = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.stack(8) });
        // What is in the memory, in each size, or something else.
        const old = try f.append(b, if (op == .cas) .{ .op = op, .ty = ty, .a = at, .b = x, .c = z } else .{ .op = op, .ty = ty, .a = at, .c = x });
        const e = try f.newExtra(3);
        const r = if (ty == .i32) old else try f.append(b, .{ .op = .zext, .ty = .i32, .from = ty, .a = old });
        f.extra[e..][0..3].* = .{ 1, r, Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = e });
        try opt.cfg.analyze(&f, &s);
        const in: Inputs = .{ @bitCast(testing.base), 0x89ab_cdef, 0, 0, 0, 0, 0, expected };
        const want = try testing.interpret(&f, &s, in, 100, true);
        var conf = small(processor == 1, &lib);
        // Or an ARMv6 without the extension K.
        if (processor == 2) conf = .{ .v7 = false, .narrow_atomics = false, .fpu = .none, .sync = &sync, .soft = &lib };
        var p: Program = try .init(&s, .{ .thumb = conf.thumb, .thumb1 = conf.thumb1, .base8 = conf.base8 }, 8, 100, 16);
        try arm32.generate(&f, &s, conf, &p);
        try p.words.finish();
        const got = try simulate(&p, &s, conf, .soft, in, 1000);
        try std.testing.expectEqual(@as(u32, @truncate(want.ret)), @as(u32, @truncate(got.ret)));
        try std.testing.expectEqualSlices(u8, &want.mem, &got.mem);
    };
}
