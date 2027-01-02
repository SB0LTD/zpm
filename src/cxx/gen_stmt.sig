//! @zpm/cxx: statements as IR, and what is destroyed on the ways out of them.
//!
//! A block destroys its variables at its end. `return`, `break`, `continue` and `goto` leave blocks:
//! they destroy what those have made so far, and the entries stay for the other ways.
//!
//! Not done, with an error at its place: try, throw, jumps past declarations with destructors.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const unit = @import("unit.sig");
const exprs = @import("expr.sig");
const lower = @import("lower.sig");
const features = @import("features.sig");
const inline_asm = @import("inline_asm.sig");
const gen_object = @import("gen_object.sig");
const ubsan = @import("ubsan.sig");
const gen_unwind = @import("gen_unwind.sig");
const bindings = @import("bindings.sig");
const gen_coroutine = @import("gen_coroutine.sig");
const result = @import("result.sig");
const gen_virtual = @import("gen_virtual.sig");
const gen_block = @import("gen_block.sig");
const blocks = @import("blocks.sig");
const gen_arc = @import("gen_arc.sig");
const objc = @import("objc.sig");
const vla = @import("vla.sig");

const ir = opt.ir;
const V = ir.V;
const B = ir.B;
const none = base.none;
const Tree = unit.Tree;
const Lower = lower.Lower;
const Error = lower.Error;
const Ref = lower.Ref;
const Int = lower.Int;
const Value = lower.Value;
const Case = lower.Case;
const Switch = lower.Switch;

const jumps_past = "a jump past the declaration of an object with a destructor is not supported";

pub fn stmt(l: *Lower, i: u32) Error!void {
    if (i == none) return;
    const u = l.u;
    const x = u.tree(i).*;
    if (x.loc != 0) l.loc = x.loc;
    const work = l.m.work.pos;
    const scope = l.scope;
    const child = l.child;
    const block = l.debug_block;
    defer {
        l.m.work.pos = work;
        l.scope = scope;
        l.child = child;
        l.debug_block = block;
    }
    // The body of the function is no other block than the function.
    if (i != l.body) switch (x.op) {
        .compound, .@"if", .@"while", .@"for", .range_for, .@"switch" => try l.openBlock(),
        else => {},
    };
    switch (x.op) {
        .empty => {},
        .asm_stmt => {
            const old = l.beginFull();
            const way = try inline_asm.code(l, i);
            try l.endFull(old);
            if (way != none) for (inline_asm.labelsOf(u.list(x.b)), 1..) |d, k| {
                const there = try l.newBlock();
                const next = try l.newBlock();
                try l.branch(try l.cmpc(.eq, if (l.m.arch == .avr) .i8 else .i32, way, @intCast(k)), there, next, 1);
                l.cur = there;
                try gotoStatement(l, i, d);
                l.cur = next;
            };
        },
        .compound => {
            const depth = l.m.cleanups.len;
            for (u.list(x.b), 0..) |s, k| {
                l.scope = i;
                l.child = @intCast(k);
                try l.stmt(s);
            }
            try l.leave(depth);
        },
        .expr_stmt => {
            const old = l.beginFull();
            try l.discard(x.a);
            try l.endFull(old);
        },
        .decl_stmt => for (u.list(x.b)) |d| try variable(l, d),
        .@"if" => try ifStatement(l, i, &x),
        .@"while" => {
            const cont = try l.newBlock();
            const end = try l.newBlock();
            const head = try l.newBlock();
            try l.enter(head);
            const depth = l.m.cleanups.len;
            l.scope = i;
            l.child = 0;
            const yes = try l.newBlock();
            const no = try l.newBlock();
            try condition(l, x.a, yes, no);
            l.cur = yes;
            l.child = 1;
            try loopBody(l, x.b, .{ .block = end, .depth = depth }, .{ .block = cont, .depth = l.m.cleanups.len });
            try l.enter(cont);
            // The variable of the condition is made anew each time.
            try l.unwind(depth);
            try l.enter(head);
            l.cur = no;
            try l.leave(depth);
            try l.enter(end);
        },
        .do => {
            const head = try l.newBlock();
            const cont = try l.newBlock();
            const end = try l.newBlock();
            const depth = l.m.cleanups.len;
            try l.enter(head);
            l.scope = i;
            l.child = 0;
            try loopBody(l, x.b, .{ .block = end, .depth = depth }, .{ .block = cont, .depth = depth });
            try l.enter(cont);
            try condition(l, x.a, head, end);
            l.cur = end;
        },
        .@"for" => {
            const xs = u.list(x.b);
            const outer = l.m.cleanups.len;
            l.scope = i;
            l.child = 0;
            try l.stmt(xs[0]);
            const head = try l.newBlock();
            const cont = try l.newBlock();
            const end = try l.newBlock();
            const no = try l.newBlock();
            try l.enter(head);
            const depth = l.m.cleanups.len;
            l.child = 1;
            if (xs[1] != none) {
                const yes = try l.newBlock();
                try condition(l, xs[1], yes, no);
                l.cur = yes;
            }
            l.child = 3;
            try loopBody(l, xs[3], .{ .block = end, .depth = depth }, .{ .block = cont, .depth = l.m.cleanups.len });
            try l.enter(cont);
            l.child = 2;
            if (xs[2] != none) {
                const old = l.beginFull();
                try l.discard(xs[2]);
                try l.endFull(old);
            }
            try l.unwind(depth);
            try l.enter(head);
            l.cur = no;
            try l.leave(depth);
            try l.enter(end);
            try l.leave(outer);
        },
        .range_for => {
            const xs = u.list(x.b);
            const outer = l.m.cleanups.len;
            l.scope = i;
            l.child = 0;
            try l.stmt(xs[0]);
            for (xs[1..4]) |d| try variable(l, d);
            const head = try l.newBlock();
            const cont = try l.newBlock();
            const end = try l.newBlock();
            const yes = try l.newBlock();
            try l.enter(head);
            const depth = l.m.cleanups.len;
            try condition(l, xs[4], yes, end);
            l.cur = yes;
            l.child = 1;
            try variable(l, xs[6]);
            l.child = 2;
            try loopBody(l, xs[7], .{ .block = end, .depth = depth }, .{ .block = cont, .depth = l.m.cleanups.len });
            try l.enter(cont);
            try l.leave(depth);
            l.child = 1;
            const old = l.beginFull();
            try l.discard(xs[5]);
            try l.endFull(old);
            try l.enter(head);
            l.cur = end;
            try l.leave(outer);
        },
        .@"switch" => try switchStatement(l, i, &x),
        .case, .default => {
            const s = l.switch_ orelse return l.no(i, "this stands outside of a switch");
            if (l.m.cleanups.len > s.depth) return l.no(i, jumps_past);
            // `case 1: case 2:` is one place.
            const b = if (isCase(l, s)) l.cur else try l.newBlock();
            if (b != l.cur) try l.enter(b);
            if (x.op == .default) {
                if (s.default != none) return l.no(i, "a switch has one 'default' only");
                s.default = b;
            } else {
                const lo = number(u.tree(x.a), s.int);
                const hi = if (x.b == none) lo else number(u.tree(x.b), s.int);
                const empty = less(s.int.signed, hi, lo);
                if (!empty) _ = try l.m.cases.add(.{ .lo = lo, .hi = hi, .block = b });
            }
            try l.stmt(x.c);
        },
        .@"break" => {
            const e = l.break_ orelse return l.no(i, "this stands outside of a loop");
            try l.unwind(e.depth);
            try l.goto(e.block);
        },
        .@"continue" => {
            const e = l.continue_ orelse return l.no(i, "this stands outside of a loop");
            try l.unwind(e.depth);
            try l.goto(e.block);
        },
        .@"return" => try returnStatement(l, &x),
        .goto => if (x.a == none) try computedGoto(l, i, x.b) else try gotoStatement(l, i, x.a),
        .label => {
            try l.enter(try labelBlock(l, x.a));
            try l.stmt(x.c);
        },
        .try_block => try gen_unwind.tryStatement(l, i, &x),
        .at_exit => _ = try l.m.cleanups.add(.{ .kind = .run, .n = x.a, .noisy = x.sub == 1, .scope = l.scope, .child = l.child }),
        .co_return => try gen_coroutine.returning(l, &x),
        .co_unhandled => try gen_coroutine.unhandled(l, &x),
        else => return l.no(i, "code for this statement is not supported yet"),
    }
}

/// What is to be put back after the statements inside of an expression.
pub const Inside = struct { depth: u32, scope: u32, child: u32, full: lower.Full };

/// The statements of `({ ... })`; its value is computed next, and then `exit` follows.
pub fn enter(l: *Lower, i: u32, x: *const Tree) Error!Inside {
    const depth = l.m.cleanups.len;
    const scope = l.scope;
    const child = l.child;
    if (l.ninside == l.inside.len) return l.no(i, "statement expressions inside of each other this deep are not supported");
    l.inside[l.ninside] = .{ .tree = i, .depth = depth };
    l.ninside += 1;
    for (l.u.list(x.b), 0..) |s, k| {
        l.scope = i;
        l.child = @intCast(k);
        try l.stmt(s);
    }
    l.scope = i;
    l.child = @intCast(l.u.list(x.b).len);
    return .{ .depth = depth, .scope = scope, .child = child, .full = l.beginFull() };
}
pub fn exit(l: *Lower, w: *const Inside) Error!void {
    try l.endFull(w.full);
    try l.leave(w.depth);
    l.ninside -= 1;
    l.scope = w.scope;
    l.child = w.child;
}

/// The value of a `case`, as the type of the switch has it.
fn number(t: *const Tree, i: Int) i128 {
    const free: u7 = @intCast(128 - i.bits);
    const v = exprs.integerOf(t) << free;
    return if (i.signed) @as(i128, @bitCast(v)) >> free else @bitCast(v >> free);
}
/// Whether `a` comes before `b`, as `number` gives them.
fn less(signed: bool, a: i128, b: i128) bool {
    return if (signed) a < b else @as(u128, @bitCast(a)) < @as(u128, @bitCast(b));
}

fn loopBody(l: *Lower, s: u32, break_: lower.Exit, continue_: lower.Exit) Error!void {
    const saved = .{ l.break_, l.continue_ };
    l.break_ = break_;
    l.continue_ = continue_;
    defer {
        l.break_ = saved[0];
        l.continue_ = saved[1];
    }
    return l.stmt(s);
}

/// A condition, which may declare a variable: that lives on in both.
fn condition(l: *Lower, i: u32, yes: B, no: B) Error!void {
    const u = l.u;
    var e = i;
    if (u.tree(i).op == .decl_stmt) {
        for (u.list(u.tree(i).b)) |d| try variable(l, d);
        e = u.tree(i).a;
    }
    // Temporaries are over on both ways.
    const t = try l.newBlock();
    const f = try l.newBlock();
    const old = l.beginFull();
    try l.cond(e, t, f);
    const list = &l.m.cleanups;
    const mark = l.full.mark;
    for ([_]B{ t, f }, [_]B{ yes, no }) |a, b| {
        l.cur = a;
        try l.unwind(mark);
        try l.enter(b);
    }
    list.len = mark;
    l.full = old;
}

fn ifStatement(l: *Lower, i: u32, x: *const Tree) Error!void {
    const u = l.u;
    const depth = l.m.cleanups.len;
    l.scope = i;
    l.child = 0;
    if (x.flags.alt) {
        // `if constexpr`: only one of the two is code.
        var e = x.a;
        if (u.tree(e).op == .decl_stmt) {
            for (u.list(u.tree(e).b)) |d| try variable(l, d);
            e = u.tree(e).a;
        }
        const v = try l.m.tryValue(e) orelse return l.no(e, "this condition is not constant");
        const yes = v == .int and v.int != 0;
        l.child = if (yes) 1 else 2;
        try l.stmt(if (yes) x.b else x.c);
        return l.leave(depth);
    }
    const asks = u.tree(x.a);
    if (asks.op == .call and u.tree(asks.a).op == .nothing and u.tree(asks.a).a == @backingInt(features.Builtin.__builtin_is_constant_evaluated)) {
        // `if consteval`: what stands there is only for constants.
        l.child = 2;
        try l.stmt(x.c);
        return l.leave(depth);
    }
    const yes = try l.newBlock();
    const no = try l.newBlock();
    const end = try l.newBlock();
    try condition(l, x.a, yes, no);
    l.cur = yes;
    l.child = 1;
    try l.stmt(x.b);
    try l.enter(end);
    l.cur = no;
    l.child = 2;
    try l.stmt(x.c);
    try l.enter(end);
    return l.leave(depth);
}

fn before(signed: bool, a: Case, b: Case) bool {
    return less(signed, a.lo, b.lo);
}

fn switchStatement(l: *Lower, i: u32, x: *const Tree) Error!void {
    const u = l.u;
    const outer = l.m.cleanups.len;
    l.scope = i;
    l.child = 0;
    try l.stmt(x.c);
    var e = x.a;
    if (u.tree(e).op == .decl_stmt) {
        for (u.list(u.tree(e).b)) |d| try variable(l, d);
        e = u.tree(e).a;
    }
    const old = l.beginFull();
    const v = try l.expr(e);
    try l.endFull(old);
    const rep = l.repOf(u.tree(e).ty);
    const int = switch (rep) {
        .int, .wide => |n| n,
        else => return error.Unsupported,
    };
    const from = l.cur;
    const end = try l.newBlock();
    var s: Switch = .{ .int = int, .first = l.m.cases.len, .depth = l.m.cleanups.len };
    defer l.m.cases.len = s.first;
    const saved = .{ l.switch_, l.break_ };
    l.switch_ = &s;
    l.break_ = .{ .block = end, .depth = s.depth };
    l.cur = try l.newBlock();
    l.child = 1;
    try l.stmt(x.b);
    try l.enter(end);
    l.switch_ = saved[0];
    l.break_ = saved[1];
    // Now all cases are known.
    const list = l.m.cases.from(s.first);
    std.mem.sort(Case, list, int.signed, before);
    for (list, 0..) |c, k| {
        if (k == 0) continue;
        if (!less(int.signed, list[k - 1].hi, c.lo)) return l.no(i, "two cases of this switch have the same value");
    }
    l.cur = from;
    if (rep == .wide) {
        try dispatchWide(l, v.pair, int, list, if (s.default == none) end else s.default);
        l.cur = end;
        return l.leave(outer);
    }
    if (l.traces(.compare)) {
        // Of a range its ends.
        const values = try l.m.work.take(u64, 2 * list.len);
        for (list, 0..) |c, k| {
            values[2 * k] = @truncate(@as(u128, @bitCast(c.lo)));
            values[2 * k + 1] = @truncate(@as(u128, @bitCast(c.hi)));
        }
        var n: usize = 0;
        for (values, 0..) |x_, k| if (k % 2 == 0 or x_ != values[k - 1]) {
            values[n] = x_;
            n += 1;
        };
        try opt.coverage.chosen(l, int, v.v, values[0..n]);
    }
    try dispatch(l, v.v, int, joined(list), if (s.default == none) end else s.default);
    l.cur = end;
    return l.leave(outer);
}

/// Whether the code goes on right behind a `case` or `default` of the switch `s`.
fn isCase(l: *const Lower, s: *const Switch) bool {
    if (l.f.blocks[l.cur].first != none) return false;
    if (s.default == l.cur) return true;
    const list = l.m.cases.from(s.first);
    return list.len != 0 and list[list.len - 1].block == l.cur;
}
/// Neighbours in the sorted list `s` that go to the same place, joined.
fn joined(s: []Case) []Case {
    var n: usize = 0;
    for (s) |c| {
        if (n > 0 and s[n - 1].block == c.block and s[n - 1].hi + 1 == c.lo) {
            s[n - 1].hi = c.hi;
            continue;
        }
        s[n] = c;
        n += 1;
    }
    return s[0..n];
}

/// The same as `dispatch` for a number in two registers.
fn dispatchWide(l: *Lower, v: [2]V, i: Int, s: []const Case, default: B) Error!void {
    if (s.len == 0) return l.branch(v[0], default, default, 0);
    const rep: lower.Rep = .{ .wide = i };
    if (s.len <= 3) {
        for (s, 0..) |c, k| {
            const next = if (k + 1 == s.len) default else try l.newBlock();
            const lo = try wideNumber(l, c.lo);
            const t = if (c.lo == c.hi) try l.compare(.equal_equal, rep, .{ .pair = v }, .{ .pair = lo }) else blk: {
                const all: Int = .{ .ty = .i64, .bits = 128, .signed = false };
                const d = try l.wideArith(.minus, all, v, lo);
                break :blk try l.compare(.less_equal, .{ .wide = all }, .{ .pair = d }, .{ .pair = try wideNumber(l, c.hi -% c.lo) });
            };
            try l.branch(t, c.block, next, 0);
            l.cur = next;
        }
        return;
    }
    const mid = s.len / 2;
    const lo = try l.newBlock();
    const hi = try l.newBlock();
    try l.branch(try l.compare(.less, rep, .{ .pair = v }, .{ .pair = try wideNumber(l, s[mid].lo) }), lo, hi, 0);
    l.cur = lo;
    try dispatchWide(l, v, i, s[0..mid], default);
    l.cur = hi;
    try dispatchWide(l, v, i, s[mid..], default);
}
fn wideNumber(l: *Lower, x: i128) Error![2]V {
    return .{ try l.con(.i64, @truncate(x)), try l.con(.i64, @truncate(x >> 64)) };
}

/// Finds the case by halves; `s` is sorted and has no overlaps.
pub fn dispatch(l: *Lower, v: V, i: Int, s: []const Case, default: B) Error!void {
    if (s.len == 0) return l.branch(v, default, default, 0);
    if (s.len > 2 and try inSet(l, v, i, s, default)) return;
    if (s.len > 4 and try table(l, v, i, s, default)) return;
    if (s.len <= 3) {
        for (s, 0..) |c, k| {
            const next = if (k + 1 == s.len) default else try l.newBlock();
            const t = if (c.lo == c.hi) try l.cmp(.eq, i.ty, v, try l.con(i.ty, @truncate(c.lo))) else blk: {
                // One comparison for a range.
                const d = try l.bin(.sub, i.ty, v, try l.con(i.ty, @truncate(c.lo)));
                break :blk try l.cmp(.ule, i.ty, d, try l.con(i.ty, @truncate(c.hi -% c.lo)));
            };
            try l.branch(t, c.block, next, 0);
            l.cur = next;
        }
        return;
    }
    const mid = s.len / 2;
    const lo = try l.newBlock();
    const hi = try l.newBlock();
    try l.branch(try l.cmp(if (i.signed) .slt else .ult, i.ty, v, try l.con(i.ty, @truncate(s[mid].lo))), lo, hi, 0);
    l.cur = lo;
    try dispatch(l, v, i, s[0..mid], default);
    l.cur = hi;
    try dispatch(l, v, i, s[mid..], default);
}
fn fromFirst(l: *Lower, v: V, i: Int, lo: i128) Error!V {
    return if (lo == 0) v else l.bin(.sub, i.ty, v, try l.con(i.ty, @truncate(lo)));
}
/// One place for all of `s`, close together: a bit for each number.
fn inSet(l: *Lower, v: V, i: Int, s: []const Case, default: B) Error!bool {
    const lo = s[0].lo;
    const span = s[s.len - 1].hi - lo;
    if (!l.m.o.optimize or span >= l.ptr.bits() or i.ty.size() > l.ptr.size()) return false;
    var set: u64 = 0;
    for (s) |c| {
        if (c.block != s[0].block) return false;
        // Never all 64: there are gaps.
        set |= ((@as(u64, 1) << @intCast(c.hi - c.lo + 1)) - 1) << @intCast(c.lo - lo);
    }
    const at = try fromFirst(l, v, i, lo);
    const near = try l.newBlock();
    try l.branch(try l.cmp(.ule, i.ty, at, try l.con(i.ty, @intCast(span))), near, default, 0);
    l.cur = near;
    const index = if (i.ty == l.ptr) at else try l.conv(if (i.ty.size() < l.ptr.size()) .zext else .trunc, l.ptr, i.ty, at);
    const bits = try l.bin(.shr, l.ptr, try l.con(l.ptr, @bitCast(set)), index);
    try l.branch(try l.cmp(.ne, l.ptr, try l.binc(.@"and", l.ptr, bits, 1), try l.con(l.ptr, 0)), s[0].block, default, 0);
    return true;
}
/// All of `s` with one jump, if they are close enough together.
fn table(l: *Lower, v: V, i: Int, s: []const Case, default: B) Error!bool {
    const lo = s[0].lo;
    const span = s[s.len - 1].hi - lo;
    if (!l.m.knowsTables() or span >= 1024 or i.ty.size() > l.ptr.size()) return false;
    var n: i128 = 0;
    for (s) |c| n += c.hi - c.lo + 1;
    if (span + 1 > 8 * n) return false;
    const count: u32 = @intCast(span + 1);
    const at = try l.f.newExtra(2 + @as(u32, @intCast(s.len)) + 1 + count);
    const ex = l.f.extra[at..];
    // The successors, each once.
    ex[2] = default;
    var ns: u32 = 1;
    for (s) |c| {
        if (std.mem.indexOfScalar(u32, ex[2..][0..ns], c.block) != null) continue;
        ex[2 + ns] = c.block;
        ns += 1;
    }
    ex[0] = ns;
    ex[1] = count;
    const list = ex[2 + ns ..][0..count];
    @memset(list, 0);
    for (s) |c| {
        const k: u32 = @intCast(std.mem.indexOfScalar(u32, ex[2..][0..ns], c.block).?);
        @memset(list[@intCast(c.lo - lo)..@intCast(c.hi - lo + 1)], k);
    }
    const from = try fromFirst(l, v, i, lo);
    const index = if (i.ty == l.ptr) from else try l.conv(.zext, l.ptr, i.ty, from);
    _ = try l.add(.{ .op = .table, .ty = l.ptr, .a = index, .aux = at });
    return true;
}

// ---- variables ----

fn variable(l: *Lower, d: u32) Error!void {
    try oneVariable(l, d);
    if (vla.isLength(l.u, d) and l.san.on.has(.vla_bound)) try vla.checkLength(l, d);
    // References to the parts of a tuple.
    for (bindings.others(l.u, d)) |k| try oneVariable(l, k);
    if (atEndOf(l, d)) |s| _ = try l.m.cleanups.add(.{ .kind = .run, .n = s, .noisy = l.u.options.exceptions, .scope = l.scope, .child = l.child });
}
/// What `__attribute__((cleanup))` does with the variable.
fn atEndOf(l: *const Lower, d: u32) ?u32 {
    const k = l.u.linkageOf(d) orelse return null;
    return if (k.at_end == none) null else k.at_end;
}
fn oneVariable(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const x = u.decl(d).*;
    if (x.kind != .variable or x.flags.@"extern") return;
    if (x.loc != 0) l.loc = x.loc;
    if (x.flags.static or x.flags.thread_local) return gen_object.localStatic(l, d);
    if (u.types.isVariable(x.ty)) return vla.code(l, d);
    if (vla.isLength(u, d)) _ = try l.m.cleanups.add(.{ .kind = .length, .decl = d, .scope = l.scope, .child = l.child });
    if (blocks.isByref(u, d)) return gen_block.variable(l, d);
    if (u.types.isRef(x.ty)) {
        const slot = try l.newSlot(8, 8);
        try l.setLocal(d, .{ .pointer = slot });
        return begin(l, d, slot);
    }
    const z = try l.measure(x.ty);
    if (!gen_coroutine.fits(l, @max(x.alignment, z.alignment))) return l.fail("a variable with this alignment in a coroutine is not supported yet");
    if (try result.isResult(l, d)) {
        try l.setLocal(d, .{ .pointer = l.ret_slot });
        if (x.init != none) try beginAt(l, d, try result.place(l));
        try l.atEnd(l.ret_slot, x.ty, d);
        if (lower.needsDestroying(u, x.ty)) l.m.cleanups.at(l.m.cleanups.len - 1).behind = true;
        return;
    }
    if (l.isLoose(@max(x.alignment, z.alignment))) {
        const slot = try l.alignedSlot(z.size, @max(x.alignment, z.alignment), x.ty);
        try l.setLocal(d, .{ .pointer = slot });
        const to: Ref = .{ .p = try l.load(l.ptr, try l.slotRef(slot), false) };
        if (x.init != none) try beginAt(l, d, to) else if (objc.ownership(u, x.ty) != null) try l.clear(to, z.size);
        try l.atEnd(slot, x.ty, d);
        if (lower.needsDestroying(u, x.ty)) l.m.cleanups.at(l.m.cleanups.len - 1).behind = true;
        return;
    }
    // The kernel lets nothing be read across its alignment, and byte by byte takes long.
    const least: u32 = if (l.inKernel() and z.size >= 16) 8 else 1;
    const slot = try l.marked(try l.newSlot(z.size, @max(least, x.alignment, z.alignment)), x.ty);
    try l.setLocal(d, .{ .slot = slot });
    if (x.flags.constexpr and x.x != none and u.types.kind(x.ty) == .array and !lower.needsDestroying(u, x.ty)) {
        // Its value is known as bytes.
        const from = try l.global(try l.m.objectOf(x.x));
        return l.copy(l.placed(try l.slotRef(slot), z.alignment), l.placed(from, z.alignment), z.size);
    }
    if (x.init != none) try begin(l, d, slot) else if (objc.ownership(u, x.ty) != null) try l.clear(try l.slotRef(slot), z.size);
    return l.atEnd(slot, x.ty, d);
}
/// Gives variable `d` in `slot` its value. What it refers to lives as long as it does.
fn begin(l: *Lower, d: u32, slot: u32) Error!void {
    return beginAt(l, d, try l.slotRef(slot));
}
fn beginAt(l: *Lower, d: u32, to: Ref) Error!void {
    const x = l.u.decl(d).*;
    const saved = l.extended;
    defer l.extended = saved;
    l.extended = .{};
    try gen_object.extend(l, x.init, l.u.types.isRef(x.ty));
    const old = l.beginFull();
    try l.initialize(x.init, .{ .ref = to, .ty = x.ty });
    return l.endFull(old);
}

/// What `return e` gives back; `.none` when it is already where the caller wants it.
pub fn resultValue(l: *Lower, e: u32) Error!Value {
    const u = l.u;
    if (e == none) return .none;
    if (u.types.isRef(l.ret_ty)) return .{ .v = try ubsan.bound(l, e) };
    if (u.types.kind(l.ret_ty) == .void) {
        try l.discard(e);
        return .none;
    }
    if (gen_arc.isCounted(l, l.ret_ty)) return .{ .v = try gen_arc.owned(l, e) };
    if (!l.isObject(l.ret_ty)) {
        const v = try l.expr(e);
        if (u.types.kind(l.ret_ty) == .pointer) try ubsan.returned(l, v);
        return v;
    }
    if (l.ret.kind == .pointer) {
        const to = try l.load(l.ptr, try l.slotRef(l.ret_slot), false);
        try l.make(e, .{ .p = to }, l.ret_ty.bare());
        return .none;
    }
    const to = try l.tempFor(l.ret_ty);
    try l.make(e, to, l.ret_ty.bare());
    return if (l.ret.kind != .ignore) .{ .at = to } else .none;
}

pub fn returnStatement(l: *Lower, x: *const Tree) Error!void {
    const old = l.beginFull();
    // A variable that was made in the place of the result stays there.
    const d = result.standing(l, x.a);
    var v: Value = if (d != none) .none else try resultValue(l, x.a);
    try l.endFull(old);
    try result.leave(l, d);
    if (l.in_handler) return l.fail("a constructor cannot return from a handler of its own 'try'");
    if (l.epilogue != none) return l.goto(l.epilogue);
    if (x.a != none and gen_arc.isCounted(l, l.ret_ty)) v = .{ .v = try gen_arc.result(l, v.v) };
    if (l.g.what == .function and l.returnsThis(l.g.decl, l.g.variant)) v = .{ .v = try l.this() };
    if (l.g.what == .thunk and l.g.result != null) {
        if (v != .v) return error.Unsupported;
        v = .{ .v = try gen_virtual.movedResult(l, v.v) };
    }
    if (x.a == none and l.u.options.c and l.g.what == .function and l.u.types.kind(l.ret_ty) != .void) return l.returnUnsaid();
    return l.returnValue(v);
}

// ---- goto ----

fn labelBlock(l: *Lower, d: u32) Error!B {
    const first = &l.labels[d % l.labels.len];
    var k = first.*;
    while (k != none) : (k = l.m.labels.at(k).next) if (l.m.labels.at(k).decl == d) return l.m.labels.at(k).block;
    const b = try l.newBlock();
    first.* = try l.m.labels.add(.{ .decl = d, .block = b, .next = first.* });
    return b;
}

/// The statements around a label, from the body of the function inwards.
const Path = struct {
    items: [100]struct { tree: u32, child: u32 } = undefined,
    len: u32 = 0,

    fn find(w: *Path, u: *unit.Unit, i: u32, label: u32) Error!bool {
        if (i == none) return false;
        const x = u.tree(i).*;
        switch (x.op) {
            .compound, .statement_expr => for (u.list(x.b), 0..) |s, k| if (try w.inside(u, i, @intCast(k), s, label)) return true,
            .@"if" => return try w.inside(u, i, 1, x.b, label) or try w.inside(u, i, 2, x.c, label),
            .@"while" => return w.inside(u, i, 1, x.b, label),
            .do => return w.inside(u, i, 0, x.b, label),
            .@"for" => return w.inside(u, i, 3, u.list(x.b)[3], label),
            .range_for => return w.inside(u, i, 2, u.list(x.b)[7], label),
            .@"switch" => return w.inside(u, i, 1, x.b, label),
            .case, .default => return w.find(u, x.c, label),
            .try_block => {
                if (try w.inside(u, i, 1, x.a, label)) return true;
                for (u.list(x.b), 0..) |h, k| if (try w.inside(u, i, @intCast(2 + k), h, label)) return true;
            },
            .handler => return w.inside(u, i, 1, x.b, label),
            .label => return x.a == label or try w.find(u, x.c, label),
            else => {},
        }
        return false;
    }
    fn inside(w: *Path, u: *unit.Unit, tree: u32, child: u32, s: u32, label: u32) Error!bool {
        if (w.len == w.items.len) return u.fail(u.tree(tree).loc, "statements inside of each other this deep are not supported with goto", none);
        w.items[w.len] = .{ .tree = tree, .child = child };
        w.len += 1;
        if (try w.find(u, s, label)) return true;
        w.len -= 1;
        return false;
    }
};

fn gotoStatement(l: *Lower, i: u32, d: u32) Error!void {
    try l.unwind(try depthAt(l, i, d));
    return l.goto(try labelBlock(l, d));
}

/// `goto *e`: every label whose address the function takes may be meant, so none of them may need
/// that something is destroyed on the way.
fn computedGoto(l: *Lower, i: u32, e: u32) Error!void {
    const u = l.u;
    const old = l.beginFull();
    const v = (try l.expr(e)).v;
    try l.endFull(old);
    var d = u.scope(u.decl(l.g.decl).inner).first;
    while (d != none) : (d = u.decl(d).sibling) {
        if (u.decl(d).kind != .label or !u.decl(d).flags.used) continue;
        const depth = try depthAt(l, i, d);
        for (l.m.cleanups.from(depth)) |c| if (!c.kind.isExceptional() and c.kind != .try_ and c.kind != .dead and c.kind != .length) return l.no(i, "a computed goto out of a block with objects that are destroyed at its end");
    }
    if (l.goto_block == none) {
        l.goto_block = try l.newBlock();
        l.goto_slot = try l.newSlot(8, 8);
    }
    try l.store(l.ptr, try l.slotRef(l.goto_slot), v, false);
    return l.goto(l.goto_block);
}
/// The code behind all computed gotos of function `f`: finds the label by its number.
pub fn computedGotos(l: *Lower, f: u32) Error!void {
    const u = l.u;
    const mark = l.m.cases.len;
    defer l.m.cases.len = mark;
    var d = u.scope(u.decl(f).inner).first;
    while (d != none) : (d = u.decl(d).sibling) {
        if (u.decl(d).kind != .label or !u.decl(d).flags.used) continue;
        const n = u.decl(d).x;
        _ = try l.m.cases.add(.{ .lo = n, .hi = n, .block = try labelBlock(l, d) });
    }
    const list = l.m.cases.from(mark);
    std.mem.sort(Case, list, false, before);
    l.cur = l.goto_block;
    const v = try l.load(l.ptr, try l.slotRef(l.goto_slot), false);
    // Another number is no label: what happens then is not defined.
    return dispatch(l, v, l.ptrInt(), list, try l.newBlock());
}

/// How many of the cleanups stay when statement `i` jumps to label `d`. An error when it would pass
/// by something that has to be made.
fn depthAt(l: *Lower, i: u32, d: u32) Error!u32 {
    const u = l.u;
    var w: Path = .{};
    // What was made in blocks around both, before the label, lives on; so does what is around `({ })`.
    var depth: u32 = 0;
    var n = l.ninside;
    while (n > 0) {
        n -= 1;
        depth = l.inside[n].depth;
        if (try w.find(u, l.inside[n].tree, d)) break;
    } else {
        depth = 0;
        if (!try w.find(u, l.body, d)) return l.no(i, "a jump into a statement expression");
    }
    const list = l.m.cleanups.slice();
    while (depth < list.len) : (depth += 1) {
        const c = list[depth];
        // Parts of the object of this constructor or destructor.
        if (c.kind.isExceptional() or c.scope == gen_coroutine.everywhere) continue;
        const stays = for (w.items[0..w.len]) |p| {
            if (p.tree == c.scope and c.child < p.child) break true;
        } else false;
        if (!stays) break;
    }
    for (w.items[0..w.len]) |p| {
        const x = u.tree(p.tree).*;
        switch (x.op) {
            .compound, .statement_expr => for (u.list(x.b)[0..p.child]) |s| try passes(l, i, s, depth),
            .@"if", .@"while" => try passes(l, i, x.a, depth),
            .@"for" => for (u.list(x.b)[0..2]) |s| try passes(l, i, s, depth),
            .range_for => {
                const xs = u.list(x.b);
                try passes(l, i, xs[0], depth);
                for ([_]u32{ xs[1], xs[2], xs[3], xs[6] }) |v| try alive(l, i, v, depth);
            },
            .@"switch" => for ([_]u32{ x.a, x.c }) |s| try passes(l, i, s, depth),
            .try_block => if (p.child == 1 and !isInside(l, p.tree, .try_, depth)) return l.no(i, "a jump into a 'try'"),
            .handler => if (!isInside(l, p.tree, .end_catch, depth)) return l.no(i, "a jump into a handler"),
            else => {},
        }
    }
    return depth;
}
/// Whether the jump comes from the same `try` or handler.
fn isInside(l: *Lower, tree: u32, kind: lower.Cleanup.Kind, depth: u32) bool {
    for (l.m.cleanups.items[0..depth]) |c| if (c.kind == kind and c.scope == tree) return true;
    return false;
}
/// The variables of statement `i` must be there when a jump lands behind it.
fn passes(l: *Lower, jump: u32, i: u32, depth: u32) Error!void {
    if (i == none) return;
    const u = l.u;
    var e = i;
    while (u.tree(e).op == .label) e = u.tree(e).c;
    if (u.tree(e).op == .at_exit) {
        for (l.m.cleanups.items[0..depth]) |c| if (c.kind == .run and c.n == u.tree(e).a) return;
        return l.no(jump, jumps_past);
    }
    if (u.tree(e).op != .decl_stmt) return;
    for (u.list(u.tree(e).b)) |d| try alive(l, jump, d, depth);
}
fn alive(l: *Lower, jump: u32, d: u32, depth: u32) Error!void {
    const u = l.u;
    const x = u.decl(d);
    if (atEndOf(l, d)) |s| {
        for (l.m.cleanups.items[0..depth]) |c| {
            if (c.kind == .run and c.n == s) break;
        } else return l.no(jump, jumps_past);
    }
    if (vla.isLength(u, d) or (x.kind == .variable and u.types.isVariable(x.ty))) {
        for (l.m.cleanups.items[0..depth]) |c| if (c.decl == d) return;
        return l.no(jump, "a jump past the declaration of an array whose length is not constant");
    }
    if (x.kind != .variable or x.flags.static or x.flags.thread_local or u.types.isRef(x.ty) or !lower.needsDestroying(u, x.ty)) return;
    for (l.m.cleanups.items[0..depth]) |c| if (c.decl == d) return;
    return l.no(jump, jumps_past);
}
