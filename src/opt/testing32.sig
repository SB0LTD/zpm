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
    _,
};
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
        _ => return error.Unsupported,
    }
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
    .from_f32 = .{ .sym = number(.from_f32), .args = .{ Loc.sse(0), none, none, none, none, none }, .ret = back },
    .from_f64 = .{ .sym = number(.from_f64), .args = .{ Loc.sse(0), none, none, none, none, none }, .ret = back },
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
fn make(f: *ir.Func, s: *ir.Scratch, seed: u64, stats: *testing.Stats, w: ?*std.Io.Writer) !?Case {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    f.* = try .init(s, .{ .insts = 200000, .blocks = 2000, .extra = 200000, .slots = 8000 });
    f.ptr = .i32;
    f.halves = if (seed % 2 == 0) &halves else &no_pack;
    var g: testing.Gen = .{ .f = f, .r = r, .big = seed % 3 == 0, .arm = true, .ptr = .i32 };
    try g.run();
    try opt.cfg.analyze(f, s);
    var c: Case = .{ .f = f, .s = s, .stats = stats, .w = w };
    for (&c.in, &c.want, 0..) |*x, *o, k| {
        x.* = .{ @bitCast(testing.base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, @floatFromInt(r.int(i8))))), @bitCast(@as(f64, @floatFromInt(r.int(i16))) / 3), r.int(u64), r.int(u32) };
        if (k == 1) x[1] = 3;
        o.* = testing.interpret(f, s, x.*, 400_000, true) catch |e| switch (e) {
            error.TooLong, error.Trap => {
                stats.skipped += 1;
                return null;
            },
            else => return e,
        };
    }
    try opt.optimizeWith(f, s, .{ .bytes = 0 }, c);
    return c;
}

/// One seed as far as the halves.
pub fn checkSplit(mem: []align(16) u8, seed: u64, stats: *testing.Stats, w: ?*std.Io.Writer) !void {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = undefined;
    const c = try make(&f, &s, seed, stats, w) orelse return;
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
