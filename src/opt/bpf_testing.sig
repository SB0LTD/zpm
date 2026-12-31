//! A simulated BPF processor: the random programs of testing.sig run on the bytes that bpf.sig
//! makes, after the checks a loader does, and must do what they did as written.

const std = @import("std");
const opt = @import("opt.sig");
const ir = opt.ir;
const bpf = opt.bpf;
const as = bpf.as;
const softfloat = opt.softfloat;
const t = @import("testing.sig");
const Ty = ir.Ty;
const V = ir.V;
const none = ir.none;

const Failure = t.Failure || ir.Error || error{ Invalid, BadCode, BadStore };

/// The one that ends the program.
const trap_symbol = 99;
/// Symbols from here on are compiler_rt's.
const first_lib = 100;
/// Where the frame ends. Below lies the frame, above what callees get on the stack; or what
/// this function gets, in the versions where a frame has any size.
const top: i64 = t.base + 8192;

fn argLoc(k: usize) u32 {
    return if (k < 5) ir.Loc.gp(@intCast(k + 1)) else ir.Loc.stack(@intCast(8 * (k - 5)));
}
/// The same with the convention of `conf`.
fn place(conf: bpf.Config, k: usize) u32 {
    if (conf.stack_args != .area) return argLoc(k);
    return if (k < 4) ir.Loc.gp(@intCast(k + 1)) else ir.Loc.stack(@intCast(8 * (k - 4)));
}
const float_conv: softfloat.Conv = .{ .args = .{ argLoc(0), argLoc(1), argLoc(2) }, .ret = ir.Loc.gp(0), .gp_clobber = bpf.clobbers };

const Libs = struct {
    pub fn symbol(_: Libs, l: softfloat.Lib) ir.Error!u32 {
        return first_lib + @as(u32, @backingInt(l));
    }
};

const Isa = as.Isa;

/// Any version, with room for what the random functions do.
fn anyVersion(r: std.Random) bpf.Config {
    const k = r.int(u3);
    var c: bpf.Config = if (k < 4) .sbpf(@intCast(k)) else .ebpf(k - 3);
    c.frame = 4096;
    c.@"align" = @max(c.@"align", 64);
    if (c.trap == .none) c.trap = .{ .symbol = trap_symbol };
    return c;
}

const Code = struct {
    words: bpf.Words,
    /// By place: the reference there.
    refs: []u32,
    starts: []bool,

    fn init(s: *ir.Scratch, isa: Isa) ir.Error!Code {
        return .{
            .words = .{
                .isa = isa,
                .w = try s.take(u64, 100000),
                .labels = try s.fill(u32, 4000, none),
                .jumps = try s.take(bpf.Words.Jump, 16000),
                .refs = try s.take(bpf.Words.Ref, 16000),
            },
            .refs = try s.fill(u32, 100000, none),
            .starts = try s.fill(bool, 100001, false),
        };
    }
    /// Puts addresses in, then looks at the code as a loader does.
    fn load(c: *Code) Failure!void {
        const p = &c.words;
        try p.finish();
        for (p.refs[0..p.nr], 0..) |r, k| {
            c.refs[r.at] = @intCast(k);
            if (r.m.op != .lddw) continue;
            const m: as.M = .{ .op = .lddw, .d = r.m.d, .imm = t.base + r.m.imm };
            p.w[r.at] = try as.encode(m, p.isa);
            p.w[r.at + 1] = as.rest(m, p.isa);
        }
        var at: usize = 0;
        var last: as.Op = .add;
        while (at < p.n) {
            c.starts[at] = true;
            const m = try as.decode(p.w[at], if (at + 1 < p.n) p.w[at + 1] else 0, p.isa);
            last = m.op;
            at += as.size(m.op);
        }
        if (at != p.n or (last != .exit and last != .ja)) return error.BadCode;
        at = 0;
        while (at < p.n) {
            const m = try as.decode(p.w[at], if (at + 1 < p.n) p.w[at + 1] else 0, p.isa);
            if (m.op.isJump()) {
                const to = @as(i64, @intCast(at)) + 1 + m.off;
                if (to < 0 or to >= p.n or !c.starts[@intCast(to)]) return error.BadCode;
            }
            at += as.size(m.op);
        }
    }
};

const Cpu = struct {
    r: [11]u64 = undefined,
    m: t.Mem = .{},
    /// The lowest place in the frame.
    low: i64 = top - 4096,

    fn store(c: *Cpu, a: i64, ty: Ty, x: u64) Failure!void {
        // Globals, the frame, and arguments of callees.
        if (a >= t.base + t.globals and (a < c.low or a >= top + 8 * (t.callee_args - 5))) return error.BadStore;
        try c.m.store(a, ty, .{ x, 0, 0, 0 });
    }
    fn load(c: *Cpu, a: i64, ty: Ty) Failure!u64 {
        return (try c.m.load(a, ty))[0];
    }
    fn after(c: *Cpu, r0: u64) void {
        for (1..6) |g| c.r[g] = 0xbad0_bad0_bad0_bad0 +% g;
        c.r[0] = r0;
    }
};

fn low(x: u64, ty: Ty) u64 {
    return @bitCast(ir.zeroExtend(@bitCast(x), ty.bits()));
}
fn sign(x: u64, ty: Ty) i64 {
    return ir.signExtend(@bitCast(x), ty.bits());
}

fn lib(l: softfloat.Lib, a: u64, b: u64, c: u64) Failure!u64 {
    const dirt: u64 = 0x7777_7777_0000_0000;
    const n = @backingInt(l);
    // Pairs: the first for f32.
    const ty: Ty = if (n & 1 == 0) .f32 else .f64;
    const x = t.toF(ty, a);
    const y = t.toF(ty, b);
    const op: ir.Op = switch (l) {
        .__addsf3, .__adddf3 => .fadd,
        .__subsf3, .__subdf3 => .fsub,
        .__mulsf3, .__muldf3 => .fmul,
        .__divsf3, .__divdf3 => .fdiv,
        .sqrtf, .sqrt => .fsqrt,
        .fmaf, .fma => .fma,
        // Below: 1 or more when either is not a number, or less than 0 for the last ones.
        .__eqsf2, .__eqdf2, .__nesf2, .__nedf2, .__ltsf2, .__ltdf2, .__lesf2, .__ledf2 => {
            const r: i32 = if (x < y) -1 else if (x == y) 0 else 1;
            return dirt | @as(u32, @bitCast(r));
        },
        .__gtsf2, .__gtdf2, .__gesf2, .__gedf2 => {
            const r: i32 = if (x > y) 1 else if (x == y) 0 else -1;
            return dirt | @as(u32, @bitCast(r));
        },
        .__floatsisf, .__floatsidf => return floatOf(ty, sign(a, .i32)),
        .__floatdisf, .__floatdidf => return floatOf(ty, @bitCast(a)),
        .__fixsfsi, .__fixdfsi => return dirt | low(t.toInt(.i32, x, true), .i32),
        .__fixsfdi, .__fixdfdi => return t.toInt(.i64, x, true),
        .__extendsfdf2 => return t.fromF(.f64, t.toF(.f32, a)),
        .__truncdfsf2 => return dirt | t.fromF(.f32, t.toF(.f64, a)),
        else => return error.Unsupported,
    };
    const r = try t.laneOp(op, ty, a, b, c);
    return if (ty == .f32) dirt | r else r;
}
fn floatOf(ty: Ty, x: i64) u64 {
    if (ty == .f32) return @as(u32, @bitCast(@as(f32, @floatFromInt(x))));
    return @bitCast(@as(f64, @floatFromInt(x)));
}

/// Runs the bytes until the function returns; r1-r5 and the stack hold what the caller passes.
fn execute(code: *const Code, c: *Cpu, conf: bpf.Config, trace: *u64, budget: u32) Failure!u64 {
    const p = &code.words;
    c.r[as.fp] = @bitCast(top);
    c.low = if (conf.isa.bump) top else top - 4096;
    const before = c.r;
    var pc: usize = 0;
    var left = budget;
    while (true) {
        if (left == 0) return error.TooLong;
        left -= 1;
        const at = pc;
        const m = try as.decode(p.w[pc], if (pc + 1 < p.n) p.w[pc + 1] else 0, p.isa);
        pc += as.size(m.op);
        const x = c.r[m.d];
        const y: u64 = if (m.b != as.no_reg) c.r[m.b] else @bitCast(m.imm);
        const next: i64 = @intCast(pc);
        const far: usize = @intCast(@max(0, next + m.off));
        switch (m.op) {
            .add, .sub, .mul, .div, .@"or", .@"and", .shl, .shr, .mod, .xor, .mov, .sar, .neg, .sdiv, .smod, .mulhu, .mulhs, .rsub => {
                const r = switch (m.op) {
                    .mov => low(y, m.ty),
                    .neg => low(0 -% x, m.ty),
                    .rsub => low(y -% x, m.ty),
                    else => low(try t.laneOp(switch (m.op) {
                        .add => .add,
                        .sub => .sub,
                        .mul => .mul,
                        .div => .udiv,
                        .@"or" => .@"or",
                        .@"and" => .@"and",
                        .shl => .shl,
                        .shr => .shr,
                        .mod => .urem,
                        .xor => .xor,
                        .sdiv => .sdiv,
                        .smod => .srem,
                        .mulhu => .mulhu,
                        .mulhs => .mulhs,
                        else => .sar,
                    }, m.ty, low(x, m.ty), low(y, m.ty), 0), m.ty),
                };
                const extend = m.ty == .i32 and switch (m.op) {
                    .add, .sub, .mul => conf.isa.signed32,
                    .mov => conf.isa.pqr and m.b != as.no_reg,
                    else => false,
                };
                c.r[m.d] = if (extend) @bitCast(sign(r, .i32)) else r;
                if (m.d == as.fp) c.low = @bitCast(r);
            },
            .hor => c.r[m.d] = x | (y << 32),
            .movsx => c.r[m.d] = low(@bitCast(ir.signExtend(@bitCast(y), @intCast(m.off))), m.ty),
            .keep => c.r[m.d] = low(x, m.ty),
            .swap => c.r[m.d] = try t.laneOp(.bswap, m.ty, low(x, m.ty), 0, 0),
            .lddw => c.r[m.d] = @bitCast(m.imm),
            .load => c.r[m.d] = try c.load(@bitCast(y +% @as(u64, @bitCast(@as(i64, m.off)))), m.ty),
            .loadsx => c.r[m.d] = @bitCast(sign(try c.load(@bitCast(y +% @as(u64, @bitCast(@as(i64, m.off)))), m.ty), m.ty)),
            .store => try c.store(@bitCast(x +% @as(u64, @bitCast(@as(i64, m.off)))), m.ty, y),
            .fetchadd, .xchg, .cmpxchg, .addmem => {
                const a: i64 = @bitCast(x +% @as(u64, @bitCast(@as(i64, m.off))));
                const old = try c.load(a, m.ty);
                switch (m.op) {
                    .fetchadd, .addmem => try c.store(a, m.ty, old +% y),
                    .xchg => try c.store(a, m.ty, y),
                    else => if (low(c.r[0], m.ty) == old) try c.store(a, m.ty, y),
                }
                if (m.op != .addmem) c.r[if (m.op == .cmpxchg) 0 else m.b] = old;
            },
            .fetchor, .fetchand, .fetchxor, .ormem, .andmem, .xormem => return error.Unsupported,
            .ja => pc = far,
            .jal => pc = @intCast(@max(0, next + m.imm)),
            .jset => if (low(x & y, m.ty) != 0) {
                pc = far;
            },
            .jeq, .jgt, .jge, .jne, .jsgt, .jsge, .jlt, .jle, .jslt, .jsle => {
                const cc = for (std.enums.values(ir.Cc)) |q| {
                    if (as.jump(q) == m.op) break q;
                } else return error.BadFlags;
                if (cc.eval(@bitCast(x), @bitCast(y), m.ty.bits())) pc = far;
            },
            .syscall => return error.Trap,
            .call, .call_reg => {
                var sym: u32 = undefined;
                if (m.op == .call) {
                    if (code.refs[at] == none) return error.BadCode;
                    sym = p.refs[code.refs[at]].m.aux;
                } else {
                    if (x != t.base + 8) return error.BadAddress;
                    sym = none;
                }
                if (sym == trap_symbol) return error.Trap;
                if (sym >= first_lib and sym != none) {
                    const l: softfloat.Lib = @fromBackingInt(@intCast(sym - first_lib));
                    c.after(try lib(l, c.r[1], c.r[2], c.r[3]));
                    continue;
                }
                var sum: u64 = sym;
                for (0..t.callee_args) |k| {
                    const q = t.argument(k);
                    const l: ir.Loc = @bitCast(place(conf, k));
                    const v = if (l.kind == .gp) c.r[l.n] else try c.load(if (conf.stack_args == .area) @as(i64, @bitCast(c.r[5])) + l.n else if (conf.isa.bump) c.low + l.n else top + l.n, .i64);
                    sum = (sum ^ low(v, q.ty)) *% 0x100000001b3;
                }
                const r = t.callee(&c.m, trace, sum);
                c.after(r);
                c.r[1] = ~r;
            },
            .exit => {
                // The call puts r6-r9 back; only the end of the frame is this function's to keep.
                if (c.r[as.fp] != before[as.fp] and !conf.isa.bump) return error.BadReturn;
                return c.r[0];
            },
        }
    }
}

fn start(c: *Cpu) void {
    c.* = .{};
    for (&c.r, 0..) |*x, i| x.* = 0xdead_0000_beef_0001 *% (i + 3);
    for (c.m.b[0..t.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[t.globals..], 0x55);
}

pub fn check(mem: []align(16) u8, seed: u64, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 });
    var g: t.Gen = .{ .f = &f, .r = r, .big = seed % 3 == 0, .arm = true, .scalar = true };
    try g.run();
    try opt.cfg.analyze(&f, &s);
    var in: [3]t.Inputs = undefined;
    var want: [3]t.Outcome = undefined;
    for (&in, &want, 0..) |*x, *o, k| {
        x.* = .{ @bitCast(t.base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, @floatFromInt(r.int(i8))))), @bitCast(@as(f64, @floatFromInt(r.int(i16))) / 3), r.int(u64), r.int(u32) };
        if (k == 1) x[1] = 3;
        o.* = t.interpret(&f, &s, x.*, 400_000, true) catch |e| switch (e) {
            error.TooLong, error.Trap => {
                stats.skipped += 1;
                return;
            },
            else => return e,
        };
    }
    f.cheap_div = r.boolean();
    try opt.optimize(&f, &s, .{});
    for (in, want) |x, o| if (!std.meta.eql(o, try t.interpret(&f, &s, x, 2_000_000, true))) return error.WrongAfterPass;

    var why: []const u8 = "";
    var conf = anyVersion(r);
    conf.why = &why;
    // The conventions of this processor.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => for (t.params, 0..) |p, k| if (p.loc == f.insts[v].aux) {
                f.insts[v].aux = place(conf, k);
                break;
            },
            .call => {
                const c = f.call(v);
                c.gp_clobber = bpf.clobbers;
                c.sse_clobber = 0;
                c.stack_size = 8 * @as(u32, if (conf.stack_args == .area) t.callee_args - 4 else t.callee_args - 5);
                c.ret[1] = ir.Loc.gp(1);
                for (0..t.callee_args) |k| f.args(v)[2 * k + 1] = place(conf, k);
            },
            else => {},
        };
    }
    try softfloat.run(&f, float_conv, Libs{});

    var code: Code = try .init(&s, conf.isa);
    bpf.select(&f, &s, conf) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    if (verbose) |w| {
        try w.writeAll("== selected\n");
        try opt.print.write(&f, w);
        try w.flush();
    }
    const ra = opt.regalloc.For(bpf.Target).run(&f, &s, conf) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    bpf.run(&f, &s, conf, &ra, &code.words) catch |e| {
        // A frame of more than 4096 bytes says so.
        if (e == error.Unsupported and why.len > 0) stats.unsupported += 1;
        return if (e == error.Unsupported and why.len > 0 and verbose == null) {} else e;
    };
    try code.load();
    if (verbose) |w| {
        try w.writeAll("== allocated\n");
        try opt.print.write(&f, w);
        for (ra.reg[0..f.n], ra.slot[0..f.n], 0..) |g1, sl, v| if (g1 != 0xff or sl != none) try w.print("%{d}: r{d} slot {d}\n", .{ v, g1, @as(i32, @bitCast(sl)) });
        var at: usize = 0;
        while (at < code.words.n) {
            const m = try as.decode(code.words.w[at], if (at + 1 < code.words.n) code.words.w[at + 1] else 0, conf.isa);
            try w.print("  {d}: {s}.{s} d={d} b={d} off={d} imm={d}\n", .{ at, @tagName(m.op), @tagName(m.ty), m.d, m.b, m.off, m.imm });
            at += as.size(m.op);
        }
        try w.flush();
    }
    const c = &(try s.take(Cpu, 1))[0];
    for (in, want) |x, o| {
        start(c);
        for (t.params, x, 0..) |q, y, k| {
            const l: ir.Loc = @bitCast(place(conf, k));
            const dirty = if (q.ty.size() == 8) y else low(y, q.ty) | (@as(u64, 0x7777_7777_7777_7700) << @intCast(q.ty.bits() - 8));
            if (l.kind == .gp) c.r[l.n] = dirty else try c.m.store((if (conf.stack_args == .area or conf.isa.bump) top else top - conf.frame) + l.n, .i64, .{ dirty, 0, 0, 0 });
        }
        if (conf.stack_args == .area) c.r[5] = @bitCast(top);
        var trace: u64 = 1;
        const ret = try execute(&code, c, conf, &trace, 8_000_000);
        const got: t.Outcome = .{ .ret = ret, .trace = trace, .mem = c.m.b[0..t.globals].* };
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

test "random functions do the same on BPF" {
    var st: t.Stats = .{};
    for (0..600) |seed| check(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    };
    try std.testing.expect(st.ran > 200);
}

/// One function of two numbers that does `op`.
fn small(s: *ir.Scratch, f: *ir.Func, ty: Ty, op: ir.Op, imm: ?i64) ir.Error!void {
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = ty, .aux = ir.Loc.gp(1) });
    const y = try f.append(b, .{ .op = .param, .ty = ty, .aux = ir.Loc.gp(2) });
    var i: ir.Inst = .{ .op = op, .ty = ty, .a = x };
    switch (op) {
        .bswap, .popcnt, .clz, .ctz, .neg, .not => {},
        else => if (imm) |k| {
            i.imm = k;
        } else {
            i.b = y;
        },
    }
    const v = try f.append(b, i);
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, v, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.cfg.analyze(f, s);
}

test "every integer operation, also those made of several" {
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    const ops = [_]ir.Op{ .add, .sub, .mul, .@"and", .@"or", .xor, .shl, .shr, .sar, .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem, .neg, .not, .clz, .ctz, .popcnt, .bswap };
    const edge = [_]u64{ 0, 1, 2, 7, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, ~@as(u64, 0) };
    for (0..8000) |round| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        const op = ops[round % ops.len];
        const ty: Ty = if (r.boolean()) .i32 else .i64;
        const n: i64 = ty.bits();
        const imm: ?i64 = if (r.boolean()) null else switch (op) {
            .shl, .shr, .sar => r.intRangeLessThan(i64, 0, n),
            else => ir.signExtend(@bitCast(if (r.boolean()) edge[r.uintLessThan(usize, edge.len)] else r.int(u64)), ty.bits()),
        };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 20, .extra = 100, .slots = 40 });
        try small(&s, &f, ty, op, imm);
        const conf = anyVersion(r);
        var code: Code = try .init(&s, conf.isa);
        try bpf.generate(&f, &s, conf, &code.words);
        try code.load();
        const c = &(try s.take(Cpu, 1))[0];
        for (0..20) |_| {
            start(c);
            const x = if (r.boolean()) edge[r.uintLessThan(usize, edge.len)] else r.int(u64);
            const y = if (r.boolean()) edge[r.uintLessThan(usize, edge.len)] else r.int(u64);
            c.r[1] = x;
            c.r[2] = y;
            const want = t.laneOp(op, ty, low(x, ty), low(if (imm) |k| @bitCast(k) else y, ty), 0) catch |e| {
                if (e == error.Trap) continue;
                return e;
            };
            var trace: u64 = 1;
            const got = try execute(&code, c, conf, &trace, 1000);
            if (low(got, ty) != low(want, ty)) {
                std.debug.print("{s}.{s} {x} {x} ({any}): want {x} got {x}\n", .{ @tagName(op), @tagName(ty), x, y, imm, low(want, ty), low(got, ty) });
                return error.WrongMachineCode;
            }
        }
    }
}

test "values that change places on the stack" {
    // More loop variables than registers, which go around in every round.
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 40, .extra = 400, .slots = 100 });
    const n = 14;
    const entry = try f.newBlock();
    const loop = try f.newBlock();
    const end = try f.newBlock();
    const rounds = try f.append(entry, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(1) });
    var first: [n]V = undefined;
    for (&first, 0..) |*x, k| x.* = try f.append(entry, .{ .op = .mul, .ty = .i64, .a = rounds, .imm = @intCast(3 * k + 1) });
    _ = try f.append(entry, .{ .op = .br });
    f.blocks[entry].succ = .{ loop, none };
    f.blocks[loop].succ = .{ loop, end };
    // The order of the predecessors is known only once they have been looked at.
    try opt.cfg.analyze(&f, &s);
    const from_entry: usize = if (f.preds(loop)[0] == entry) 0 else 1;
    var x: [n]V = undefined;
    for (&x) |*p| p.* = try f.append(loop, .{ .op = .phi, .ty = .i64, .aux = try f.newExtra(2) });
    const count = try f.append(loop, .{ .op = .phi, .ty = .i64, .aux = try f.newExtra(2) });
    const less = try f.append(loop, .{ .op = .add, .ty = .i64, .a = count, .imm = -1 });
    for (x, 0..) |p, k| {
        f.inputs(p)[from_entry] = first[k];
        f.inputs(p)[1 - from_entry] = x[(k + 1) % n];
    }
    f.inputs(count)[from_entry] = rounds;
    f.inputs(count)[1 - from_entry] = less;
    const more = try f.append(loop, .{ .op = .icmp, .ty = .i64, .cc = .ne, .a = less });
    _ = try f.append(loop, .{ .op = .cbr, .a = more });
    var sum = try f.append(end, .{ .op = .iconst, .ty = .i64 });
    for (x) |p| sum = try f.append(end, .{ .op = .add, .ty = .i64, .a = try f.append(end, .{ .op = .mul, .ty = .i64, .a = sum, .imm = 31 }), .b = p });
    const at = try f.newExtra(3);
    f.extra[at..][0..3].* = .{ 1, sum, ir.Loc.gp(0) };
    _ = try f.append(end, .{ .op = .ret, .aux = at });
    try opt.cfg.analyze(&f, &s);

    var code: Code = try .init(&s, .sbpf3);
    try bpf.generate(&f, &s, .solana, &code.words);
    try code.load();
    const c = &(try s.take(Cpu, 1))[0];
    for ([_]u64{ 1, 2, 5, 13, 14, 15, 100 }) |k| {
        start(c);
        c.r[1] = k;
        var want: u64 = 0;
        // After k rounds the loop has shifted k - 1 times.
        for (0..n) |j| want = want *% 31 +% k *% (3 * ((j + k - 1) % n) + 1);
        var trace: u64 = 1;
        try std.testing.expectEqual(want, try execute(&code, c, .solana, &trace, 100_000));
    }
}

test "what a frame cannot hold is refused by name" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 20, .extra = 100, .slots = 40 });
    const b = try f.newBlock();
    const big = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(5000, 3) });
    const y = try f.append(b, .{ .op = .load, .ty = .i64, .a = big, .flags = .{ .@"volatile" = true } });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, y, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.cfg.analyze(&f, &s);
    var why: []const u8 = "";
    var conf: bpf.Config = .solana;
    conf.why = &why;
    var code: Code = try .init(&s, .sbpf3);
    try std.testing.expectError(error.Unsupported, bpf.generate(&f, &s, conf, &code.words));
    try std.testing.expect(std.mem.startsWith(u8, why, "more than 4096"));
}

/// A function that returns what `make` puts into its only block.
fn generated(s: *ir.Scratch, conf: bpf.Config, comptime make: fn (f: *ir.Func, b: ir.B) ir.Error!V) !Code {
    var f: ir.Func = try .init(s, .{ .insts = 400, .blocks = 20, .extra = 100, .slots = 40 });
    const b = try f.newBlock();
    const v = try make(&f, b);
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, v, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.cfg.analyze(&f, s);
    var code: Code = try .init(s, conf.isa);
    try bpf.generate(&f, s, conf, &code.words);
    return code;
}
test "a frame of any size, where the version has them" {
    const T = struct {
        fn make(f: *ir.Func, b: ir.B) ir.Error!V {
            const big = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(5000, 3) });
            return f.append(b, .{ .op = .load, .ty = .i64, .a = big, .flags = .{ .@"volatile" = true } });
        }
    };
    for ([_]u2{ 1, 2 }) |version| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        const code = try generated(&s, .sbpf(version), T.make);
        const m = try as.decode(code.words.w[0], 0, code.words.isa);
        try std.testing.expectEqual(as.M{ .op = .add, .d = as.fp, .imm = -5056 }, m);
    }
    var s: ir.Scratch = .{ .mem = &test_mem };
    try std.testing.expectError(error.Unsupported, generated(&s, .sbpf(0), T.make));
}
test "a constant that is called is the number of a function of the system" {
    const T = struct {
        fn make(f: *ir.Func, b: ir.B) ir.Error!V {
            const number = try f.append(b, .{ .op = .iconst, .ty = .i64, .imm = 14 });
            const c = try f.newExtra(ir.Call.words);
            const v = try f.append(b, .{ .op = .call, .ty = .i64, .a = number, .info = c });
            f.call(v).* = .{ .gp_clobber = bpf.clobbers, .sse_clobber = 0, .ret = .{ ir.Loc.gp(0), none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
            return v;
        }
    };
    var s: ir.Scratch = .{ .mem = &test_mem };
    const code = try generated(&s, .ebpf(3), T.make);
    try std.testing.expectEqual([8]u8{ 0x85, 0, 0, 0, 14, 0, 0, 0 }, as.bytes(code.words.w[0], false));
}
test "an atomic operation before version 3" {
    const T = struct {
        fn make(comptime used: bool) fn (f: *ir.Func, b: ir.B) ir.Error!V {
            return struct {
                fn run(f: *ir.Func, b: ir.B) ir.Error!V {
                    const p = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(1) });
                    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(2) });
                    const old = try f.append(b, .{ .op = .fetchadd, .ty = .i64, .a = p, .c = x });
                    return if (used) old else x;
                }
            }.run;
        }
    };
    var s: ir.Scratch = .{ .mem = &test_mem };
    const code = try generated(&s, .ebpf(1), T.make(false));
    const found = for (code.words.w[0..code.words.n]) |w| {
        if ((try as.decode(w, 0, code.words.isa)).op == .addmem) break true;
    } else false;
    try std.testing.expect(found);
    s = .{ .mem = &test_mem };
    try std.testing.expectError(error.Unsupported, generated(&s, .ebpf(1), T.make(true)));
}
