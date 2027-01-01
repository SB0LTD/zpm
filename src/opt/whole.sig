//! Inlining over many functions: which calls are worth a copy of what they call.
//!
//! The front end keeps functions as it built them (`Kept`) and says which one a symbol is; `run`
//! then goes through the calls of one function, and through those the copies bring along. What is
//! copied depends on the functions alone, never on the order in which they are compiled.

const std = @import("std");
const ir = @import("ir.sig");
const inliner = @import("inline.sig");
const known = @import("known.sig");
const Func = ir.Func;
const Error = ir.Error;
const V = ir.V;
const none = ir.none;

/// What the program says about copying a function.
pub const Wish = enum(u8) { plain, hinted, always };

/// A function that callers may take a copy of.
pub const Kept = struct {
    body: inliner.Body,
    /// `cost` of it, optimized.
    cost: u32,
    /// Which function it is: a copy of a function in itself has a limit.
    id: u32,
    wish: Wish = .plain,
    /// Nobody outside the file can name it, and there is one call: the copy replaces it.
    once: bool = false,
    /// Registers that text in it writes, which the caller has to save then.
    gp: u32 = 0,
    sse: u32 = 0,
};

/// Above this nobody wants a copy of a function that does not ask for it. Known arguments may take
/// most of it away (known.sig).
pub const max_cost = 400;
/// A copy of this cost is about as small as the call: only memory limits how many there are.
pub const max_tiny = 12;
/// But this much where the copy is all that stays of it.
pub const max_once = 400;
/// And a function with more instructions than this is not looked at.
pub const max_insts = 1200;
/// The same for one that has to be copied.
pub const max_always = 12_000;

/// Instructions left after optimization, about. What only an exception reaches does not count: nobody
/// waits for it.
pub fn cost(f: *const Func) u32 {
    var n: u32 = 0;
    var behind: [64]u64 = @splat(0);
    for (f.rpo[0..f.nr]) |b| if (b < 4096 and b != f.rpo[0]) {
        for (f.preds(b)) |p| {
            if (isIn(&behind, p)) continue;
            const t = f.term(p);
            if (t == none or f.insts[t].op != .invoke or f.blocks[p].succ[1] != b) break;
        } else behind[b / 64] |= @as(u64, 1) << @intCast(b % 64);
    };
    for (f.rpo[0..f.nr]) |b| {
        if (isIn(&behind, b)) continue;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .nop, .param, .slot, .iconst, .copy, .phi, .br, .ret, .callres => {},
            .call => n += 3 + f.call(v).nargs,
            else => n += @intFromBool(!known.arrives(f.insts, &f.insts[v])),
        };
    }
    return n;
}

fn isIn(set: *const [64]u64, b: ir.B) bool {
    return b < 4096 and (set[b / 64] >> @intCast(b % 64)) & 1 != 0;
}

/// Bytes of the variables that `x` keeps in memory, about. A caller that calls itself would have them in
/// every frame: more than `max_frame` is only worth it where a copy is small.
pub fn frameOf(x: inliner.Body) u64 {
    var n: u64 = 0;
    for (x.slots) |y| {
        if (y.size > 16) n += y.size;
    }
    return n;
}
pub const max_frame = 512;

/// No way through `f`, which is analyzed, leads to a `ret`: it ends the program, throws, or runs on.
pub fn neverReturns(f: *const Func) bool {
    for (f.rpo[0..f.nr]) |b| {
        const t = f.term(b);
        if (t == none or f.insts[t].op == .ret) return false;
    }
    return true;
}
/// `call` does not come back: takes away what is behind it. An instruction stays there, since the
/// place a call returns to has to be in the function for those who look at the stack.
fn cut(f: *Func, call: V) Error!void {
    const b = f.insts[call].block;
    if (f.guarded(b) == call) return;
    while (f.blocks[b].last != call) f.remove(f.blocks[b].last);
    f.blocks[b].succ = .{ none, none };
    f.blocks[b].hint = 0;
    _ = try f.append(b, .{ .op = .trap, .loc = f.insts[call].loc });
}

pub const Options = struct {
    small: bool = false,
    /// Instructions one function may gain.
    growth: u32 = 6000,
};

/// Whether instructions as text may be in the object file twice: a label with a name may not.
pub fn isMovable(text: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, "\n;");
    while (it.next()) |line0| {
        const line = std.mem.trimStart(u8, line0, " \t\r");
        var n: usize = 0;
        while (n < line.len and (std.ascii.isAlphanumeric(line[n]) or line[n] == '_' or line[n] == '.' or line[n] == '$' or line[n] == '"')) n += 1;
        // `1:` may be there any number of times.
        if (n > 0 and n < line.len and line[n] == ':' and !std.ascii.isDigit(line[0])) return false;
    }
    return true;
}

test "text that may be copied" {
    try std.testing.expect(isMovable("\tmovq %fs:0, %rax\n\tleaq x@TPOFF(%rax), %rax\n"));
    try std.testing.expect(isMovable("1:\tjmp 1b\n"));
    try std.testing.expect(isMovable("\tadd x0, x0, :tprel_hi12:x, lsl #12\n"));
    try std.testing.expect(!isMovable("\tnop\nentry: ret\n"));
    try std.testing.expect(!isMovable("nop; .Lx:"));
}

const Call = struct { v: V, depth: u8, again: u8 };
const max_calls = 2048;

/// `self`: `Kept.id` of `f`. The host has
/// - `find(sym) Error!?*const Kept`: the function a call goes to,
/// - `isQuiet(sym) bool`: no exception leaves it,
/// - `symbols(k) Error![]const u32`: this function's number for each symbol of `k`,
/// - `took(k) void`: a copy was made,
/// - perhaps `moved(k, first) Error!void`: the copy begins with instruction `first`,
/// - perhaps `isEnd(sym) bool`: the function never returns (`neverReturns`).
pub fn run(f: *Func, s: *ir.Scratch, self: u32, o: Options, host: anytype) Error!void {
    if (!f.has_call) return;
    const mark = s.pos;
    defer s.pos = mark;
    // Places the front end says are rare.
    const rare = try s.fill(bool, f.blocks.len, false);
    for (0..f.nb) |b| spread(f, rare, @intCast(b));
    const list = try s.take(Call, max_calls);
    var n: usize = 0;
    for (0..f.n) |v| if (f.insts[v].op == .call and f.insts[v].block != none and n < list.len) {
        list[n] = .{ .v = @intCast(v), .depth = 0, .again = 0 };
        n += 1;
    };
    const limit = f.n + o.growth;
    var at: usize = 0;
    while (at < n) : (at += 1) {
        const c = list[at];
        const i = &f.insts[c.v];
        const sym = i.aux;
        const b = i.block;
        if (sym == none or b == none) continue;
        if (f.guarded(b) == c.v) {
            // A copy has calls of its own, which would need the landing pad too.
            if (!host.isQuiet(sym)) continue;
            const t = &f.insts[f.term(b)];
            t.op = .br;
            t.aux = none;
            f.blocks[b].succ[1] = none;
            f.blocks[b].hint = 0;
        }
        const found: ?*const Kept = try host.find(sym);
        if (@hasDecl(@typeInfo(@TypeOf(host)).pointer.child, "isEnd")) if (host.isEnd(sym)) {
            try cut(f, c.v);
            continue;
        };
        const k = found orelse continue;
        const again = c.again + @intFromBool(k.id == self);
        if (again > 2) continue;
        // C++ has layers of functions that do next to nothing. Two that call each other end at some depth, too.
        if (c.depth > 8 and (c.depth > 24 or k.cost > max_tiny or f.n + k.body.insts.len > limit)) continue;
        if (k.id == self and k.cost > 25) continue;
        const most = worth(f, c.v, k, rare[b], o.small, c.depth == 0);
        if (k.wish != .always and k.cost > most) {
            if (most < 45 or !knows(f, c.v)) continue;
            if (try known.cost(f, c.v, k.body, s) > most) continue;
        }
        if (f.n + k.body.insts.len > limit and !(k.wish == .always and c.depth == 0)) {
            if (k.cost > max_tiny or o.small or !inliner.hasRoom(f, k.body)) continue;
        }
        if (!inliner.possible(f, c.v, k.body)) continue;
        const symbols = try host.symbols(k);
        const first = f.n;
        const blocks = f.nb;
        const was_rare = rare[b];
        try inliner.expand(f, c.v, k.body, symbols);
        @memset(rare[blocks..f.nb], was_rare);
        for (blocks..f.nb) |x| spread(f, rare, @intCast(x));
        host.took(k);
        if (@hasDecl(@typeInfo(@TypeOf(host)).pointer.child, "moved")) try host.moved(k, first);
        for (first..first + k.body.insts.len) |v| if (f.insts[v].op == .call and f.insts[v].block != none and n < list.len) {
            list[n] = .{ .v = @intCast(v), .depth = c.depth + 1, .again = again };
            n += 1;
        };
    }
}

fn spread(f: *const Func, rare: []bool, b: ir.B) void {
    const x = &f.blocks[b];
    if (x.hint == 1 and x.succ[0] != none) rare[x.succ[0]] = true;
    if (x.hint == 2 and x.succ[1] != none) rare[x.succ[1]] = true;
}

/// An argument is a number that is known.
pub fn knows(f: *const Func, call: V) bool {
    const ar = f.args(call);
    var j: usize = 0;
    while (j < ar.len) : (j += 2) if (f.insts[ar[j]].op == .iconst) return true;
    return false;
}

/// What a copy at `call` may cost.
fn worth(f: *const Func, call: V, k: *const Kept, rare: bool, small: bool, first: bool) u32 {
    if (k.once and first and !rare and frameOf(k.body) <= max_frame) return max_once;
    if (small) return 8;
    if (rare) return 6;
    var most: u32 = if (k.wish == .hinted) 65 else 45;
    // Known arguments make the copy smaller than the original.
    const ar = f.args(call);
    var j: usize = 0;
    while (j < ar.len) : (j += 2) switch (f.insts[ar[j]].op) {
        .iconst => most += 6,
        .sym => most += 10,
        .slot => most += 6,
        else => {},
    };
    return @min(most, 110);
}

test "inline over functions" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 4 << 20);
    defer std.testing.allocator.free(mem);
    var s: ir.Scratch = .{ .mem = mem };
    const caps: ir.Caps = .{ .insts = 2000, .blocks = 200, .extra = 2000, .slots = 100 };
    // g(x) = x + 1, and h, which goes to the landing pad of its call.
    var g: Func = try .init(&s, caps);
    {
        const b = try g.newBlock();
        const x = try g.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
        const y = try g.append(b, .{ .op = .add, .ty = .i64, .a = x, .imm = 1 });
        const e = try g.newExtra(3);
        g.extra[e..][0..3].* = .{ 1, y, ir.Loc.gp(0) };
        _ = try g.append(b, .{ .op = .ret, .aux = e });
    }
    const kept: Kept = .{ .body = inliner.body(&g), .cost = 1, .id = 7 };
    const Host = struct {
        k: *const Kept,
        quiet: bool,
        taken: u32 = 0,
        fn find(h: *@This(), sym: u32) Error!?*const Kept {
            return if (sym == 3) h.k else null;
        }
        fn isQuiet(h: *@This(), _: u32) bool {
            return h.quiet;
        }
        fn symbols(_: *@This(), _: *const Kept) Error![]const u32 {
            return &.{};
        }
        fn took(h: *@This(), _: *const Kept) void {
            h.taken += 1;
        }
    };
    // One call, and a body that would be too much for more of them.
    {
        var f: Func = try .init(&s, caps);
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
        const info = try f.newExtra(ir.Call.words + 2);
        f.extra[info..][0 .. ir.Call.words + 2].* = .{ 0xfff, 0, ir.Loc.gp(0), none, 0, 0, 0, none, none, none, none, none, none, 1, x, ir.Loc.gp(7) };
        const r = try f.append(b, .{ .op = .call, .ty = .i64, .aux = 3, .info = info });
        var k = kept;
        k.cost = max_once;
        try std.testing.expect(k.cost > worth(&f, r, &k, false, false, true));
        k.once = true;
        try std.testing.expect(k.cost <= worth(&f, r, &k, false, false, true));
        try std.testing.expect(k.cost > worth(&f, r, &k, false, false, false));
        try std.testing.expect(k.cost > worth(&f, r, &k, true, false, true));
    }
    // One that never returns: nothing is left behind it.
    {
        const End = struct {
            fn find(_: *@This(), _: u32) Error!?*const Kept {
                return null;
            }
            pub fn isEnd(_: *@This(), sym: u32) bool {
                return sym == 3;
            }
            fn isQuiet(_: *@This(), _: u32) bool {
                return false;
            }
            fn symbols(_: *@This(), _: *const Kept) Error![]const u32 {
                return &.{};
            }
            fn took(_: *@This(), _: *const Kept) void {}
        };
        var f: Func = try .init(&s, caps);
        const b = try f.newBlock();
        const info = try f.newExtra(2 * ir.Call.words);
        for ([_]u32{ 0, ir.Call.words }) |n| f.extra[info + n ..][0..ir.Call.words].* = .{ 0xfff, 0, none, none, 0, 0, 0, none, none, none, none, none, none, 0 };
        f.has_call = true;
        const r = try f.append(b, .{ .op = .call, .aux = 3, .info = info });
        _ = try f.append(b, .{ .op = .call, .aux = 3, .info = info + ir.Call.words });
        const e = try f.newExtra(1);
        f.extra[e] = 0;
        _ = try f.append(b, .{ .op = .ret, .aux = e });
        var host: End = .{};
        try run(&f, &s, 1, .{}, &host);
        try std.testing.expectEqual(r, f.blocks[b].first);
        try std.testing.expectEqual(ir.Op.trap, f.insts[f.term(b)].op);
        try std.testing.expectEqual(f.term(b), f.insts[r].next);
        try @import("cfg.sig").analyze(&f, &s);
        try std.testing.expect(neverReturns(&f));
    }
    for ([_]bool{ false, true }) |quiet| {
        var f: Func = try .init(&s, caps);
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
        const info = try f.newExtra(ir.Call.words + 2);
        f.extra[info..][0 .. ir.Call.words + 2].* = .{ 0xfff, 0, ir.Loc.gp(0), none, 0, 0, 0, none, none, none, none, none, none, 1, x, ir.Loc.gp(7) };
        f.has_call = true;
        const r = try f.append(b, .{ .op = .call, .ty = .i64, .aux = 3, .info = info });
        _ = try f.append(b, .{ .op = .invoke, .aux = 0 });
        const next = try f.newBlock();
        const pad = try f.newBlock();
        f.blocks[b].succ = .{ next, pad };
        const e = try f.newExtra(3);
        f.extra[e..][0..3].* = .{ 1, r, ir.Loc.gp(0) };
        _ = try f.append(next, .{ .op = .ret, .aux = e });
        _ = try f.append(pad, .{ .op = .trap });
        var host: Host = .{ .k = &kept, .quiet = quiet };
        try run(&f, &s, 1, .{}, &host);
        try std.testing.expectEqual(@as(u32, @intFromBool(quiet)), host.taken);
        try std.testing.expectEqual(quiet, f.insts[r].op != .call);
        try std.testing.expectEqual(!quiet, f.guarded(b) == r);
    }
}
