//! Every built-in function of x86_builtins.sig through the code generators: the recipe names
//! instructions that there are, its operands fit, and each encoding that a set of features leads to
//! exists. What the functions give is tested by programs in C, which run on the real processor.

const std = @import("std");
const ir = @import("ir.sig");
const opt = @import("opt.sig");
const x86 = @import("x86_lower.sig");
const table = @import("x86_builtins.sig");
const features = @import("x86_features.sig");
const testing = std.testing;
const V = ir.V;
const Ty = ir.Ty;
const none = ir.none;

const Error = ir.Error;
/// What x86_lower.sig needs of a front end.
const Front = struct {
    f: *ir.Func,
    cur: ir.B,
    ptr: Ty = .i64,
    m: struct {
        /// Every constant is one symbol here.
        pub fn constant(_: *const @This(), b: []const u8, alignment: u32) Error!u32 {
            return if (b.len % 16 == 0 and alignment == b.len) 1 else error.Unsupported;
        }
    } = .{},

    const Ref = struct { p: V, off: i64 = 0, loose: u8 = 0 };
    const Out = struct { ty: Ty = .void, loc: u32 = none };
    const Blob = struct { gp: u32 = 0, sse: u32 = 0, ret: [2]Out = .{ .{}, .{} } };

    pub fn add(l: *Front, i: ir.Inst) Error!V {
        return l.f.append(l.cur, i);
    }
    pub fn con(l: *Front, ty: Ty, x: i64) Error!V {
        return l.add(.{ .op = .iconst, .ty = ty, .imm = ir.signExtend(x, ty.bits()) });
    }
    pub fn bin(l: *Front, op: ir.Op, ty: Ty, a: V, b: V) Error!V {
        return l.add(.{ .op = op, .ty = ty, .a = a, .b = b });
    }
    pub fn binc(l: *Front, op: ir.Op, ty: Ty, a: V, x: i64) Error!V {
        return l.add(.{ .op = op, .ty = ty, .a = a, .imm = ir.signExtend(x, ty.bits()) });
    }
    pub fn un(l: *Front, op: ir.Op, ty: Ty, a: V) Error!V {
        return l.add(.{ .op = op, .ty = ty, .a = a });
    }
    pub fn conv(l: *Front, op: ir.Op, ty: Ty, from: Ty, a: V) Error!V {
        return l.add(.{ .op = op, .ty = ty, .from = from, .a = a });
    }
    pub fn cmp(l: *Front, cc: ir.Cc, ty: Ty, a: V, b: V) Error!V {
        return l.add(.{ .op = if (ty.isFloat()) .fcmp else .icmp, .cc = cc, .ty = ty, .a = a, .b = b });
    }
    pub fn cmpc(l: *Front, cc: ir.Cc, ty: Ty, a: V, x: i64) Error!V {
        return l.add(.{ .op = .icmp, .cc = cc, .ty = ty, .a = a, .imm = ir.signExtend(x, ty.bits()) });
    }
    pub fn sel(l: *Front, ty: Ty, c: V, x: V, y: V) Error!V {
        return l.add(.{ .op = .select, .ty = ty, .a = c, .b = x, .c = y });
    }
    pub fn temp(l: *Front, size: u64, _: u32) Error!Ref {
        return .{ .p = try l.add(.{ .op = .slot, .ty = l.ptr, .aux = try l.f.newSlot(@intCast(size), 4) }) };
    }
    pub fn addr(l: *Front, r: Ref) Error!V {
        return if (r.off == 0) r.p else l.binc(.add, l.ptr, r.p, r.off);
    }
    pub fn load(l: *Front, ty: Ty, r: Ref, vol: bool) Error!V {
        return l.add(.{ .op = .load, .ty = ty, .a = r.p, .imm = r.off, .flags = .{ .@"volatile" = vol } });
    }
    pub fn store(l: *Front, ty: Ty, r: Ref, x: V, vol: bool) Error!void {
        _ = try l.add(.{ .op = .store, .ty = ty, .a = r.p, .imm = r.off, .c = x, .flags = .{ .@"volatile" = vol } });
    }
    pub fn blob(l: *Front, text: []const u8, args: []const [2]u32, o: Blob) Error![2]V {
        if (!std.mem.startsWith(u8, text, "\t.byte 0x")) return error.Unsupported;
        const n: u32 = @intCast(args.len);
        const info = try l.f.newExtra(ir.Call.words + 2 * n);
        var gp = o.gp;
        var sse = o.sse;
        for (o.ret) |r| if (r.loc != none) {
            const at: ir.Loc = @bitCast(r.loc);
            if (at.kind == .gp) gp |= @as(u32, 1) << @intCast(at.n) else sse |= @as(u32, 1) << @intCast(at.n);
        };
        l.f.extra[info..][0..ir.Call.words].* = .{ gp, sse, o.ret[0].loc, o.ret[1].loc, 0, 0, 0, ir.none, ir.none, ir.none, ir.none, ir.none, ir.none, n };
        for (args, 0..) |a, i| l.f.extra[info + ir.Call.words + 2 * i ..][0..2].* = a;
        const v = try l.add(.{ .op = .call, .ty = o.ret[0].ty, .a = none, .aux = 2, .info = info });
        return .{ v, if (o.ret[1].loc == none) none else try l.add(.{ .op = .callres, .ty = o.ret[1].ty, .a = v }) };
    }
};
const Make = x86.For(Front, Error);

const Sink = struct {
    bytes: u32 = 0,
    pub fn begin(_: *Sink, _: opt.emit.Frame) Error!void {}
    pub fn label(_: *Sink, _: ir.B) Error!void {}
    pub fn inst(s: *Sink, m: opt.emit.M) Error!void {
        if (m.op != .bytes) return;
        const b = m.bytes orelse return error.Unsupported;
        if (b.n == 0) return error.Unsupported;
        s.bytes += 1;
    }
};
const Sink32 = struct {
    pub fn begin(_: *Sink32, _: opt.x86_32.Frame) Error!void {}
    pub fn label(_: *Sink32, _: ir.B) Error!void {}
    pub fn inst(_: *Sink32, m: opt.x86_32.as.M) Error!void {
        if (m.op == .bytes and (m.bytes orelse return error.Unsupported).n == 0) return error.Unsupported;
    }
};

const Result = enum { made, large, other };
/// `what`: why not.
fn make(mem: []align(16) u8, b: *const table.Builtin, set: x86.Set, long: bool, what: *[]const u8) !Result {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 50, .extra = 2000, .slots = 100 });
    f.ptr = if (long) .i64 else .i32;
    var l: Front = .{ .f = &f, .cur = try f.newBlock(), .ptr = f.ptr };
    const from = try l.temp(256, 16);

    var sig: x86.Sig = .{ .text = b.sig };
    const ret = sig.next() orelse return error.BadSignature;
    var v: [10]V = undefined;
    var known: [10]?i64 = @splat(null);
    var n: usize = 0;
    while (sig.next()) |t| : (n += 1) {
        if (n == v.len or (t.kind == .void and !t.ptr)) return error.BadSignature;
        if (t.constant) known[n] = 4;
        const ty: Ty = if (t.ptr) l.ptr else if (t.lanes != 0) x86.whole(t.bytes()) orelse {
            if (t.bytes() == 64) return .large;
            what.* = "the size of a vector";
            return error.BadSignature;
        } else switch (t.kind) {
            .flt => if (t.size == 4) .f32 else .f64,
            .half, .bf => .i16,
            else => if (t.size == 0) l.ptr else .int(t.size),
        };
        v[n] = if (t.constant) try l.con(ty, 4) else try l.load(ty, .{ .p = from.p, .off = @intCast(32 * (n % 8)) }, true);
    }
    var m: Make = .{ .l = &l, .set = set, .long = long };
    const r = m.builtin(b, v[0..n], known[0..n]) catch |e| {
        what.* = m.why orelse @errorName(e);
        if (m.why) |w| if (std.mem.eql(u8, w, "vectors of 64 bytes")) return .large;
        if (m.why != null and !long) return .other;
        return e;
    };
    if ((ret.kind == .void and !ret.ptr) != (r == none)) return error.WrongResult;
    if (r != none) {
        const ty = f.typeOf(r);
        const want: Ty = if (ret.lanes != 0) x86.whole(ret.bytes()) orelse return .large else if (ret.kind == .flt) (if (ret.size == 4) .f32 else .f64) else ty;
        if (ty != want) {
            what.* = @tagName(ty);
            return error.WrongResult;
        }
        try l.store(ty, from, r, true);
    }
    const e = try f.newExtra(1);
    f.extra[e] = 0;
    _ = try l.add(.{ .op = .ret, .aux = e });

    what.* = "code generation";
    const g = set.generator();
    if (long) {
        try opt.optimize(&f, &s, .{ .bytes = 16, .tables = true });
        var sink: Sink = .{};
        _ = try opt.generate(&f, &s, .{
            .regs = .{ .saved_gp = 0xf808, .avx = g.avx, .bmi2 = g.bmi2 },
            .feat = g,
            .in_align = 16,
            .call_align = if (g.avx) 32 else 16,
        }, &sink);
        return .made;
    }
    try opt.optimize(&f, &s, .{ .bytes = 0 });
    var sink: Sink32 = .{};
    _ = try opt.x86_32.generate(&f, &s, .{ .sse41 = g.sse41, .avx = g.avx, .popcnt = g.popcnt, .lzcnt = g.lzcnt, .bmi = g.bmi }, &sink);
    return .made;
}

const all: x86.Set = .{ .bits = std.math.maxInt(u128) };
/// The features of the first way in `needs`, and SSE2.
fn least(needs: []const u8) !x86.Set {
    var s: x86.Set = .{};
    s.add(.sse2);
    var ways = std.mem.splitScalar(u8, needs, '|');
    var it = std.mem.splitScalar(u8, ways.next().?, ',');
    while (it.next()) |x| if (x.len != 0) s.add(x86.Set.named(x) orelse return error.NoSuchFeature);
    return s;
}

var test_mem: [4 << 20]u8 align(16) = undefined;

test "every built-in function has its instructions" {
    var made: u32 = 0;
    var without: u32 = 0;
    var bad: u32 = 0;
    for (&table.builtins) |*b| {
        if (b.how.len == 0) {
            without += 1;
            continue;
        }
        for ([_]x86.Set{ try least(b.needs), all }) |set| {
            if (!x86.allows(set, b.needs)) return error.NotAllowed;
            var what: []const u8 = "";
            const r = make(&test_mem, b, set, true, &what) catch |e| {
                bad += 1;
                std.debug.print("{s}: {t}: {s}\n", .{ b.name, e, what });
                continue;
            };
            made += @intFromBool(r == .made);
        }
    }
    try testing.expectEqual(0, bad);
    try testing.expect(made > 1000);
    try testing.expect(without < 600);
}

test "the same with registers of 32 bits" {
    var made: u32 = 0;
    var bad: u32 = 0;
    for (&table.builtins) |*b| {
        if (b.how.len == 0) continue;
        // Integers of 64 bits are divided before; that is not to be tested here.
        var sig: x86.Sig = .{ .text = b.sig };
        const wide = while (sig.next()) |t| {
            if (t.lanes == 0 and !t.ptr and t.kind == .int and t.size == 8) break true;
        } else false;
        if (wide) continue;
        for ([_]x86.Set{ try least(b.needs), all }) |set| {
            var what: []const u8 = "";
            const r = make(&test_mem, b, set, false, &what) catch |e| {
                bad += 1;
                std.debug.print("{s}: {t}: {s}\n", .{ b.name, e, what });
                continue;
            };
            made += @intFromBool(r == .made);
        }
    }
    try testing.expectEqual(0, bad);
    try testing.expect(made > 700);
}

test "the tables are sorted and their words are known" {
    const t = &table.builtins;
    for (t[0 .. t.len - 1], t[1..]) |*a, *b| try testing.expect(std.mem.order(u8, a.name, b.name) == .lt);
    for (t) |*b| {
        try testing.expectEqual(b, x86.find(b.name).?);
        var ways = std.mem.splitScalar(u8, b.needs, '|');
        while (ways.next()) |w| {
            var it = std.mem.splitScalar(u8, w, ',');
            while (it.next()) |x| if (x.len != 0 and x86.Set.named(x) == null) {
                std.debug.print("{s} needs {s}\n", .{ b.name, x });
                return error.NoSuchFeature;
            };
        }
    }
    try testing.expectEqual(null, x86.find("paddb"));
}

test "target(...)" {
    var wrong: []const u8 = "";
    var s: x86.Set = .{};
    s.add(.sse2);
    const a = s.target("avx2, bmi", &wrong).?;
    try testing.expect(a.has(.avx2) and a.has(.avx) and a.has(.sse4_2) and a.has(.bmi) and !a.has(.fma));
    try testing.expect(x86.allows(a, "avx") and !x86.allows(a, "avx,fma") and x86.allows(a, "fma|avx"));
    const b = a.target("no-avx", &wrong).?;
    try testing.expect(!b.has(.avx2) and !b.has(.avx) and b.has(.bmi) and b.has(.sse2));
    try testing.expect(s.target("arch=haswell", &wrong).?.has(.fma));
    try testing.expectEqual(null, s.target("avx3", &wrong));
    try testing.expectEqualStrings("avx3", wrong);
    try testing.expect(s.lacks(a) != null and a.lacks(s) == null);
    try testing.expectEqual(@as(?u32, 10), x86.cpuBit("avx2"));
}
