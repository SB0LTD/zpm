//! 32-bit x86 without the processor: the random functions of testing.sig, compiled by
//! x86_32.sig and run by a simulated machine of eight general registers, the flags, SSE2, the
//! x87 stack and a stack in memory. The result, the calls and the memory have to be those of
//! the function as it was written.

const std = @import("std");
const opt = @import("opt.sig");
const testing = @import("testing.sig");
const testing32 = @import("testing32.sig");
const ir = opt.ir;
const x86 = opt.x86_32;
const as = x86.as;
const Ty = ir.Ty;
const Loc = ir.Loc;
const V = ir.V;
const B = ir.B;
const none = ir.none;
const Val = testing.Val;
const Failure = testing.Failure;
const base = testing.base;
const nparams = testing.params.len;
const nargs = testing.callee_args;

/// Collects the instructions, and their bytes: each must have some.
pub const Program = struct {
    code: []as.M,
    n: usize = 0,
    labels: []u32,
    bytes: as.Code,

    pub fn init(s: *ir.Scratch, n: usize, blocks: usize) ir.Error!Program {
        return .{
            .code = try s.take(as.M, n),
            .labels = try s.fill(u32, blocks, none),
            .bytes = .{
                .b = try s.take(u8, 8 * n),
                .labels = try s.fill(u32, blocks, none),
                .jumps = try s.take(as.Code.Jump, n),
                .refs = try s.take(as.Ref, n),
            },
        };
    }
    pub fn label(p: *Program, b: B) ir.Error!void {
        p.labels[b] = @intCast(p.n);
        try p.bytes.label(b);
    }
    pub fn inst(p: *Program, m: as.M) ir.Error!void {
        if (p.n == p.code.len) return error.NoSpace;
        p.code[p.n] = m;
        p.n += 1;
        try p.bytes.inst(m);
    }
};

const Flags = struct { c: bool = false, z: bool = false, s: bool = false, o: bool = false, p: ?bool = null };

/// Symbols from here on are functions reached by their address.
const code_base = 0x4000_0000;
/// Returns its first argument, a double, on the x87 stack.
const float_callee = 90;

const Cpu = struct {
    r: [8]u32 = undefined,
    x: [8]Val = undefined,
    st: [8]f64 = undefined,
    ns: usize = 0,
    m: testing.Mem = .{},
    flags: ?Flags = null,
    syms: u32 = 0,

    fn addr(c: *const Cpu, x: as.Mem) i64 {
        var a: u32 = @bitCast(x.disp);
        if (x.sym != none) a +%= c.symbol(x.sym);
        if (x.base != as.no_reg) a +%= c.r[x.base];
        if (x.index != as.no_reg) a +%= c.r[x.index] << @intCast(x.scale);
        return a;
    }
    fn symbol(_: *const Cpu, n: u32) u32 {
        return if (n == 0) @intCast(base) else code_base + n;
    }
    fn reg(c: *const Cpu, g: u8, ty: Ty) Failure!u32 {
        if (g >= 8 or (ty == .i8 and g >= 4)) return error.BadRegister;
        return @truncate(testing.mask(.{ c.r[g], 0, 0, 0 }, ty)[0]);
    }
    /// A general operand, cut to its type.
    fn arg(c: *Cpu, x: as.Arg, ty: Ty) Failure!u32 {
        return switch (x) {
            .none => error.Unsupported,
            .reg => |g| c.reg(g, ty),
            .imm => |i| @truncate(testing.mask(.{ @bitCast(i), 0, 0, 0 }, ty)[0]),
            .mem => |y| @truncate((try c.m.load(c.addr(y), ty))[0]),
        };
    }
    fn vector(c: *Cpu, x: as.Arg, ty: Ty) Failure!Val {
        return switch (x) {
            .reg => |g| if (g >= as.vec and g < as.st0) c.x[g - as.vec] else error.BadRegister,
            .mem => |y| c.m.load(c.addr(y), ty),
            else => error.Unsupported,
        };
    }
    fn vec(c: *Cpu, g: u8) Failure!*Val {
        if (g < as.vec or g >= as.st0) return error.BadRegister;
        return &c.x[g - as.vec];
    }
    fn set(c: *Cpu, g: u8, ty: Ty, x: u32) Failure!void {
        if (g >= 8 or (ty == .i8 and g >= 4)) return error.BadRegister;
        c.r[g] = switch (ty) {
            .i32 => x,
            .i16 => (c.r[g] & 0xffff_0000) | (x & 0xffff),
            .i8 => (c.r[g] & 0xffff_ff00) | (x & 0xff),
            else => return error.Unsupported,
        };
    }
    fn holds(c: *const Cpu, cc: as.Cond) Failure!bool {
        const f = c.flags orelse return error.BadFlags;
        const n: u4 = @backingInt(cc);
        const yes = switch (n >> 1) {
            0 => f.o,
            1 => f.c,
            2 => f.z,
            3 => f.c or f.z,
            4 => f.s,
            5 => f.p orelse return error.BadFlags,
            6 => f.s != f.o,
            else => f.z or f.s != f.o,
        };
        return yes != (n & 1 == 1);
    }
    /// a + b + carry, or a - b - carry, with their flags.
    fn sum(c: *Cpu, ty: Ty, a: u32, b: u32, carry: bool, minus: bool) u32 {
        const bits = ty.bits();
        const x: i64 = a;
        const y: i64 = b;
        const k: i64 = @intFromBool(carry);
        const whole = if (minus) x - y - k else x + y + k;
        const sx = ir.signExtend(x, bits);
        const sy = ir.signExtend(y, bits);
        const signed = if (minus) sx - sy - k else sx + sy + k;
        const r = ir.zeroExtend(whole, bits);
        c.flags = .{ .c = whole != r, .z = r == 0, .s = ir.signExtend(whole, bits) < 0, .o = ir.signExtend(signed, bits) != signed };
        return @intCast(r);
    }
    fn logic(c: *Cpu, ty: Ty, x: u32) void {
        c.flags = .{ .z = x == 0, .s = ir.signExtend(x, ty.bits()) < 0 };
    }
    fn push(c: *Cpu, x: u32) Failure!void {
        c.r[as.esp] -%= 4;
        try c.m.store(c.r[as.esp], .i32, .{ x, 0, 0, 0 });
    }
    fn pop(c: *Cpu) Failure!u32 {
        const x = (try c.m.load(c.r[as.esp], .i32))[0];
        c.r[as.esp] +%= 4;
        return @truncate(x);
    }
    fn pair(c: *const Cpu, hi: u8, lo: u8) u64 {
        return c.r[lo] | (@as(u64, c.r[hi]) << 32);
    }
    /// What is under the stack belongs to whoever is called or interrupts.
    fn spoil(c: *Cpu, to: u32) void {
        const n = to -% @as(u32, @intCast(base));
        if (n > testing.globals and n <= testing.mem_size) @memset(c.m.b[testing.globals..n], 0xcc);
    }
};

/// How the tests' functions are called.
pub const Convention = struct {
    /// The first two general arguments are in ecx and edx.
    fast: bool = false,
    /// The callee takes its arguments off.
    pops: bool = false,

    const param_size = 44;
    const arg_size = 68;
    fn param(c: Convention, k: usize) u32 {
        if (c.fast and k < 2) return Loc.gp(if (k == 0) as.ecx else as.edx);
        return Loc.stack(([nparams]u32{ 0, 4, 8, 16, 20, 24, 32, 40 })[k]);
    }
    fn arg(c: Convention, k: usize) u32 {
        if (c.fast and (k == 1 or k == 3)) return Loc.gp(if (k == 1) as.ecx else as.edx);
        return Loc.stack(([nargs]u32{ 0, 8, 12, 20, 24, 32, 36, 40, 48, 56, 64 })[k]);
    }

    /// The function and its calls get these locations.
    fn give(c: Convention, f: *ir.Func, indirect: bool) !void {
        for (f.rpo[0..f.nr]) |b| {
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
                .param => {
                    const k = for (testing.params32, 0..) |p, k| {
                        if (p.loc == f.insts[v].aux) break k;
                    } else return error.TestUnexpectedResult;
                    f.insts[v].aux = c.param(k);
                },
                .call => {
                    const ar = f.args(v);
                    if (ar.len != 2 * nargs) return error.TestUnexpectedResult;
                    for (0..nargs) |k| ar[2 * k + 1] = c.arg(k);
                    f.call(v).* = .{
                        .gp_clobber = clobber,
                        .sse_clobber = 0xff,
                        .ret = .{ Loc.gp(as.eax), Loc.gp(as.edx) },
                        .stack_size = arg_size,
                        .noreturn_ = 0,
                        .pop = if (c.pops) arg_size else 0,
                        .nargs = nargs,
                    };
                    if (indirect) {
                        const to = try f.iconst(v, .i32, code_base + @as(i64, f.insts[v].aux));
                        f.insts[v].a = to;
                    }
                },
                else => {},
            };
        }
    }
};

const clobber = (1 << as.eax) | (1 << as.ecx) | (1 << as.edx);
const back = [2]u32{ Loc.gp(as.eax), Loc.gp(as.edx) };
const four = [6]u32{ Loc.stack(0), Loc.stack(4), Loc.stack(8), Loc.stack(12), none, none };
fn sym(s: testing32.Sym) u32 {
    return @backingInt(s);
}
pub const halves: ir.Halves = .{
    .pack = true,
    .ret_hi = Loc.gp(as.edx),
    .gp_clobber = clobber,
    .sse_clobber = 0xff,
    .udiv = .{ .sym = sym(.udiv), .args = four, .ret = back, .stack = 16 },
    .sdiv = .{ .sym = sym(.sdiv), .args = four, .ret = back, .stack = 16 },
    .urem = .{ .sym = sym(.urem), .args = four, .ret = back, .stack = 16 },
    .srem = .{ .sym = sym(.srem), .args = four, .ret = back, .stack = 16 },
    .from_f32 = .{ .sym = sym(.from_f32), .args = four, .ret = back, .stack = 4 },
    .from_f64 = .{ .sym = sym(.from_f64), .args = four, .ret = back, .stack = 8 },
};

fn library(c: *Cpu, s: u32) Failure!u64 {
    const at = c.r[as.esp];
    var w: [4]u32 = undefined;
    for (&w, 0..) |*x, k| x.* = @truncate((try c.m.load(at + 4 * @as(i64, @intCast(k)), .i32))[0]);
    // What does not fit is the least number here, as in the interpreter for x86.
    if (s == sym(.from_f32)) return testing.toInt(.i64, testing.toF(.f32, w[0]), false);
    if (s == sym(.from_f64)) return testing.toInt(.i64, testing.toF(.f64, w[0] | (@as(u64, w[1]) << 32)), false);
    return try testing32.library(&c.m, s, &w) orelse error.Unsupported;
}

pub const End = struct {
    out: testing.Outcome,
    top: ?f64,
    /// The function that it jumped to instead of returning, and what that one finds.
    to: ?u32 = null,
    entry: [8]u32 = @splat(0),
    r: [8]u32 = @splat(0),
    args: [4]u32 = @splat(0),
};
/// A jump out of the function whose return address is at `sp`.
fn jumped(c: *Cpu, to: u32, sp: u32, entry: *const [8]u32, trace: u64) Failure!End {
    if (to < code_base) return error.BadRegister;
    if (c.r[as.esp] != sp or c.ns != 0) return error.BadStack;
    for ([_]u8{ as.ebx, as.esi, as.edi, as.ebp }) |g| if (c.r[g] != entry[g]) return error.BadReturn;
    var end: End = .{
        .out = .{ .ret = 0, .trace = trace, .mem = c.m.b[0..testing.globals].* },
        .top = null,
        .to = to - code_base,
        .entry = entry.*,
        .r = c.r,
    };
    for (&end.args, 1..) |*x, k| x.* = @truncate((try c.m.load(sp + 4 * @as(i64, @intCast(k)), .i32))[0]);
    return end;
}

/// Runs the machine instructions.
pub fn simulate(p: *const Program, s: *ir.Scratch, conf: x86.Config, conv: Convention, in: testing.Inputs, budget: u32) (Failure || ir.Error)!End {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    c.* = .{};
    for (&c.r, 0..) |*x, i| x.* = 0xdead_0001 *% @as(u32, @intCast(2 * i + 3));
    for (&c.x, 0..) |*x, i| x.* = @splat(0xdead_0000_beef_0001 *% (i + 3));
    for (c.m.b[0..testing.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[testing.globals..], 0x55);
    // The return address at `sp`, stack arguments above.
    var sp: u32 = @intCast(base + testing.mem_size - 1024);
    if (conf.in_align < 16) sp -= conf.in_align;
    sp -= 4;
    const home = 0x1234_5678;
    try c.m.store(sp, .i32, .{ home, 0, 0, 0 });
    for (testing.params32, in, 0..) |q, x, k| {
        const l: Loc = @bitCast(conv.param(k));
        if (l.kind == .gp) c.r[l.n] = @truncate(x) else try c.m.store(sp + 4 + @as(i64, l.n), q.ty, .{ x, 0, 0, 0 });
    }
    c.r[as.esp] = sp;
    const entry = c.r;
    var trace: u64 = 1;
    var pc: usize = 0;
    var left = budget;
    while (true) {
        if (left == 0) return error.TooLong;
        if (pc == p.n) return error.BadReturn;
        left -= 1;
        const i = &p.code[pc];
        pc += 1;
        switch (i.op) {
            .mov => try c.set(i.d, .i32, try c.arg(i.b, .i32)),
            .store => try c.m.store(c.addr(i.b.mem), i.ty, .{ if (i.a == as.no_reg) @as(u64, @bitCast(i.imm)) else try c.reg(i.a, i.ty), 0, 0, 0 }),
            .lea => try c.set(i.d, .i32, @intCast(c.addr(i.b.mem))),
            .movzx => try c.set(i.d, .i32, try c.arg(i.b, i.from)),
            .movsx => try c.set(i.d, .i32, @truncate(@as(u64, @bitCast(ir.signExtend(try c.arg(i.b, i.from), i.from.bits()))))),
            .add, .adc, .sub, .sbb, .cmp, .@"and", .@"or", .xor, .@"test" => {
                const to_mem = i.d == as.no_reg;
                const x = if (to_mem) try c.arg(i.b, i.ty) else try c.reg(i.d, i.ty);
                const y: u32 = if (to_mem) @truncate(@as(u64, @bitCast(i.imm))) else try c.arg(i.b, i.ty);
                const carry = if (i.op == .adc or i.op == .sbb) try c.holds(.b) else false;
                const r = switch (i.op) {
                    .add, .adc => c.sum(i.ty, x, y, carry, false),
                    .sub, .sbb, .cmp => c.sum(i.ty, x, y, carry, true),
                    .@"and", .@"test" => x & y,
                    .@"or" => x | y,
                    else => x ^ y,
                };
                switch (i.op) {
                    .@"and", .@"or", .xor, .@"test" => c.logic(i.ty, r),
                    else => {},
                }
                if (i.op == .cmp or i.op == .@"test") continue;
                if (to_mem) try c.m.store(c.addr(i.b.mem), i.ty, .{ r, 0, 0, 0 }) else try c.set(i.d, i.ty, r);
            },
            .imul => {
                try c.set(i.d, .i32, try c.reg(i.d, .i32) *% try c.arg(i.b, .i32));
                c.flags = null;
            },
            .imul3 => {
                try c.set(i.d, .i32, try c.arg(i.b, .i32) *% @as(u32, @truncate(@as(u64, @bitCast(i.imm)))));
                c.flags = null;
            },
            .shl, .shr, .sar => {
                if (i.b == .reg and i.b.reg != as.ecx) return error.BadRegister;
                const k: u5 = @truncate(try c.arg(i.b, .i32));
                const x = try c.reg(i.d, .i32);
                try c.set(i.d, .i32, switch (i.op) {
                    .shl => x << k,
                    .shr => x >> k,
                    else => @bitCast(@as(i32, @bitCast(x)) >> k),
                });
                c.flags = null;
            },
            .neg => try c.set(i.d, .i32, c.sum(.i32, 0, try c.reg(i.d, .i32), false, true)),
            .not => try c.set(i.d, .i32, ~try c.reg(i.d, .i32)),
            .bswap => try c.set(i.d, .i32, @byteSwap(try c.reg(i.d, .i32))),
            .mul, .imul1 => {
                const y = try c.arg(i.b, .i32);
                const r: u64 = if (i.op == .mul) @as(u64, c.r[0]) * y else @bitCast(ir.signExtend(c.r[0], 32) * ir.signExtend(y, 32));
                c.r[as.eax] = @truncate(r);
                c.r[as.edx] = @truncate(r >> 32);
                c.flags = null;
            },
            .cdq => c.r[as.edx] = if (c.r[as.eax] >> 31 != 0) 0xffff_ffff else 0,
            .div, .idiv => {
                const y = try c.arg(i.b, .i32);
                const x = c.pair(as.edx, as.eax);
                if (y == 0) return error.Trap;
                if (i.op == .div) {
                    if (x / y > 0xffff_ffff) return error.Trap;
                    c.r[as.eax] = @intCast(x / y);
                    c.r[as.edx] = @intCast(x % y);
                } else {
                    const n: i64 = @bitCast(x);
                    const d = ir.signExtend(y, 32);
                    if (n == std.math.minInt(i64) and d == -1) return error.Trap;
                    const q = std.math.cast(i32, @divTrunc(n, d)) orelse return error.Trap;
                    c.r[as.eax] = @bitCast(q);
                    c.r[as.edx] = @bitCast(@as(i32, @intCast(@rem(n, d))));
                }
                c.flags = null;
            },
            .bsf, .bsr, .tzcnt, .lzcnt, .popcnt => {
                const x = try c.arg(i.b, .i32);
                // Nothing is said about bsf's and bsr's result for 0.
                try c.set(i.d, .i32, if (x == 0 and (i.op == .bsf or i.op == .bsr)) 0xbad0_0bad else switch (i.op) {
                    .bsf, .tzcnt => @ctz(x),
                    .bsr => 31 - @as(u32, @clz(x)),
                    .lzcnt => @clz(x),
                    else => @popCount(x),
                });
                c.flags = null;
            },
            .setcc => try c.set(i.d, .i8, @intFromBool(try c.holds(i.cc))),
            .cmov => {
                const x = try c.arg(i.b, .i32);
                if (try c.holds(i.cc)) try c.set(i.d, .i32, x);
            },
            .xchg => {
                const x = try c.reg(i.d, .i32);
                try c.set(i.d, .i32, try c.reg(i.a, .i32));
                try c.set(i.a, .i32, x);
            },
            .xchg_mem, .xadd_mem => {
                const at = c.addr(i.b.mem);
                const old: u32 = @truncate((try c.m.load(at, i.ty))[0]);
                const x = try c.reg(i.d, i.ty);
                try c.m.store(at, i.ty, .{ if (i.op == .xchg_mem) x else x +% old, 0, 0, 0 });
                try c.set(i.d, i.ty, old);
                if (i.op == .xadd_mem) c.flags = null;
            },
            .cas_mem => {
                const at = c.addr(i.b.mem);
                const old: u32 = @truncate((try c.m.load(at, i.ty))[0]);
                if (old == try c.reg(as.eax, i.ty)) try c.m.store(at, i.ty, .{ try c.reg(i.a, i.ty), 0, 0, 0 }) else try c.set(as.eax, i.ty, old);
                c.flags = null;
            },
            .cas8_mem, .xchg8_mem, .xadd8_mem => {
                const at = c.addr(i.b.mem);
                const old = (try c.m.load(at, .i64))[0];
                const same = old == c.pair(as.edx, as.eax);
                const new = if (i.op != .xadd8_mem) c.pair(as.ecx, as.ebx) else old +% (try c.m.load(c.addr(i.m2), .i64))[0];
                if (i.op != .cas8_mem or same) try c.m.store(at, .i64, .{ new, 0, 0, 0 });
                c.r[as.eax] = @truncate(old);
                c.r[as.edx] = @truncate(old >> 32);
                if (i.op == .xadd8_mem) {
                    c.r[as.ebx] = @truncate(new);
                    c.r[as.ecx] = @truncate(new >> 32);
                }
                c.flags = null;
            },
            .mfence => {},
            .push => try c.push(try c.arg(i.b, .i32)),
            .pop => {
                const x = try c.pop();
                // The address counts from where the stack pointer is now.
                if (i.b == .mem) try c.m.store(c.addr(i.b.mem), .i32, .{ x, 0, 0, 0 }) else if (i.b == .reg) try c.set(i.b.reg, .i32, x) else return error.Unsupported;
            },
            .probe => {
                const to = try c.reg(i.d, .i32);
                while (c.r[as.esp] != to) {
                    c.r[as.esp] -%= 4096;
                    _ = try c.m.load(c.r[as.esp], .i32);
                }
                c.flags = null;
            },
            .jmp => pc = p.labels[i.aux],
            .jcc => if (try c.holds(i.cc)) {
                pc = p.labels[i.aux];
            },
            .call_sym, .call => {
                const at = c.r[as.esp];
                if (at % conf.call_align != 0 or c.ns != 0) return error.BadStack;
                const to = if (i.op == .call_sym) i.aux else blk: {
                    const x = try c.arg(i.b, .i32);
                    if (x < code_base) return error.BadRegister;
                    break :blk x - code_base;
                };
                c.spoil(at);
                var r: u64 = undefined;
                var gone: u32 = 0;
                if (to == float_callee) {
                    c.st[0] = @bitCast((try c.m.load(at, .f64))[0]);
                    c.ns = 1;
                    r = 0xbad0_0001_bad0_0002;
                } else if (to >= sym(.udiv)) {
                    r = try library(c, to);
                } else {
                    var sum: u64 = to;
                    for (0..nargs) |k| {
                        const ty = testing.argument32(k).ty;
                        const l: Loc = @bitCast(conv.arg(k));
                        const x = if (l.kind == .gp) Val{ try c.reg(@intCast(l.n), ty), 0, 0, 0 } else try c.m.load(at + @as(i64, l.n), ty);
                        sum = testing.mix(sum, testing.mask(x, ty)[0], ty.size() == 8);
                    }
                    r = testing.callee(&c.m, &trace, sum);
                    if (conv.pops) gone = Convention.arg_size;
                    // The arguments are the callee's.
                    for (0..Convention.arg_size) |k| c.m.b[at - @as(u32, @intCast(base)) + k] = 0xee;
                }
                c.r[as.eax] = @truncate(r);
                c.r[as.edx] = @truncate(r >> 32);
                c.r[as.ecx] = 0xbad0_bad0;
                for (&c.x, 0..) |*x, g| x.* = @splat(0xbad0_bad0_bad0_bad0 +% g);
                c.r[as.esp] = at + gone;
                c.flags = null;
            },
            .jmp_sym => return jumped(c, code_base + i.aux, sp, &entry, trace),
            .jmp_reg => return jumped(c, try c.arg(i.b, .i32), sp, &entry, trace),
            .ret => {
                // With the address of another function right under its own return address.
                if (c.r[as.esp] == sp - 4 and i.imm == 0) return jumped(c, try c.pop(), sp, &entry, trace);
                if (c.r[as.esp] != sp or try c.pop() != home) return error.BadReturn;
                for ([_]u8{ as.ebx, as.esi, as.edi, as.ebp }) |g| if (c.r[g] != entry[g]) return error.BadReturn;
                if (i.imm != @as(i64, if (conv.pops) Convention.param_size else 0)) return error.BadReturn;
                if (c.ns > 1) return error.BadStack;
                return .{
                    .out = .{ .ret = c.pair(as.edx, as.eax), .trace = trace, .mem = c.m.b[0..testing.globals].* },
                    .top = if (c.ns == 1) c.st[0] else null,
                };
            },
            .ud2 => return error.Trap,
            .endbr => {},
            .sym => try c.set(i.d, .i32, c.symbol(i.aux) +% @as(u32, @truncate(@as(u64, @bitCast(i.imm))))),

            .fmov => (try c.vec(i.d)).* = try c.vector(i.b, i.ty),
            .fcmov => if (try c.holds(i.cc)) {
                (try c.vec(i.d)).* = try c.vector(i.b, i.ty);
            },
            .fload => (try c.vec(i.d)).* = try c.m.load(c.addr(i.b.mem), i.ty),
            .fstore => try c.m.store(c.addr(i.b.mem), i.ty, (try c.vec(i.a)).*),
            .movd => if (i.d != as.no_reg and i.d >= as.vec) {
                (try c.vec(i.d)).* = .{ try c.arg(i.b, .i32), 0, 0, 0 };
            } else try c.set(i.d, .i32, @truncate((try c.vec(i.a)).*[0])),
            .fand, .fxor => {
                const d = try c.vec(i.d);
                const y = try c.vector(i.b, i.ty);
                for (d, y) |*x, z| x.* = if (i.op == .fand) x.* & z else x.* ^ z;
                // The interpreter has one NaN.
                const z = testing.toF(i.ty, d[0]);
                if (z != z) d[0] = testing.fromF(i.ty, z);
            },
            .fcmp => {
                const x = testing.toF(i.ty, (try c.vec(i.d)).*[0]);
                const y = testing.toF(i.ty, (try c.vector(i.b, i.ty))[0]);
                const un = x != x or y != y;
                c.flags = .{ .c = un or x < y, .z = un or x == y, .p = un };
            },
            .fcmpeq, .fcmpne => {
                const d = try c.vec(i.d);
                const same = testing.toF(i.ty, d[0]) == testing.toF(i.ty, (try c.vector(i.b, i.ty))[0]);
                const all: u64 = if (same == (i.op == .fcmpeq)) ~@as(u64, 0) else 0;
                d[0] = if (i.ty == .f64) all else (d[0] & ~@as(u64, 0xffff_ffff)) | (all & 0xffff_ffff);
            },
            .cvt_int_float => {
                const x: f64 = @floatFromInt(ir.signExtend(try c.arg(i.b, .i32), 32));
                lower(try c.vec(i.d), i.ty, testing.fromF(i.ty, x));
            },
            .cvt_float_int => try c.set(i.d, .i32, @truncate(testing.toInt(.i32, testing.toF(i.from, (try c.vector(i.b, i.from))[0]), false))),
            .cvt_float => {
                const x = testing.toF(i.from, (try c.vector(i.b, i.from))[0]);
                lower(try c.vec(i.d), i.ty, testing.fromF(i.ty, x));
            },
            .vones => (try c.vec(i.d)).* = .{ ~@as(u64, 0), ~@as(u64, 0), 0, 0 },
            .vshl, .vshr => {
                const d = try c.vec(i.d);
                const k: u6 = @intCast(i.imm);
                for (d[0..2]) |*x| x.* = if (i.ty == .v2i64)
                    (if (i.op == .vshl) x.* << k else x.* >> k)
                else blk: {
                    const lo: u32 = @truncate(x.*);
                    const hi: u32 = @truncate(x.* >> 32);
                    const n: u5 = @intCast(i.imm);
                    break :blk if (i.op == .vshl) (lo << n) | (@as(u64, hi << n) << 32) else (lo >> n) | (@as(u64, hi >> n) << 32);
                };
            },
            .interleave => {
                if (i.ty != .v4i32) return error.Unsupported;
                const d = try c.vec(i.d);
                const y = try c.vector(i.b, i.ty);
                {
                const x = d[0];
                d.* = .{ (x & 0xffff_ffff) | (y[0] << 32), (x >> 32) | ((y[0] >> 32) << 32), 0, 0 };
            }
            },
            .shuffle => {
                const y = try c.vector(i.b, i.ty);
                const w = [4]u32{ @truncate(y[0]), @truncate(y[0] >> 32), @truncate(y[1]), @truncate(y[1] >> 32) };
                var x: [4]u64 = undefined;
                for (&x, 0..) |*q, k| q.* = w[@intCast((@as(u64, @bitCast(i.imm)) >> @intCast(2 * k)) & 3)];
                (try c.vec(i.d)).* = .{ x[0] | (x[1] << 32), x[2] | (x[3] << 32), 0, 0 };
            },
            .fsqrt => lower(try c.vec(i.d), i.ty, (try testing.alu(.fsqrt, i.ty, try c.vector(i.b, i.ty), testing.zero, testing.zero))[0]),
            .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax => {
                const op: ir.Op = switch (i.op) {
                    .fadd => .fadd,
                    .fsub => .fsub,
                    .fmul => .fmul,
                    .fdiv => .fdiv,
                    .fmin => .fmin,
                    else => .fmax,
                };
                const d = try c.vec(i.d);
                lower(d, i.ty, (try testing.alu(op, i.ty, d.*, try c.vector(i.b, i.ty), testing.zero))[0]);
            },
            .fld => {
                if (c.ns == c.st.len) return error.BadStack;
                // Only the top is ever used.
                if (c.ns != 0) return error.BadStack;
                const at = c.addr(i.b.mem);
                c.st[0] = if (i.ty == .void) blk: {
                    // 80 bits; a double is enough for the tests.
                    const x: u80 = (try c.m.load(at, .i64))[0];
                    const y: u80 = (try c.m.load(at + 8, .i16))[0] & 0xffff;
                    break :blk @floatCast(@as(f80, @bitCast(x | (y << 64))));
                } else testing.toF(i.ty, (try c.m.load(at, i.ty))[0]);
                c.ns = 1;
            },
            .fstp => {
                if (c.ns == 0) return error.BadStack;
                c.ns -= 1;
                if (i.b == .none) continue;
                const at = c.addr(i.b.mem);
                if (i.ty == .void) {
                    const x: u80 = @bitCast(@as(f80, c.st[0]));
                    try c.m.store(at, .i64, .{ @truncate(x), 0, 0, 0 });
                    try c.m.store(at + 8, .i16, .{ @intCast(x >> 64), 0, 0, 0 });
                } else try c.m.store(at, i.ty, .{ testing.fromF(i.ty, c.st[0]), 0, 0, 0 });
            },
            else => return error.Unsupported,
        }
    }
}
/// A scalar result: what is above it stays.
fn lower(d: *Val, ty: Ty, x: u64) void {
    d[0] = if (ty == .f32) (d[0] & ~@as(u64, 0xffff_ffff)) | (x & 0xffff_ffff) else x;
}

const Watch = struct {
    f: *ir.Func,
    s: *ir.Scratch,
    in: []const testing.Inputs,
    want: []const testing.Outcome,
    stats: *testing.Stats,

    pub fn after(t: @This(), name: []const u8) !void {
        t.stats.pass = name;
        for (t.in, t.want) |x, o| {
            const got = try testing.interpret(t.f, t.s, x, 2_000_000, false);
            if (!std.meta.eql(got, o)) return error.WrongAfterPass;
        }
    }
};

/// One seed: a random function in one of the conventions and with some of the extensions.
pub fn check(mem: []align(16) u8, seed: u64, stats: *testing.Stats, w: ?*std.Io.Writer) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 200000, .blocks = 2000, .extra = 200000, .slots = 8000 });
    f.ptr = .i32;
    f.halves = &halves;
    var g: testing.Gen = .{ .f = &f, .r = r, .big = seed % 3 == 0, .ptr = .i32 };
    try g.run();
    try opt.cfg.analyze(&f, &s);
    var in: [3]testing.Inputs = undefined;
    var want: [3]testing.Outcome = undefined;
    for (&in, &want, 0..) |*x, *o, k| {
        x.* = .{ @bitCast(base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, @floatFromInt(r.int(i8))))), @bitCast(@as(f64, @floatFromInt(r.int(i16))) / 3), r.int(u64), r.int(u32) };
        if (k == 1) x[1] = 3;
        o.* = testing.interpret(&f, &s, x.*, 400_000, false) catch |e| switch (e) {
            error.TooLong, error.Trap => {
                stats.skipped += 1;
                return;
            },
            else => return e,
        };
    }
    try opt.optimizeWith(&f, &s, .{ .bytes = 0 }, Watch{ .f = &f, .s = &s, .in = &in, .want = &want, .stats = stats });
    stats.pass = "code generation";
    const conv: Convention = .{ .fast = seed % 4 >= 2, .pops = seed % 2 == 1 };
    try conv.give(&f, r.boolean());
    const more = r.boolean();
    const windows = r.boolean();
    const conf: x86.Config = .{
        .sse41 = more,
        .popcnt = more,
        .lzcnt = more,
        .bmi = more,
        .landing = more,
        .twice = more,
        .in_align = if (windows) 4 else 16,
        .call_align = if (windows) 4 else 16,
        .pop = if (conv.pops) Convention.param_size else 0,
    };
    var p: Program = try .init(&s, 200000, 6000);
    _ = x86.generate(&f, &s, conf, &p) catch |e| {
        if (w) |x| try opt.print.write(&f, x);
        return e;
    };
    try p.bytes.finish();
    if (w) |x| {
        try opt.print.write(&f, x);
        for (p.code[0..p.n], 0..) |m, k| {
            for (p.labels, 0..) |l, b| if (l == k) try x.print("b{d}:\n", .{b});
            try x.print("  {d}: {s}.{s} {s} d={d} a={d} b={any} imm={d} aux={d}\n", .{ k, @tagName(m.op), @tagName(m.ty), @tagName(m.cc), m.d, m.a, m.b, m.imm, @as(i32, @bitCast(m.aux)) });
        }
        try x.flush();
    }
    stats.pass = "the machine";
    for (in, want) |x, o| {
        const got = try simulate(&p, &s, conf, conv, x, 8_000_000);
        if (!std.meta.eql(got.out, o)) return error.WrongMachineCode;
    }
    stats.ran += 1;
}

var test_mem: [128 << 20]u8 align(16) = undefined;

test "random functions on a simulated 32-bit x86" {
    var st: testing.Stats = .{};
    for (0..600) |seed| check(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} in {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 400);
}

/// The function `body` makes, compiled and run once.
fn runOne(comptime body: fn (f: *ir.Func, b: B) anyerror!void, conf: x86.Config, in: testing.Inputs) !End {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 20, .extra = 2000, .slots = 60 });
    f.ptr = .i32;
    f.halves = &halves;
    const b = try f.newBlock();
    try body(&f, b);
    try opt.cfg.analyze(&f, &s);
    var p: Program = try .init(&s, 4000, 100);
    _ = try x86.generate(&f, &s, conf, &p);
    try p.bytes.finish();
    return simulate(&p, &s, conf, .{}, in, 10000);
}
fn give(f: *ir.Func, b: B, x: V, loc: u32) !void {
    const at = try f.newExtra(3);
    f.extra[at..][0..3].* = .{ 1, x, loc };
    _ = try f.append(b, .{ .op = .ret, .aux = at });
}
fn callFloat(f: *ir.Func, b: B, x: V) !V {
    const at = try f.newExtra(ir.Call.words + 2);
    const v = try f.append(b, .{ .op = .call, .ty = .f64, .aux = float_callee, .info = at });
    f.call(v).* = .{ .gp_clobber = clobber, .sse_clobber = 0xff, .ret = .{ x86.top, none }, .stack_size = 8, .noreturn_ = 0, .nargs = 1 };
    f.args(v)[0..2].* = .{ x, Loc.stack(0) };
    f.has_call = true;
    return v;
}

test "floats go back on the x87 stack" {
    const T = struct {
        fn body(f: *ir.Func, b: B) anyerror!void {
            const x = try f.append(b, .{ .op = .param, .ty = .f64, .aux = Loc.stack(24) });
            const y = try callFloat(f, b, x);
            // One whose result nobody wants still has to leave the stack.
            _ = try callFloat(f, b, y);
            const z = try callFloat(f, b, y);
            try give(f, b, try f.append(b, .{ .op = .fadd, .ty = .f64, .a = y, .b = z }), x86.top);
        }
    };
    const end = try runOne(T.body, .{}, .{ @bitCast(base), 0, 0, 0, 0, @bitCast(@as(f64, 1.25)), 0, 0 });
    try std.testing.expectEqual(@as(?f64, 2.5), end.top);
}

test "80 bits go through the x87 stack from slot to slot" {
    const T = struct {
        fn body(f: *ir.Func, b: B) anyerror!void {
            const x = try f.append(b, .{ .op = .param, .ty = .f64, .aux = Loc.stack(24) });
            const slot = try f.newSlot(16, 2);
            const to = try f.append(b, .{ .op = .slot, .ty = .i32, .aux = slot });
            const at = try f.newExtra(ir.Call.words + 4);
            const v = try f.append(b, .{ .op = .call, .ty = .void, .aux = float_callee, .info = at });
            f.call(v).* = .{ .gp_clobber = clobber, .sse_clobber = 0xff, .ret = .{ none, none }, .stack_size = 8, .noreturn_ = 0, .nargs = 2 };
            f.args(v)[0..4].* = .{ x, Loc.stack(0), to, x86.top80 };
            f.has_call = true;
            try give(f, b, to, x86.top80);
        }
    };
    const end = try runOne(T.body, .{}, .{ @bitCast(base), 0, 0, 0, 0, @bitCast(@as(f64, -1.25)), 0, 0 });
    try std.testing.expectEqual(@as(?f64, -1.25), end.top);
}

test "the second half of a result has a place of its own" {
    const T = struct {
        fn body(f: *ir.Func, b: B) anyerror!void {
            const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = Loc.stack(8) });
            const one = try f.append(b, .{ .op = .iconst, .ty = .i64, .imm = 1 });
            const at = try f.newExtra(ir.Call.words + 4);
            const v = try f.append(b, .{ .op = .call, .ty = .i64, .aux = sym(.udiv), .info = at });
            f.call(v).* = .{ .gp_clobber = clobber, .sse_clobber = 0xff, .ret = .{ Loc.gp(as.eax), none }, .stack_size = 16, .noreturn_ = 0, .nargs = 2 };
            f.args(v)[0..4].* = .{ x, Loc.stack(0), one, Loc.stack(8) };
            f.has_call = true;
            try give(f, b, v, Loc.gp(as.eax));
        }
    };
    const x: u64 = 0x8765_4321_9abc_def1;
    const end = try runOne(T.body, .{}, .{ @bitCast(base), 0, x, 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(x, end.out.ret);
}

test "a tail call gives its frame back and jumps" {
    const T = struct {
        fn Of(comptime target: enum { known, table, value }, comptime registers: usize) type {
            return struct {
                fn body(f: *ir.Func, b: B) anyerror!void {
                    const p = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.stack(0) });
                    const q = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.stack(4) });
                    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = Loc.stack(8) });
                    const y = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(as.eax) });
                    const z = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(as.edx) });
                    // Something in the frame.
                    const slot = try f.newSlot(8, 3);
                    f.slots[slot].keep = true;
                    const at = try f.append(b, .{ .op = .slot, .ty = .i32, .aux = slot });
                    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = at, .c = x, .flags = .{ .@"volatile" = true } });
                    // The halves of x go one place down, and what was there above them.
                    const all = [_]u32{ x, Loc.stack(4), q, Loc.stack(12), z, Loc.gp(as.eax), y, Loc.gp(as.edx), q, Loc.gp(as.ecx) };
                    const n = 2 + registers;
                    const more = @intFromBool(target == .value);
                    const e = try f.newExtra(@intCast(1 + 2 * (n + more)));
                    f.extra[e] = @intCast(n + more);
                    @memcpy(f.extra[e + 1 ..][0 .. 2 * n], all[0 .. 2 * n]);
                    if (target == .value) f.extra[e + 1 + 2 * n ..][0..2].* = .{ p, x86.tail };
                    _ = try f.append(b, .{ .op = .ret, .aux = e, .imm = if (target == .value) 2 else 1, .info = if (target == .value) none else 5 });
                }
            };
        }
    };
    const x: u64 = 0x8765_4321_9abc_def1;
    const in: testing.Inputs = .{ code_base + 5, 77, x, 0, 0, 0, 0, 0 };
    const how: [6]as.How = @splat(.got);
    inline for (.{ .known, .table, .value }) |target| inline for (.{ 2, 3 }) |registers| for ([_]u32{ 16, 4 }) |in_align| {
        const conf: x86.Config = .{ .in_align = in_align, .how = if (target == .table) &how else &.{} };
        const end = try runOne(T.Of(target, registers).body, conf, in);
        try std.testing.expectEqual(5, end.to.?);
        try std.testing.expectEqual(end.entry[as.edx], end.r[as.eax]);
        try std.testing.expectEqual(end.entry[as.eax], end.r[as.edx]);
        if (registers == 3) try std.testing.expectEqual(77, end.r[as.ecx]);
        try std.testing.expectEqual([4]u32{ code_base + 5, 0x9abc_def1, 0x8765_4321, 77 }, end.args);
    };
}

test "a naked function has nothing around its body" {
    const T = struct {
        fn body(f: *ir.Func, b: B) anyerror!void {
            _ = try f.append(b, .{ .op = .trap });
        }
        fn calls(f: *ir.Func, b: B) anyerror!void {
            const at = try f.newExtra(ir.Call.words);
            const v = try f.append(b, .{ .op = .call, .ty = .void, .aux = float_callee, .info = at });
            f.call(v).* = .{ .gp_clobber = clobber, .sse_clobber = 0xff, .ret = .{ none, none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
            f.has_call = true;
            _ = try f.append(b, .{ .op = .trap });
        }
        fn leaves(f: *ir.Func, b: B) anyerror!void {
            try give(f, b, try f.append(b, .{ .op = .iconst, .ty = .i32, .imm = 1 }), Loc.gp(as.eax));
        }
    };
    const in: testing.Inputs = @splat(0);
    try std.testing.expectError(error.Trap, runOne(T.body, .{ .naked = true }, in));
    // What it calls, which is inline assembly, finds the stack as it was: not aligned for a call.
    try std.testing.expectError(error.BadStack, runOne(T.calls, .{ .naked = true }, in));
    try std.testing.expectError(error.Unsupported, runOne(T.leaves, .{ .naked = true }, in));
}

test "atomics on 8 bytes" {
    const T = struct {
        fn body(f: *ir.Func, b: B) anyerror!void {
            const p = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.stack(0) });
            const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = Loc.stack(8) });
            const order: ir.Flags = .{ .ordered = true };
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = p, .c = x, .flags = order });
            // x, then 2x
            const y = try f.append(b, .{ .op = .fetchadd, .ty = .i64, .a = p, .c = x, .flags = order });
            const w = try f.append(b, .{ .op = .load, .ty = .i64, .a = p, .flags = order });
            // Not what is expected: stays 2x.
            const n = try f.append(b, .{ .op = .cas, .ty = .i64, .a = p, .b = y, .c = y, .flags = order });
            // As expected: 1.
            const one = try f.append(b, .{ .op = .iconst, .ty = .i64, .imm = 1 });
            const m = try f.append(b, .{ .op = .cas, .ty = .i64, .a = p, .b = one, .c = w, .flags = order });
            const l = try f.append(b, .{ .op = .swap, .ty = .i64, .a = p, .c = x, .flags = order });
            var r = try f.append(b, .{ .op = .add, .ty = .i64, .a = y, .b = w });
            r = try f.append(b, .{ .op = .add, .ty = .i64, .a = r, .b = n });
            r = try f.append(b, .{ .op = .add, .ty = .i64, .a = r, .b = m });
            try give(f, b, try f.append(b, .{ .op = .add, .ty = .i64, .a = r, .b = l }), Loc.gp(0));
        }
    };
    const x: u64 = 0x8765_4321_9abc_def1;
    const end = try runOne(T.body, .{}, .{ @bitCast(base), 0, x, 0, 0, 0, 0, 0 });
    // x + 2x + 2x + 2x + 1
    try std.testing.expectEqual(7 *% x +% 1, end.out.ret);
    try std.testing.expectEqual(x, std.mem.readInt(u64, end.out.mem[0..8], .little));
}

test "a function that needs more than SSE2 is refused" {
    const T = struct {
        fn body(f: *ir.Func, b: B) anyerror!void {
            const x = try f.append(b, .{ .op = .param, .ty = .f64, .aux = Loc.stack(24) });
            try give(f, b, try f.append(b, .{ .op = .fround, .ty = .f64, .a = x, .imm = 1 }), x86.top);
        }
    };
    const in: testing.Inputs = @splat(0);
    var what: ir.Op = .nop;
    try std.testing.expectError(error.Unsupported, runOne(T.body, .{ .refused = &what }, in));
    try std.testing.expectEqual(ir.Op.fround, what);
    var some = in;
    some[5] = @bitCast(@as(f64, 1.5));
    // The simulated processor has no roundsd: that it was asked for is enough.
    try std.testing.expectError(error.Unsupported, runOne(T.body, .{ .sse41 = true }, some));
}
