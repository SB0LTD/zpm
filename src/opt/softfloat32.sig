//! Floats on an ARM processor without the registers for them, or with registers for 32-bit
//! floats only: they become integers of their size, and arithmetic becomes calls of the
//! library functions that ARM's run-time standard (RTABI) names. Runs before split64.sig.
//!
//! What stays a float are values that a calling convention puts in a float register; they are
//! turned into integers, or from integers, right there.

const std = @import("std");
const ir = @import("ir.sig");
const Func = ir.Func;
const Error = ir.Error;
const Inst = ir.Inst;
const Ty = ir.Ty;
const Loc = ir.Loc;
const V = ir.V;
const none = ir.none;

/// The functions; `f` for 32 bits, `d` for 64.
pub const Fn = enum(u8) {
    fadd, // __aeabi_fadd
    fsub,
    fmul,
    fdiv,
    fcmpeq, // __aeabi_fcmpeq: 1 or 0
    fcmplt,
    fcmple,
    fcmpgt,
    fcmpge,
    f2iz, // __aeabi_f2iz
    f2lz,
    f2d,
    i2f,
    l2f,
    fsqrt, // sqrtf, as C calls it
    dadd,
    dsub,
    dmul,
    ddiv,
    dcmpeq,
    dcmplt,
    dcmple,
    dcmpgt,
    dcmpge,
    d2iz,
    d2lz,
    d2f,
    i2d,
    l2d,
    dsqrt, // sqrt
    // Not in the standard. Where there is one it is used, else bits and comparisons do it.
    fneg,
    fabs,
    fmin,
    fmax,
    dneg,
    dabs,
    dmin,
    dmax,

    pub const count = std.enums.values(Fn).len;
};

pub const Lib = struct {
    /// The caller's symbols, by `Fn`.
    syms: [Fn.count]u32 = @splat(none),
    /// Registers a library function may change.
    gp_clobber: u32,
    sse_clobber: u32 = 0,
    /// The processor computes with 32-bit floats itself.
    single: bool = false,
    /// C functions take floats in float registers.
    hard: bool = false,
};

/// Needs cfg.analyze, and changes no block.
pub fn run(f: *Func, lib: *const Lib) Error!void {
    if (f.ptr != .i32) return error.Unsupported;
    const p: Soft = .{ .f = f, .lib = lib };
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            try p.one(v);
            v = nx;
        }
    }
}

const Soft = struct {
    f: *Func,
    lib: *const Lib,

    /// The integer that stands for a float of type `ty`; null: it stays.
    fn as(p: *const Soft, ty: Ty) ?Ty {
        if (ty == .f64) return .i64;
        return if (ty == .f32 and !p.lib.single) .i32 else null;
    }

    /// `v` becomes the call of `what`, its result of type `ty`.
    fn call(p: *const Soft, v: V, what: Fn, args: []const V, ty: Ty) Error!void {
        const f = p.f;
        const sym = p.lib.syms[@backingInt(what)];
        if (sym == none) return error.Unsupported;
        const n: u32 = @intCast(args.len);
        const at = try f.newExtra(ir.Call.words + 2 * n);
        const i = &f.insts[v];
        i.* = .{ .op = .call, .ty = ty, .aux = sym, .info = at, .loc = i.loc, .block = i.block, .prev = i.prev, .next = i.next };
        f.call(v).* = .{
            .gp_clobber = p.lib.gp_clobber,
            .sse_clobber = p.lib.sse_clobber,
            .ret = .{ Loc.gp(0), if (ty == .i64 and !f.big) Loc.gp(1) else none },
            .stack_size = 0,
            .noreturn_ = 0,
            .nargs = n,
        };
        var g: u32 = 0;
        for (args, 0..) |x, k| {
            f.args(v)[2 * k] = x;
            f.args(v)[2 * k + 1] = Loc.gp(g);
            g += if (f.typeOf(x) == .i64) 2 else 1;
        }
        f.has_call = true;
    }
    fn has(p: *const Soft, what: Fn) bool {
        return p.lib.syms[@backingInt(what)] != none;
    }
    /// The function for the size of `ty`.
    fn of(ty: Ty, single: Fn, double: Fn) Fn {
        return if (ty == .f32) single else double;
    }
    /// `x`, a 32-bit float that the processor knows, in a general register.
    fn general(p: *const Soft, at: V, x: V) Error!V {
        if (p.f.typeOf(x) != .f32) return x;
        return p.f.before(at, .{ .op = .bitcast, .ty = .i32, .from = .f32, .a = x });
    }
    /// `v` is a call whose i32 is a 32-bit float; for a processor that knows them, one in its register.
    fn floated(p: *const Soft, v: V) Error!void {
        if (!p.lib.single) return;
        const f = p.f;
        const c = try f.make(f.insts[v]);
        // The call goes in front of its old name.
        f.insts[c].block = none;
        f.insts[c].prev = none;
        f.insts[c].next = none;
        f.linkBefore(v, c);
        const i = &f.insts[v];
        i.* = .{ .op = .bitcast, .ty = .f32, .from = .i32, .a = c, .loc = i.loc, .block = i.block, .prev = i.prev, .next = i.next };
    }

    fn one(p: *const Soft, v: V) Error!void {
        const f = p.f;
        const i = f.insts[v];
        const j = &f.insts[v];
        const to = p.as(i.ty);
        switch (i.op) {
            .param => if (to) |t| {
                const loc: Loc = @bitCast(i.aux);
                if (loc.kind != .sse) {
                    j.ty = t;
                    return;
                }
                if (!p.lib.single) return error.Unsupported;
                // It arrives in a float register.
                const x = try f.before(v, i);
                f.insts[v] = .{ .op = .bitcast, .ty = t, .from = i.ty, .a = x, .loc = i.loc, .block = i.block, .prev = x, .next = f.insts[v].next };
            },
            .iconst => if (to) |t| {
                j.ty = t;
                j.imm = ir.signExtend(i.imm, t.bits());
            },
            .phi, .select, .load, .store, .copy, .reload => if (to) |t| {
                j.ty = t;
            },
            .fadd, .fsub, .fmul, .fdiv => if (to) |t| {
                if (i.b == none) return error.Unsupported;
                return p.call(v, switch (i.op) {
                    .fadd => of(i.ty, .fadd, .dadd),
                    .fsub => of(i.ty, .fsub, .dsub),
                    .fmul => of(i.ty, .fmul, .dmul),
                    else => of(i.ty, .fdiv, .ddiv),
                }, &.{ i.a, i.b }, t);
            },
            .fmin, .fmax => if (to) |t| {
                const min = i.op == .fmin;
                const whole = if (min) of(i.ty, .fmin, .dmin) else of(i.ty, .fmax, .dmax);
                if (p.has(whole)) return p.call(v, whole, &.{ i.a, i.b }, t);
                const c = try f.before(v, .{});
                try p.call(c, if (min) of(i.ty, .fcmplt, .dcmplt) else of(i.ty, .fcmpgt, .dcmpgt), &.{ i.a, i.b }, .i32);
                const ok = try f.before(v, .{ .op = .icmp, .ty = .i32, .cc = .ne, .a = c, .imm = 0 });
                j.op = .select;
                j.ty = t;
                j.a = ok;
                j.b = i.a;
                j.c = i.b;
            },
            .fneg, .fabs => if (to) |t| {
                const neg = i.op == .fneg;
                const whole = if (neg) of(i.ty, .fneg, .dneg) else of(i.ty, .fabs, .dabs);
                if (p.has(whole)) return p.call(v, whole, &.{i.a}, t);
                const sign = @as(i64, 1) << @intCast(t.bits() - 1);
                j.op = if (neg) .xor else .@"and";
                j.ty = t;
                j.imm = ir.signExtend(if (neg) sign else ~sign, t.bits());
                j.flags = .{};
            },
            .fsqrt => if (to) |t| {
                const what = of(i.ty, .fsqrt, .dsqrt);
                if (!p.lib.hard) return p.call(v, what, &.{i.a}, t);
                // A C function with a 64-bit float in a register.
                const x = try f.before(v, .{ .op = .bitcast, .ty = .f64, .from = .i64, .a = i.a });
                const c = try f.before(v, .{});
                try p.call(c, what, &.{x}, .f64);
                f.args(c)[1] = Loc.sse(0);
                f.call(c).ret = .{ Loc.sse(0), none };
                f.insts[v] = .{ .op = .bitcast, .ty = t, .from = .f64, .a = c, .loc = i.loc, .block = i.block, .prev = c, .next = f.insts[v].next };
            },
            .fcmp => if (p.as(i.ty) != null) {
                if (i.b == none) return error.Unsupported;
                const c = try f.before(v, .{});
                try p.call(c, switch (i.cc) {
                    .eq, .ne => of(i.ty, .fcmpeq, .dcmpeq),
                    .ult => of(i.ty, .fcmplt, .dcmplt),
                    .ule => of(i.ty, .fcmple, .dcmple),
                    .ugt => of(i.ty, .fcmpgt, .dcmpgt),
                    .uge => of(i.ty, .fcmpge, .dcmpge),
                    else => return error.Unsupported,
                }, &.{ i.a, i.b }, .i32);
                j.op = .icmp;
                j.ty = .i32;
                j.cc = if (i.cc == .ne) .eq else .ne;
                j.a = c;
                j.b = none;
                j.imm = 0;
                j.flags = .{};
            },
            .sitofp => {
                const wide = i.from == .i64;
                if (to == null and !wide) return; // the processor does it
                if (!wide and i.from != .i32) return error.Unsupported;
                try p.call(v, if (wide) of(i.ty, .l2f, .l2d) else of(i.ty, .i2f, .i2d), &.{i.a}, if (i.ty == .f32) .i32 else .i64);
                if (i.ty == .f32) try p.floated(v);
            },
            .fptosi => {
                const wide = i.ty == .i64;
                if (p.as(i.from) == null and !wide) return;
                const x = try p.general(v, i.a);
                const what = if (wide) of(i.from, .f2lz, .d2lz) else of(i.from, .f2iz, .d2iz);
                if (wide or i.ty == .i32) return p.call(v, what, &.{x}, i.ty);
                const c = try f.before(v, .{});
                try p.call(c, what, &.{x}, .i32);
                j.op = .trunc;
                j.from = .i32;
                j.a = c;
            },
            .fpext => {
                if (i.ty != .f64 or i.from != .f32) return error.Unsupported;
                return p.call(v, .f2d, &.{try p.general(v, i.a)}, .i64);
            },
            .fptrunc => {
                if (i.ty != .f32 or i.from != .f64) return error.Unsupported;
                try p.call(v, .d2f, &.{i.a}, .i32);
                try p.floated(v);
            },
            .bitcast => {
                const from = p.as(i.from) orelse i.from;
                const ty = to orelse i.ty;
                j.from = from;
                j.ty = ty;
                if (from == ty) j.op = .copy;
            },
            .call, .callres => {
                if (i.op == .call) try p.sent(v, f.args(v));
                const t = to orelse return;
                const c = f.call(if (i.op == .call) v else i.a);
                const loc: Loc = @bitCast(c.place(if (i.op == .call) 0 else 1 + @as(usize, @intCast(i.imm))));
                if (loc.kind != .sse) {
                    f.insts[v].ty = t;
                    return;
                }
                if (!p.lib.single) return error.Unsupported;
                // The result stays where it arrives; its users read an integer.
                const x = try f.make(.{ .op = .bitcast, .ty = t, .from = i.ty, .a = v, .loc = i.loc });
                p.rename(v, x);
                var after = v;
                while (f.insts[after].next != none and f.insts[f.insts[after].next].op == .callres) after = f.insts[after].next;
                f.linkAfter(after, x);
            },
            .ret => try p.sent(v, f.rets(v)),
            .fma, .fround => if (to != null) return error.Unsupported,
            else => if (to != null or i.ty.isVec() or i.from.isVec()) return error.Unsupported,
        }
    }

    /// Values that go where a convention says. They are integers by now: each is made before it is used.
    fn sent(p: *const Soft, v: V, pairs: []u32) Error!void {
        var k: usize = 0;
        while (k < pairs.len) : (k += 2) {
            const x = pairs[k];
            const loc: Loc = @bitCast(pairs[k + 1]);
            if (loc.kind != .sse) continue;
            if (!p.lib.single) return error.Unsupported;
            const from = p.f.typeOf(x);
            if (from != .i64) continue;
            pairs[k] = try p.f.before(v, .{ .op = .bitcast, .ty = .f64, .from = from, .a = x });
        }
    }
    /// Everybody but `to` itself reads `to` for `from`.
    fn rename(p: *const Soft, from: V, to: V) void {
        const f = p.f;
        for (f.rpo[0..f.nr]) |b| {
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                if (f.insts[v].op == .callres) continue; // names the call
                var k: u32 = 0;
                while (f.operand(v, k)) |x| : (k += 1) if (x.* == from) {
                    x.* = to;
                };
            }
        }
    }
};
