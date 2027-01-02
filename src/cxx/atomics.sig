//! @zpm/cxx: atomic operations: the built-in functions of the three families, `__c11_atomic_...`
//! on `_Atomic(T)`, `__atomic_...` and the old `__sync_...` on ordinary objects, and what a
//! program does to an `_Atomic(T)` without them. From the checks to the IR.
//!
//! Objects of 1, 2, 4 and 8 bytes are handled as integers of that size by instructions; larger
//! ones, and those of odd sizes, by `__atomic_load` and its like in compiler-rt. Every operation
//! is sequentially consistent except stores that ask for less.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const features = @import("features.sig");
const parser = @import("parser.sig");
const convert_ = @import("convert.sig");
const checks = @import("check.sig");
const lower = @import("lower.sig");
const gen_expr = @import("gen_expr.sig");

const V = opt.ir.V;
const Ty = opt.ir.Ty;
const none = base.none;
const Type = types.Type;
const Tree = unit.Tree;
const Parser = parser.Parser;
const Lower = lower.Lower;
const Rep = lower.Rep;
const Ref = lower.Ref;
const Value = lower.Value;

// ---- the names ----

const Op = enum { add, sub, @"and", @"or", xor, nand, max, min };
const Form = struct {
    family: enum { c11, gnu, sync },
    what: enum { load, store, exchange, compare, update, test_and_set, clear, release, fence, signal_fence, lock_free, init },
    op: Op = .add,
    /// `add_fetch` gives the new value, `fetch_add` the old one.
    after: bool = false,
    /// `__atomic_load` and its like: values are in memory, whatever they are.
    by_address: bool = false,
    /// `__sync_val_compare_and_swap` gives what was there, the others whether it was as expected.
    gives_value: bool = false,
};

fn formOf(b: features.Builtin) ?Form {
    const name = @tagName(b);
    if (std.mem.cutPrefix(u8, name, "__sync_")) |s| {
        const f: Form = .{ .family = .sync, .what = .update };
        if (std.mem.cutPrefix(u8, s, "fetch_and_")) |o| return with(f, o, false);
        if (std.mem.cutSuffix(u8, s, "_and_fetch")) |o| return with(f, o, true);
        if (std.mem.eql(u8, s, "bool_compare_and_swap")) return .{ .family = .sync, .what = .compare };
        if (std.mem.eql(u8, s, "val_compare_and_swap")) return .{ .family = .sync, .what = .compare, .gives_value = true };
        if (std.mem.eql(u8, s, "lock_release")) return .{ .family = .sync, .what = .release };
        if (std.mem.eql(u8, s, "synchronize")) return .{ .family = .sync, .what = .fence };
        return .{ .family = .sync, .what = .exchange };
    }
    const c11 = std.mem.cutPrefix(u8, name, "__c11_atomic_");
    const s = c11 orelse std.mem.cutPrefix(u8, name, "__atomic_") orelse return null;
    const f: Form = .{ .family = if (c11 != null) .c11 else .gnu, .what = .update };
    if (std.mem.cutPrefix(u8, s, "fetch_")) |o| return with(f, o, false);
    if (std.mem.cutSuffix(u8, s, "_fetch")) |o| return with(f, o, true);
    var r = f;
    const plain = std.mem.cutSuffix(u8, s, "_n") orelse s;
    r.by_address = c11 == null and plain.len == s.len;
    if (std.mem.eql(u8, plain, "load")) {
        r.what = .load;
    } else if (std.mem.eql(u8, plain, "store")) {
        r.what = .store;
    } else if (std.mem.eql(u8, plain, "exchange")) {
        r.what = .exchange;
    } else if (std.mem.startsWith(u8, plain, "compare_exchange")) {
        r.what = .compare;
    } else if (std.mem.eql(u8, s, "init")) {
        r.what = .init;
    } else if (std.mem.eql(u8, s, "test_and_set")) {
        r.what = .test_and_set;
    } else if (std.mem.eql(u8, s, "clear")) {
        r.what = .clear;
    } else if (std.mem.eql(u8, s, "thread_fence")) {
        r.what = .fence;
    } else if (std.mem.eql(u8, s, "signal_fence")) {
        r.what = .signal_fence;
    } else if (std.mem.endsWith(u8, s, "lock_free")) {
        r.what = .lock_free;
    } else return null;
    return r;
}
fn with(f: Form, name: []const u8, after: bool) ?Form {
    var r = f;
    r.op = std.meta.stringToEnum(Op, name) orelse return null;
    r.after = after;
    return r;
}

// ---- checks ----

/// The settled call, or null when it is none of these functions. The code finds the type of the
/// object in that of the first argument.
pub fn check(p: *Parser, x: *const Tree, b: features.Builtin, args: []const u32) base.Error!?Tree {
    const f = formOf(b) orelse return null;
    const u = p.u;
    const t = &u.types;
    const int = Type.basic(.int);
    var out: [6]u32 = undefined;
    // How many there are, without and with the orders.
    const c11 = f.family == .c11;
    const n: usize = switch (f.what) {
        .fence => if (f.family == .sync) 0 else 1,
        .signal_fence, .release => 1,
        .load => if (f.by_address) 3 else 2,
        .store, .update, .exchange => if (f.family == .sync) 2 else if (f.what == .exchange and f.by_address) 4 else 3,
        .compare => if (f.family == .sync) 3 else if (c11) 5 else 6,
        .test_and_set, .clear, .init => 2,
        .lock_free => if (c11) 1 else 2,
    };
    // Old programs name more variables behind those of `__sync_...`.
    if (args.len < n or (args.len > n and f.family != .sync)) return p.failAt(x.loc, "this built-in function has another number of arguments", none);
    var result: Type = .basic(.void);
    switch (f.what) {
        .fence, .signal_fence => if (n == 1) {
            out[0] = try checks.convert(p, args[0], int);
        },
        .lock_free => {
            out[0] = try checks.convert(p, args[0], try checks.sizeType(p));
            if (n == 2) out[1] = try checks.convert(p, args[1], try t.pointer(try t.withCv(.basic(.void), true, true)));
            result = .basic(.bool);
        },
        .test_and_set, .clear => {
            out[0] = try checks.convert(p, args[0], try t.pointer(try t.withCv(.basic(.void), false, true)));
            out[1] = try checks.convert(p, args[1], int);
            if (f.what == .test_and_set) result = .basic(.bool);
        },
        else => {
            const a = try convert_.rvalue(p, args[0]);
            out[0] = a;
            if (t.kind(u.tree(a).ty) != .pointer) return p.failAt(x.loc, "the address of an object is expected here", none);
            const place = t.pointee(u.tree(a).ty);
            if (c11 and t.kind(place) != .atomic) return p.failAt(x.loc, "the address of an _Atomic object is expected here", none);
            if (place.is_const and f.what != .load) return p.failAt(x.loc, "this is const", none);
            const v = t.unatomic(place).bare();
            try suits(p, &f, v, x.loc);
            const second: Type = if (f.what == .update and t.kind(v) == .pointer) checks.differenceType(p) else v;
            // The values, then the orders.
            var k: usize = 1;
            switch (f.what) {
                .load => if (f.by_address) {
                    out[1] = try addressOf(p, args[1], v, true, x.loc);
                    k = 2;
                },
                .compare => {
                    const sync = f.family == .sync;
                    out[1] = if (sync) try checks.convert(p, args[1], v) else try addressOf(p, args[1], v, true, x.loc);
                    out[2] = if (f.by_address) try addressOf(p, args[2], v, false, x.loc) else try checks.convert(p, args[2], v);
                    k = 3;
                    if (!sync and !c11) {
                        // Whether it may fail for no reason.
                        out[3] = try checks.convert(p, args[3], .basic(.bool));
                        k = 4;
                    }
                },
                .release => {},
                else => {
                    out[1] = if (f.by_address) try addressOf(p, args[1], v, false, x.loc) else try checks.convert(p, args[1], second);
                    k = 2;
                    if (f.what == .exchange and f.by_address) {
                        out[2] = try addressOf(p, args[2], v, true, x.loc);
                        k = 3;
                    }
                },
            }
            while (k < n) : (k += 1) out[k] = try checks.convert(p, args[k], int);
            result = switch (f.what) {
                .load, .exchange => if (f.by_address) .basic(.void) else v,
                .update => v,
                .compare => if (f.gives_value) v else .basic(.bool),
                else => .basic(.void),
            };
        },
    }
    return try checks.builtinCall(p, x, b, out[0..n], result);
}

/// A pointer to a value of type `v` in memory. `written`: it is changed.
fn addressOf(p: *Parser, e: u32, v: Type, written: bool, where: u32) base.Error!u32 {
    const t = &p.u.types;
    const a = try convert_.rvalue(p, e);
    const ty = p.u.tree(a).ty;
    if (t.kind(ty) != .pointer or !t.pointee(ty).sameBare(v)) return p.failAt(where, "the address of a value of the object's type is expected here", none);
    if (written and t.pointee(ty).is_const) return p.failAt(where, "this is const", none);
    return a;
}

/// Whether the operation can be done to a value of type `v`.
fn suits(p: *Parser, f: *const Form, v: Type, where: u32) base.Error!void {
    const u = p.u;
    const t = &u.types;
    const k = t.kind(v);
    const size = (try layout.sizeOf(u, v, where)).size;
    if (size == 0) return p.failAt(where, "an atomic operation on this type is not possible", none);
    if (u.classType(v)) |c| {
        if (!u.classOf(c).trivial_copy) return p.failAt(where, "an atomic operation needs a type that can be copied as bytes", none);
    } else if (k == .array or k == .func) return p.failAt(where, "an atomic operation on this type is not possible", none);
    const number = (t.isInteger(v) and k != .bool) or (k == .enum_ and f.family != .c11);
    if (f.what == .update) {
        const right = switch (f.op) {
            .add, .sub => number or k == .pointer or (t.isFloat(v) and f.family != .sync),
            else => number,
        };
        if (!right) return p.failAt(where, "atomic arithmetic on this type is not possible", none);
        if (k == .pointer and f.family == .c11) _ = try layout.sizeOf(u, t.pointee(v), where);
        if (k == .bitint and t.intBits(v) != 8 * size) return p.failAt(where, "atomic arithmetic on a _BitInt of this width is not supported yet", none);
    } else if (f.family != .c11 and !f.by_address and !(number or k == .pointer or k == .bool)) {
        return p.failAt(where, "this atomic operation is for integers and pointers; the one without _n takes others", none);
    }
}

// ---- code ----

/// The integer an object of this size is handled as; null: the library does it.
fn wordOf(size: u64) ?Ty {
    return switch (size) {
        1, 2, 4, 8 => .int(@intCast(size)),
        else => null,
    };
}

pub fn code(l: *Lower, i: u32, x: *const Tree, b: features.Builtin, into: ?Ref) lower.Error!?Value {
    const f = formOf(b) orelse return null;
    const u = l.u;
    const args = u.list(x.b);
    switch (f.what) {
        .fence, .signal_fence => {
            for (args) |a| try l.discard(a);
            _ = try l.add(.{ .op = .fence, .imm = @intFromBool(f.what == .fence) });
            return .none;
        },
        .lock_free => {
            const n = try l.m.tryValue(args[0]) orelse return l.no(i, "this size must be a constant");
            const free = !u.target.locks and n == .int and n.int >= 0 and n.int <= (if (l.hasEights() or l.m.arch == .x86) @as(i128, 8) else 4) and wordOf(@intCast(n.int)) != null;
            return .{ .v = try l.con(.i8, @intFromBool(free)) };
        },
        .test_and_set, .clear => {
            const p = (try l.expr(args[0])).v;
            const strict = try order(l, args[1..]);
            if (f.what == .clear) {
                try storeBits(l, .i8, p, try l.con(.i8, 0), strict);
                return .none;
            }
            return .{ .v = try l.cmpc(.ne, .i8, try exchange(l, .i8, p, try l.con(.i8, 1)), 0) };
        },
        else => {},
    }
    const ty = u.types.pointee(u.tree(args[0]).ty);
    const v = u.types.unatomic(ty).bare();
    const size = try l.sizeOf(ty);
    const p = (try l.expr(args[0])).v;
    const word = wordOf(size) orelse {
        return try byLibrary(l, &f, args, p, ty, into);
    };
    switch (f.what) {
        .load => {
            const to: ?V = if (f.by_address) (try l.expr(args[1])).v else null;
            _ = try order(l, args[@as(usize, if (f.by_address) 2 else 1)..]);
            const r = try loadBits(l, word, p);
            if (to) |q| {
                try put(l, .{ .p = q }, v, word, r);
                return .none;
            }
            return try fromBits(l, v, word, r, into);
        },
        .store, .init => {
            const n = try given(l, &f, args[1], v, word);
            if (f.what == .init) {
                try l.store(word, .{ .p = p }, n, false);
            } else try storeBits(l, word, p, n, try order(l, args[2..]));
            return .none;
        },
        .release => {
            try storeBits(l, word, p, try l.con(word, 0), false);
            return .none;
        },
        .exchange => {
            const n = try given(l, &f, args[1], v, word);
            const to: ?V = if (f.by_address) (try l.expr(args[2])).v else null;
            if (args.len > 2) _ = try order(l, args[@as(usize, if (f.by_address) 3 else 2)..]);
            const r = try exchange(l, word, p, n);
            if (to) |q| {
                try put(l, .{ .p = q }, v, word, r);
                return .none;
            }
            return try fromBits(l, v, word, r, into);
        },
        .compare => {
            if (f.family == .sync) {
                const want = try toBits(l, v, word, try l.expr(args[1]));
                const new = try toBits(l, v, word, try l.expr(args[2]));
                const was = try swapIf(l, word, p, want, new);
                if (f.gives_value) return try fromBits(l, v, word, was, into);
                return .{ .v = try l.cmp(.eq, word, was, want) };
            }
            const expected: Ref = .{ .p = (try l.expr(args[1])).v };
            const new = try given(l, &f, args[2], v, word);
            _ = try order(l, args[3..]);
            const want = try bitsAt(l, expected, try l.sizeOf(v), word);
            const was = try swapIf(l, word, p, want, new);
            const same = try l.cmp(.eq, word, was, want);
            const differs = try l.newBlock();
            const end = try l.newBlock();
            try l.branch(same, end, differs, 0);
            l.cur = differs;
            // The program learns what was there.
            try put(l, expected, v, word, was);
            try l.enter(end);
            return .{ .v = same };
        },
        .update => {
            var n = try l.expr(args[1]);
            if (u.types.kind(v) == .pointer) {
                // C11 counts objects, GCC bytes.
                if (f.family == .c11) n = .{ .v = try gen_expr.times(l, n.v, try l.sizeOf(u.types.pointee(v))) };
            }
            const y = try toBits(l, v, word, n);
            if (args.len > 2) _ = try order(l, args[2..]);
            const old = try update(l, f.op, v, word, p, y);
            return try fromBits(l, v, word, if (f.after) try combine(l, f.op, v, word, old, y) else old, null);
        },
        else => unreachable,
    }
}

/// Whether the first of these orders asks for a store that everybody sees before what follows.
/// They are computed even though most are constants.
fn order(l: *Lower, orders: []const u32) lower.Error!bool {
    var strict = true;
    for (orders, 0..) |e, k| {
        const v = try l.m.tryValue(e) orelse {
            try l.discard(e);
            continue;
        };
        // Relaxed and release.
        if (k == 0 and v == .int) strict = v.int != 0 and v.int != 3;
    }
    return strict;
}

/// The value of an argument, or what is at the address it gives.
fn given(l: *Lower, f: *const Form, e: u32, v: Type, word: Ty) lower.Error!V {
    if (f.by_address) return bitsAt(l, .{ .p = (try l.expr(e)).v }, try l.sizeOf(v), word);
    return toBits(l, v, word, try l.expr(e));
}

// Values as integers.

fn toBits(l: *Lower, v: Type, word: Ty, x: Value) lower.Error!V {
    switch (x) {
        .v => |n| {
            const ty = l.f.typeOf(n);
            return if (ty.isInt()) n else l.conv(.bitcast, word, ty, n);
        },
        .at => |r| return bitsAt(l, r, try l.sizeOf(v), word),
        else => return error.Unsupported,
    }
}
/// `size` bytes at `r`, and zeros where the object is larger.
fn bitsAt(l: *Lower, r: Ref, size: u64, word: Ty) lower.Error!V {
    if (size == word.size()) return l.load(word, r, false);
    const t = try l.temp(8, 8);
    try l.store(.i64, t, try l.con(.i64, 0), false);
    try l.copy(l.placed(t, 1), l.placed(r, 1), size);
    return l.load(word, t, false);
}
fn put(l: *Lower, to: Ref, v: Type, word: Ty, bits: V) lower.Error!void {
    const size = try l.sizeOf(v);
    if (size == word.size()) return l.store(word, to, bits, false);
    const t = try l.temp(8, 8);
    try l.store(word, t, bits, false);
    return l.copy(l.placed(to, 1), l.placed(t, 1), size);
}
fn fromBits(l: *Lower, v: Type, word: Ty, bits: V, into: ?Ref) lower.Error!Value {
    switch (l.repOf(v)) {
        .int, .half => return .{ .v = bits },
        .flt => |t| return .{ .v = try l.conv(.bitcast, t, word, bits) },
        .mem => {
            const to = into orelse try l.temp(8, 8);
            try put(l, to, v, word, bits);
            return .{ .at = to };
        },
        else => return error.Unsupported,
    }
}

// The operations.

pub fn loadBits(l: *Lower, word: Ty, p: V) lower.Error!V {
    const v = try l.add(.{ .op = .load, .ty = word, .a = p, .flags = .{ .@"volatile" = true, .ordered = true } });
    // The compiler moves nothing across it.
    _ = try l.add(.{ .op = .fence });
    return v;
}
pub fn storeBits(l: *Lower, word: Ty, p: V, v: V, strict: bool) lower.Error!void {
    if (strict and (l.m.arch == .x86_64 or l.m.arch == .x86)) {
        _ = try exchange(l, word, p, v);
        return;
    }
    _ = try l.add(.{ .op = .fence });
    _ = try l.add(.{ .op = .store, .ty = word, .a = p, .c = v, .flags = .{ .@"volatile" = true, .ordered = true } });
}
pub fn exchange(l: *Lower, word: Ty, p: V, v: V) lower.Error!V {
    return l.add(.{ .op = .swap, .ty = word, .a = p, .c = v, .flags = .{ .ordered = true } });
}
/// Gives what was there.
pub fn swapIf(l: *Lower, word: Ty, p: V, want: V, new: V) lower.Error!V {
    return l.add(.{ .op = .cas, .ty = word, .a = p, .b = new, .c = want, .flags = .{ .ordered = true } });
}

fn combine(l: *Lower, op: Op, v: Type, word: Ty, a: V, b: V) lower.Error!V {
    const rep = l.repOf(v);
    if (rep == .flt) {
        const x = try l.arith(if (op == .add) .plus else .minus, rep, try fromBits(l, v, word, a, null), try fromBits(l, v, word, b, null));
        return toBits(l, v, word, x);
    }
    if (rep != .int) return error.Unsupported;
    return switch (op) {
        .add => l.bin(.add, word, a, b),
        .sub => l.bin(.sub, word, a, b),
        .@"and" => l.bin(.@"and", word, a, b),
        .@"or" => l.bin(.@"or", word, a, b),
        .xor => l.bin(.xor, word, a, b),
        .nand => l.un(.not, word, try l.bin(.@"and", word, a, b)),
        .max => l.sel(word, try l.cmp(if (rep.int.signed) .sgt else .ugt, word, a, b), a, b),
        .min => l.sel(word, try l.cmp(if (rep.int.signed) .slt else .ult, word, a, b), a, b),
    };
}
/// Gives the old value.
fn update(l: *Lower, op: Op, v: Type, word: Ty, p: V, y: V) lower.Error!V {
    if (l.repOf(v) == .int and (op == .add or op == .sub)) {
        const n = if (op == .add) y else try l.un(.neg, word, y);
        return l.add(.{ .op = .fetchadd, .ty = word, .a = p, .c = n, .flags = .{ .ordered = true } });
    }
    // Again until nobody was in between.
    const slot = try l.newSlot(8, 8);
    try l.store(word, try l.slotRef(slot), try loadBits(l, word, p), false);
    const head = try l.newBlock();
    const end = try l.newBlock();
    try l.enter(head);
    const old = try l.load(word, try l.slotRef(slot), false);
    const was = try swapIf(l, word, p, old, try combine(l, op, v, word, old, y));
    try l.store(word, try l.slotRef(slot), was, false);
    try l.branch(try l.cmp(.eq, word, was, old), end, head, 2);
    l.cur = end;
    return l.load(word, try l.slotRef(slot), false);
}

// ---- large objects ----

/// `ty`: the type of the object, perhaps `_Atomic(T)` with more bytes than T.
fn byLibrary(l: *Lower, f: *const Form, args: []const u32, p: V, ty: Type, into: ?Ref) lower.Error!Value {
    const v = l.u.types.unatomic(ty).bare();
    switch (f.what) {
        .load => {
            const to: ?V = if (f.by_address) (try l.expr(args[1])).v else null;
            _ = try order(l, args[@as(usize, if (f.by_address) 2 else 1)..]);
            const r = try loadLarge(l, p, ty);
            if (to == null) return handOver(l, v, r, into);
            try l.copy(.{ .p = to.? }, r, try l.sizeOf(v));
            return .none;
        },
        .store, .init => {
            const r = try inMemory(l, f, args[1], ty);
            if (f.what == .init) {
                try l.copy(.{ .p = p }, r, try l.sizeOf(ty));
            } else {
                _ = try order(l, args[2..]);
                try storeLarge(l, p, r, ty);
            }
            return .none;
        },
        .exchange => {
            const r = try inMemory(l, f, args[1], ty);
            const to: ?V = if (f.by_address) (try l.expr(args[2])).v else null;
            if (args.len > 2) _ = try order(l, args[@as(usize, if (f.by_address) 3 else 2)..]);
            const old = try room(l, ty);
            _ = try l.callNamed("__atomic_exchange", .none, &.{ try bytes(l, ty), .{ .v = p }, .{ .v = try l.addr(r) }, .{ .v = try l.addr(old) }, try strictest(l) }, &.{ l.ptrRep(), l.ptrRep(), l.ptrRep(), l.ptrRep(), l.intRep() });
            if (to == null) return handOver(l, v, old, into);
            try l.copy(.{ .p = to.? }, old, try l.sizeOf(v));
            return .none;
        },
        .compare => {
            const sync = f.family == .sync;
            const expected: Ref = if (sync) undefined else .{ .p = (try l.expr(args[1])).v };
            const want = try room(l, ty);
            if (sync) {
                try l.write(v, want, try l.expr(args[1]));
            } else try l.copy(want, expected, try l.sizeOf(v));
            const new = try inMemory(l, f, args[2], ty);
            if (!sync) _ = try order(l, args[3..]);
            const all = [_]Value{ try bytes(l, ty), .{ .v = p }, .{ .v = try l.addr(want) }, .{ .v = try l.addr(new) }, try strictest(l), try strictest(l) };
            const r = (try l.callNamed("__atomic_compare_exchange", l.intRep(), &all, &.{ l.ptrRep(), l.ptrRep(), l.ptrRep(), l.ptrRep(), l.intRep(), l.intRep() })).v;
            // Without success `want` is what was there; with it, nothing has changed.
            if (f.gives_value) return handOver(l, v, want, into);
            const same = try l.cmpc(.ne, l.intRep().int.ty, r, 0);
            if (sync) return .{ .v = same };
            const differs = try l.newBlock();
            const end = try l.newBlock();
            try l.branch(same, end, differs, 0);
            l.cur = differs;
            try l.copy(expected, want, try l.sizeOf(v));
            try l.enter(end);
            return .{ .v = same };
        },
        .update => {
            const c: Operation = .{ .op = f.op, .right = try l.expr(args[1]) };
            if (args.len > 2) _ = try order(l, args[2..]);
            const r = try changeLarge(l, p, ty, &c, operated);
            return r[@intFromBool(f.after)];
        },
        .release => {
            const r = try room(l, ty);
            try storeLarge(l, p, r, ty);
            return .none;
        },
        else => return error.Unsupported,
    }
}
fn bytes(l: *Lower, ty: Type) lower.Error!Value {
    return .{ .v = try l.con(l.ptr, @intCast(try l.sizeOf(ty))) };
}
fn strictest(l: *Lower) lower.Error!Value {
    return .{ .v = try l.con(l.intRep().int.ty, 5) };
}
/// Zeros of the object's size: the bytes that belong to no value have to be the same everywhere.
fn room(l: *Lower, ty: Type) lower.Error!Ref {
    const t = try l.tempFor(ty);
    try l.clear(t, try l.sizeOf(ty));
    return t;
}
fn inMemory(l: *Lower, f: *const Form, e: u32, ty: Type) lower.Error!Ref {
    const v = l.u.types.unatomic(ty).bare();
    const t = try room(l, ty);
    if (f.by_address) {
        try l.copy(t, .{ .p = (try l.expr(e)).v }, try l.sizeOf(v));
    } else try l.write(v, t, try l.expr(e));
    return t;
}
fn handOver(l: *Lower, v: Type, r: Ref, into: ?Ref) lower.Error!Value {
    const to = into orelse return l.read(v, r);
    try l.copy(to, r, try l.sizeOf(v));
    return .{ .at = to };
}
fn loadLarge(l: *Lower, p: V, ty: Type) lower.Error!Ref {
    const t = try room(l, ty);
    _ = try l.callNamed("__atomic_load", .none, &.{ try bytes(l, ty), .{ .v = p }, .{ .v = try l.addr(t) }, try strictest(l) }, &.{ l.ptrRep(), l.ptrRep(), l.ptrRep(), l.intRep() });
    return t;
}
fn storeLarge(l: *Lower, p: V, from: Ref, ty: Type) lower.Error!void {
    _ = try l.callNamed("__atomic_store", .none, &.{ try bytes(l, ty), .{ .v = p }, .{ .v = try l.addr(from) }, try strictest(l) }, &.{ l.ptrRep(), l.ptrRep(), l.ptrRep(), l.intRep() });
}

// ---- _Atomic(T) without a function ----

/// What `++` and `op=` do: `old op right`, in the type of `rep`; of a pointer `delta` bytes more.
pub const Change = struct { op: lex.Kind, rep: Rep, right: Value = .none, delta: ?V = null };

/// Changes the object at `r`, of type `ty`: `_Atomic(T)`. Gives the old value and the new one.
pub fn change(l: *Lower, r: Ref, ty: Type, c: Change) lower.Error![2]Value {
    const v = l.u.types.unatomic(ty).bare();
    const p = try l.addr(r);
    const own = l.repOf(v);
    const word = wordOf(try l.sizeOf(ty)) orelse {
        return changeLarge(l, p, ty, &c, changed);
    };
    // Whole integers wrap around as the instruction does.
    const add: ?V = c.delta orelse blk: {
        if (own != .int or c.rep != .int or (c.op != .plus and c.op != .minus)) break :blk null;
        if (l.u.types.kind(v) == .bool or own.int.bits != own.int.ty.bits()) break :blk null;
        const y = try l.resize(c.right.v, c.rep.int, word);
        break :blk if (c.op == .plus) y else try l.un(.neg, word, y);
    };
    if (add) |y| {
        const old = try l.add(.{ .op = .fetchadd, .ty = word, .a = p, .c = y, .flags = .{ .ordered = true } });
        return .{ .{ .v = old }, .{ .v = try l.bin(.add, word, old, y) } };
    }
    const slot = try l.newSlot(8, 8);
    try l.store(word, try l.slotRef(slot), try loadBits(l, word, p), false);
    const head = try l.newBlock();
    const end = try l.newBlock();
    try l.enter(head);
    const bits = try l.load(word, try l.slotRef(slot), false);
    const old = try fromBits(l, v, word, bits, null);
    const new = try changed(l, v, &c, old);
    const was = try swapIf(l, word, p, bits, try toBits(l, v, word, new));
    try l.store(word, try l.slotRef(slot), was, false);
    try l.branch(try l.cmp(.eq, word, was, bits), end, head, 1);
    l.cur = end;
    return .{ old, new };
}
/// The same for an object that only the library changes: `f` makes the new value from the old one.
fn changeLarge(l: *Lower, p: V, ty: Type, c: anytype, comptime f: fn (*Lower, Type, @TypeOf(c), Value) lower.Error!Value) lower.Error![2]Value {
    const v = l.u.types.unatomic(ty).bare();
    // The library gives what was there when somebody was faster.
    const want = try loadLarge(l, p, ty);
    const new = try room(l, ty);
    const head = try l.newBlock();
    const end = try l.newBlock();
    try l.enter(head);
    const y = try f(l, v, c, try l.read(v, want));
    try l.write(v, new, y);
    const all = [_]Value{ try bytes(l, ty), .{ .v = p }, .{ .v = try l.addr(want) }, .{ .v = try l.addr(new) }, try strictest(l), try strictest(l) };
    const done = (try l.callNamed("__atomic_compare_exchange", l.intRep(), &all, &.{ l.ptrRep(), l.ptrRep(), l.ptrRep(), l.ptrRep(), l.intRep(), l.intRep() })).v;
    try l.branch(try l.cmpc(.ne, l.intRep().int.ty, done, 0), end, head, 1);
    l.cur = end;
    return .{ try l.read(v, want), try l.read(v, new) };
}

/// `old op right` for the functions that are named after it.
const Operation = struct { op: Op, right: Value };
fn operated(l: *Lower, v: Type, c: *const Operation, old: Value) lower.Error!Value {
    const rep = l.repOf(v);
    switch (c.op) {
        .add => return l.arith(.plus, rep, old, c.right),
        .sub => return l.arith(.minus, rep, old, c.right),
        .@"and" => return l.arith(.amp, rep, old, c.right),
        .@"or" => return l.arith(.pipe, rep, old, c.right),
        .xor => return l.arith(.caret, rep, old, c.right),
        .nand, .max, .min => {},
    }
    if (rep != .wide) return error.Unsupported;
    if (c.op == .nand) {
        const ones = try l.con(.i64, -1);
        return l.arith(.caret, rep, try l.arith(.amp, rep, old, c.right), .{ .pair = .{ ones, ones } });
    }
    const keeps = try l.compare(if (c.op == .max) .greater else .less, rep, old, c.right);
    var r: [2]V = undefined;
    for (&r, old.pair, c.right.pair) |*o, a, b| o.* = try l.sel(.i64, keeps, a, b);
    return .{ .pair = r };
}

fn changed(l: *Lower, v: Type, c: *const Change, old: Value) lower.Error!Value {
    const own = l.repOf(v);
    const y = try l.arith(c.op, c.rep, try l.convert(old, own, c.rep), c.right);
    return if (l.u.types.kind(v) == .bool) .{ .v = try l.truth(y, c.rep) } else l.convert(y, c.rep, own);
}

/// The value of the object at `r`, of type `ty`: `_Atomic(T)`.
pub fn read(l: *Lower, r: Ref, ty: Type, into: ?Ref) lower.Error!Value {
    const v = l.u.types.unatomic(ty).bare();
    const p = try l.addr(r);
    const word = wordOf(try l.sizeOf(ty)) orelse return handOver(l, v, try loadLarge(l, p, ty), into);
    return fromBits(l, v, word, try loadBits(l, word, p), into);
}
pub fn write(l: *Lower, r: Ref, ty: Type, x: Value) lower.Error!void {
    const v = l.u.types.unatomic(ty).bare();
    const p = try l.addr(r);
    if (wordOf(try l.sizeOf(ty))) |word| return storeBits(l, word, p, try toBits(l, v, word, x), true);
    const t = try room(l, ty);
    try l.write(v, t, x);
    return storeLarge(l, p, t, ty);
}
