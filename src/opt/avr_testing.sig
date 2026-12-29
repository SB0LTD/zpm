//! The random functions of testing.sig on a simulated AVR, which runs the machine code itself.

const std = @import("std");
const opt = @import("opt.sig");
const t = @import("testing.sig");
const ir = opt.ir;
const avr = opt.avr;
const as = avr.as;
const Ty = ir.Ty;
const B = ir.B;
const none = ir.none;
const Failure = t.Failure;
const flag = as.flag;

/// The library as `Lib` describes it.
const Sym = enum(u32) {
    mulqi = 100,
    mulhi,
    mulsi,
    muldi,
    umulh,
    smulh,
    udivmodqi,
    divmodqi,
    udivmodhi,
    divmodhi,
    udivmodsi,
    divmodsi,
    udivdi,
    umoddi,
    divdi,
    moddi,
    memcpy,
    memmove,
    memset,
};
const library: avr.Lib = lib: {
    var l: avr.Lib = .{};
    for (std.meta.tags(Sym)) |s| @field(l, @tagName(s)) = @backingInt(s);
    break :lib l;
};

fn conventions(f: *ir.Func) void {
    for (f.rpo[0..f.nr]) |b| {
        const v = f.blocks[b].last;
        if (v == none or f.insts[v].op != .ret) continue;
        const ar = f.rets(v);
        var k: usize = 1;
        while (k < ar.len) : (k += 2) ar[k] = ir.Loc.gp(18);
    }
}

const top = 0xf000;
const stack_from = 0x8000;
const Cpu = struct {
    r: [32]u8 = undefined,
    sp: u16 = top,
    /// The status; null: nobody can say.
    f: [8]?bool = @splat(null),
    m: t.Mem = .{},
    stack: [0x8000]u8 = @splat(0x55),

    fn at(c: *Cpu, a: u16) Failure!*u8 {
        if (a >= stack_from) return &c.stack[a - stack_from];
        return &(try c.m.at(t.base + @as(i64, a), 1))[0];
    }
    fn pair(c: *const Cpu, g: u8) u16 {
        return @as(u16, c.r[g]) | (@as(u16, c.r[g + 1]) << 8);
    }
    fn setPair(c: *Cpu, g: u8, x: u16) void {
        c.r[g] = @truncate(x);
        c.r[g + 1] = @intCast(x >> 8);
    }
    fn get(c: *const Cpu, g: u8, n: u32) u64 {
        var x: u64 = 0;
        for (0..n) |k| x |= @as(u64, c.r[g + k]) << @intCast(8 * k);
        return x;
    }
    fn put(c: *Cpu, g: u8, n: u32, x: u64) void {
        for (0..n) |k| c.r[g + k] = @truncate(x >> @intCast(8 * k));
    }
    fn bit(c: *const Cpu, n: u8) Failure!bool {
        return c.f[n] orelse error.BadFlags;
    }
    /// N and Z of a byte, and V; S follows.
    fn signs(c: *Cpu, x: u8, v: bool) void {
        c.f[flag.n] = x & 0x80 != 0;
        c.f[flag.z] = x == 0;
        c.f[flag.v] = v;
        c.f[flag.s] = (x & 0x80 != 0) != v;
    }
    fn plus(c: *Cpu, a: u8, b: u8, carry: bool) u8 {
        const all = @as(u32, a) + b + @intFromBool(carry);
        const x: u8 = @truncate(all);
        c.signs(x, (~(a ^ b)) & (a ^ x) & 0x80 != 0);
        c.f[flag.c] = all > 0xff;
        return x;
    }
    /// `goes_on`: zero only if it was zero before.
    fn minus(c: *Cpu, a: u8, b: u8, borrow: bool, goes_on: bool) Failure!u8 {
        const before = if (goes_on) try c.bit(flag.z) else true;
        const x = a -% b -% @intFromBool(borrow);
        c.signs(x, (a ^ b) & (a ^ x) & 0x80 != 0);
        c.f[flag.z] = x == 0 and before;
        c.f[flag.c] = @as(u32, a) < @as(u32, b) + @intFromBool(borrow);
        return x;
    }
    /// adiw and sbiw.
    fn wide(c: *Cpu, a: u16, x: u16, v: bool) void {
        _ = a;
        c.f[flag.n] = x & 0x8000 != 0;
        c.f[flag.z] = x == 0;
        c.f[flag.v] = v;
        c.f[flag.s] = (x & 0x8000 != 0) != v;
    }
    fn right(c: *Cpu, x: u8, in: bool) u8 {
        const out = x & 1 != 0;
        const y = (x >> 1) | (if (in) @as(u8, 0x80) else 0);
        c.signs(y, (y & 0x80 != 0) != out);
        c.f[flag.c] = out;
        return y;
    }
    fn push(c: *Cpu, x: u8) Failure!void {
        if (c.sp < stack_from + 16) return error.BadStack;
        (try c.at(c.sp)).* = x;
        c.sp -= 1;
    }
    fn pop(c: *Cpu) Failure!u8 {
        c.sp += 1;
        if (c.sp > top) return error.BadStack;
        return (try c.at(c.sp)).*;
    }

    /// Whether the library has it.
    fn call(c: *Cpu, sym: u32) Failure!bool {
        const s = std.enums.fromInt(Sym, sym) orelse return false;
        const Out = struct { g: u8, n: u32, x: u64 };
        var out: [2]Out = .{ .{ .g = 0, .n = 0, .x = 0 }, .{ .g = 0, .n = 0, .x = 0 } };
        switch (s) {
            .mulqi => out[0] = .{ .g = 24, .n = 1, .x = c.r[24] *% c.r[22] },
            .mulhi => out[0] = .{ .g = 24, .n = 2, .x = c.get(24, 2) *% c.get(22, 2) },
            .mulsi => out[0] = .{ .g = 22, .n = 4, .x = c.get(22, 4) *% c.get(18, 4) },
            .muldi => out[0] = .{ .g = 18, .n = 8, .x = c.get(18, 8) *% c.get(10, 8) },
            .umulh, .smulh => out[0] = .{ .g = 18, .n = 8, .x = try t.laneOp(if (s == .umulh) .mulhu else .mulhs, .i64, c.get(18, 8), c.get(10, 8), 0) },
            .udivmodqi, .divmodqi, .udivmodhi, .divmodhi, .udivmodsi, .divmodsi => {
                // How many bytes, the two operands, the quotient and the rest.
                const u: [5]u8 = switch (s) {
                    .udivmodqi, .divmodqi => .{ 1, 24, 22, 24, 25 },
                    .udivmodhi, .divmodhi => .{ 2, 24, 22, 22, 24 },
                    else => .{ 4, 22, 18, 18, 22 },
                };
                const n: u32 = u[0];
                const signed = s == .divmodqi or s == .divmodhi or s == .divmodsi;
                const x = c.get(u[1], n);
                const y = c.get(u[2], n);
                out[0] = .{ .g = u[3], .n = n, .x = try t.laneOp(if (signed) .sdiv else .udiv, Ty.int(n), x, y, 0) };
                out[1] = .{ .g = u[4], .n = n, .x = try t.laneOp(if (signed) .srem else .urem, Ty.int(n), x, y, 0) };
            },
            .udivdi, .umoddi, .divdi, .moddi => out[0] = .{ .g = 18, .n = 8, .x = try t.laneOp(switch (s) {
                .udivdi => .udiv,
                .umoddi => .urem,
                .divdi => .sdiv,
                else => .srem,
            }, .i64, c.get(18, 8), c.get(10, 8), 0) },
            .memcpy, .memmove, .memset => {
                const to = c.pair(24);
                const from = c.pair(22);
                const n = c.pair(20);
                const back = s == .memmove and from < to;
                for (0..n) |j| {
                    const k: u16 = @intCast(if (back) n - 1 - j else j);
                    (try c.at(to +% k)).* = if (s == .memset) @truncate(from) else (try c.at(from +% k)).*;
                }
                out[0] = .{ .g = 24, .n = 2, .x = to };
            },
        }
        c.spoil(avr.call_clobber);
        for (out) |o| c.put(o.g, o.n, o.x);
        return true;
    }
    fn spoil(c: *Cpu, set: u32) void {
        for (&c.r, 0..) |*x, g| if ((set >> @intCast(g)) & 1 != 0) {
            x.* = @truncate(0xb1 +% g *% 7);
        };
        for (c.f[0..flag.i]) |*x| x.* = null;
    }
};

/// Runs the code of `p`, whose `finish` has not failed.
fn simulate(p: *const avr.Code, s: *ir.Scratch, conf: avr.Config, params: []const t.Param, in: []const u64, budget: u32) (Failure || ir.Error)!t.Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    c.* = .{};
    for (&c.r, 0..) |*x, g| x.* = @truncate(g *% 29 +% 5);
    for (c.m.b[0..t.globals], 0..) |*x, k| x.* = @truncate(k *% 37 +% 11);
    @memset(c.m.b[t.globals..], 0x55);
    const interrupt = conf.kind != .normal;
    if (!interrupt) c.r[1] = 0;
    c.f = @splat(false);
    c.f[flag.i] = !interrupt;
    // The caller's arguments, and below them where it goes on.
    const back = 3 - @as(u16, @intFromBool(!conf.long_pc));
    c.sp = top - 64;
    const mine = c.sp;
    for (params, in) |q, x| {
        const l: ir.Loc = @bitCast(q.loc);
        const n = q.ty.size();
        switch (l.kind) {
            .gp => c.put(@intCast(l.n), n, x),
            .stack => for (0..n) |k| {
                (try c.at(@intCast(mine + 1 + l.n + k))).* = @truncate(x >> @intCast(8 * k));
            },
            .sse => return error.Unsupported,
        }
    }
    for (0..back) |k| try c.push(@intCast(0xa0 + k));
    const entry = c.r;
    const status = c.f;

    var trace: u64 = 1;
    var pc: u32 = 0;
    var left = budget;
    while (true) {
        if (left == 0) return error.TooLong;
        left -= 1;
        if (pc >= p.len) return error.BadAddress;
        var m: as.M = undefined;
        var size: u32 = 0;
        const ref: ?*const avr.Code.Ref = for (p.refs[0..p.nr]) |*x| {
            if (x.at == pc) break x;
        } else null;
        if (ref) |x| if (x.m.kind == .call) {
            pc += x.size;
            if (c.r[1] != 0) return error.BadRegister;
            if (try c.call(x.m.sym)) continue;
            var sum: u64 = x.m.sym;
            for (0..t.callee_args) |k| {
                const q = t.argument16(k);
                const l: ir.Loc = @bitCast(q.loc);
                const n = q.ty.size();
                var y: u64 = 0;
                if (l.kind == .gp) y = c.get(@intCast(l.n), n) else for (0..n) |j| {
                    y |= @as(u64, (try c.at(@intCast(c.sp + 1 + l.n + j))).*) << @intCast(8 * j);
                }
                sum = t.mix(sum, y, false);
            }
            const y = t.callee(&c.m, &trace, sum);
            c.spoil(avr.call_clobber);
            c.put(18, 8, y);
            continue;
        };
        var w: [2]u16 = .{ 0, 0 };
        for (&w, 0..) |*x, k| if (pc + 2 * k + 2 <= p.len) {
            x.* = std.mem.readInt(u16, p.bytes[pc + 2 * k ..][0..2], .little);
        };
        m = as.decode(&w) orelse return error.Unsupported;
        size = if (m.op.isLong()) 4 else 2;
        pc += size;
        if (ref) |x| switch (x.m.kind) {
            // The globals are at 0.
            .sym => m.k = if (m.op == .ldi) (x.m.k >> @intCast(8 * @as(u32, x.m.part))) & 0xff else x.m.k & 0xffff,
            .jump => {
                pc = x.to;
                continue;
            },
            else => return error.Unsupported,
        };
        const a = c.r[m.d];
        const b = c.r[m.r & 31];
        const k: u8 = @truncate(@as(u32, @bitCast(m.k)));
        switch (m.op) {
            .add => c.r[m.d] = c.plus(a, b, false),
            .adc => c.r[m.d] = c.plus(a, b, try c.bit(flag.c)),
            .sub => c.r[m.d] = try c.minus(a, b, false, false),
            .sbc => c.r[m.d] = try c.minus(a, b, try c.bit(flag.c), true),
            .subi => c.r[m.d] = try c.minus(a, k, false, false),
            .sbci => c.r[m.d] = try c.minus(a, k, try c.bit(flag.c), true),
            .cp => _ = try c.minus(a, b, false, false),
            .cpc => _ = try c.minus(a, b, try c.bit(flag.c), true),
            .cpi => _ = try c.minus(a, k, false, false),
            .@"and", .andi, .@"or", .ori, .eor => {
                const x = switch (m.op) {
                    .@"and" => a & b,
                    .andi => a & k,
                    .@"or" => a | b,
                    .ori => a | k,
                    else => a ^ b,
                };
                c.r[m.d] = x;
                c.signs(x, false);
            },
            .mov => c.r[m.d] = b,
            .movw => {
                if (!conf.movw) return error.Unsupported;
                c.setPair(m.d, c.pair(m.r));
            },
            .mul => {
                if (!conf.mul) return error.Unsupported;
                const x = @as(u16, a) * b;
                c.setPair(0, x);
                c.f[flag.c] = x & 0x8000 != 0;
                c.f[flag.z] = x == 0;
            },
            .ldi => c.r[m.d] = k,
            .com => {
                c.r[m.d] = ~a;
                c.signs(~a, false);
                c.f[flag.c] = true;
            },
            .neg => c.r[m.d] = try c.minus(0, a, false, false),
            .swap => c.r[m.d] = (a >> 4) | (a << 4),
            .inc => {
                c.r[m.d] = a +% 1;
                c.signs(a +% 1, a == 0x7f);
            },
            .dec => {
                c.r[m.d] = a -% 1;
                c.signs(a -% 1, a == 0x80);
            },
            .asr => c.r[m.d] = c.right(a, a & 0x80 != 0),
            .lsr => c.r[m.d] = c.right(a, false),
            .ror => c.r[m.d] = c.right(a, try c.bit(flag.c)),
            .push => try c.push(a),
            .pop => c.r[m.d] = try c.pop(),
            .adiw => {
                const x = c.pair(m.d);
                const y = x +% k;
                c.setPair(m.d, y);
                c.wide(x, y, ~x & y & 0x8000 != 0);
                c.f[flag.c] = ~y & x & 0x8000 != 0;
            },
            .sbiw => {
                const x = c.pair(m.d);
                const y = x -% k;
                c.setPair(m.d, y);
                c.wide(x, y, x & ~y & 0x8000 != 0);
                c.f[flag.c] = y & ~x & 0x8000 != 0;
            },
            .ldd, .ld_x => c.r[m.d] = (try c.at(c.pair(m.r) +% k)).*,
            .std, .st_x => (try c.at(c.pair(m.r) +% k)).* = a,
            .ld_inc, .st_inc => {
                // Nobody knows what happens then.
                if (m.d & 30 == m.r) return error.BadRegister;
                const x = c.pair(m.r);
                if (m.op == .ld_inc) c.r[m.d] = (try c.at(x)).* else (try c.at(x)).* = a;
                c.setPair(m.r, x +% 1);
            },
            .lds => c.r[m.d] = (try c.at(@intCast(m.k))).*,
            .sts => (try c.at(@intCast(m.k))).* = a,
            .in => c.r[m.d] = switch (k) {
                as.io.spl => @truncate(c.sp),
                as.io.sph => @intCast(c.sp >> 8),
                as.io.sreg => x: {
                    var x: u8 = 0;
                    for (c.f, 0..) |y, n| x |= @as(u8, @intFromBool(y orelse false)) << @intCast(n);
                    break :x x;
                },
                else => return error.Unsupported,
            },
            .out => switch (k) {
                as.io.spl => c.sp = (c.sp & 0xff00) | a,
                as.io.sph => {
                    if (try c.bit(flag.i)) return error.BadStack;
                    c.sp = (c.sp & 0xff) | (@as(u16, a) << 8);
                },
                as.io.sreg => for (&c.f, 0..) |*y, n| {
                    y.* = (a >> @intCast(n)) & 1 != 0;
                },
                else => return error.Unsupported,
            },
            .bset => c.f[m.r] = true,
            .bclr => c.f[m.r] = false,
            .sbrc, .sbrs => if (((a >> @intCast(m.r)) & 1 != 0) == (m.op == .sbrs)) {
                // Over one instruction, however long.
                const far = for (p.refs[0..p.nr]) |*x| {
                    if (x.at == pc) break x.size == 4;
                } else false;
                pc += if (far) 4 else 2;
            },
            .brbs, .brbc => if (try c.bit(m.r) == (m.op == .brbs)) {
                pc = @intCast(@as(i32, @intCast(pc)) + 2 * m.k);
            },
            .rjmp => pc = @intCast(@as(i32, @intCast(pc)) + 2 * m.k),
            .@"break" => return error.Trap,
            .ret, .reti => {
                if ((m.op == .reti) != interrupt) return error.BadReturn;
                for (0..back) |j| if (try c.pop() != 0xa0 + back - 1 - j) return error.BadReturn;
                if (c.sp != mine) return error.BadStack;
                const keep: u32 = if (interrupt) 0xffff_ffff else avr.call_saved | 2;
                for (c.r, entry, 0..) |x, y, g| if ((keep >> @intCast(g)) & 1 != 0 and x != y) return error.BadReturn;
                if (interrupt) {
                    if (!std.meta.eql(c.f[0..7].*, status[0..7].*)) return error.BadReturn;
                } else if (!try c.bit(flag.i)) return error.BadReturn;
                return .{ .ret = c.get(18, 8), .trace = trace, .mem = c.m.b[0..t.globals].* };
            },
            else => return error.Unsupported,
        }
    }
}

fn code(s: *ir.Scratch, conf: avr.Config) ir.Error!avr.Code {
    return .{
        .m = try s.take(avr.Item, 200000),
        .at = try s.take(u32, 200001),
        .size = try s.take(u16, 200000),
        .labels = try s.fill(u32, 40000, none),
        .bytes = try s.take(u8, 800000),
        .refs = try s.take(avr.Code.Ref, 20000),
        .unwind = try s.take(avr.Unwind, 4000),
        .far = conf.far,
    };
}

/// One seed, as `testing.check`.
pub fn check(mem: []align(16) u8, seed: u64, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 });
    f.ptr = .i16;
    var g: t.Gen = .{ .f = &f, .r = r, .big = seed % 3 == 0, .arm = true, .scalar = true, .ptr = .i16 };
    try g.run();
    try opt.cfg.analyze(&f, &s);
    var in: [3]t.Inputs = undefined;
    var want: [3]t.Outcome = undefined;
    for (&in, &want, 0..) |*x, *o, k| {
        x.* = .{ 0, r.int(u32), r.int(u64), r.int(u8), r.int(u32), r.int(u64), r.int(u64), r.int(u32) };
        if (k == 1) x[1] = 3;
        o.* = t.interpret(&f, &s, x.*, 400_000, true) catch |e| switch (e) {
            error.TooLong, error.Trap => {
                stats.skipped += 1;
                return;
            },
            else => return e,
        };
    }
    try opt.optimize(&f, &s, .{ .bytes = 0 });
    if (verbose) |w| {
        try w.writeAll("== optimized\n");
        try opt.print.write(&f, w);
        try w.flush();
    }
    for (in, want) |x, o| if (!std.meta.eql(try t.interpret(&f, &s, x, 2_000_000, true), o)) return error.WrongAfterPass;
    conventions(&f);
    const conf: avr.Config = .{
        .mul = r.uintLessThan(u32, 4) != 0,
        .movw = r.uintLessThan(u32, 4) != 0,
        .long_pc = r.uintLessThan(u32, 4) == 0,
        .low_first = r.boolean(),
        .frame = r.boolean(),
        .lib = library,
    };
    var p = try code(&s, conf);
    avr.generate(&f, &s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    try p.finish();
    if (verbose) |w| {
        try w.writeAll("== generated\n");
        for (p.m[0..p.n], 0..) |m, k| {
            for (p.labels, 0..) |l, b| if (l == k) try w.print("b{d}:\n", .{b});
            try w.print("  {x}: {s} {s} d={d} r={d} k={d} sym={d}\n", .{ p.at[k], @tagName(m.kind), @tagName(m.op), m.d, m.r, m.k, @as(i32, @bitCast(m.sym)) });
        }
        try w.flush();
    }
    for (in, want) |x, o| {
        const got = try simulate(&p, &s, conf, &t.params16, &x, 40_000_000);
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

test "random functions do the same on AVR" {
    var st: t.Stats = .{};
    for (0..300) |seed| check(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    };
    try std.testing.expect(st.ran > 200);
    try std.testing.expectEqual(@as(u32, 0), st.unsupported);
}

const Body = *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V;
/// One block of `body` between parameters and a result, run on `in`.
fn small(conf0: avr.Config, tys: []const Ty, in: []const u64, out: Ty, body: Body) !u64 {
    var conf = conf0;
    conf.lib = library;
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 4000, .blocks = 40, .extra = 2000, .slots = 400 });
    f.ptr = .i16;
    const b = try f.newBlock();
    var x: [4]ir.V = undefined;
    var params: [4]t.Param = undefined;
    // From r25 down, as C has them.
    var g: u32 = 26;
    for (tys, x[0..tys.len], params[0..tys.len]) |ty, *v, *q| {
        g -= std.mem.alignForward(u32, ty.size(), 2);
        q.* = .{ .ty = ty, .loc = ir.Loc.gp(g) };
        v.* = try f.append(b, .{ .op = .param, .ty = ty, .aux = q.loc });
    }
    var r = try body(&f, b, x[0..tys.len]);
    if (out != .i64) r = try f.append(b, .{ .op = .zext, .ty = .i64, .from = out, .a = r });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, r, ir.Loc.gp(18) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{ .bytes = 0 });
    var p = try code(&s, conf);
    try avr.generate(&f, &s, conf, &p);
    try p.finish();
    return (try simulate(&p, &s, conf, params[0..tys.len], in, 100_000)).ret;
}

const numbers = [_]u64{ 0, 1, 2, 3, 0x7f, 0x80, 0x81, 0xff, 0x100, 0x7fff, 0x8000, 0xffff, 0x1_0000, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x1234_5678_9abc_def0, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff };
const integers = [_]Ty{ .i8, .i16, .i32, .i64 };

fn binary(comptime op: ir.Op, comptime ty: Ty) Body {
    return struct {
        fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = op, .ty = ty, .a = x[0], .b = x[1] });
        }
    }.body;
}
fn unary(comptime op: ir.Op, comptime ty: Ty) Body {
    return struct {
        fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = op, .ty = ty, .a = x[0] });
        }
    }.body;
}
test "AVR: arithmetic at its edges" {
    inline for (integers) |ty| {
        inline for (.{ .add, .sub, .mul, .mulhu, .mulhs, .@"and", .xor, .shl, .shr, .sar, .udiv, .urem, .sdiv, .srem }) |op| {
            for (numbers) |a| for (numbers) |b| for ([_]bool{ true, false }) |mul| {
                const x = a & t.mask(@splat(~@as(u64, 0)), ty)[0];
                const y = b & t.mask(@splat(~@as(u64, 0)), ty)[0];
                const r = t.laneOp(op, ty, x, y, 0) catch continue;
                try std.testing.expectEqual(t.mask(.{ r, 0, 0, 0 }, ty)[0], try small(.{ .mul = mul }, &.{ ty, ty }, &.{ x, y }, ty, binary(op, ty)));
            };
        }
        inline for (.{ .neg, .not, .clz, .ctz, .popcnt, .bswap }) |op| for (numbers) |a| {
            const x = a & t.mask(@splat(~@as(u64, 0)), ty)[0];
            const r = try t.laneOp(op, ty, x, 0, 0);
            try std.testing.expectEqual(t.mask(.{ r, 0, 0, 0 }, ty)[0], try small(.{}, &.{ty}, &.{x}, ty, unary(op, ty)));
        };
    }
}
test "AVR: comparisons" {
    inline for (integers) |ty| {
        inline for (comptime std.meta.tags(ir.Cc)) |cc| {
            const F = struct {
                fn two(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    return f.append(b, .{ .op = .icmp, .ty = ty, .cc = cc, .a = x[0], .b = x[1] });
                }
                fn one(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const c = try f.append(b, .{ .op = .icmp, .ty = ty, .cc = cc, .a = x[0], .imm = 1 });
                    return f.append(b, .{ .op = .select, .ty = ty, .a = c, .b = x[1], .c = x[0] });
                }
            };
            for (numbers) |a| for (numbers) |b| {
                const x = t.mask(.{ a, 0, 0, 0 }, ty)[0];
                const y = t.mask(.{ b, 0, 0, 0 }, ty)[0];
                const w: u64 = @intFromBool(cc.eval(@bitCast(x), @bitCast(y), ty.bits()));
                try std.testing.expectEqual(w, try small(.{}, &.{ ty, ty }, &.{ x, y }, .i8, F.two));
                const o = if (cc.eval(@bitCast(x), 1, ty.bits())) y else x;
                try std.testing.expectEqual(o, try small(.{}, &.{ ty, ty }, &.{ x, y }, ty, F.one));
            };
        }
    }
}
test "AVR: a frame that no distance reaches across" {
    const F = struct {
        fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const big = try f.newSlot(300, 0);
            f.slots[big].keep = true;
            const near = try f.newSlot(8, 0);
            f.slots[near].keep = true;
            const p = try f.append(b, .{ .op = .slot, .ty = .i16, .aux = near });
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = p, .c = x[0], .flags = .{ .@"volatile" = true } });
            const q = try f.append(b, .{ .op = .slot, .ty = .i16, .aux = big, .imm = 200 });
            _ = try f.append(b, .{ .op = .store, .ty = .i16, .a = q, .c = x[1], .flags = .{ .@"volatile" = true } });
            const y = try f.append(b, .{ .op = .load, .ty = .i64, .a = p, .flags = .{ .@"volatile" = true } });
            const z = try f.append(b, .{ .op = .load, .ty = .i16, .a = q, .flags = .{ .@"volatile" = true } });
            const w = try f.append(b, .{ .op = .zext, .ty = .i64, .from = .i16, .a = z });
            return f.append(b, .{ .op = .add, .ty = .i64, .a = y, .b = w });
        }
    };
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0 + 0x4321), try small(.{}, &.{ .i64, .i16 }, &.{ 0x1234_5678_9abc_def0, 0x4321 }, .i64, F.body));
}
test "AVR: an interrupt leaves everything as it was" {
    for ([_]avr.Config{ .{ .kind = .signal, .lib = library }, .{ .kind = .interrupt, .lib = library } }) |conf| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 4000, .blocks = 40, .extra = 2000, .slots = 400 });
        f.ptr = .i16;
        const b = try f.newBlock();
        const p = try f.append(b, .{ .op = .sym, .ty = .i16, .aux = 7, .imm = 8 });
        const x = try f.append(b, .{ .op = .load, .ty = .i32, .a = p });
        const y = try f.append(b, .{ .op = .mul, .ty = .i32, .a = x, .imm = 0x10203 });
        _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = p, .c = y });
        const n = try f.newExtra(1);
        f.extra[n] = 0;
        _ = try f.append(b, .{ .op = .ret, .aux = n });
        try opt.optimize(&f, &s, .{ .bytes = 0 });
        var c = try code(&s, conf);
        try avr.generate(&f, &s, conf, &c);
        try c.finish();
        const got = try simulate(&c, &s, conf, &.{}, &.{}, 10_000);
        var old: [4]u8 = undefined;
        for (&old, 8..) |*o, k| o.* = @truncate(k *% 37 +% 11);
        try std.testing.expectEqual(std.mem.readInt(u32, &old, .little) *% 0x10203, std.mem.readInt(u32, got.mem[8..12], .little));
    }
}
