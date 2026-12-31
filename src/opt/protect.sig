//! The stack protector (`-fstack-protector`): a function whose variables a program might run over
//! the end of keeps a value above them, which only this program knows, and looks whether it is still
//! there before it returns. What was written over the return address then ends the program instead of
//! deciding where it goes on.
//!
//! It runs behind every pass that removes variables: only what is really in memory counts. Above all
//! other slots lies the value, then come arrays of characters, other arrays, variables whose address
//! goes somewhere, and the rest (`ir.Slot.rank`): what runs over the end of an array meets no variable
//! on its way that is not an array too.
//!
//! The value is read again from where it comes from for each look, so it stays in no register.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const Func = ir.Func;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// What a front end is told about it: names and instructions instead of numbers.
pub const Source = struct {
    which: @FieldType(ir.Canary, "which"),
    /// An array of so many bytes is a large one: `--param ssp-buffer-size`.
    buffer: u32 = 8,
    guard: union(enum) {
        variable: Name,
        /// Instructions that leave the value in `ret`, and change `gp_clobber`.
        code: struct { text: []const u8, ret: u32, gp_clobber: u32 },
    },
    mixed: bool = false,
    fail: Name,
    argument: @FieldType(@FieldType(ir.Canary, "fail"), "argument") = .none,
    /// Where that goes.
    loc: u32 = none,
    stack: u32 = 0,
    pop: u32 = 0,
    gp_clobber: u32,
    sse_clobber: u32,

    /// As the assembler has it, without quotes. `indirect`: its address comes from a table.
    pub const Name = struct { link: []const u8, indirect: bool = false };

    /// `m` is the module of C's or C++'s front end: it numbers symbols.
    pub fn canary(x: *const Source, m: anytype) !ir.Canary {
        return .{
            .which = x.which,
            .from = switch (x.guard) {
                .variable => |v| .{ .variable = try m.symNamed(v.link, v.indirect) },
                .code => |c| .{ .code = .{ .sym = try m.blob(c.text), .ret = c.ret, .gp_clobber = c.gp_clobber } },
            },
            .mixed = x.mixed,
            .fail = .{
                .sym = try m.symNamed(x.fail.link, x.fail.indirect),
                .argument = x.argument,
                .loc = x.loc,
                .stack = x.stack,
                .pop = x.pop,
                .gp_clobber = x.gp_clobber,
                .sse_clobber = x.sse_clobber,
            },
        };
    }
    /// What an array is to a slot: `bytes` of it, or 0 where nobody knows how many.
    pub fn array(x: *const Source, bytes: u64, chars: bool) Holds {
        // Without `strong` only text counts.
        if (x.which == .buffers and !chars) return .array;
        return if (bytes >= x.buffer) .buffer else .array;
    }
};
pub const Holds = @FieldType(ir.Slot, "holds");
/// Of two members of an object.
pub fn worse(a: Holds, b: Holds) Holds {
    return if (@backingInt(a) >= @backingInt(b)) a else b;
}

/// Needs the order of the blocks (cfg.sig), and leaves it right. False: the function needs nothing.
pub fn run(f: *Func, s: *ir.Scratch, c: *const ir.Canary) Error!bool {
    if (!wanted(f, c)) return false;
    // A function that comes back to its first instruction would write the value twice.
    if (f.blocks[0].npreds != 0) return error.Unsupported;
    var first = f.blocks[0].first;
    while (f.insts[first].op == .param) first = f.insts[first].next;

    const size = f.ptr.size();
    const slot = try f.newSlot(size, @intCast(@ctz(size)));
    f.slots[slot].keep = true;
    f.slots[slot].top = true;
    var p: Pass = .{ .f = f, .c = c, .slot = slot };
    var x = try p.value(first);
    if (c.mixed) x = try p.mix(first, x);
    const at = try p.place(first);
    _ = try f.before(first, .{ .op = .store, .ty = f.ptr, .a = at, .c = x, .flags = .{ .@"volatile" = true } });

    // The new blocks are not in the list.
    const n = f.nr;
    for (0..n) |k| {
        var b = f.rpo[k];
        if (c.noreturn_ and f.insts[f.term(b)].op != .invoke) {
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                if (f.insts[v].op != .call or f.call(v).noreturn_ == 0 or p.isOwn(v)) continue;
                b = try p.look(b, v);
            }
        }
        const last = f.term(b);
        if (f.insts[last].op != .ret) continue;
        var to = last;
        // ThreadSanitizer hears of the end behind it.
        var before = if (c.last != none) f.insts[last].prev else none;
        while (before != none) : (before = f.insts[before].prev) {
            if (f.insts[before].op != .call or f.insts[before].aux != c.last) continue;
            to = before;
            break;
        }
        _ = try p.look(b, to);
    }
    f.has_call = true;
    try cfg.analyze(f, s);
    return true;
}

/// Whether the function has something to protect; puts the slots in order.
fn wanted(f: *Func, c: *const ir.Canary) bool {
    for (f.slots[0..f.ns]) |*x| x.near = 0;
    var any = c.which == .all or c.dynamic;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none or f.insts[p.*].op != .slot) continue;
                const y = &f.insts[p.*];
                const x = &f.slots[y.aux];
                const near: u8 = switch (x.holds) {
                    .buffer => 3,
                    .array => 2,
                    .value => @intFromBool(leaves(i, k, y.imm, x.size)),
                };
                x.near = @max(x.near, near);
                if (near == 3 or (near != 0 and c.which == .strong)) any = true;
            }
        }
    }
    return any;
}

/// Whether this use of the address of a slot, `off` bytes behind its beginning, may touch something
/// else than the slot, or lets others do so.
fn leaves(i: *const ir.Inst, k: u32, off: i64, size: u32) bool {
    switch (i.op) {
        .load, .store => {
            if (k != 0 or i.b != none) return true;
            const from = std.math.add(i64, off, i.imm) catch return true;
            return from < 0 or from > @as(i64, size) - @as(i64, i.ty.size());
        },
        .memcpy, .memmove, .memset => {
            // Of a length that only the program knows; as the length itself; or past the end.
            if (k == 2 or i.c != none or (i.op == .memset and k == 1)) return true;
            return off < 0 or i.imm < 0 or off > size or i.imm > @as(i64, size) - off;
        },
        .swap, .fetchadd, .cas => return k != 0 or off < 0 or off > @as(i64, size) - @as(i64, i.ty.size()),
        // Nothing but whether it is the same as another one.
        .icmp => return false,
        else => return true,
    }
}

const Pass = struct {
    f: *Func,
    c: *const ir.Canary,
    slot: u32,
    /// Where all functions go that call the last one without an argument.
    end: B = none,

    fn isOwn(p: *const Pass, v: V) bool {
        return p.f.insts[v].aux == p.c.fail.sym and p.f.insts[v].a == none;
    }
    fn place(p: *Pass, at: V) Error!V {
        return p.f.before(at, .{ .op = .slot, .ty = p.f.ptr, .aux = p.slot });
    }
    fn mix(p: *Pass, at: V, x: V) Error!V {
        const y = try p.f.before(at, .{ .op = .frame, .ty = p.f.ptr, .imm = 1 });
        return p.f.before(at, .{ .op = .xor, .ty = p.f.ptr, .a = x, .b = y });
    }
    /// The value as the program has it, in front of `at`.
    fn value(p: *Pass, at: V) Error!V {
        const f = p.f;
        switch (p.c.from) {
            .variable => |sym| {
                const a = try f.before(at, .{ .op = .sym, .ty = f.ptr, .aux = sym });
                return f.before(at, .{ .op = .load, .ty = f.ptr, .a = a, .flags = .{ .@"volatile" = true } });
            },
            .code => |x| {
                const v = try p.call(at, x.sym, &.{}, f.ptr);
                f.call(v).* = .{ .gp_clobber = x.gp_clobber, .sse_clobber = 0, .ret = .{ x.ret, none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
                return v;
            },
        }
    }
    fn call(p: *Pass, at: V, sym: u32, args: []const [2]u32, ty: ir.Ty) Error!V {
        const f = p.f;
        const info = try f.newExtra(@intCast(ir.Call.words + 2 * args.len));
        const v = try f.before(at, .{ .op = .call, .ty = ty, .aux = sym, .info = info });
        for (args, 0..) |x, k| f.extra[info + ir.Call.words + 2 * k ..][0..2].* = x;
        return v;
    }
    /// Looks in front of `at`, which is in `b`. The block that `at` is in then.
    fn look(p: *Pass, b: B, at: V) Error!B {
        const f = p.f;
        const loc = f.insts[at].loc;
        const slot = try p.place(at);
        var was = try f.before(at, .{ .op = .load, .ty = f.ptr, .a = slot, .flags = .{ .@"volatile" = true } });
        if (p.c.mixed) was = try p.mix(at, was);
        const now = try p.value(at);
        const same = try f.before(at, .{ .op = .icmp, .ty = f.ptr, .cc = .eq, .a = was, .b = now });
        const good = try split(f, at);
        const bad = try p.ending(was, loc);
        _ = try f.append(b, .{ .op = .cbr, .a = same, .loc = loc });
        f.blocks[b].succ = .{ good, bad };
        f.blocks[b].hint = 2;
        return good;
    }
    /// The block that ends the program.
    fn ending(p: *Pass, was: V, loc: u32) Error!B {
        const f = p.f;
        const x = &p.c.fail;
        if (p.end != none) return p.end;
        const b = try f.newBlock();
        // A line of its own would say which return it was, but one block serves all of them.
        // Whoever writes over return addresses may have changed that function too.
        const stop = try f.append(b, .{ .op = .trap, .loc = loc });
        const v = switch (x.argument) {
            .none => try p.call(stop, x.sym, &.{}, .void),
            .value => try p.call(stop, x.sym, &.{.{ was, x.loc }}, .void),
            .text => text: {
                const empty = try f.newSlot(f.ptr.size(), @intCast(@ctz(f.ptr.size())));
                f.slots[empty].keep = true;
                const zero = try f.iconst(stop, .i8, 0);
                const a = try f.before(stop, .{ .op = .slot, .ty = f.ptr, .aux = empty });
                _ = try f.before(stop, .{ .op = .store, .ty = .i8, .a = a, .c = zero, .flags = .{ .@"volatile" = true } });
                break :text try p.call(stop, x.sym, &.{.{ a, x.loc }}, .void);
            },
        };
        f.call(v).* = .{
            .gp_clobber = x.gp_clobber,
            .sse_clobber = x.sse_clobber,
            .ret = .{ none, none },
            .stack_size = x.stack,
            .noreturn_ = 1,
            .pop = x.pop,
            .nargs = if (x.argument == .none) 0 else 1,
        };
        if (x.argument != .value) p.end = b;
        return b;
    }
};

/// Everything from `at` on goes to a block of its own, with the successors of the old one, which has
/// no end then.
fn split(f: *Func, at: V) Error!B {
    const b = f.insts[at].block;
    const n = try f.newBlock();
    const last = f.blocks[b].last;
    const before = f.insts[at].prev;
    f.blocks[n].succ = f.blocks[b].succ;
    f.blocks[n].hint = f.blocks[b].hint;
    f.blocks[n].first = at;
    f.blocks[n].last = last;
    f.insts[at].prev = none;
    f.blocks[b].last = before;
    if (before != none) f.insts[before].next = none else f.blocks[b].first = none;
    var v = at;
    while (v != none) : (v = f.insts[v].next) f.insts[v].block = n;
    // Phis there know the way by the block it comes from.
    for (f.succs(n)) |t| for (f.preds(t)) |*q| if (q.* == b) {
        q.* = n;
    };
    f.blocks[b].succ = .{ none, none };
    return n;
}

// Tests.

const opt = @import("opt.sig");
const testing = std.testing;

const test_canary: ir.Canary = .{
    .which = .strong,
    .from = .{ .variable = 70 },
    .fail = .{ .sym = 71, .gp_clobber = 0x0fc7, .sse_clobber = 0xffff },
};

const Bench = struct {
    s: ir.Scratch,
    f: Func,
    b: B,
    x: V,

    fn init(mem: []align(16) u8) !Bench {
        var s: ir.Scratch = .{ .mem = mem };
        var f: Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 400, .slots = 20 });
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
        return .{ .s = s, .f = f, .b = b, .x = x };
    }
    fn slot(t: *Bench, size: u32, holds: @FieldType(ir.Slot, "holds")) !V {
        const n = try t.f.newSlot(size, 3);
        t.f.slots[n].holds = holds;
        return t.f.append(t.b, .{ .op = .slot, .ty = .i64, .aux = n });
    }
    fn call(t: *Bench, sym: u32, arg: V, noreturn_: bool) !void {
        const info = try t.f.newExtra(ir.Call.words + 2);
        const v = try t.f.append(t.b, .{ .op = .call, .aux = sym, .info = info });
        t.f.call(v).* = .{ .gp_clobber = 0x0fc7, .sse_clobber = 0xffff, .ret = .{ none, none }, .stack_size = 0, .noreturn_ = @intFromBool(noreturn_), .nargs = 1 };
        t.f.args(v)[0..2].* = .{ arg, ir.Loc.gp(7) };
        t.f.has_call = true;
    }
    fn ret(t: *Bench, v: V) !void {
        const n = try t.f.newExtra(3);
        t.f.extra[n..][0..3].* = .{ 1, v, ir.Loc.gp(0) };
        _ = try t.f.append(t.b, .{ .op = .ret, .aux = n });
    }
    fn count(t: *const Bench, op: ir.Op, aux: u32) u32 {
        var n: u32 = 0;
        for (t.f.rpo[0..t.f.nr]) |b| {
            var v = t.f.blocks[b].first;
            while (v != none) : (v = t.f.insts[v].next) n += @intFromBool(t.f.insts[v].op == op and t.f.insts[v].aux == aux);
        }
        return n;
    }
};
var test_mem: [1 << 21]u8 align(16) = undefined;

test "only functions with something to protect get a value" {
    const Case = struct { which: @FieldType(ir.Canary, "which"), holds: @FieldType(ir.Slot, "holds"), given: bool, want: bool };
    for ([_]Case{
        .{ .which = .strong, .holds = .value, .given = false, .want = false },
        .{ .which = .strong, .holds = .value, .given = true, .want = true },
        .{ .which = .strong, .holds = .array, .given = false, .want = true },
        .{ .which = .buffers, .holds = .value, .given = true, .want = false },
        .{ .which = .buffers, .holds = .array, .given = true, .want = false },
        .{ .which = .buffers, .holds = .buffer, .given = true, .want = true },
        .{ .which = .all, .holds = .value, .given = false, .want = true },
    }) |c| {
        var t: Bench = try .init(&test_mem);
        var canary = test_canary;
        canary.which = c.which;
        t.f.canary = &canary;
        const p = try t.slot(40, c.holds);
        _ = try t.f.append(t.b, .{ .op = .store, .ty = .i64, .a = p, .c = t.x, .flags = .{ .@"volatile" = true } });
        if (c.given) try t.call(5, p, false);
        const y = try t.f.append(t.b, .{ .op = .load, .ty = .i64, .a = p, .flags = .{ .@"volatile" = true } });
        try t.ret(y);
        try opt.optimize(&t.f, &t.s, .{});
        try testing.expectEqual(@as(u32, @intFromBool(c.want)), t.count(.call, 71));
        // Read once for the frame and once for the look.
        try testing.expectEqual(@as(u32, if (c.want) 2 else 0), t.count(.sym, 70));
        if (c.want) try testing.expectEqual(ir.Op.trap, t.f.insts[t.f.term(t.f.rpo[t.f.nr - 1])].op);
    }
}

test "a variable that became a value needs none" {
    var t: Bench = try .init(&test_mem);
    t.f.canary = &test_canary;
    const p = try t.slot(8, .value);
    _ = try t.f.append(t.b, .{ .op = .store, .ty = .i64, .a = p, .c = t.x });
    try t.ret(try t.f.append(t.b, .{ .op = .load, .ty = .i64, .a = p }));
    try opt.optimize(&t.f, &t.s, .{});
    try testing.expectEqual(@as(u32, 1), t.f.nr);
    try testing.expectEqual(@as(u32, 0), t.count(.call, 71));
}

test "arrays lie above what they must not reach, and the value above them" {
    var t: Bench = try .init(&test_mem);
    t.f.canary = &test_canary;
    const buffer = try t.slot(24, .buffer);
    const given = try t.slot(8, .value);
    const array = try t.slot(16, .array);
    const own = try t.slot(8, .value);
    for ([_]V{ buffer, given, array, own }) |p| _ = try t.f.append(t.b, .{ .op = .store, .ty = .i64, .a = p, .c = t.x, .flags = .{ .@"volatile" = true } });
    try t.call(5, given, false);
    try t.ret(t.x);
    try opt.optimize(&t.f, &t.s, .{});
    const Sink = struct {
        pub fn begin(_: @This(), _: opt.emit.Frame) !void {}
        pub fn label(_: @This(), _: u32) !void {}
        pub fn inst(_: @This(), _: opt.emit.M) !void {}
    };
    _ = try opt.generate(&t.f, &t.s, .{
        .regs = .{ .saved_gp = 0xf008, .saved_sse = 0, .bmi2 = false, .avx = false },
        .feat = .{},
        .in_align = 16,
        .call_align = 16,
    }, Sink{});
    const s = t.f.slots;
    // In the order they were made, and the value last.
    try testing.expect(s[4].off >= s[0].off + 24);
    try testing.expect(s[0].off >= s[2].off + 16);
    try testing.expect(s[2].off >= s[1].off + 8);
    try testing.expect(s[1].off >= s[3].off + 8);
}

test "exceptions look too, and code that ends the frame stays with the return" {
    var t: Bench = try .init(&test_mem);
    var canary = test_canary;
    canary.which = .all;
    canary.noreturn_ = true;
    canary.last = 9;
    canary.mixed = true;
    canary.fail.argument = .value;
    canary.fail.loc = ir.Loc.gp(1);
    t.f.canary = &canary;
    const yes = try t.f.newBlock();
    const no = try t.f.newBlock();
    const c = try t.f.append(t.b, .{ .op = .icmp, .ty = .i64, .cc = .eq, .a = t.x, .imm = 3 });
    _ = try t.f.append(t.b, .{ .op = .cbr, .a = c });
    t.f.blocks[t.b].succ = .{ yes, no };
    t.b = yes;
    try t.call(6, t.x, true);
    _ = try t.f.append(yes, .{ .op = .unreach });
    t.b = no;
    try t.call(9, t.x, false);
    try t.ret(t.x);
    try opt.optimize(&t.f, &t.s, .{});
    // One for the frame, two looks, each with an end that gets what it found.
    try testing.expectEqual(@as(u32, 3), t.count(.sym, 70));
    try testing.expectEqual(@as(u32, 2), t.count(.call, 71));
    for (t.f.rpo[0..t.f.nr]) |b| {
        const last = t.f.term(b);
        if (t.f.insts[last].op != .ret) continue;
        const before = t.f.insts[last].prev;
        try testing.expectEqual(@as(u32, 9), t.f.insts[before].aux);
        try testing.expectEqual(none, t.f.insts[before].prev);
    }
}

test "a frame that was written over does not return" {
    const T = opt.testing;
    for ([_]bool{ false, true }) |over| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 400, .slots = 20 });
        f.canary = &test_canary;
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(2) });
        const n = try f.newSlot(16, 3);
        f.slots[n].holds = .buffer;
        const p = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = n });
        // The processor puts the value right behind it.
        for (0..@as(u32, if (over) 3 else 2)) |k| _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = p, .c = x, .imm = @intCast(8 * k), .flags = .{ .@"volatile" = true } });
        const y = try f.append(b, .{ .op = .load, .ty = .i64, .a = p, .imm = 8, .flags = .{ .@"volatile" = true } });
        const r = try f.newExtra(3);
        f.extra[r..][0..3].* = .{ 1, y, ir.Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = r });
        try opt.optimize(&f, &s, .{});
        var prog: T.Program = .{ .code = try s.take(opt.emit.M, 1000), .labels = try s.fill(u32, 100, none) };
        const conf: opt.emit.Config = .{
            .regs = .{ .saved_gp = 0xf008, .saved_sse = 0, .bmi2 = false, .avx = false },
            .feat = .{},
            .in_align = 16,
            .call_align = 16,
        };
        _ = try opt.generate(&f, &s, conf, &prog);
        var in: T.Inputs = @splat(0);
        in[2] = 0x1234_5678;
        const got = T.simulate(&prog, &s, conf, in, 1000);
        if (over) try testing.expectError(error.Trap, got) else try testing.expectEqual(@as(u64, 0x1234_5678), (try got).ret);
    }
}
