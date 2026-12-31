//! @zpm/cxx: `return v;` where `v` is a variable of the function: it is made where the caller wants the
//! result, and `return` leaves it there, [class.copy.elision]. And what happens to a result when the
//! destructor of a variable throws after it was made, [except.ctor].
//!
//! Which variables: those of a class that is returned in memory, when every `return` in the rest
//! of their block names them. This is what Clang and GCC do, whether they optimize or not. Constants
//! are computed without it, as the standard asks.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const classes = @import("class.sig");
const traits = @import("traits.sig");
const lower = @import("lower.sig");
const gen_unwind = @import("gen_unwind.sig");

const none = base.none;
const Unit = unit.Unit;
const Lower = lower.Lower;
const Error = lower.Error;
const Ref = lower.Ref;
const Cleanup = lower.Cleanup;

/// The variable that the operand of a `return` copies or moves; none if it is something else.
fn returned(u: *const Unit, e: u32) u32 {
    if (e == none) return none;
    const x = u.tree(e).*;
    if (x.op == .paren) return returned(u, x.a);
    if (x.op != .construct or x.a == none or !classes.isCopyLike(u, x.a) or u.funcOf(x.a).role != .constructor) return none;
    const l = u.list(x.b);
    if (l.len == 0) return none;
    var i = l[0];
    while (u.tree(i).op == .cast) i = u.tree(i).a;
    const y = u.tree(i).*;
    // As a member of `v` or a base of it: that is a copy.
    if (y.op != .name or !y.ty.sameBare(x.ty)) return none;
    return y.a;
}

/// Calls `f` for the statements inside of `i`.
fn inside(u: *const Unit, i: u32, ctx: anytype) bool {
    const x = u.tree(i).*;
    var one: [2]u32 = .{ none, none };
    var list: []const u32 = &.{};
    switch (x.op) {
        .compound => list = u.list(x.b),
        .@"if" => one = .{ x.b, x.c },
        .@"while", .do, .handler => one[0] = x.b,
        .@"switch" => one = .{ x.c, x.b },
        .@"for" => one = .{ u.list(x.b)[0], u.list(x.b)[3] },
        .range_for => one = .{ u.list(x.b)[0], u.list(x.b)[7] },
        .case, .default, .label => one[0] = x.c,
        .try_block => {
            one[0] = x.a;
            list = u.list(x.b);
        },
        else => return false,
    }
    for (one) |s| if (s != none and ctx.at(s)) return true;
    for (list) |s| if (s != none and ctx.at(s)) return true;
    return false;
}

/// Looks for a `return` of anything but `d`.
const Others = struct {
    u: *const Unit,
    d: u32,
    n: *u32,

    fn at(o: Others, i: u32) bool {
        const x = o.u.tree(i);
        if (x.op == .@"return") {
            if (returned(o.u, x.a) != o.d) return true;
            o.n.* += 1;
            return false;
        }
        return inside(o.u, i, o);
    }
};

/// Looks for the block that declares `d`, and at what follows there.
const Block = struct {
    u: *const Unit,
    d: u32,
    good: *bool,

    fn at(b: Block, i: u32) bool {
        const u = b.u;
        const x = u.tree(i).*;
        if (x.op == .compound) {
            const l = u.list(x.b);
            for (l, 0..) |s, k| if (u.tree(s).op == .decl_stmt and std.mem.indexOfScalar(u32, u.list(u.tree(s).b), b.d) != null) {
                var n: u32 = 0;
                const others: Others = .{ .u = u, .d = b.d, .n = &n };
                for (l[k + 1 ..]) |y| if (others.at(y)) return true;
                b.good.* = n != 0;
                return true;
            };
        }
        return inside(u, i, b);
    }
};

/// Whether variable `d` is made in the place of the result.
pub fn isResult(l: *Lower, d: u32) Error!bool {
    const u = l.u;
    const x = u.decl(d).*;
    if (l.g.what != .function or l.ret.kind != .pointer or l.ret_slot == none or l.epilogue != none) return false;
    if (u.types.kind(x.ty) != .record or x.ty.is_volatile or !x.ty.sameBare(l.ret_ty)) return false;
    if (x.alignment > (try l.measure(x.ty)).alignment) return false;
    // It is copied before `cleanup` gets it.
    if (u.linkageOf(d)) |k| if (k.at_end != none) return false;
    const f = u.funcOf(l.g.decl);
    if (f.body == none or f.returns_inside) return false;
    var good = false;
    const b: Block = .{ .u = u, .d = d, .good = &good };
    _ = b.at(f.body);
    return good;
}

/// Where the caller wants the result.
pub fn place(l: *Lower) Error!Ref {
    return .{ .p = try l.load(l.ptr, try l.slotRef(l.ret_slot), false) };
}

/// The variable in the place of the result that `return e` gives back; none: the result is to be made.
pub fn standing(l: *Lower, e: u32) u32 {
    if (l.ret_slot == none) return none;
    const d = returned(l.u, e);
    if (d == none) return none;
    const i = l.m.locals.get(d) orelse return none;
    return switch (l.m.local_list.at(i).where) {
        .pointer => |s| if (s == l.ret_slot) d else none,
        else => none,
    };
}

/// Destroys the variables of the function; the result is there. `d`: the variable it is, or none.
pub fn leave(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const list = &l.m.cleanups;
    const has_end = l.ret.kind == .pointer and l.ret_slot != none and u.types.kind(l.ret_ty) == .record and lower.needsDestroying(u, l.ret_ty);
    var own: u32 = none;
    if (d != none) for (list.slice(), 0..) |c, k| if (c.decl == d and c.kind == .object) {
        own = @intCast(k);
    };
    const throws = has_end and gen_unwind.on(l) and !l.unwinding and try mayThrow(l);
    if (own == none and !throws) return l.unwind(0);
    const end = list.len;
    if (own != none) {
        list.at(own).kind = .dead;
        if (throws) forget(l, own);
    }
    if (throws) try gen_unwind.keepPlace(l, try place(l), l.ret_ty, .complete, 0);
    const hole = l.hole;
    var i = end;
    while (i > 0) {
        i -= 1;
        l.hole = .{ i, end };
        try l.clean(list.at(i));
    }
    l.hole = hole;
    list.len = end;
    if (own != none) {
        list.at(own).kind = .object;
        if (throws) forget(l, own);
    }
}

/// The code made for these entries undoes another set of them.
fn forget(l: *Lower, from: u32) void {
    for (l.m.cleanups.from(from)) |*c| c.way = none;
}

/// Whether something that ends with the function can throw.
fn mayThrow(l: *Lower) Error!bool {
    const u = l.u;
    for (0..l.m.cleanups.len) |k| {
        const c = l.m.cleanups.items[k];
        switch (c.kind) {
            .end_catch => if (c.noisy) return true,
            .object => {
                const class = u.classType(u.types.cvOf(c.ty)) orelse continue;
                if (!try traits.noThrow(l.p, try l.m.special(class, .destructor, l.loc))) return true;
            },
            else => {},
        }
    }
    return false;
}
