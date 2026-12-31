//! Tells ThreadSanitizer's run-time library about every access to memory (`-fsanitize-thread`).
//!
//! A call goes in front of each load, store and copy of memory that another thread may reach;
//! what never leaves the function's own frame, and what never changes, is left out. The function
//! says where it was called from when it starts, and that it is done when it returns. Atomic
//! operations the library performs itself: a front end either calls it for them, or gives the names
//! (`ir.Threads.Atomic`) and they are made calls here.
//!
//! It runs behind the passes that remove accesses, and in front of those that move or widen them.

const std = @import("std");
const ir = @import("ir.sig");
const simplify = @import("simplify.sig");
const Func = ir.Func;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const none = ir.none;

/// Needs the order of the blocks (cfg.sig); keeps it.
pub fn run(f: *Func, s: *ir.Scratch, t: *const ir.Threads) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    const out = try s.fill(bool, f.ns, false);
    simplify.escapes(f, out);
    var p: Pass = .{ .f = f, .t = t, .out = out };
    var any = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = f.insts[v];
            if (t.atomic) |*x| if (i.flags.ordered or i.op == .fence) {
                if (if (i.op == .fence) i.imm != 0 else p.shared(i.a)) {
                    try p.atomic(v, x);
                    any = true;
                }
                continue;
            };
            if (!t.accesses) {
                any = any or i.op == .call;
                continue;
            }
            switch (i.op) {
                .load => if (!i.flags.constant and p.shared(i.a)) {
                    try p.access(v, &t.read, t.read_range, i.ty.size());
                    any = true;
                },
                .store => if (!i.flags.constant and p.shared(i.a)) {
                    try p.access(v, &t.write, t.write_range, i.ty.size());
                    any = true;
                },
                .memcpy, .memmove, .memset => {
                    if (i.c == none and i.imm == 0) continue;
                    const sides = [2]V{ i.a, if (i.op == .memset) none else i.b };
                    for (sides, [2]u32{ t.write_range, t.read_range }) |x, sym| if (x != none and p.shared(x)) {
                        const n = if (i.c != none) i.c else try f.iconst(v, f.ptr, i.imm);
                        try p.call(v, sym, &.{ x, n });
                        any = true;
                    };
                },
                .call => any = true,
                else => {},
            }
        }
    }
    if (!any) return false;
    // A function that comes back to its first instruction would enter twice.
    if (f.blocks[0].npreds != 0) return error.Unsupported;
    var first = f.blocks[0].first;
    while (f.insts[first].op == .param) first = f.insts[first].next;
    const from = try f.before(first, .{ .op = .frame, .ty = f.ptr, .imm = 0 });
    try p.call(first, t.entry, &.{from});
    for (f.rpo[0..f.nr]) |b| {
        const last = f.term(b);
        if (f.insts[last].op == .ret) try p.call(last, t.exit, &.{});
    }
    f.has_call = true;
    return true;
}

/// The functions of the library, as a front end of C or C++ calls them: `library` of its module `m`
/// gives the number of a symbol. `out`: how one with addresses for arguments is called; `args` and
/// `ret`: the same for up to five numbers and a result.
pub fn libraryOf(m: anytype, out: *const Outside, args: [5]u32, ret: u32, extends: bool) !ir.Threads {
    var t: ir.Threads = .{
        .read = undefined,
        .write = undefined,
        .read_range = try m.library("__tsan_read_range"),
        .write_range = try m.library("__tsan_write_range"),
        .entry = try m.library("__tsan_func_entry"),
        .exit = try m.library("__tsan_func_exit"),
        .args = out.args,
        .gp_clobber = out.gp_clobber,
        .sse_clobber = out.sse_clobber,
        .stack = out.stack,
    };
    // Nothing is said about where an access lies: those that ask for no alignment always do.
    const reads = [_][]const u8{ "__tsan_read1", "__tsan_unaligned_read2", "__tsan_unaligned_read4", "__tsan_unaligned_read8", "__tsan_unaligned_read16" };
    const writes = [_][]const u8{ "__tsan_write1", "__tsan_unaligned_write2", "__tsan_unaligned_write4", "__tsan_unaligned_write8", "__tsan_unaligned_write16" };
    for (reads, &t.read) |name, *x| x.* = try m.library(name);
    for (writes, &t.write) |name, *x| x.* = try m.library(name);
    var a: ir.Threads.Atomic = .{
        .load = undefined,
        .store = undefined,
        .exchange = undefined,
        .fetch_add = undefined,
        .compare_exchange_val = undefined,
        .thread_fence = try m.library("__tsan_atomic_thread_fence"),
        .args = args,
        .ret = ret,
        .extends = extends,
    };
    inline for (.{ "load", "store", "exchange", "fetch_add", "compare_exchange_val" }) |what| {
        inline for (.{ "8", "16", "32", "64" }, 0..) |bits, k| {
            @field(a, what)[k] = try m.library("__tsan_atomic" ++ bits ++ "_" ++ what);
        }
    }
    t.atomic = a;
    return t;
}
const Outside = @import("coverage.sig").Outside;

const Pass = struct {
    f: *Func,
    t: *const ir.Threads,
    out: []const bool,

    /// Whether anybody but this function may have the address.
    fn shared(p: *const Pass, a: V) bool {
        const i = &p.f.insts[a];
        return i.op != .slot or p.out[i.aux];
    }
    /// Makes the atomic operation `v` a call; what used its result uses that of the call.
    fn atomic(p: *Pass, v: V, x: *const ir.Threads.Atomic) Error!void {
        const f = p.f;
        const i = f.insts[v];
        const strict = 5;
        var args: [5]V = undefined;
        var n: u32 = 0;
        const sized: *const [4]u32 = switch (i.op) {
            .fence => {
                args[0] = try p.word(v, x, try f.iconst(v, .i32, strict));
                return p.become(v, x, x.thread_fence, args[0..1], false);
            },
            .load => &x.load,
            .store => &x.store,
            .swap => &x.exchange,
            .fetchadd => &x.fetch_add,
            .cas => &x.compare_exchange_val,
            else => return error.Unsupported,
        };
        if (!i.ty.isInt() or i.ty.size() > 8) return error.Unsupported;
        if (i.op != .load and i.op != .store and i.imm != 0) return error.Unsupported;
        args[0] = if (i.op == .load or i.op == .store) try p.addressOf(v) else i.a;
        n = 1;
        if (i.op != .load) {
            args[n] = try p.word(v, x, i.c);
            n += 1;
        }
        if (i.op == .cas) {
            args[n] = try p.word(v, x, i.b);
            args[n + 1] = try p.word(v, x, try f.iconst(v, .i32, strict));
            n += 2;
        }
        args[n] = try p.word(v, x, try f.iconst(v, .i32, strict));
        n += 1;
        try p.become(v, x, sized[@ctz(i.ty.size())], args[0..n], i.op != .store);
    }
    /// A number as it is passed.
    fn word(p: *Pass, at: V, x: *const ir.Threads.Atomic, v0: V) Error!V {
        const f = p.f;
        var v = v0;
        const ty = f.typeOf(v);
        if (ty.size() < 4) v = try f.before(at, .{ .op = .zext, .ty = .i32, .from = ty, .a = v });
        if (ty.size() < 8 and x.extends) v = try f.before(at, .{ .op = .sext, .ty = .i64, .from = .i32, .a = v });
        return v;
    }
    fn become(p: *Pass, v: V, x: *const ir.Threads.Atomic, sym: u32, args: []const V, gives: bool) Error!void {
        const f = p.f;
        const n: u32 = @intCast(args.len);
        const info = try f.newExtra(ir.Call.words + 2 * n);
        const i = &f.insts[v];
        i.op = .call;
        if (!gives) i.ty = .void;
        i.flags = .{};
        i.a = none;
        i.b = none;
        i.c = none;
        i.scale = 0;
        i.imm = 0;
        i.aux = sym;
        i.info = info;
        f.call(v).* = .{
            .gp_clobber = p.t.gp_clobber,
            .sse_clobber = p.t.sse_clobber,
            .ret = .{ if (gives) x.ret else none, none },
            .stack_size = p.t.stack,
            .noreturn_ = 0,
            .nargs = n,
        };
        for (args, x.args[0..n], 0..) |a, loc, k| {
            f.args(v)[2 * k] = a;
            f.args(v)[2 * k + 1] = loc;
        }
    }
    /// The call for the load or store `v`.
    fn access(p: *Pass, v: V, sized: *const [5]u32, range: u32, size: u32) Error!void {
        const a = try p.addressOf(v);
        if (size <= 16) return p.call(v, sized[@ctz(size)], &.{a});
        try p.call(v, range, &.{ a, try p.f.iconst(v, p.f.ptr, size) });
    }
    /// What the load or store `v` touches.
    fn addressOf(p: *Pass, v: V) Error!V {
        const f = p.f;
        const i = f.insts[v];
        var a = i.a;
        if (i.b != none) {
            var x = i.b;
            if (i.scale != 0) x = try f.before(v, .{ .op = .shl, .ty = f.ptr, .a = x, .imm = i.scale });
            a = try f.before(v, .{ .op = .add, .ty = f.ptr, .a = a, .b = x });
        }
        if (i.imm != 0) a = try f.before(v, .{ .op = .add, .ty = f.ptr, .a = a, .imm = i.imm });
        return a;
    }
    fn call(p: *Pass, at: V, sym: u32, args: []const V) Error!void {
        const f = p.f;
        const n: u32 = @intCast(args.len);
        const info = try f.newExtra(ir.Call.words + 2 * n);
        const v = try f.before(at, .{ .op = .call, .ty = .void, .aux = sym, .info = info });
        f.call(v).* = .{
            .gp_clobber = p.t.gp_clobber,
            .sse_clobber = p.t.sse_clobber,
            .ret = .{ none, none },
            .stack_size = p.t.stack,
            .noreturn_ = 0,
            .nargs = n,
        };
        for (args, p.t.args[0..n], 0..) |x, loc, k| {
            f.args(v)[2 * k] = x;
            f.args(v)[2 * k + 1] = loc;
        }
    }
};

const test_threads: ir.Threads = .{
    .read = .{ 10, 11, 12, 13, 14 },
    .write = .{ 20, 21, 22, 23, 24 },
    .read_range = 30,
    .write_range = 31,
    .entry = 40,
    .exit = 41,
    .args = .{ ir.Loc.gp(7), ir.Loc.gp(6) },
    .gp_clobber = 0x0fc7,
    .sse_clobber = 0xffff,
};

test "accesses that others see are announced" {
    const opt = @import("opt.sig");
    var mem: [1 << 20]u8 align(16) = undefined;
    var s: ir.Scratch = .{ .mem = &mem };
    var f: Func = try .init(&s, .{ .insts = 400, .blocks = 10, .extra = 400, .slots = 10 });
    f.threads = &test_threads;
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
    const y = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(6) });
    // A variable of its own becomes a value; an array of its own stays memory, but private.
    const own = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(8, 3) });
    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = own, .c = y });
    const array = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(64, 3) });
    _ = try f.append(b, .{ .op = .memset, .a = array, .b = y, .imm = 64 });
    const at = try f.append(b, .{ .op = .@"and", .ty = .i64, .a = y, .imm = 7 });
    const mine = try f.append(b, .{ .op = .load, .ty = .i32, .a = array, .b = at, .scale = 2 });
    // These are not.
    const old = try f.append(b, .{ .op = .load, .ty = .i32, .a = x, .b = at, .scale = 2, .imm = 8 });
    const sum = try f.append(b, .{ .op = .add, .ty = .i32, .a = old, .b = mine });
    _ = try f.append(b, .{ .op = .store, .ty = .i16, .a = x, .c = try f.append(b, .{ .op = .trunc, .ty = .i16, .a = sum, .from = .i32 }) });
    _ = try f.append(b, .{ .op = .memcpy, .a = x, .b = array, .imm = 40 });
    _ = try f.append(b, .{ .op = .load, .ty = .i8, .a = x, .imm = 1, .flags = .{ .@"volatile" = true } });
    const n = try f.newExtra(1);
    f.extra[n] = 0;
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    const want = [_]u32{ 40, 12, 21, 31, 10, 41 };
    var got: [want.len]u32 = @splat(0);
    var k: usize = 0;
    var v = f.blocks[0].first;
    while (v != none) : (v = f.insts[v].next) if (f.insts[v].op == .call) {
        try std.testing.expect(k < got.len);
        got[k] = f.insts[v].aux;
        k += 1;
    };
    try std.testing.expectEqualSlices(u32, &want, &got);
    // Where it was called from is asked for first, behind the parameters.
    v = f.blocks[0].first;
    while (f.insts[v].op == .param) v = f.insts[v].next;
    try std.testing.expectEqual(ir.Op.frame, f.insts[v].op);
}
test "atomic operations are calls of the library" {
    const opt = @import("opt.sig");
    var mem: [1 << 20]u8 align(16) = undefined;
    var s: ir.Scratch = .{ .mem = &mem };
    var f: Func = try .init(&s, .{ .insts = 400, .blocks = 10, .extra = 400, .slots = 10 });
    var t = test_threads;
    t.atomic = .{
        .load = .{ 50, 51, 52, 53 },
        .store = .{ 60, 61, 62, 63 },
        .exchange = .{ 70, 71, 72, 73 },
        .fetch_add = .{ 80, 81, 82, 83 },
        .compare_exchange_val = .{ 90, 91, 92, 93 },
        .thread_fence = 99,
        .args = .{ ir.Loc.gp(7), ir.Loc.gp(6), ir.Loc.gp(2), ir.Loc.gp(1), ir.Loc.gp(8) },
        .ret = ir.Loc.gp(0),
        .extends = false,
    };
    f.threads = &t;
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
    const y = try f.append(b, .{ .op = .param, .ty = .i32, .aux = ir.Loc.gp(6) });
    const old = try f.append(b, .{ .op = .load, .ty = .i32, .a = x, .flags = .{ .@"volatile" = true, .ordered = true } });
    const was = try f.append(b, .{ .op = .cas, .ty = .i32, .a = x, .b = y, .c = old, .flags = .{ .ordered = true } });
    _ = try f.append(b, .{ .op = .fence });
    _ = try f.append(b, .{ .op = .store, .ty = .i8, .a = x, .c = try f.append(b, .{ .op = .trunc, .ty = .i8, .from = .i32, .a = was }), .flags = .{ .@"volatile" = true, .ordered = true } });
    _ = try f.append(b, .{ .op = .fence, .imm = 1 });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, was, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    const want = [_]u32{ 40, 52, 92, 60, 99, 41 };
    var k: usize = 0;
    var v = f.blocks[0].first;
    while (v != none) : (v = f.insts[v].next) if (f.insts[v].op == .call) {
        try std.testing.expect(k < want.len);
        try std.testing.expectEqual(want[k], f.insts[v].aux);
        if (want[k] == 92) try std.testing.expectEqual(5, f.call(v).nargs);
        k += 1;
    };
    try std.testing.expectEqual(want.len, k);
}
test "a function that touches nothing says nothing" {
    const opt = @import("opt.sig");
    var mem: [1 << 18]u8 align(16) = undefined;
    var s: ir.Scratch = .{ .mem = &mem };
    var f: Func = try .init(&s, .{ .insts = 40, .blocks = 4, .extra = 40, .slots = 4 });
    f.threads = &test_threads;
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
    const y = try f.append(b, .{ .op = .add, .ty = .i64, .a = x, .imm = 1 });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, y, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    var v = f.blocks[0].first;
    while (v != none) : (v = f.insts[v].next) try std.testing.expect(f.insts[v].op != .call);
}
