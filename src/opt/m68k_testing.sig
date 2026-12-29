//! The random functions of testing.sig on a simulated 68020: every register and flag, words that
//! overlap, the stack that instructions push to, and floats of 80 bits.

const std = @import("std");
const opt = @import("opt.sig");
const t = @import("testing.sig");
const t32 = @import("testing32.sig");
const ir = opt.ir;
const m68k = opt.m68k;
const as = m68k.as;
const Ty = ir.Ty;
const B = ir.B;
const none = ir.none;
const Failure = t.Failure;

/// d0-d3, a0-a2 and fp0-fp3.
const gp_clobber: u32 = 0x070f;
const sse_clobber: u32 = 0x0f;
/// C's: d0, d1, a0, a1, fp0 and fp1.
const c_gp: u32 = 0x0303;
const c_sse: u32 = 0x03;

/// Where testing.sig puts parameters, as registers of this machine.
fn parameter(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return switch (l.kind) {
        .stack => loc,
        .sse => ir.Loc.sse(@as(u32, l.n) * 2),
        .gp => ir.Loc.gp(([_]u32{ 8, 10, 2, 3 })[l.n]),
    };
}
/// And the arguments of its calls.
fn argument(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return switch (l.kind) {
        .stack => loc,
        .sse => ir.Loc.sse(@as(u32, l.n) * 2),
        .gp => ir.Loc.gp(([_]u32{ 2, 3, 8, 0 })[l.n]),
    };
}
/// The two results: d2 and d3.
fn result(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return if (loc == none) none else ir.Loc.gp(if (l.n == 0) 2 else 3);
}
fn conventions(f: *ir.Func) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => f.insts[v].aux = parameter(f.insts[v].aux),
            .call => {
                const c = f.call(v);
                c.gp_clobber = gp_clobber;
                c.sse_clobber = sse_clobber;
                for (&c.ret) |*x| x.* = result(x.*);
                const ar = f.args(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = argument(ar[k]);
            },
            .ret => {
                const ar = f.rets(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = result(ar[k]);
            },
            else => {},
        };
    }
}

/// The library's functions take everything on the stack, upper halves first.
const halves: ir.Halves = blk: {
    const L = struct {
        fn helper(s: t32.Sym, args: [6]u32, stack: u32) ir.Halves.Helper {
            return .{ .sym = @backingInt(s), .args = args, .ret = .{ ir.Loc.gp(1), ir.Loc.gp(0) }, .stack = stack };
        }
        fn places(comptime n: usize, at: [n]u32) [6]u32 {
            var r: [6]u32 = @splat(none);
            for (at, r[0..n]) |x, *o| o.* = ir.Loc.stack(x);
            return r;
        }
    };
    const two = L.places(4, .{ 4, 0, 12, 8 });
    const value = L.places(4, .{ 0, 8, 4, 12 });
    break :blk .{
        .gp_clobber = c_gp,
        .sse_clobber = c_sse,
        .udiv = L.helper(.udiv, two, 16),
        .sdiv = L.helper(.sdiv, two, 16),
        .urem = L.helper(.urem, two, 16),
        .srem = L.helper(.srem, two, 16),
        .from_f32 = L.helper(.from_f32, L.places(1, .{0}), 4),
        .from_f64 = L.helper(.from_f64, L.places(1, .{0}), 8),
        .load = L.helper(.load, L.places(2, .{ 0, 4 }), 8),
        .store = L.helper(.store, value, 16),
        .swap = L.helper(.swap, value, 16),
        .fetchadd = L.helper(.fetchadd, value, 16),
        .cas = L.helper(.cas, L.places(6, .{ 0, 4, 12, 8, 16, 20 }), 24),
    };
};

const Cpu = struct {
    conf: m68k.Config,
    r: [16]u32 = undefined,
    f: [8]f80 = undefined,
    x: bool = false,
    n: bool = false,
    z: bool = false,
    v: bool = false,
    c: bool = false,
    /// How the last two floats compared, or the last one with 0.
    fcc: enum { less, same, more, unordered } = .same,
    /// How floats are rounded.
    control: u32 = 0,
    m: t.Mem = .{ .big = true },
    tries: u32 = 0,

    const bad: u32 = 0xbad0_bad0;
    /// What the caller left as its return address.
    const back: u32 = 0x00c0_ffee;

    fn bitsOf(z: as.Size) u32 {
        return 8 * z.bytes();
    }
    fn tyOf(z: as.Size) Failure!Ty {
        return switch (z) {
            .b => .i8,
            .w => .i16,
            .l, .s => .i32,
            .d => .i64,
            .x => error.Unsupported,
        };
    }
    fn index(c: *const Cpu, m: as.Mem) u32 {
        if (m.index == as.no_reg) return 0;
        const y = c.r[m.index];
        return (if (m.short) @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(y))))))) else y) << @as(u5, @intCast(m.scale));
    }
    fn place(c: *Cpu, m: as.Mem, z: as.Size) Failure!i64 {
        if (m.step != .no) {
            const n: u32 = if (z == .b and m.base == as.sp) 2 else z.bytes();
            if (m.step == .before) c.r[m.base] -%= n;
            defer if (m.step == .after) {
                c.r[m.base] +%= n;
            };
            return c.r[m.base];
        }
        if (m.base != as.no_reg and m.base > as.sp) return error.BadRegister;
        var a: u32 = @bitCast(m.disp);
        if (m.sym != none) {
            if (m.how != .absolute and m.how != .relative) return error.Unsupported;
            a +%= @intCast(t.base);
        }
        if (m.base != as.no_reg) a +%= c.r[m.base];
        return a +% c.index(m);
    }
    fn read(c: *Cpu, e: as.Ea, z: as.Size) Failure!u64 {
        return switch (e) {
            .none => error.Unsupported,
            .reg => |g| if (g >= as.vec or (z == .b and g >= as.a0) or z == .d) error.BadRegister else c.r[g] & @as(u32, @truncate((@as(u64, 1) << @intCast(bitsOf(z))) - 1)),
            .imm => |x| if (z == .d) @bitCast(x) else @as(u64, @bitCast(x)) & ((@as(u64, 1) << @intCast(bitsOf(z))) - 1),
            .name => |x| @intCast(t.base + x.off),
            // The table has nothing but this address.
            .mem => |m| if (m.sym != none and m.how == .got) @intCast(t.base) else (try c.m.load(try c.place(m, z), try tyOf(z)))[0],
        };
    }
    fn write(c: *Cpu, e: as.Ea, z: as.Size, x: u64) Failure!void {
        switch (e) {
            .reg => |g| {
                if (g > as.sp or (z == .b and g >= as.a0) or z == .d) return error.BadRegister;
                if (g >= as.a0) {
                    c.r[g] = if (z == .w) @truncate(@as(u64, @bitCast(ir.signExtend(@bitCast(x), 16)))) else @truncate(x);
                    if (g == as.sp and c.r[g] % 2 != 0) return error.BadStack;
                    return;
                }
                const mask: u32 = @truncate((@as(u64, 1) << @intCast(bitsOf(z))) - 1);
                c.r[g] = (c.r[g] & ~mask) | (@as(u32, @truncate(x)) & mask);
            },
            .mem => |m| try c.m.store(try c.place(m, z), try tyOf(z), .{ x, 0, 0, 0 }),
            else => return error.Unsupported,
        }
    }
    fn isAddress(e: as.Ea) bool {
        return e == .reg and e.reg >= as.a0 and e.reg <= as.sp;
    }
    fn logic(c: *Cpu, x: u64, z: as.Size) void {
        const y = ir.signExtend(@bitCast(x), bitsOf(z));
        c.n = y < 0;
        c.z = y == 0;
        c.v = false;
        c.c = false;
    }
    /// x + y + in, or x - y - in, with all flags but X.
    fn sum(c: *Cpu, less: bool, x: u64, y: u64, in: bool, z: as.Size) u64 {
        const n = bitsOf(z);
        const mask = (@as(u64, 1) << @intCast(n)) - 1;
        const i: u64 = @intFromBool(in);
        const r = (if (less) x -% y -% i else x +% y +% i);
        c.logic(r & mask, z);
        c.c = (r >> @intCast(n)) & 1 != 0;
        const sx = ir.signExtend(@bitCast(x), n);
        const sy = ir.signExtend(@bitCast(y), n);
        const w = if (less) sx - sy - @as(i64, @intCast(i)) else sx + sy + @as(i64, @intCast(i));
        c.v = ir.signExtend(w, n) != w;
        return r & mask;
    }
    fn holds(c: *const Cpu, cc: u8) bool {
        return switch (cc) {
            0 => true,
            1 => false,
            2 => !c.c and !c.z,
            3 => c.c or c.z,
            4 => !c.c,
            5 => c.c,
            6 => !c.z,
            7 => c.z,
            8 => !c.v,
            9 => c.v,
            10 => !c.n,
            11 => c.n,
            12 => c.n == c.v,
            13 => c.n != c.v,
            14 => c.n == c.v and !c.z,
            else => c.n != c.v or c.z,
        };
    }
    fn asks(c: *const Cpu, p: u8) Failure!bool {
        const yes = switch (p & 7) {
            1 => c.fcc == .same,
            2 => c.fcc == .more,
            3 => c.fcc == .more or c.fcc == .same,
            4 => c.fcc == .less,
            5 => c.fcc == .less or c.fcc == .same,
            6 => c.fcc == .less or c.fcc == .more,
            7 => c.fcc != .unordered,
            else => false,
        };
        if (p < 8) return yes;
        if (p > 15) return error.Unsupported;
        // The other half says the opposite of the first, the other way round.
        return !(try c.asks(15 - p));
    }

    // Floats.
    /// What a NaN carries stays in it. The 68881 also makes a signalling one quiet, which code that
    /// moves such a value through its registers cannot help; not here, where it would be a difference.
    fn wide(ty: Ty, x: u64) f80 {
        if (ty == .f32) {
            const y: f32 = @bitCast(@as(u32, @truncate(x)));
            if (y != y) return nanOf((x >> 31) & 1 != 0, @as(u63, @truncate(x & 0x7f_ffff)) << 40);
            return y;
        }
        const y: f64 = @bitCast(x);
        if (y != y) return nanOf(x >> 63 != 0, @as(u63, @truncate(x & 0xf_ffff_ffff_ffff)) << 11);
        return y;
    }
    fn nanOf(minus: bool, fraction: u63) f80 {
        return @bitCast((@as(u80, @intFromBool(minus)) << 79) | (@as(u80, 0xffff) << 63) | fraction);
    }
    fn slim(ty: Ty, x: f80) u64 {
        const bits: u80 = @bitCast(x);
        const minus: u64 = @intCast(bits >> 79);
        const fraction: u63 = @truncate(bits);
        if (ty == .f32) {
            if (x != x) return (minus << 31) | 0x7f80_0000 | @max(1, fraction >> 40);
            return @as(u32, @bitCast(@as(f32, @floatCast(x))));
        }
        if (x != x) return (minus << 63) | (0x7ff << 52) | @max(1, fraction >> 11);
        return @bitCast(@as(f64, @floatCast(x)));
    }
    fn float(c: *Cpu, e: as.Ea, z: as.Size) Failure!f80 {
        if (e == .reg and e.reg >= as.vec) return if (z == .x) c.f[e.reg - as.vec] else error.BadRegister;
        const x = try c.read(e, z);
        return switch (z) {
            .s => wide(.f32, x),
            .d => wide(.f64, x),
            .b, .w, .l => @as(f64, @floatFromInt(ir.signExtend(@bitCast(x), bitsOf(z)))),
            .x => error.Unsupported,
        };
    }
    fn tell(c: *Cpu, x: f80, y: f80) void {
        c.fcc = if (x < y) .less else if (x > y) .more else if (x == y) .same else .unordered;
    }
    fn setFloat(c: *Cpu, e: as.Ea, x: f80) Failure!void {
        if (e != .reg or e.reg < as.vec) return error.BadRegister;
        c.f[e.reg - as.vec] = x;
        c.tell(x, 0);
    }
    /// `ty`: what the instruction rounds to; `.void`: what the processor has been told.
    fn calc(c: *const Cpu, op: ir.Op, ty0: Ty, x: f80, y: f80) Failure!f80 {
        if (c.control & 0x30 != 0) return error.Unsupported;
        const ty: Ty = if (ty0 != .void) ty0 else if (c.control & 0xc0 == 0x80) .f64 else .void;
        if (ty != .void) return wide(ty, try t.laneOp(op, ty, slim(ty, x), slim(ty, y), 0));
        const r: f80 = switch (op) {
            .fadd => x + y,
            .fsub => x - y,
            .fmul => x * y,
            .fdiv => x / y,
            else => @sqrt(x),
        };
        return if (r != r) std.math.nan(f80) else r;
    }

    /// Every instruction that goes on to the next one.
    fn run(c: *Cpu, i: *const as.M) (Failure || ir.Error)!void {
        const z = i.size;
        switch (i.op) {
            .nop => {},
            .move => {
                const x = try c.read(i.s, z);
                try c.write(i.d, z, x);
                if (!isAddress(i.d)) c.logic(x, z);
            },
            .lea => try c.write(i.d, .l, @intCast(try c.place(i.s.mem, .l))),
            .pea => try c.write(.{ .mem = .{ .base = as.sp, .step = .before } }, .l, @intCast(try c.place(i.s.mem, .l))),
            .exg => std.mem.swap(u32, &c.r[i.s.reg], &c.r[i.d.reg]),
            .swap => {
                const g = &c.r[i.d.reg];
                g.* = std.math.rotl(u32, g.*, @as(u5, 16));
                c.logic(g.*, .l);
            },
            .clr => {
                try c.write(i.d, z, 0);
                c.logic(0, z);
            },
            .add, .sub => {
                const less = i.op == .sub;
                if (isAddress(i.d)) {
                    var y = try c.read(i.s, z);
                    if (z == .w) y = @bitCast(ir.signExtend(@bitCast(y), 16));
                    const x: u64 = c.r[i.d.reg];
                    return c.write(i.d, .l, if (less) x -% y else x +% y);
                }
                const y = try c.read(i.s, z);
                const r = c.sum(less, try c.read(i.d, z), y, false, z);
                c.x = c.c;
                try c.write(i.d, z, r);
            },
            .addx, .subx => {
                const zero = c.z;
                const r = c.sum(i.op == .subx, try c.read(i.d, z), try c.read(i.s, z), c.x, z);
                c.x = c.c;
                c.z = c.z and zero;
                try c.write(i.d, z, r);
            },
            .cmp => {
                if (i.s == .mem and i.d == .mem) return error.Unsupported;
                var y = try c.read(i.s, z);
                if (isAddress(i.d)) {
                    if (z == .w) y = @as(u32, @truncate(@as(u64, @bitCast(ir.signExtend(@bitCast(y), 16)))));
                    _ = c.sum(true, c.r[i.d.reg], y, false, .l);
                } else _ = c.sum(true, try c.read(i.d, z), y, false, z);
            },
            .neg => {
                const r = c.sum(true, 0, try c.read(i.d, z), false, z);
                c.x = c.c;
                try c.write(i.d, z, r);
            },
            .not => {
                const r = ~try c.read(i.d, z);
                try c.write(i.d, z, r);
                c.logic(r, z);
            },
            .tst => c.logic(try c.read(i.d, z), z),
            .@"and", .@"or", .eor => {
                if (isAddress(i.s) or (i.op == .eor and i.s == .mem)) return error.BadRegister;
                const y = try c.read(i.s, z);
                const x = try c.read(i.d, z);
                const r = switch (i.op) {
                    .@"and" => x & y,
                    .@"or" => x | y,
                    else => x ^ y,
                };
                try c.write(i.d, z, r);
                c.logic(r, z);
            },
            .extw, .extl, .extbl => {
                const from: as.Size = if (i.op == .extl) .w else .b;
                const to: as.Size = if (i.op == .extw) .w else .l;
                const r: u64 = @bitCast(ir.signExtend(@bitCast(try c.read(i.d, from)), bitsOf(from)));
                try c.write(i.d, to, r);
                c.logic(r, to);
            },
            .asl, .asr, .lsl, .lsr, .rol, .ror => {
                const n = bitsOf(z);
                const x = try c.read(i.d, z);
                const k = if (i.s == .imm) @as(u64, @intCast(i.s.imm)) else try c.read(i.s, .l) & 63;
                if (isAddress(i.s)) return error.BadRegister;
                const sx: u64 = @bitCast(ir.signExtend(@bitCast(x), n));
                var last = false;
                const r = switch (i.op) {
                    .asl, .lsl => l: {
                        last = k != 0 and k <= n and (x >> @intCast(n - k)) & 1 != 0;
                        break :l x << @intCast(k);
                    },
                    .lsr => l: {
                        last = k != 0 and (x >> @intCast(k - 1)) & 1 != 0;
                        break :l x >> @intCast(k);
                    },
                    .asr => l: {
                        last = k != 0 and (sx >> @intCast(k - 1)) & 1 != 0;
                        break :l @as(u64, @bitCast(@as(i64, @bitCast(sx)) >> @intCast(k)));
                    },
                    else => l: {
                        const w = k % n;
                        const y = if (i.op == .ror) w else (n - w) % n;
                        break :l (x >> @intCast(y)) | (x << @intCast((n - y) % n));
                    },
                };
                try c.write(i.d, z, r);
                c.logic(r, z);
                c.c = last;
                if (k != 0 and i.op != .rol and i.op != .ror) c.x = last;
            },
            .mulu, .muls => {
                const y = try c.read(i.s, .l);
                const x: u64 = c.r[i.d.reg];
                const p: u64 = if (i.op == .mulu) x *% y else @bitCast(ir.signExtend(@bitCast(x), 32) *% ir.signExtend(@bitCast(y), 32));
                if (i.r != as.no_reg) try c.write(.{ .reg = i.r }, .l, p >> 32);
                try c.write(i.d, .l, p);
                c.logic(p, .l);
                c.v = !c.v;
            },
            .divu, .divs => {
                if (i.imm != 0) return error.Unsupported;
                const y = try c.read(i.s, .l);
                const x: u64 = c.r[i.d.reg];
                const q = try t.laneOp(if (i.op == .divu) .udiv else .sdiv, .i32, x, y, 0);
                const w = try t.laneOp(if (i.op == .divu) .urem else .srem, .i32, x, y, 0);
                if (i.r != as.no_reg) try c.write(.{ .reg = i.r }, .l, w);
                try c.write(i.d, .l, q);
                c.logic(q, .l);
            },
            .bfffo => {
                if (i.imm != 32) return error.Unsupported;
                const x: u32 = @truncate(try c.read(i.s, .l));
                try c.write(i.d, .l, @clz(x));
                c.logic(x, .l);
            },
            .btst, .bchg, .bclr, .bset => {
                const y = try c.read(i.s, .b);
                const size: as.Size = if (i.d == .reg) .l else .b;
                // One place, even where reading would move the register.
                if (i.d == .mem and i.d.mem.step != .no) return error.Unsupported;
                const x = try c.read(i.d, size);
                const bit = @as(u64, 1) << @intCast(y % bitsOf(size));
                c.z = x & bit == 0;
                switch (i.op) {
                    .bchg => try c.write(i.d, size, x ^ bit),
                    .bclr => try c.write(i.d, size, x & ~bit),
                    .bset => try c.write(i.d, size, x | bit),
                    else => {},
                }
            },
            .scc => try c.write(i.d, .b, if (c.holds(i.cc)) 0xff else 0),
            .link => {
                try c.write(.{ .mem = .{ .base = as.sp, .step = .before } }, .l, c.r[i.d.reg]);
                c.r[i.d.reg] = c.r[as.sp];
                c.r[as.sp] +%= @as(u32, @bitCast(@as(i32, @intCast(i.imm))));
            },
            .unlk => {
                c.r[as.sp] = c.r[i.d.reg];
                const x = try c.read(.{ .mem = .{ .base = as.sp, .step = .after } }, .l);
                c.r[i.d.reg] = @truncate(x);
            },
            .movem_out, .movem_in, .fmovem_out, .fmovem_in => {
                const out = i.op == .movem_out or i.op == .fmovem_out;
                const m = if (out) i.d.mem else i.s.mem;
                if (m.step != .no) return error.Unsupported;
                var a = try c.place(m, .l);
                const floats = i.op == .fmovem_out or i.op == .fmovem_in;
                for (0..16) |g| if ((i.imm >> @intCast(g)) & 1 != 0) {
                    if (!floats) {
                        if (out) try c.m.store(a, .i32, .{ c.r[g], 0, 0, 0 }) else c.r[g] = @truncate((try c.m.load(a, .i32))[0]);
                        a += 4;
                        continue;
                    }
                    if (g > 7) return error.Unsupported;
                    if (out) {
                        const x: u80 = @bitCast(c.f[g]);
                        try c.m.store(a, .i32, .{ @as(u64, @intCast(x >> 64)) << 16, 0, 0, 0 });
                        try c.m.store(a + 4, .i64, .{ @truncate(x), 0, 0, 0 });
                    } else {
                        const high: u80 = @intCast((try c.m.load(a, .i32))[0] >> 16);
                        c.f[g] = @bitCast((high << 64) | (try c.m.load(a + 4, .i64))[0]);
                    }
                    a += 12;
                };
            },
            .cas => {
                // Now and then somebody was in between.
                const a = try c.place(i.d.mem, z);
                const ty = try tyOf(z);
                const there = (try c.m.load(a, ty))[0];
                const want = try c.read(i.s, z);
                _ = c.sum(true, there, want, false, z);
                if (c.z) {
                    try c.m.store(a, ty, .{ try c.read(.{ .reg = i.r }, z), 0, 0, 0 });
                } else try c.write(i.s, z, there);
            },
            .illegal => return error.Trap,
            .fmove => {
                if (i.d == .reg and i.d.reg >= as.vec) {
                    const x = try c.float(i.s, z);
                    if (c.control & 0xc0 != 0 and c.control & 0xc0 != 0x80) return error.Unsupported;
                    return c.setFloat(i.d, x);
                }
                const x = try c.float(i.s, .x);
                switch (z) {
                    .s, .d => {
                        if (c.control & 0x30 != 0) return error.Unsupported;
                        try c.write(i.d, z, slim(if (z == .s) .f32 else .f64, x));
                    },
                    .l => {
                        // What does not fit is the nearest there is.
                        if (c.control & 0x30 != 0x10) return error.Unsupported;
                        try c.write(i.d, .l, t.toInt(.i32, @floatCast(x), true));
                    },
                    else => return error.Unsupported,
                }
            },
            .fsmove => {
                if (!c.conf.round) return error.Unsupported;
                try c.setFloat(i.d, wide(.f32, slim(.f32, try c.float(i.s, z))));
            },
            .fadd, .fsub, .fmul, .fdiv, .fsqrt, .fsadd, .fssub, .fsmul, .fsdiv, .fssqrt, .fdadd, .fdsub, .fdmul, .fddiv, .fdsqrt => {
                const ty: Ty = switch (i.op) {
                    .fadd, .fsub, .fmul, .fdiv, .fsqrt => .void,
                    .fsadd, .fssub, .fsmul, .fsdiv, .fssqrt => .f32,
                    else => .f64,
                };
                if (ty != .void and !c.conf.round) return error.Unsupported;
                const op: ir.Op = switch (i.op) {
                    .fadd, .fsadd, .fdadd => .fadd,
                    .fsub, .fssub, .fdsub => .fsub,
                    .fmul, .fsmul, .fdmul => .fmul,
                    .fdiv, .fsdiv, .fddiv => .fdiv,
                    else => .fsqrt,
                };
                const y = try c.float(i.s, z);
                const x = if (op == .fsqrt) y else try c.float(i.d, .x);
                try c.setFloat(i.d, try c.calc(op, ty, x, y));
            },
            .fcmp => c.tell(try c.float(i.d, .x), try c.float(i.s, z)),
            .fscc => try c.write(i.d, .b, if (try c.asks(i.cc)) 0xff else 0),
            .fpcr_in => c.control = @truncate(try c.read(i.s, .l)),
            else => return error.Unsupported,
        }
    }
    /// What is at `loc`, for the function that is called.
    fn at(c: *Cpu, loc: u32, ty: Ty) Failure!u64 {
        const l: ir.Loc = @bitCast(loc);
        return switch (l.kind) {
            .gp => if (ty.size() == 8) both(c.r[l.n], c.r[l.n + 1]) else c.r[l.n],
            .sse => slim(ty, c.f[l.n]),
            .stack => (try c.m.load(@as(i64, c.r[as.sp]) + l.n, if (ty.size() < 4) .i32 else ty))[0],
        };
    }
};
/// Two registers as one number.
fn both(high: u32, low: u32) u64 {
    return (@as(u64, high) << 32) | low;
}
/// The result of a function of the run-time library; null: it is none.
fn library(c: *Cpu, sym: u32) (Failure || ir.Error)!?u64 {
    if (sym < 100) return null;
    const h = &halves;
    const list = [_]*const ir.Halves.Helper{ &h.udiv, &h.sdiv, &h.urem, &h.srem, &h.from_f32, &h.from_f64, &h.load, &h.store, &h.swap, &h.fetchadd, &h.cas };
    for (list) |x| if (x.sym == sym) {
        var args: [6]u32 = @splat(0);
        if (x == &h.from_f64) {
            const v = try c.at(x.args[0], .f64);
            args[0] = @truncate(v);
            args[1] = @truncate(v >> 32);
        } else for (x.args, &args) |loc, *o| if (loc != none) {
            o.* = @truncate(try c.at(loc, .i32));
        };
        return try t32.library(&c.m, sym, &args) orelse return error.Unsupported;
    };
    return error.Unsupported;
}

/// Runs the instructions of `p`, whose `finish` has not failed. `low`: the stack is no multiple of 4.
pub fn simulate(p: *const m68k.Code, s: *ir.Scratch, conf: m68k.Config, locs: []const u32, tys: []const Ty, in: []const u64, low: bool, budget: u32) (Failure || ir.Error)!t.Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    c.* = .{ .conf = conf };
    for (&c.r, 0..) |*x, i| x.* = 0xdead_0001 *% @as(u32, @intCast(i + 3));
    for (&c.f, 0..) |*x, i| x.* = @as(f64, @floatFromInt(i)) + 0.1;
    for (c.m.b[0..t.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[t.globals..], 0x55);
    const entry_sp: i64 = t.base + t.mem_size - 1024 - @as(i64, if (low) 2 else 0);
    c.r[as.sp] = @intCast(entry_sp);
    try c.m.store(entry_sp, .i32, .{ Cpu.back, 0, 0, 0 });
    for (locs, tys, in) |loc, ty, x| {
        const l: ir.Loc = @bitCast(loc);
        // Nobody may count on what is above.
        const y: u64 = if (ty == .i8) x | 0x5500 else x;
        switch (l.kind) {
            .gp => if (ty.size() == 8) {
                c.r[l.n] = @truncate(y >> 32);
                c.r[l.n + 1] = @truncate(y);
            } else {
                c.r[l.n] = @truncate(y);
            },
            .sse => c.f[l.n] = Cpu.wide(ty, y),
            .stack => try c.m.store(entry_sp + 4 + l.n, if (ty.size() < 4) .i32 else ty, .{ y, 0, 0, 0 }),
        }
    }
    const entry = c.*;
    var trace: u64 = 1;
    var pc: usize = 0;
    var left = budget;
    while (true) {
        if (left == 0) return error.TooLong;
        left -= 1;
        if (pc >= p.n) return error.BadAddress;
        const i = &p.m[pc];
        defer pc += 1;
        switch (i.op) {
            // One less: the next round begins behind it.
            .bcc => if (c.holds(i.cc)) {
                pc = try p.target(pc) -% @as(usize, 1);
            },
            .bra => pc = try p.target(pc) -% @as(usize, 1),
            .fbcc => if (try c.asks(i.cc)) {
                pc = try p.target(pc) -% @as(usize, 1);
            },
            .call_sym => {
                const known = try library(c, i.aux);
                var sum: u64 = i.aux;
                if (known == null) for (0..t.callee_args) |k| {
                    const q = t.argument32(k);
                    const y = try c.at(argument(q.loc), q.ty);
                    sum = t.mix(sum, t.mask(.{ y, 0, 0, 0 }, q.ty)[0], q.ty.size() == 8);
                };
                const r = known orelse t.callee(&c.m, &trace, sum);
                if (c.control != 0) return error.BadFlags;
                for (0..16) |g| if (((if (known == null) gp_clobber else c_gp) >> @intCast(g)) & 1 != 0) {
                    c.r[g] = Cpu.bad +% @as(u32, @intCast(g));
                };
                for (0..8) |g| if (((if (known == null) sse_clobber else c_sse) >> @intCast(g)) & 1 != 0) {
                    c.f[g] = 12345.5;
                };
                // Below the stack pointer nothing lasts.
                @memset(try c.m.at(@as(i64, c.r[as.sp]) - 64, 64), 0x5a);
                c.x = !c.x;
                const to: usize = if (known == null) 2 else 0;
                c.r[to] = @truncate(r >> 32);
                c.r[to + 1] = @truncate(r);
            },
            .rts, .rtd => {
                if (c.r[as.sp] != entry.r[as.sp] or (try c.m.load(entry_sp, .i32))[0] != Cpu.back) return error.BadReturn;
                if ((i.op == .rtd) != (conf.pop != 0) or c.control != 0) return error.BadReturn;
                if (c.r[as.fp] != entry.r[as.fp]) return error.BadReturn;
                for (0..16) |g| if ((conf.saved_gp >> @intCast(g)) & 1 != 0 and c.r[g] != entry.r[g]) return error.BadReturn;
                for (0..8) |g| if ((conf.saved_sse >> @intCast(g)) & 1 != 0 and c.f[g] != entry.f[g]) return error.BadReturn;
                return .{ .ret = both(c.r[2], c.r[3]), .trace = trace, .mem = c.m.b[0..t.globals].* };
            },
            else => try c.run(i),
        }
    }
}

fn code(s: *ir.Scratch) ir.Error!m68k.Code {
    return .{
        .m = try s.take(as.M, 100000),
        .at = try s.take(u32, 100001),
        .size = try s.take(u16, 100000),
        .labels = try s.fill(u32, 4000, none),
        .bytes = try s.take(u8, 1000000),
        .refs = try s.take(m68k.Code.Ref, 8000),
    };
}

fn show(f: *ir.Func, p: *const m68k.Code, w: *std.Io.Writer) !void {
    try w.writeAll("== generated\n");
    try opt.print.write(f, w);
    for (p.m[0..p.n], 0..) |m, k| {
        for (p.labels, 0..) |l, b| if (l == k) try w.print("b{d}:\n", .{b});
        try w.print("  {d}: {x} {s}.{s} s={any} d={any} r={d} cc={d} imm={d} aux={d}\n", .{ k, p.at[k], @tagName(m.op), @tagName(m.size), m.s, m.d, m.r, m.cc, m.imm, @as(i32, @bitCast(m.aux)) });
    }
    try w.flush();
}

/// One seed on a processor.
pub fn check(mem: []align(16) u8, seed: u64, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = undefined;
    const c = try t32.makeFor(&f, &s, true, seed, stats, verbose) orelse return;
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x5eed);
    const r = prng.random();
    f.halves = &halves;
    conventions(&f);
    stats.pass = "m68k";
    var how: [64]as.How = undefined;
    for (&how) |*x| x.* = ([_]as.How{ .absolute, .relative, .got })[r.uintLessThan(usize, 3)];
    var what: ir.Op = .nop;
    const dynamic = r.uintLessThan(u32, 4) == 0;
    const conf: m68k.Config = .{
        .round = r.boolean(),
        .frame = r.uintLessThan(u32, 4) == 0,
        .dynamic = dynamic,
        // No variable here has to be where its alignment says, only to be there.
        .in_align = if (dynamic) 16 else 2,
        .how = &how,
        .refused = &what,
    };
    var p = try code(&s);
    m68k.generate(&f, &s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        if (e == error.Unsupported and verbose == null) return;
        std.debug.print("refused: {s}\n", .{@tagName(what)});
        return e;
    };
    try p.finish();
    if (verbose) |w| try show(&f, &p, w);
    var locs: [t.params.len]u32 = undefined;
    var tys: [t.params.len]Ty = undefined;
    for (t.params32, &locs, &tys) |q, *l, *ty| {
        l.* = parameter(q.loc);
        ty.* = q.ty;
    }
    for (c.in, c.want) |x, o| {
        const got = try simulate(&p, &s, conf, &locs, &tys, &x, r.boolean(), 16_000_000);
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

test "random functions do the same on a 68020" {
    var st: t.Stats = .{};
    for (0..500) |seed| check(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 300);
    try std.testing.expect(st.unsupported < 40);
}

const Body = *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V;
/// One block of `body` between parameters and a result, run on `in`. The parameters arrive in the
/// registers `regs`.
fn small(round: bool, regs: []const u32, tys: []const Ty, in: []const u64, out: Ty, body: Body) !u64 {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 4000, .blocks = 40, .extra = 2000, .slots = 400 });
    f.big = true;
    f.ptr = .i32;
    f.halves = &halves;
    const b = try f.newBlock();
    var x: [8]ir.V = undefined;
    for (tys, regs, x[0..tys.len]) |ty, l, *v| v.* = try f.append(b, .{ .op = .param, .ty = ty, .aux = l });
    var r = try body(&f, b, x[0..tys.len]);
    if (out.isSse()) r = try f.append(b, .{ .op = .bitcast, .ty = Ty.int(out.size()), .from = out, .a = r });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, r, ir.Loc.gp(if (out.size() == 8) 2 else 3) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    const conf: m68k.Config = .{ .round = round };
    var p = try code(&s);
    try m68k.generate(&f, &s, conf, &p);
    try p.finish();
    const got = (try simulate(&p, &s, conf, regs, tys, in, false, 100_000)).ret;
    return if (out.size() == 8) got else @as(u32, @truncate(got));
}
const Loc = ir.Loc;

test "what needs data registers with operands in address registers" {
    const F = struct {
        fn high(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const u = try f.append(b, .{ .op = .mulhu, .ty = .i32, .a = x[0], .b = x[1] });
            const i = try f.append(b, .{ .op = .mulhs, .ty = .i32, .a = x[0], .b = x[1] });
            const w = try f.append(b, .{ .op = .urem, .ty = .i32, .a = x[0], .b = x[1] });
            const q = try f.append(b, .{ .op = .udiv, .ty = .i32, .a = x[0], .b = x[1] });
            const y = try f.append(b, .{ .op = .xor, .ty = .i32, .a = u, .b = i });
            const z = try f.append(b, .{ .op = .sub, .ty = .i32, .a = w, .b = q });
            return f.append(b, .{ .op = .xor, .ty = .i32, .a = y, .b = z });
        }
        /// Constants on either side.
        fn pick(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const c = try f.append(b, .{ .op = .icmp, .ty = .i32, .cc = .slt, .a = x[0], .b = x[1] });
            const k = try f.append(b, .{ .op = .iconst, .ty = .i32, .imm = -77 });
            const l = try f.append(b, .{ .op = .iconst, .ty = .i32, .imm = 1234 });
            const m = try f.append(b, .{ .op = .select, .ty = .i32, .a = c, .b = k, .c = l });
            const e = try f.append(b, .{ .op = .@"and", .ty = .i32, .a = x[1], .imm = 0x8000 });
            const g = try f.append(b, .{ .op = .icmp, .ty = .i32, .cc = .ne, .a = e, .imm = 0 });
            const h = try f.append(b, .{ .op = .select, .ty = .i32, .a = g, .b = m, .c = x[0] });
            return f.append(b, .{ .op = .add, .ty = .i32, .a = h, .b = x[0] });
        }
        fn count(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const p = try f.append(b, .{ .op = .popcnt, .ty = .i32, .a = x[0] });
            const q = try f.append(b, .{ .op = .ctz, .ty = .i32, .a = x[0] });
            const r = try f.append(b, .{ .op = .clz, .ty = .i32, .a = x[1] });
            const s = try f.append(b, .{ .op = .bswap, .ty = .i32, .a = x[1] });
            const pq = try f.append(b, .{ .op = .shl, .ty = .i32, .a = p, .b = q });
            const rs = try f.append(b, .{ .op = .sub, .ty = .i32, .a = s, .b = r });
            return f.append(b, .{ .op = .xor, .ty = .i32, .a = pq, .b = rs });
        }
    };
    const ab = [_][2]u32{ .{ 1, 2 }, .{ 0xffff_ffff, 0xffff_fffe }, .{ 0x8000_0000, 3 }, .{ 0x1234_5678, 0x9abc_def0 }, .{ 7, 7 } };
    const places = [_][2]u32{ .{ Loc.gp(0), Loc.gp(2) }, .{ Loc.gp(8), Loc.gp(10) }, .{ Loc.gp(2), Loc.gp(8) }, .{ Loc.gp(10), Loc.gp(3) } };
    for (places) |regs| for (ab) |x| {
        const in = [_]u64{ x[0], x[1] };
        const tys = [_]Ty{ .i32, .i32 };
        const sx: i32 = @bitCast(x[0]);
        const sy: i32 = @bitCast(x[1]);
        const u: u32 = @truncate((@as(u64, x[0]) * x[1]) >> 32);
        const i: u32 = @truncate(@as(u64, @bitCast(@as(i64, sx) * sy)) >> 32);
        const chosen: u32 = if (x[1] & 0x8000 == 0) x[0] else @bitCast(@as(i32, if (sx < sy) -77 else 1234));
        const want = [_]u32{
            (u ^ i) ^ ((x[0] % x[1]) -% (x[0] / x[1])),
            chosen +% x[0],
            (@as(u32, @popCount(x[0])) << @intCast(@ctz(x[0]))) ^ (@byteSwap(x[1]) -% @clz(x[1])),
        };
        for (want, [_]Body{ F.high, F.pick, F.count }) |w, body| {
            try std.testing.expectEqual(w, try small(false, &regs, &tys, &in, .i32, body));
        }
    };
}
test "carries between halves" {
    const F = struct {
        fn all(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const p = try f.append(b, .{ .op = .add, .ty = .i64, .a = x[0], .b = x[1] });
            const q = try f.append(b, .{ .op = .sub, .ty = .i64, .a = x[0], .b = x[1] });
            const r = try f.append(b, .{ .op = .add, .ty = .i64, .a = p, .imm = 0x1_ffff_fff7 });
            const c = try f.append(b, .{ .op = .icmp, .ty = .i64, .cc = .slt, .a = q, .b = r });
            const d = try f.append(b, .{ .op = .icmp, .ty = .i64, .cc = .ule, .a = x[0], .b = r });
            const s = try f.append(b, .{ .op = .select, .ty = .i64, .a = c, .b = q, .c = r });
            const w = try f.append(b, .{ .op = .zext, .ty = .i64, .from = .i8, .a = d });
            const y = try f.append(b, .{ .op = .shl, .ty = .i64, .a = w, .imm = 33 });
            return f.append(b, .{ .op = .xor, .ty = .i64, .a = s, .b = y });
        }
    };
    const all = [_]u64{ 0, 1, 0xffff_ffff, 0x1_0000_0000, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff, 0x1234_5678_9abc_def0 };
    for (all) |x| for (all) |y| {
        const p = x +% y;
        const q = x -% y;
        const r = p +% 0x1_ffff_fff7;
        const s = if (@as(i64, @bitCast(q)) < @as(i64, @bitCast(r))) q else r;
        const want = s ^ (@as(u64, @intFromBool(x <= r)) << 33);
        try std.testing.expectEqual(want, try small(false, &.{ Loc.gp(2), Loc.stack(0) }, &.{ .i64, .i64 }, &.{ x, y }, .i64, F.all));
    };
}
test "one step in memory for bytes, halves and words" {
    const F = struct {
        /// The number at `x[0]` moves to a slot; then all three operations on what is at its end.
        fn of(comptime ty: Ty) type {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const s = try f.append(b, .{ .op = .slot, .ty = .i32, .aux = try f.newSlot(4, 1) });
                    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = s, .c = x[0], .flags = .{ .@"volatile" = true } });
                    const p = try f.append(b, .{ .op = .slot, .ty = .i32, .aux = f.insts[s].aux, .imm = 4 - ty.size() });
                    const y = if (ty == .i32) x[1] else try f.append(b, .{ .op = .trunc, .ty = ty, .from = .i32, .a = x[1] });
                    const one = try f.append(b, .{ .op = .fetchadd, .ty = ty, .a = p, .c = y, .flags = .{ .ordered = true } });
                    const now = try f.append(b, .{ .op = .add, .ty = ty, .a = one, .b = y });
                    // There it is, then there it is not.
                    const two = try f.append(b, .{ .op = .cas, .ty = ty, .a = p, .b = one, .c = now });
                    const three = try f.append(b, .{ .op = .cas, .ty = ty, .a = p, .b = y, .c = now });
                    const four = try f.append(b, .{ .op = .swap, .ty = ty, .a = p, .c = y });
                    const last = try f.append(b, .{ .op = .load, .ty = .i32, .a = s, .flags = .{ .@"volatile" = true } });
                    var r = last;
                    for ([_]ir.V{ one, two, three, four }) |v| {
                        const z = if (ty == .i32) v else try f.append(b, .{ .op = .zext, .ty = .i32, .from = ty, .a = v });
                        const m = try f.append(b, .{ .op = .mul, .ty = .i32, .a = r, .imm = 31 });
                        r = try f.append(b, .{ .op = .xor, .ty = .i32, .a = m, .b = z });
                    }
                    return r;
                }
            };
        }
    };
    const a: u32 = 0x89ab_cdef;
    const c: u32 = 0x1234_f7a3;
    inline for ([_]Ty{ .i8, .i16, .i32 }) |ty| {
        const I = if (ty == .i8) u8 else if (ty == .i16) u16 else u32;
        const old: I = @truncate(a);
        const y: I = @truncate(c);
        var want: u32 = (a & ~@as(u32, std.math.maxInt(I))) | y;
        for ([_]I{ old, old +% y, old, old }) |v| want = (want *% 31) ^ v;
        for ([_][2]u32{ .{ Loc.gp(0), Loc.gp(2) }, .{ Loc.gp(8), Loc.gp(10) } }) |regs| {
            try std.testing.expectEqual(want, try small(false, &regs, &.{ .i32, .i32 }, &.{ a, c }, .i32, F.of(ty).body));
        }
    }
}
test "floats: signs, rounding and choices" {
    const F = struct {
        fn negative(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const n = try f.append(b, .{ .op = .fneg, .ty = .f64, .a = x[0] });
            const m = try f.append(b, .{ .op = .fmin, .ty = .f64, .a = n, .b = x[1] });
            const k = try f.append(b, .{ .op = .iconst, .ty = .f64, .imm = @bitCast(@as(f64, 1.1)) });
            return f.append(b, .{ .op = .fadd, .ty = .f64, .a = m, .b = k });
        }
        fn larger(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const n = try f.append(b, .{ .op = .fabs, .ty = .f64, .a = x[0] });
            const m = try f.append(b, .{ .op = .fmax, .ty = .f64, .a = n, .b = x[1] });
            const c = try f.append(b, .{ .op = .fcmp, .ty = .f64, .cc = .ne, .a = m, .b = n });
            const z = try f.append(b, .{ .op = .zext, .ty = .i32, .from = .i8, .a = c });
            const y = try f.append(b, .{ .op = .sitofp, .ty = .f64, .from = .i32, .a = z });
            return f.append(b, .{ .op = .fsub, .ty = .f64, .a = m, .b = y });
        }
        fn third(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const p = try f.append(b, .{ .op = .fptrunc, .ty = .f32, .from = .f64, .a = x[0] });
            const q = try f.append(b, .{ .op = .fptrunc, .ty = .f32, .from = .f64, .a = x[1] });
            const d = try f.append(b, .{ .op = .fdiv, .ty = .f32, .a = p, .b = q });
            const m = try f.append(b, .{ .op = .fmul, .ty = .f32, .a = d, .b = d });
            const w = try f.append(b, .{ .op = .fpext, .ty = .f64, .from = .f32, .a = m });
            return f.append(b, .{ .op = .fdiv, .ty = .f64, .a = w, .b = x[1] });
        }
    };
    const nan = std.math.nan(f64);
    const regs = [_]u32{ Loc.sse(0), Loc.sse(2) };
    for ([_]bool{ false, true }) |round| for ([_][2]f64{ .{ 1, 2 }, .{ -3, 0.5 }, .{ 0.25, 0.25 }, .{ nan, 4 }, .{ 1, 3 } }) |x| {
        const in = [_]u64{ @bitCast(x[0]), @bitCast(x[1]) };
        const min = if (-x[0] < x[1]) -x[0] else x[1];
        const max = if (x[1] < @abs(x[0])) @abs(x[0]) else x[1];
        const more: f64 = if (max != @abs(x[0])) 1 else 0;
        const third = @as(f32, @floatCast(x[0])) / @as(f32, @floatCast(x[1]));
        try std.testing.expectEqual(@as(u64, @bitCast(min + 1.1)), try small(round, &regs, &.{ .f64, .f64 }, &in, .f64, F.negative));
        try std.testing.expectEqual(@as(u64, @bitCast(max - more)), try small(round, &regs, &.{ .f64, .f64 }, &in, .f64, F.larger));
        if (x[0] == x[0]) try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, third * third) / x[1])), try small(round, &regs, &.{ .f64, .f64 }, &in, .f64, F.third));
    };
}
test "a tail call gives its frame back and jumps" {
    for ([_]bool{ false, true }) |indirect| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        f.ptr = .i32;
        f.big = true;
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(0) });
        const y = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(2) });
        const z = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.stack(0) });
        // The two registers and the place on the stack change places in a circle.
        const pairs: []const u32 = if (indirect)
            &.{ 4, x, Loc.gp(2), y, Loc.stack(0), z, Loc.gp(0), z, Loc.gp(9) }
        else
            &.{ 3, x, Loc.gp(2), y, Loc.stack(0), z, Loc.gp(0) };
        const n = try f.newExtra(@intCast(pairs.len));
        @memcpy(f.extra[n..][0..pairs.len], pairs);
        _ = try f.append(b, .{ .op = .ret, .aux = n, .imm = if (indirect) 2 else 1, .info = if (indirect) none else 5 });
        try opt.optimize(&f, &s, .{});
        var p = try code(&s);
        try m68k.generate(&f, &s, .{}, &p);
        try p.finish();
        const last = p.m[p.n - 1];
        try std.testing.expectEqual(if (indirect) as.Op.jmp else as.Op.jmp_sym, last.op);
        if (indirect) try std.testing.expectEqual(9, last.d.mem.base) else try std.testing.expectEqual(5, p.refs[0].sym);
        try std.testing.expectEqual(as.Op.unlk, p.m[p.n - 2].op);
        var stores: u32 = 0;
        for (p.m[0..p.n]) |m| stores += @intFromBool(m.op == .move and m.d == .mem and m.d.mem.base == as.fp and m.d.mem.disp == 8);
        try std.testing.expectEqual(1, stores);
    }
}
test "how to undo the frame" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
    f.ptr = .i32;
    f.big = true;
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i32, .aux = Loc.gp(2) });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, x, Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    var c = try code(&s);
    c.unwind = try s.take(m68k.Unwind, 100);
    try m68k.generate(&f, &s, .{ .frame = true }, &c);
    try c.finish();
    const Op = m68k.Unwind.Op;
    const want = [_]Op{
        .{ .cfa = .{ .reg = 14, .off = 8 } },
        .{ .saved = .{ .reg = 14, .off = -8 } },
        .remember,
        .{ .restored = 14 },
        .{ .cfa = .{ .reg = 15, .off = 4 } },
        .recall,
    };
    try std.testing.expectEqual(want.len, c.nu);
    for (want, c.unwind[0..c.nu]) |w, u| try std.testing.expectEqualDeep(w, u.op);
    // link.w %a6,#0; move.l %d2,%d0; unlk %a6; rts
    try std.testing.expectEqualSlices(u8, &.{ 0x4e, 0x56, 0, 0, 0x20, 0x02, 0x4e, 0x5e, 0x4e, 0x75 }, c.bytes[0..c.len]);
}
test "a naked function is its body" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 40, .extra = 200, .slots = 40 });
    f.ptr = .i32;
    f.big = true;
    const b = try f.newBlock();
    const at = try f.newExtra(ir.Call.words);
    const v = try f.append(b, .{ .op = .call, .aux = 3, .info = at });
    // It writes to d5, and still nothing is saved.
    f.call(v).* = .{ .gp_clobber = 1 << 5, .sse_clobber = 0, .ret = .{ none, none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
    f.has_call = true;
    _ = try f.append(b, .{ .op = .unreach });
    try opt.optimize(&f, &s, .{});
    var p = try code(&s);
    p.inlined = &.{ false, false, false, true };
    p.each_call = &.{ 6, 6, 6, 12 };
    try m68k.generate(&f, &s, .{ .naked = true }, &p);
    try p.finish();
    try std.testing.expectEqual(1, p.n);
    try std.testing.expectEqual(as.Op.call_sym, p.m[0].op);
    try std.testing.expectEqual(12, p.len);
    try std.testing.expect(p.refs[0].whole);
}
