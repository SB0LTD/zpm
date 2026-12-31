//! The random functions of testing.sig on a simulated z/Architecture processor.

const std = @import("std");
const opt = @import("opt.sig");
const t = @import("testing.sig");
const ir = opt.ir;
const z = opt.s390x;
const as = z.as;
const Ty = ir.Ty;
const B = ir.B;
const none = ir.none;
const Failure = t.Failure;

/// Where testing.sig puts parameters and arguments, as registers of this machine. The sixth
/// goes into one that a function has to give back.
fn argument(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return switch (l.kind) {
        .stack => loc,
        .sse => ir.Loc.sse(2 * l.n),
        .gp => ir.Loc.gp(switch (l.n) {
            7 => 2,
            6 => 3,
            2 => 4,
            1 => 5,
            8 => 6,
            else => 7,
        }),
    };
}
/// The two results.
fn result(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return if (loc == none) none else ir.Loc.gp(if (l.n == 0) 2 else 3);
}
const gp_clobber: u32 = 0x403f;
const sse_clobber: u32 = 0x00ff;

fn conventions(f: *ir.Func) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => f.insts[v].aux = argument(f.insts[v].aux),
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

const Cpu = struct {
    /// 0-15 general, 16-31 floating; below an f32 lies anything.
    r: [32]u64 = undefined,
    /// The condition code, where it is one that this program may ask for.
    cc: ?u2 = null,
    m: t.Mem = .{ .big = true },
    /// Something happened that the interpreter does differently, and the language does not define.
    odd: bool = false,

    const junk: u64 = 0xdead_1234;

    fn set(c: *Cpu, d: u8, v: u64) Failure!void {
        if (d > 15) return error.BadRegister;
        if (d == 15 and v % 8 != 0) return error.BadStack;
        c.r[d] = v;
    }
    fn set32(c: *Cpu, d: u8, v: u64) Failure!void {
        if (d > 15) return error.BadRegister;
        try c.set(d, (c.r[d] & 0xffff_ffff_0000_0000) | (v & 0xffff_ffff));
    }
    fn extended(v: u64) u64 {
        return @bitCast(ir.signExtend(@bitCast(v), 32));
    }
    fn general(c: *const Cpu, g: u8) Failure!u64 {
        if (g > 15) return error.BadRegister;
        return c.r[g];
    }
    /// A base or an index: 0 is none.
    fn based(c: *const Cpu, g: u8) Failure!i64 {
        return if (g == 0) 0 else @bitCast(try c.general(g));
    }
    /// The bits of the float in `g`.
    fn float(c: *const Cpu, g: u8, ty: Ty) Failure!u64 {
        if (g < 16 or g > 31) return error.BadRegister;
        return if (ty == .f64) c.r[g] else c.r[g] >> 32;
    }
    fn setFloat(c: *Cpu, g: u8, ty: Ty, v: u64) Failure!void {
        if (g < 16 or g > 31) return error.BadRegister;
        c.r[g] = if (ty == .f64) v else (v << 32) | junk;
    }
    fn calc(c: *Cpu, op: ir.Op, d: u8, x: u64, y: u64) Failure!void {
        try c.set(d, try t.laneOp(op, .i64, x, y, 0));
    }
    fn calc32(c: *Cpu, op: ir.Op, d: u8, x: u64, y: u64) Failure!void {
        try c.set32(d, try t.laneOp(op, .i32, x & 0xffff_ffff, y & 0xffff_ffff, 0));
    }
    fn order(a: i64, b: i64) u2 {
        return if (a == b) 0 else if (a < b) 1 else 2;
    }
    fn unsignedOrder(a: u64, b: u64) u2 {
        return if (a == b) 0 else if (a < b) 1 else 2;
    }
    fn pair(c: *Cpu, d: u8) Failure!void {
        _ = c;
        if (d & 1 != 0 or d > 14) return error.BadRegister;
    }
};
/// What an instruction leaves in the condition code is of no use to these programs.
fn spoils(op: as.Op) bool {
    return switch (op) {
        .agr, .ar, .sgr, .sr, .ngr, .nr, .ogr, .@"or", .xgr, .xr, .lcgr, .lcr, .flogr, .popcnt => true,
        .agrk, .ark, .sgrk, .srk, .ngrk, .nrk, .ogrk, .ork, .xgrk, .xrk => true,
        .aghi, .ahi, .agfi, .afi, .nill, .nihf, .nilf, .oihf, .oilf, .xihf, .xilf, .risbg, .srag, .sra => true,
        .adbr, .aebr, .sdbr, .sebr, .cfebr, .cfdbr, .cgebr, .cgdbr, .call => true,
        else => false,
    };
}

/// Runs the instructions of `p`, whose `finish` has not failed. `odd`: see `Cpu.odd`.
pub fn simulate(p: *const z.Code, s: *ir.Scratch, conf: z.Config, locs: []const u32, tys: []const Ty, in: []const u64, budget: u32, odd: *bool) (Failure || ir.Error)!t.Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    c.* = .{};
    defer odd.* = c.odd;
    for (&c.r, 0..) |*x, i| x.* = 0xdead_0000_beef_0001 *% (i + 3);
    for (c.m.b[0..t.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[t.globals..], 0x55);
    const entry_sp: i64 = t.base + t.mem_size - 1024;
    c.r[15] = @bitCast(entry_sp);
    for (locs, tys, in) |loc, ty, x| {
        const l: ir.Loc = @bitCast(loc);
        const y: u64 = switch (ty) {
            .i32 => x | (Cpu.junk << 32),
            .i8 => x | 0x5500,
            .f32 => (x << 32) | Cpu.junk,
            else => x,
        };
        switch (l.kind) {
            .gp => c.r[l.n] = y,
            .sse => c.r[16 + l.n] = y,
            .stack => try c.m.store(entry_sp + 160 + l.n, .i64, .{ y, 0, 0, 0 }),
        }
    }
    const entry = c.r;
    var trace: u64 = 1;
    var pc: usize = 0;
    var left = budget;
    while (true) {
        if (left == 0) return error.TooLong;
        left -= 1;
        if (pc >= p.n) return error.BadAddress;
        const i = &p.m[pc];
        const to: usize = if (i.aux != none) (if (i.aux < p.labels.len) p.labels[i.aux] else 0) else @intCast(@max(0, @as(i64, @intCast(pc)) +% i.to));
        pc += 1;
        const d = c.r[i.d];
        const a = c.r[i.a];
        const b = c.r[i.b];
        const sa: i64 = @bitCast(a);
        const sb: i64 = @bitCast(b);
        const wa = ir.signExtend(sa, 32);
        const wb = ir.signExtend(sb, 32);
        const imm: u64 = @bitCast(i.imm);
        const lo: u64 = 0xffff_ffff;
        const ty: Ty = switch (i.op) {
            .ler, .lzer, .aebr, .sebr, .meebr, .debr, .maebr, .sqebr, .cebr, .fiebr, .cefbr, .cegbr, .cfebr, .cgebr => .f32,
            else => .f64,
        };
        if (spoils(i.op)) c.cc = null;
        // Of `multi` the first and the last register, else a base and an index.
        const at: i64 = switch (as.info(i.op).f) {
            .mem => (try c.based(i.a)) +% (try c.based(i.b)) +% i.imm,
            .multi => (try c.based(i.a)) +% i.imm,
            .rsy, .rs => (try c.based(i.b)) +% i.imm,
            else => 0,
        };
        const n: u64 = @as(u64, @bitCast(at)) & 63;
        const n6: u6 = @intCast(n);
        switch (i.op) {
            .lgr => try c.set(i.d, try c.general(i.a)),
            .lr => try c.set32(i.d, try c.general(i.a)),
            .agr => try c.calc(.add, i.d, d, a),
            .ar => try c.calc32(.add, i.d, d, a),
            .sgr => try c.calc(.sub, i.d, d, a),
            .sr => try c.calc32(.sub, i.d, d, a),
            .ngr => try c.calc(.@"and", i.d, d, a),
            .nr => try c.calc32(.@"and", i.d, d, a),
            .ogr => try c.calc(.@"or", i.d, d, a),
            .@"or" => try c.calc32(.@"or", i.d, d, a),
            .xgr => try c.calc(.xor, i.d, d, a),
            .xr => try c.calc32(.xor, i.d, d, a),
            .msgr => try c.calc(.mul, i.d, d, a),
            .msr => try c.calc32(.mul, i.d, d, a),
            .lcgr => try c.calc(.neg, i.d, a, 0),
            .lcr => try c.calc32(.neg, i.d, a, 0),
            .lgfr => try c.set(i.d, @bitCast(wa)),
            .llgfr => try c.set(i.d, a & lo),
            .lghr => try c.set(i.d, @bitCast(ir.signExtend(sa, 16))),
            .llghr => try c.set(i.d, a & 0xffff),
            .lgbr => try c.set(i.d, @bitCast(ir.signExtend(sa, 8))),
            .llgcr => try c.set(i.d, a & 0xff),
            .lrvgr => try c.set(i.d, @byteSwap(a)),
            .lrvr => try c.set32(i.d, @byteSwap(a) >> 32),
            .flogr => {
                try c.pair(i.d);
                const k = @clz(a);
                try c.set(i.d, k);
                try c.set(i.d + 1, if (k == 64) 0 else a & ~(@as(u64, 1) << @intCast(63 - k)));
            },
            .mlgr => {
                try c.pair(i.d);
                const x = @as(u128, c.r[i.d + 1]) * a;
                try c.set(i.d, @truncate(x >> 64));
                try c.set(i.d + 1, @truncate(x));
            },
            .dlgr, .dlr => {
                try c.pair(i.d);
                const l = i.op == .dlgr;
                const bits: u6 = if (l) 63 else 31;
                const y = if (l) a else a & lo;
                const h = if (l) d else d & lo;
                const x = ((@as(u128, h) << bits) << 1) | (if (l) c.r[i.d + 1] else c.r[i.d + 1] & lo);
                if (y == 0 or h >= y) return error.Trap;
                if (l) {
                    try c.set(i.d, @intCast(x % y));
                    try c.set(i.d + 1, @intCast(x / y));
                } else {
                    try c.set32(i.d, @intCast(x % y));
                    try c.set32(i.d + 1, @intCast(x / y));
                }
            },
            .dsgr, .dsgfr => {
                try c.pair(i.d);
                const x = c.r[i.d + 1];
                const y: u64 = if (i.op == .dsgr) a else @bitCast(wa);
                try c.calc(.srem, i.d, x, y);
                try c.calc(.sdiv, i.d + 1, x, y);
            },
            .popcnt => {
                if (i.c != 8) return error.Unsupported;
                try c.set(i.d, @popCount(a));
            },
            .cgr => c.cc = Cpu.order(sa, sb),
            .cr => c.cc = Cpu.order(wa, wb),
            .clgr => c.cc = Cpu.unsignedOrder(a, b),
            .clr => c.cc = Cpu.unsignedOrder(a & lo, b & lo),
            .cgfi => c.cc = Cpu.order(sa, i.imm),
            .cfi => c.cc = Cpu.order(wa, i.imm),
            .clgfi => c.cc = Cpu.unsignedOrder(a, imm),
            .clfi => c.cc = Cpu.unsignedOrder(a & lo, imm),
            .tmll, .tmlh, .tmhl, .tmhh => {
                const m = imm << switch (i.op) {
                    .tmll => 0,
                    .tmlh => 16,
                    .tmhl => 32,
                    else => 48,
                };
                const x = a & m;
                // Of the others the highest bit decides.
                c.cc = if (x == 0) 0 else if (x == m) 3 else if (@clz(x) == @clz(m)) 2 else 1;
            },
            .ipm => try c.set32(i.d, (d & 0xff_ffff) | 0x0500_0000 | (@as(u64, c.cc orelse return error.BadFlags) << 28)),
            .agrk => try c.calc(.add, i.d, a, b),
            .ark => try c.calc32(.add, i.d, a, b),
            .sgrk => try c.calc(.sub, i.d, a, b),
            .srk => try c.calc32(.sub, i.d, a, b),
            .ngrk => try c.calc(.@"and", i.d, a, b),
            .nrk => try c.calc32(.@"and", i.d, a, b),
            .ogrk => try c.calc(.@"or", i.d, a, b),
            .ork => try c.calc32(.@"or", i.d, a, b),
            .xgrk => try c.calc(.xor, i.d, a, b),
            .xrk => try c.calc32(.xor, i.d, a, b),
            .locgr => if ((@as(u8, 8) >> (c.cc orelse return error.BadFlags)) & i.c != 0) try c.set(i.d, try c.general(i.a)),
            .lghi, .lgfi, .llilf => try c.set(i.d, imm),
            .llihf => try c.set(i.d, imm << 32),
            .iihf => try c.set(i.d, (d & lo) | (imm << 32)),
            .iilf => try c.set32(i.d, imm),
            .aghi, .agfi => try c.calc(.add, i.d, d, imm),
            .ahi, .afi => try c.calc32(.add, i.d, d, imm),
            .mghi, .msgfi => try c.calc(.mul, i.d, d, imm),
            .mhi, .msfi => try c.calc32(.mul, i.d, d, imm),
            .nill => try c.set(i.d, d & (imm | ~@as(u64, 0xffff))),
            .nihf => try c.set(i.d, d & ((imm << 32) | lo)),
            .nilf => try c.set32(i.d, d & imm),
            .oihf => try c.set(i.d, d | (imm << 32)),
            .oilf => try c.set32(i.d, d | imm),
            .xihf => try c.set(i.d, d ^ (imm << 32)),
            .xilf => try c.set32(i.d, d ^ imm),
            .risbg => {
                const x = std.math.rotl(u64, a, @as(u6, @intCast((imm >> 16) & 63)));
                const first: u6 = @intCast(imm & 63);
                const last: u6 = @intCast((imm >> 8) & 63);
                // Bit 0 is the highest here.
                const from = ~@as(u64, 0) >> first;
                const until = ~@as(u64, 0) << (63 - last);
                const m = if (first <= last) from & until else from | until;
                try c.set(i.d, (x & m) | (if ((imm >> 15) & 1 != 0) 0 else d & ~m));
            },
            .sllg => try c.set(i.d, a << n6),
            .srlg => try c.set(i.d, a >> n6),
            .srag => try c.set(i.d, @bitCast(sa >> n6)),
            .rllg => try c.set(i.d, std.math.rotl(u64, a, n6)),
            .rll => try c.set32(i.d, std.math.rotl(u32, @as(u32, @truncate(a)), @as(u5, @truncate(n)))),
            .sll => try c.set32(i.d, (d & lo) << n6),
            .srl => try c.set32(i.d, (d & lo) >> n6),
            .sra => try c.set32(i.d, @bitCast(ir.signExtend(@bitCast(d), 32) >> n6)),
            .la => try c.set(i.d, @bitCast(at)),
            .lg => try c.set(i.d, (try c.m.load(at, .i64))[0]),
            .l => try c.set32(i.d, (try c.m.load(at, .i32))[0]),
            .lgf => try c.set(i.d, @bitCast(ir.signExtend(@bitCast((try c.m.load(at, .i32))[0]), 32))),
            .llgf => try c.set(i.d, (try c.m.load(at, .i32))[0]),
            .lgh => try c.set(i.d, @bitCast(ir.signExtend(@bitCast((try c.m.load(at, .i16))[0]), 16))),
            .llgh => try c.set(i.d, (try c.m.load(at, .i16))[0]),
            .lgb => try c.set(i.d, @bitCast(ir.signExtend(@bitCast((try c.m.load(at, .i8))[0]), 8))),
            .llgc => try c.set(i.d, (try c.m.load(at, .i8))[0]),
            .stg => try c.m.store(at, .i64, .{ try c.general(i.d), 0, 0, 0 }),
            .st => try c.m.store(at, .i32, .{ try c.general(i.d), 0, 0, 0 }),
            .sth => try c.m.store(at, .i16, .{ try c.general(i.d), 0, 0, 0 }),
            .stc => try c.m.store(at, .i8, .{ try c.general(i.d), 0, 0, 0 }),
            .ld => try c.setFloat(i.d, .f64, (try c.m.load(at, .i64))[0]),
            .le => try c.setFloat(i.d, .f32, (try c.m.load(at, .i32))[0]),
            .std => try c.m.store(at, .i64, .{ try c.float(i.d, .f64), 0, 0, 0 }),
            .ste => try c.m.store(at, .i32, .{ try c.float(i.d, .f32), 0, 0, 0 }),
            .stmg, .lmg => {
                if (i.c < i.d or i.c > 15) return error.BadRegister;
                for (i.d..i.c + 1, 0..) |g, k| {
                    const o = at + 8 * @as(i64, @intCast(k));
                    if (i.op == .stmg) try c.m.store(o, .i64, .{ c.r[g], 0, 0, 0 }) else try c.set(@intCast(g), (try c.m.load(o, .i64))[0]);
                }
            },
            .cs, .csg => {
                const l: Ty = if (i.op == .cs) .i32 else .i64;
                if (@mod(at, @as(i64, l.size())) != 0) return error.BadAddress;
                const x = (try c.m.load(at, l))[0];
                const same = x == (if (i.op == .cs) d & lo else d);
                if (same) {
                    try c.m.store(at, l, .{ try c.general(i.c), 0, 0, 0 });
                } else if (i.op == .cs) try c.set32(i.d, x) else try c.set(i.d, x);
                c.cc = if (same) 0 else 1;
            },
            .brc => {
                if (i.c == 15 or (@as(u8, 8) >> (c.cc orelse return error.BadFlags)) & i.c != 0) pc = to;
            },
            .cgrj, .crj, .clgrj, .clrj, .cgij, .cij, .clgij, .clij => {
                const x: u2 = switch (i.op) {
                    .cgrj => Cpu.order(sa, sb),
                    .crj => Cpu.order(wa, wb),
                    .clgrj => Cpu.unsignedOrder(a, b),
                    .clrj => Cpu.unsignedOrder(a & lo, b & lo),
                    .cgij => Cpu.order(sa, i.imm),
                    .cij => Cpu.order(wa, i.imm),
                    .clgij => Cpu.unsignedOrder(a, imm),
                    else => Cpu.unsignedOrder(a & lo, imm),
                };
                if ((@as(u8, 8) >> x) & i.c != 0) pc = to;
            },
            .ldr => {
                var x = try c.float(i.a, .f64);
                // Every NaN as the same one, as the interpreter computes.
                if (i.from == .f32) x = (t.fromF(.f32, t.toF(.f32, x >> 32)) << 32) | Cpu.junk;
                if (i.from == .f64) x = t.fromF(.f64, t.toF(.f64, x));
                try c.setFloat(i.d, .f64, x);
            },
            .lzdr, .lzer => try c.setFloat(i.d, ty, 0),
            .ldgr => try c.setFloat(i.d, .f64, try c.general(i.a)),
            .lgdr => try c.set(i.d, try c.float(i.a, .f64)),
            .adbr, .aebr, .sdbr, .sebr, .mdbr, .meebr, .ddbr, .debr => {
                const op: ir.Op = switch (i.op) {
                    .adbr, .aebr => .fadd,
                    .sdbr, .sebr => .fsub,
                    .mdbr, .meebr => .fmul,
                    else => .fdiv,
                };
                try c.setFloat(i.d, ty, try t.laneOp(op, ty, try c.float(i.d, ty), try c.float(i.a, ty), 0));
            },
            .madbr, .maebr => try c.setFloat(i.d, ty, try t.laneOp(.fma, ty, try c.float(i.a, ty), try c.float(i.b, ty), try c.float(i.d, ty))),
            .sqdbr, .sqebr => try c.setFloat(i.d, ty, try t.laneOp(.fsqrt, ty, try c.float(i.a, ty), 0, 0)),
            .lcdfr => try c.setFloat(i.d, .f64, (try c.float(i.a, .f64)) ^ (1 << 63)),
            .lpdfr => try c.setFloat(i.d, .f64, (try c.float(i.a, .f64)) & ~@as(u64, 1 << 63)),
            .cdbr, .cebr => {
                const x = t.toF(ty, try c.float(i.a, ty));
                const y = t.toF(ty, try c.float(i.b, ty));
                c.cc = if (x == y) 0 else if (x < y) 1 else if (x > y) 2 else 3;
            },
            .fidbr, .fiebr => {
                const x = t.toF(ty, try c.float(i.a, ty));
                try c.setFloat(i.d, ty, t.fromF(ty, switch (i.c) {
                    5 => @trunc(x),
                    6 => @ceil(x),
                    7 => @floor(x),
                    else => return error.Unsupported,
                }));
            },
            .ldebr => try c.setFloat(i.d, .f64, t.fromF(.f64, t.toF(.f32, try c.float(i.a, .f32)))),
            .ledbr => try c.setFloat(i.d, .f32, t.fromF(.f32, t.toF(.f64, try c.float(i.a, .f64)))),
            .cefbr => try c.setFloat(i.d, .f32, @as(u32, @bitCast(@as(f32, @floatFromInt(wa))))),
            .cegbr => try c.setFloat(i.d, .f32, @as(u32, @bitCast(@as(f32, @floatFromInt(sa))))),
            .cdfbr => try c.setFloat(i.d, .f64, @bitCast(@as(f64, @floatFromInt(wa)))),
            .cdgbr => try c.setFloat(i.d, .f64, @bitCast(@as(f64, @floatFromInt(sa)))),
            .cfebr, .cfdbr, .cgebr, .cgdbr => {
                if (i.c != 5) return error.Unsupported;
                const word = i.op == .cfebr or i.op == .cfdbr;
                const x = t.toF(ty, try c.float(i.a, ty));
                // Not a number is the least of all; the interpreter says 0.
                if (x != x) c.odd = true;
                const y = if (x != x) @as(u64, 1) << (if (word) 31 else 63) else t.toInt(if (word) .i32 else .i64, x, true);
                if (word) try c.set32(i.d, y) else try c.set(i.d, y);
            },
            .sym => {
                c.r[1] = 0xbad1;
                try c.set(i.d, @bitCast(t.base + i.imm));
            },
            .call => {
                var sum: u64 = i.aux;
                for (0..t.callee_args) |k| {
                    const q = t.argument(k);
                    const l: ir.Loc = @bitCast(argument(q.loc));
                    var x = switch (l.kind) {
                        .gp => c.r[l.n],
                        .sse => try c.float(@intCast(16 + l.n), q.ty),
                        .stack => (try c.m.load(@as(i64, @bitCast(c.r[15])) + 160 + l.n, .i64))[0],
                    };
                    x = t.mask(.{ x, 0, 0, 0 }, q.ty)[0];
                    sum = (sum ^ x) *% 0x100000001b3;
                }
                const r = t.callee(&c.m, &trace, sum);
                for (0..16) |g| if ((gp_clobber >> @intCast(g)) & 1 != 0) {
                    c.r[g] = 0xbad0_bad0_bad0_bad0 +% g;
                };
                for (0..16) |g| if ((sse_clobber >> @intCast(g)) & 1 != 0) {
                    c.r[16 + g] = 0xbad0_bad0_bad0_bad0 +% g;
                };
                // Its own registers are saved in what this function has left it for that.
                @memset(try c.m.at(@bitCast(c.r[15]), 160), 0x77);
                c.r[2] = r;
                c.r[3] = ~r;
            },
            .bcr => {
                if (i.a == 0) continue; // the barrier
                if (i.c != 15 or i.a != 14) return error.Unsupported;
                if (c.r[14] != entry[14] or c.r[15] != entry[15] or c.r[11] != entry[11]) return error.BadReturn;
                for (0..16) |g| {
                    if ((conf.saved_gp >> @intCast(g)) & 1 != 0 and c.r[g] != entry[g]) return error.BadReturn;
                    if ((conf.saved_sse >> @intCast(g)) & 1 != 0 and c.r[16 + g] != entry[16 + g]) return error.BadReturn;
                }
                return .{ .ret = c.r[2], .trace = trace, .mem = c.m.b[0..t.globals].* };
            },
            .trap => return error.Trap,
            else => return error.Unsupported,
        }
    }
}

/// The bytes of `p` are its instructions.
fn reread(p: *const z.Code) !void {
    for (p.m[0..p.n], p.at[0..p.n], p.size[0..p.n]) |m0, at, size| {
        if (as.info(m0.op).f == .pseudo or as.isJump(m0.op)) continue;
        var m = m0;
        m.from = .void;
        m.loc = 0;
        for ([_]*u8{ &m.d, &m.a, &m.b, &m.c }) |g| g.* &= 15;
        const back = as.decode(p.bytes[at..][0..size]) orelse return error.WrongMachineCode;
        if (!std.meta.eql(m, back)) return error.WrongMachineCode;
    }
}

fn code(s: *ir.Scratch) ir.Error!z.Code {
    return .{
        .m = try s.take(as.M, 100000),
        .at = try s.take(u32, 100001),
        .size = try s.take(u16, 100000),
        .labels = try s.fill(u32, 4000, none),
        .bytes = try s.take(u8, 600000),
        .refs = try s.take(z.Code.Ref, 8000),
    };
}

/// One seed, as `testing.check`.
pub fn check(mem: []align(16) u8, seed: u64, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 });
    var g: t.Gen = .{ .f = &f, .r = r, .big = seed % 3 == 0, .arm = true, .scalar = true };
    try g.run();
    f.big = true;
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
    try opt.optimize(&f, &s, .{});
    for (in, want) |x, o| if (!std.meta.eql(try t.interpret(&f, &s, x, 2_000_000, true), o)) return error.WrongAfterPass;
    conventions(&f);
    if (verbose) |w| {
        try w.writeAll("== optimized\n");
        try opt.print.write(&f, w);
        try w.flush();
    }
    const conf: z.Config = .{ .frame = r.boolean(), .distinct_ops = r.boolean(), .load_store_on_cond = r.boolean(), .miscellaneous_extensions_3 = r.boolean() };
    var p = try code(&s);
    z.generate(&f, &s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    try p.finish();
    try reread(&p);
    if (verbose) |w| {
        try w.writeAll("== generated\n");
        try opt.print.write(&f, w);
        for (p.m[0..p.n], 0..) |m, k| {
            for (p.labels, 0..) |l, b| if (l == k) try w.print("b{d}:\n", .{b});
            try w.print("  {d}: {x} {s} d={d} a={d} b={d} c={d} imm={d} aux={d} to={d}\n", .{ k, p.at[k], @tagName(m.op), m.d, m.a, m.b, m.c, m.imm, @as(i32, @bitCast(m.aux)), m.to });
        }
        try w.flush();
    }
    var locs: [t.params.len]u32 = undefined;
    var tys: [t.params.len]Ty = undefined;
    for (t.params, &locs, &tys) |q, *l, *ty| {
        l.* = argument(q.loc);
        ty.* = q.ty;
    }
    for (in, want) |x, o| {
        var odd = false;
        const got = simulate(&p, &s, conf, &locs, &tys, &x, 4_000_000, &odd) catch |e| {
            if (odd) break;
            return e;
        };
        if (odd) break;
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) }); if (verbose != null) for (&o.mem, &got.mem, 0..) |q, w, k| if (q != w) std.debug.print("DIFF {x}: {x} {x}\n", .{ k, q, w });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

test "random functions do the same on z/Architecture" {
    var st: t.Stats = .{};
    for (0..300) |seed| check(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    };
    try std.testing.expect(st.ran > 200);
}

/// One block of `body` between parameters and a result, run on `in`.
fn small(conf: z.Config, tys: []const Ty, in: []const u64, out: Ty, body: *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V) !u64 {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 40, .extra = 200, .slots = 40 });
    f.big = true;
    const b = try f.newBlock();
    var x: [8]ir.V = undefined;
    var locs: [8]u32 = undefined;
    for (tys, x[0..tys.len], locs[0..tys.len], 0..) |ty, *v, *l, k| {
        l.* = if (ty.isSse()) ir.Loc.sse(@intCast(2 * k)) else ir.Loc.gp(@intCast(2 + k));
        v.* = try f.append(b, .{ .op = .param, .ty = ty, .aux = l.* });
    }
    var r = try body(&f, b, x[0..tys.len]);
    if (out.isSse()) r = try f.append(b, .{ .op = .bitcast, .ty = Ty.int(out.size()), .from = out, .a = r });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, r, ir.Loc.gp(2) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    var p = try code(&s);
    try z.generate(&f, &s, conf, &p);
    try p.finish();
    var odd = false;
    const o = try simulate(&p, &s, conf, locs[0..tys.len], tys, in, 100_000, &odd);
    return o.ret;
}

test "rounding" {
    const F = struct {
        fn floor(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .fround, .ty = .f64, .a = x[0], .imm = 1 });
        }
        fn ceil(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return f.append(b, .{ .op = .fround, .ty = .f32, .a = x[0], .imm = 2 });
        }
    };
    for ([_]f64{ 1.5, -1.5, 0.25, -0.25, 0, -0.0, 1e300, -4503599627370497, 4503599627370495.5, std.math.inf(f64) }) |x| {
        try std.testing.expectEqual(@as(u64, @bitCast(@floor(x))), try small(.{}, &.{.f64}, &.{@bitCast(x)}, .f64, F.floor));
        const y: f32 = @floatCast(x);
        const got = try small(.{}, &.{.f32}, &.{@as(u32, @bitCast(y))}, .f32, F.ceil);
        try std.testing.expectEqual(@as(u32, @bitCast(@ceil(y))), @as(u32, @truncate(got)));
    }
}
test "upper halves, bits and choices" {
    const F = struct {
        fn high(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const u = try f.append(b, .{ .op = .mulhu, .ty = .i32, .a = x[0], .b = x[1] });
            const i = try f.append(b, .{ .op = .mulhs, .ty = .i32, .a = x[0], .b = x[1] });
            return f.append(b, .{ .op = .xor, .ty = .i32, .a = u, .b = i });
        }
        fn least(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const c = try f.append(b, .{ .op = .icmp, .ty = .i32, .cc = .ult, .a = x[0], .b = x[1] });
            return f.append(b, .{ .op = .select, .ty = .i32, .a = c, .b = x[0], .c = x[1] });
        }
        fn bit(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const m = try f.append(b, .{ .op = .@"and", .ty = .i32, .a = x[0], .imm = 1 << 20 });
            const c = try f.append(b, .{ .op = .icmp, .ty = .i32, .cc = .ne, .a = m, .imm = 0 });
            const o = try f.append(b, .{ .op = .@"or", .ty = .i32, .a = x[1], .imm = 1 << 20 });
            return f.append(b, .{ .op = .select, .ty = .i32, .a = c, .b = o, .c = x[0] });
        }
        fn turn(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const l = try f.append(b, .{ .op = .shl, .ty = .i32, .a = x[0], .imm = 7 });
            const h = try f.append(b, .{ .op = .shr, .ty = .i32, .a = x[0], .imm = 25 });
            return f.append(b, .{ .op = .@"or", .ty = .i32, .a = l, .b = h });
        }
    };
    const ab = [_][2]u32{ .{ 1, 2 }, .{ 0xffff_ffff, 0xffff_fffe }, .{ 0x8000_0000, 3 }, .{ 0x1234_5678, 0x9abc_def0 }, .{ 7, 7 } };
    for (ab) |x| {
        const in = [_]u64{ x[0], x[1] };
        const tys = [_]Ty{ .i32, .i32 };
        const u: u32 = @truncate((@as(u64, x[0]) * x[1]) >> 32);
        const i: u32 = @truncate(@as(u64, @bitCast(@as(i64, @as(i32, @bitCast(x[0]))) * @as(i32, @bitCast(x[1])))) >> 32);
        const want = [_]u32{ u ^ i, @min(x[0], x[1]), if (x[0] & (1 << 20) != 0) x[1] | (1 << 20) else x[0], std.math.rotl(u32, x[0], @as(u5, 7)) };
        for (want, [_]*const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V{ F.high, F.least, F.bit, F.turn }) |w, body| {
            for ([_]bool{ false, true }) |new| {
                const got = try small(.{ .distinct_ops = new, .load_store_on_cond = new }, &tys, &in, .i32, body);
                try std.testing.expectEqual(w, @as(u32, @truncate(got)));
            }
        }
    }
}
test "every comparison as a value and as a choice" {
    const Body = *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V;
    const F = struct {
        fn all(comptime ty: Ty, comptime cc: ir.Cc, comptime choice: bool) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const c = try f.append(b, .{ .op = if (ty.isInt()) .icmp else .fcmp, .ty = ty, .cc = cc, .a = x[0], .b = x[1] });
                    if (!choice) return f.append(b, .{ .op = .zext, .ty = .i64, .from = .i8, .a = c });
                    const y = try f.append(b, .{ .op = .iconst, .ty = .i64, .imm = 1 });
                    const n = try f.append(b, .{ .op = .iconst, .ty = .i64, .imm = 0 });
                    return f.append(b, .{ .op = .select, .ty = .i64, .a = c, .b = y, .c = n });
                }
            }.body;
        }
    };
    const nan: u64 = @bitCast(std.math.nan(f64));
    const one: u64 = @bitCast(@as(f64, 1));
    const two: u64 = @bitCast(@as(f64, 2));
    inline for ([_]Ty{ .i8, .i32, .i64, .f64 }) |ty| inline for (std.enums.values(ir.Cc)) |cc| {
        if (ty.isInt() or !cc.isSigned()) inline for ([_]bool{ false, true }) |choice| {
            const ints = [_][2]u64{ .{ 1, 1 }, .{ 1, 2 }, .{ 2, 1 }, .{ ~@as(u64, 0), 1 }, .{ 1, ~@as(u64, 0) } };
            const floats = [_][2]u64{ .{ one, one }, .{ one, two }, .{ two, one }, .{ nan, one }, .{ one, nan } };
            for (if (ty.isInt()) ints else floats) |x| {
                const p: f64 = @bitCast(x[0]);
                const q: f64 = @bitCast(x[1]);
                const want = if (ty.isInt()) cc.eval(@bitCast(x[0]), @bitCast(x[1]), ty.bits()) else switch (cc) {
                    .eq => p == q,
                    .ne => p != q,
                    .ult => p < q,
                    .ule => p <= q,
                    .ugt => p > q,
                    else => p >= q,
                };
                for ([_]bool{ false, true }) |new| {
                    try std.testing.expectEqual(@as(u64, @intFromBool(want)), try small(.{ .load_store_on_cond = new }, &.{ ty, ty }, &x, .i64, F.all(ty, cc, choice)));
                }
            }
        };
    };
}
test "the arguments of a variadic function lie where its caller left room" {
    const F = struct {
        fn third(f: *ir.Func, b: B, _: []const ir.V) ir.Error!ir.V {
            const a = try f.append(b, .{ .op = .frame, .ty = .i64, .imm = 2 });
            const x = try f.append(b, .{ .op = .load, .ty = .i64, .a = a, .imm = 16 + 16 });
            const y = try f.append(b, .{ .op = .load, .ty = .i64, .a = a, .imm = 128 + 24 });
            return f.append(b, .{ .op = .add, .ty = .i64, .a = x, .b = y });
        }
    };
    // The fourth of `small`'s parameters arrives in f6.
    try std.testing.expectEqual(99 + 7, try small(.{ .varargs = true }, &.{ .i64, .i64, .i64, .f64 }, &.{ 5, 6, 99, 7 }, .i64, F.third));
}
test "a large frame touches its pages" {
    const F = struct {
        fn far(comptime size: u32) *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const a = try f.append(b, .{ .op = .slot, .ty = f.ptr, .aux = try f.newSlot(size, 3) });
                    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = a, .c = x[0], .flags = .{ .@"volatile" = true } });
                    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = a, .c = x[1], .imm = size - 8, .flags = .{ .@"volatile" = true } });
                    return f.append(b, .{ .op = .load, .ty = .i32, .a = a, .flags = .{ .@"volatile" = true } });
                }
            }.body;
        }
    };
    inline for (.{ 2000, 4096, 5000, 9000, 12288, 14000 }) |size| {
        for ([_]bool{ false, true }) |frame| {
            // Above an i32 lies anything.
            const got = try small(.{ .probe = true, .frame = frame }, &.{ .i32, .i32 }, &.{ 77, 5 }, .i32, F.far(size));
            try std.testing.expectEqual(77, @as(u32, @truncate(got)));
        }
    }
}
test "a tail call gives its frame back and jumps" {
    for ([_]bool{ false, true }) |indirect| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(2) });
        const y = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(3) });
        const at = try f.newExtra(7);
        // The arguments change places, and one goes where this function's own ones came.
        f.extra[at..][0..7].* = .{ 3, y, ir.Loc.gp(2), x, ir.Loc.stack(0), x, ir.Loc.gp(14) };
        if (!indirect) f.extra[at] = 2;
        _ = try f.append(b, .{ .op = .ret, .aux = at, .imm = if (indirect) 2 else 1, .info = if (indirect) none else 5 });
        try opt.optimize(&f, &s, .{});
        var p = try code(&s);
        try z.generate(&f, &s, .{}, &p);
        try p.finish();
        const last = p.m[p.n - 1];
        if (indirect) {
            try std.testing.expectEqual(as.M{ .op = .bcr, .c = 15, .a = 1 }, last);
        } else {
            try std.testing.expectEqual(1, p.nr);
            try std.testing.expectEqual(as.Op.tail, last.op);
            try std.testing.expectEqual(5, last.aux);
            try std.testing.expectEqual(p.len - 6, p.refs[0].at);
        }
        // The frame is gone.
        try std.testing.expectEqual(as.M{ .op = .lmg, .d = 11, .c = 15, .a = 11, .imm = 88 }, p.m[p.n - 2]);
        var stores: u32 = 0;
        for (p.m[0..p.n]) |m| stores += @intFromBool(m.op == .stg and m.a == 11 and m.imm == 160);
        try std.testing.expectEqual(1, stores);
    }
}
test "a naked function is its body" {
    for ([_]bool{ true, false }) |good| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 40, .extra = 200, .slots = 40 });
        const b = try f.newBlock();
        if (good) {
            const at = try f.newExtra(ir.Call.words);
            const v = try f.append(b, .{ .op = .call, .aux = 3, .info = at });
            // It writes to r6, and still nothing is saved.
            f.call(v).* = .{ .gp_clobber = 1 << 6, .sse_clobber = 0, .ret = .{ none, none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
            f.has_call = true;
        } else {
            const v = try f.append(b, .{ .op = .frame, .ty = .i64, .imm = 1 });
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = v, .c = v });
        }
        _ = try f.append(b, .{ .op = .unreach });
        try opt.optimize(&f, &s, .{});
        var p = try code(&s);
        const r = z.generate(&f, &s, .{ .naked = true }, &p);
        if (!good) {
            try std.testing.expectError(error.Unsupported, r);
            continue;
        }
        try r;
        try std.testing.expectEqual(1, p.n);
        try std.testing.expectEqual(as.Op.call, p.m[0].op);
    }
}
test "atomic operations of every size" {
    const Body = *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V;
    const F = struct {
        fn all(comptime op: ir.Op, comptime ty: Ty, comptime ordered: bool) Body {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    // Small ones in the lower half of a word.
                    const p = if (ty.size() < 4) try f.append(b, .{ .op = .add, .ty = .i64, .a = x[0], .imm = 6 }) else x[0];
                    var i: ir.Inst = .{ .op = op, .ty = ty, .a = p, .c = x[1], .flags = .{ .ordered = ordered } };
                    if (op == .cas) {
                        i.b = x[1];
                        i.c = x[2];
                    }
                    const old = try f.append(b, i);
                    const n = try f.append(b, .{ .op = .load, .ty = ty, .a = p, .flags = .{ .@"volatile" = true, .ordered = ordered } });
                    if (ty.size() >= 4) return f.append(b, .{ .op = .xor, .ty = ty, .a = old, .b = n });
                    const y = try f.append(b, .{ .op = .zext, .ty = .i32, .from = ty, .a = old });
                    const x2 = try f.append(b, .{ .op = .zext, .ty = .i32, .from = ty, .a = n });
                    return f.append(b, .{ .op = .xor, .ty = .i32, .a = y, .b = x2 });
                }
            }.body;
        }
    };
    inline for ([_]Ty{ .i8, .i16, .i32, .i64 }) |ty| inline for ([_]ir.Op{ .swap, .fetchadd, .cas }) |op| inline for ([_]bool{ false, true }) |ordered| {
        // As `simulate` fills the memory.
        var old: u64 = 0;
        const from: usize = if (ty.size() < 4) 6 else 0;
        for (0..ty.size()) |k| old |= @as(u64, @as(u8, @truncate((from + k) *% 37 +% 11))) << @intCast(8 * (ty.size() - 1 - k));
        for ([_]u64{ old, old +% 1 }) |expected| {
            const new: u64 = 0x1122_3344_5566_7788;
            const after: i64 = ir.zeroExtend(@bitCast(switch (op) {
                .swap => new,
                .fetchadd => old +% new,
                else => if (expected == old) new else old,
            }), ty.bits());
            const w: Ty = if (ty == .i64) .i64 else .i32;
            const got = try small(.{}, &.{ .i64, ty, ty }, &.{ @bitCast(t.base), new, expected }, w, F.all(op, ty, ordered));
            const want = ir.zeroExtend(@as(i64, @bitCast(old)) ^ after, w.bits());
            try std.testing.expectEqual(@as(u64, @bitCast(want)), if (w == .i32) got & 0xffff_ffff else got);
        }
    };
}
