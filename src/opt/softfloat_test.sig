//! Functions for a processor whose registers for floats and vectors must not be touched, as a
//! kernel wants them: what comes out has only general registers, and does the same.
//!
//! Run with the other tests of `opt.sig`.

const std = @import("std");
const opt = @import("opt.sig");
const ir = opt.ir;
const softfloat = opt.softfloat;
const testing = opt.testing;
const testing_x86_32 = opt.testing_x86_32;
const emit = opt.emit;
const arm64 = opt.arm64;
const x86_32 = opt.x86_32;
const Loc = ir.Loc;
const V = ir.V;
const B = ir.B;
const none = ir.none;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

var room: [32 << 20]u8 align(16) = undefined;

const Machine = enum { x86_64, arm64, x86 };
const inputs: testing.Inputs = .{ @bitCast(testing.base), 0, 0, 0, 0, 0, 0, 0 };

const Libs = struct {
    pub fn symbol(_: Libs, l: softfloat.Lib) ir.Error!u32 {
        return 100 + @as(u32, @backingInt(l));
    }
};
fn convention(m: Machine) softfloat.Conv {
    return switch (m) {
        .x86_64 => .{ .args = .{ Loc.gp(7), Loc.gp(6), Loc.gp(2) }, .ret = Loc.gp(0), .gp_clobber = 0x0fc7 },
        .arm64 => .{ .args = .{ Loc.gp(0), Loc.gp(1), Loc.gp(2) }, .ret = Loc.gp(0), .gp_clobber = 0x4007_ffff },
        .x86 => .{ .args = @splat(none), .ret = Loc.gp(0), .gp_clobber = 7, .stack = true },
    };
}

/// Writes a function block by block.
const Build = struct {
    f: *ir.Func,
    b: B,
    ptr: ir.Ty,

    fn add(b: *Build, i: ir.Inst) !V {
        return b.f.append(b.b, i);
    }
    fn con(b: *Build, ty: ir.Ty, x: i64) !V {
        return b.add(.{ .op = .iconst, .ty = ty, .imm = x });
    }
    fn get(b: *Build, slot: u32, ty: ir.Ty) !V {
        return b.add(.{ .op = .load, .ty = ty, .a = try b.add(.{ .op = .slot, .ty = b.ptr, .aux = slot }) });
    }
    fn set(b: *Build, slot: u32, ty: ir.Ty, x: V) !void {
        _ = try b.add(.{ .op = .store, .ty = ty, .a = try b.add(.{ .op = .slot, .ty = b.ptr, .aux = slot }), .c = x });
    }
    fn goto(b: *Build, to: B) !void {
        _ = try b.f.append(b.b, .{ .op = .br });
        b.f.blocks[b.b].succ[0] = to;
        b.b = to;
    }
    fn leave(b: *Build) !void {
        const at = try b.f.newExtra(1);
        b.f.extra[at] = 0;
        _ = try b.add(.{ .op = .ret, .aux = at });
    }
};
fn begin(s: *ir.Scratch, m: Machine) !Build {
    const f = &(try s.take(ir.Func, 1))[0];
    f.* = try .init(s, .{ .insts = 8000, .blocks = 60, .extra = 8000, .slots = 400 });
    if (m == .x86) {
        f.ptr = .i32;
        f.halves = &testing_x86_32.halves;
    }
    return .{ .f = f, .b = try f.newBlock(), .ptr = if (m == .x86) .i32 else .i64 };
}
fn globals(b: *Build, m: Machine) !V {
    return b.add(.{ .op = .param, .ty = b.ptr, .aux = if (m == .x86) Loc.stack(0) else testing.params[0].loc });
}

/// The rest of the way, with no registers but the general ones. Gives back the globals if it ran.
fn finish(s: *ir.Scratch, f: *ir.Func, m: Machine, run: bool) !?[testing.globals]u8 {
    switch (m) {
        .x86_64 => {
            const conf: emit.Config = .{
                .regs = .{ .saved_gp = 0xf008, .general = true },
                .feat = .{},
                .in_align = 16,
                .call_align = 16,
            };
            var p: testing.Program = .{ .code = try s.take(emit.M, 20000), .labels = try s.fill(u32, 400, none) };
            p.frame = try opt.generate(f, s, conf, &p);
            for (p.code[0..p.n]) |i| {
                try expect(@backingInt(i.op) < @backingInt(emit.Op.fmov));
                for ([_]u8{ i.d, i.a, if (i.b == .reg) i.b.reg else 0 }) |g| try expect(g < 16 or g == 0xff);
            }
            return if (run) (try testing.simulate(&p, s, conf, inputs, 10000)).mem else null;
        },
        .arm64 => {
            var p: testing.Program64 = .{
                .code = try s.take(arm64.as.M, 20000),
                .labels = try s.fill(u32, 400, none),
                .words = .{
                    .w = try s.take(u32, 20000),
                    .labels = try s.fill(u32, 400, none),
                    .jumps = try s.take(arm64.Words.Jump, 1000),
                    .refs = try s.take(arm64.Words.Ref, 1000),
                    .sym_words = 2,
                },
            };
            const conf: arm64.Config = .{ .general = true, .saved_sse = 0 };
            try arm64.generate(f, s, conf, &p);
            for (p.code[0..p.n]) |i| {
                try expect(@backingInt(i.op) < @backingInt(arm64.as.Op.fmov));
                for ([_]u8{ i.d, i.a, i.b, i.c }) |g| try expect(g < arm64.as.vec);
            }
            return if (run) (try testing.simulate64(&p, s, conf, inputs, 10000)).mem else null;
        },
        .x86 => {
            const conf: x86_32.Config = .{ .general = true };
            var p: testing_x86_32.Program = try .init(s, 20000, 400);
            _ = try x86_32.generate(f, s, conf, &p);
            for (p.code[0..p.n]) |i| {
                for ([_]u8{ i.d, i.a, if (i.b == .reg) i.b.reg else 0 }) |g| try expect(g < x86_32.as.vec or g == x86_32.as.no_reg);
            }
            try p.bytes.finish();
            return if (run) (try testing_x86_32.simulate(&p, s, conf, .{}, inputs, 10000)).out.mem else null;
        },
    }
}

test "values in memory change places without a vector register" {
    // for (k = 0; k < 5; k++) { t = x[0]; x[0] = x[1]; ... x[n - 1] = t; }, kept in as many variables
    for (std.enums.values(Machine)) |m| for ([_]u32{ 3, 24 }) |n| for ([_]ir.Ty{ .i32, .i64 }) |ty| {
        var s: ir.Scratch = .{ .mem = &room };
        var b = try begin(&s, m);
        const p = try globals(&b, m);
        var slot: [24]u32 = undefined;
        for (slot[0..n], 0..) |*x, k| {
            x.* = try b.f.newSlot(8, 3);
            try b.set(x.*, ty, try b.add(.{ .op = .load, .ty = ty, .a = p, .imm = @intCast(8 * k) }));
        }
        const count = try b.f.newSlot(4, 2);
        try b.set(count, .i32, try b.con(.i32, 0));
        const head = try b.f.newBlock();
        const end = try b.f.newBlock();
        try b.goto(head);
        const first = try b.get(slot[0], ty);
        for (1..n) |k| try b.set(slot[k - 1], ty, try b.get(slot[k], ty));
        try b.set(slot[n - 1], ty, first);
        const next = try b.add(.{ .op = .add, .ty = .i32, .a = try b.get(count, .i32), .imm = 1 });
        try b.set(count, .i32, next);
        const less = try b.add(.{ .op = .icmp, .ty = .i32, .cc = .slt, .a = next, .imm = 5 });
        _ = try b.add(.{ .op = .cbr, .a = less });
        b.f.blocks[head].succ = .{ head, end };
        b.b = end;
        for (slot[0..n], 0..) |x, k| _ = try b.add(.{ .op = .store, .ty = ty, .a = p, .imm = @intCast(8 * k), .c = try b.get(x, ty) });
        try b.leave();
        try opt.optimize(b.f, &s, .{ .unaligned = true });
        const got = (try finish(&s, b.f, m, true)).?;
        var want: [testing.globals]u8 = undefined;
        for (&want, 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
        const before = want;
        for (0..n) |k| @memcpy(want[8 * k ..][0..ty.size()], before[8 * ((k + 5) % n) ..][0..ty.size()]);
        try std.testing.expectEqualSlices(u8, &want, &got);
    };
}

test "floats are computed by the library, in general registers" {
    for (std.enums.values(Machine)) |m| for ([_]ir.Ty{ .f32, .f64 }) |ty| {
        var s: ir.Scratch = .{ .mem = &room };
        var b = try begin(&s, m);
        const p = try globals(&b, m);
        // More of them than there are registers.
        var x: [20]V = undefined;
        for (&x, 0..) |*v, k| v.* = try b.add(.{ .op = .load, .ty = ty, .a = p, .imm = @intCast(8 * k) });
        var sum = try b.add(.{ .op = .iconst, .ty = ty, .imm = if (ty == .f32) 0x3f80_0000 else 0x3ff0_0000_0000_0000 });
        for (x) |v| sum = try b.add(.{ .op = .fadd, .ty = ty, .a = sum, .b = v });
        sum = try b.add(.{ .op = .fmul, .ty = ty, .a = sum, .b = x[3] });
        sum = try b.add(.{ .op = .fneg, .ty = ty, .a = sum });
        const less = try b.add(.{ .op = .fcmp, .ty = ty, .cc = .ult, .a = sum, .b = x[4] });
        sum = try b.add(.{ .op = .select, .ty = ty, .a = less, .b = sum, .c = x[5] });
        const whole = try b.add(.{ .op = .fptosi, .ty = .i32, .from = ty, .a = sum });
        const back = try b.add(.{ .op = .sitofp, .ty = ty, .from = .i32, .a = whole });
        _ = try b.add(.{ .op = .store, .ty = ty, .a = p, .c = back });
        try b.leave();
        try opt.optimize(b.f, &s, .{ .unaligned = true });
        try expect(softfloat.hasFloats(b.f));
        try std.testing.expectError(error.Unsupported, finish(&s, b.f, m, false));
        try softfloat.run(b.f, convention(m), Libs{});
        try expect(!softfloat.hasFloats(b.f));
        var calls: u32 = 0;
        for (b.f.rpo[0..b.f.nr]) |k| {
            var v = b.f.blocks[k].first;
            while (v != none) : (v = b.f.insts[v].next) if (b.f.insts[v].op == .call) {
                calls += 1;
                const c = b.f.call(v);
                // Two numbers of 64 bits, or one of 32.
                if (m == .x86) try expect(c.stack_size == if (c.nargs == 2) 2 * ty.size() else if (b.f.typeOf(b.f.args(v)[0]) == .i64) @as(u32, 8) else 4);
            };
        }
        // 20 additions, the product, the comparison and two conversions.
        try expectEqual(24, calls);
        _ = try finish(&s, b.f, m, false);
    };
}

test "bits are counted without a vector register" {
    for ([_]ir.Ty{ .i32, .i64 }) |ty| {
        var s: ir.Scratch = .{ .mem = &room };
        var b = try begin(&s, .arm64);
        const p = try globals(&b, .arm64);
        const x = try b.add(.{ .op = .load, .ty = ty, .a = p });
        _ = try b.add(.{ .op = .store, .ty = ty, .a = p, .c = try b.add(.{ .op = .popcnt, .ty = ty, .a = x }) });
        try b.leave();
        try opt.optimize(b.f, &s, .{});
        const got = (try finish(&s, b.f, .arm64, true)).?;
        var before: [8]u8 = undefined;
        for (&before, 0..) |*y, i| y.* = @truncate(i *% 37 +% 11);
        const n = @popCount(std.mem.readInt(u64, &before, .little) & if (ty == .i64) ~@as(u64, 0) else 0xffff_ffff);
        try expectEqual(@as(u64, n), if (ty == .i64) std.mem.readInt(u64, got[0..8], .little) else std.mem.readInt(u32, got[0..4], .little));
    }
}

test "8 bytes at once on 32-bit x86" {
    var s: ir.Scratch = .{ .mem = &room };
    var b = try begin(&s, .x86);
    const p = try globals(&b, .x86);
    const x = try b.add(.{ .op = .load, .ty = .i64, .a = p, .flags = .{ .ordered = true, .@"volatile" = true } });
    _ = try b.add(.{ .op = .store, .ty = .i64, .a = p, .imm = 16, .c = x, .flags = .{ .ordered = true, .@"volatile" = true } });
    try b.leave();
    try opt.cfg.analyze(b.f, &s);
    const got = (try finish(&s, b.f, .x86, true)).?;
    try std.testing.expectEqualSlices(u8, got[0..8], got[16..24]);
}
