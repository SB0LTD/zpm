//! @zpm/cxx: where C differs from C++ in what an expression means: conversions that C++ does not
//! have, initializers with designators in any order, compound literals, and _Generic.
//!
//! Everything here ends in the trees that C++ has already, so that constants and code need nothing
//! more. The one new tree is `compound_literal`: `(T){...}` is an object of the block around it.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const check = @import("check.sig");
const convert = @import("convert.sig");
const constant = @import("constant.sig");
const objc = @import("objc.sig");
const old_c = @import("old_c.sig");

const none = base.none;
const Error = base.Error;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Type = types.Type;

// ---- conversions ----

pub const Loose = struct {
    /// Only the type changes, not the value.
    same_value: bool = true,
    /// What to say about it.
    warning: []const u8 = "",
};

/// A conversion of C between types that are no classes, which C++ refuses. `from` has decayed.
pub fn loosely(p: *const Parser, from: Type, to: Type) ?Loose {
    const t = &p.u.types;
    const f = t.kind(from);
    const k = t.kind(to);
    if (k == .enum_) return if (t.isArithmetic(from) or f == .enum_) .{ .same_value = false } else null;
    if (f == .pointer and t.isInteger(to) and k != .bool and !isKept(p, from)) return .{ .same_value = false, .warning = "this pointer becomes a number" };
    if (k == .pointer and (t.isInteger(from) or f == .enum_) and !isKept(p, to)) return .{ .same_value = false, .warning = "this number becomes a pointer" };
    if (f != .pointer or k != .pointer) return null;
    const a = t.pointee(from);
    const b = t.pointee(to);
    if (objc.ownersDiffer(p.u, a, b)) return null;
    const drops = !t.cvOf(b).covers(t.cvOf(a));
    if (t.kind(a) == .void or t.kind(b) == .void) return .{ .warning = if (drops) "this conversion forgets 'const'" else "" };
    if (!drops and t.kind(a) == .array and old_c.compatible(p, a, b)) return .{};
    if (t.cvOf(a).sameBare(t.cvOf(b))) return .{ .warning = "this conversion forgets 'const'" };
    // `int (*)()` and `int (*)(int)`.
    if (!drops and old_c.compatible(p, a.bare(), b.bare())) return .{};
    return .{ .warning = "this pointer becomes one to another type" };
}

/// A pointer to a block or an object of Objective-C, which no number becomes.
fn isKept(p: *const Parser, ty: Type) bool {
    const u = p.u;
    const c = u.classType(u.types.cvOf(u.types.pointee(ty))) orelse return false;
    return u.classOf(c).block or u.classOf(c).objc != none;
}

/// The type of `a ? b : c` and of a comparison when one side is a `void *`; null when none is.
pub fn withVoid(p: *Parser, a: Type, b: Type) Error!?Type {
    const t = &p.u.types;
    if (t.kind(a) != .pointer or t.kind(b) != .pointer) return null;
    const x = t.pointee(a);
    const y = t.pointee(b);
    if (t.kind(x) != .void and t.kind(y) != .void) return null;
    const cx = t.cvOf(x);
    const cy = t.cvOf(y);
    return try t.pointer(try t.withCv(.basic(.void), cx.is_const or cy.is_const, cx.is_volatile or cy.is_volatile));
}

/// A truth value has the type int in C.
pub fn truthAsInt(p: *Parser, y: unit.Tree) Error!unit.Tree {
    const inner = try p.make(y);
    p.u.tree(inner).flags.checked = true;
    return .{ .op = .cast, .sub = @backingInt(unit.CastKind.implicit), .a = inner, .ty = .basic(.int), .loc = y.loc };
}
/// What `truthAsInt` was made from, or `e`.
pub fn truthOf(p: *const Parser, e: u32) u32 {
    const x = p.u.tree(e);
    if (x.op != .cast or x.sub != @backingInt(unit.CastKind.implicit) or p.u.types.kind(x.ty) != .int) return e;
    const y = p.u.tree(x.a);
    return if (p.u.types.kind(y.ty) == .bool and (y.op == .binary or y.op == .unary)) x.a else e;
}

// ---- designators ----

/// `sub` of a tree `designated`: `a` is a name, an index, or the first of the indices up to `c`.
pub const by_name: u8 = 0;
pub const by_index: u8 = 1;

/// At `[` in a list: whether this is a designator, `[0].a[1] = x`, and not an expression.
pub fn atDesignator(p: *Parser) Error!bool {
    const m = p.mark();
    defer p.back(m);
    while (true) switch (p.kind()) {
        .l_square => p.skipBalanced() catch |e| return if (e == error.NoSpace) e else false,
        .dot => {
            p.next();
            if (p.token().sym == none) return false;
            p.next();
        },
        .equal => return true,
        else => return false,
    };
}

/// `.a.b[1] = x`: a tree `designated` whose value is again one.
pub fn designator(p: *Parser) Error!u32 {
    const u = p.u;
    const at = p.loc();
    var x: unit.Tree = .{ .op = .designated };
    if (p.eat(.dot)) {
        if (!p.at(.ident)) return p.fail("the name of a member is expected here");
        x.a = p.token().sym;
        p.next();
    } else {
        try p.expect(.l_square);
        x.sub = by_index;
        x.a = try indexOf(p);
        x.c = if (p.eat(.ellipsis)) try indexOf(p) else x.a;
        if (x.c < x.a) return p.failAt(at, "the last index is before the first", none);
        try p.expect(.r_square);
    }
    if (p.at(.dot) or p.at(.l_square)) {
        x.b = try designator(p);
    } else {
        // Old programs of GNU C leave the `=` out.
        _ = p.eat(.equal);
        x.b = if (p.at(.l_brace)) try exprs.bracedList(p) else try exprs.readAssignment(p);
    }
    if (x.sub == by_index and x.a != x.c) {
        // The value stands in several elements. `aggregate` sees to it that it is computed once, but not for
        // a part of each.
        var v = x.b;
        while (u.tree(v).op == .designated) v = u.tree(v).b;
        if (v != x.b and isComputed(p, v)) return p.failAt(at, "a range of elements with a value for a part of each that is computed is not supported", none);
    }
    return p.over(.designated, at, &.{x.b}, x);
}

/// Whether a value may do something, or cost something.
fn isComputed(p: *const Parser, e: u32) bool {
    return switch (p.u.tree(e).op) {
        .int, .real, .string => false,
        else => true,
    };
}

fn indexOf(p: *Parser) Error!u32 {
    const where = p.loc();
    const n = try constant.unsigned(p, try exprs.constantExpression(p));
    if (n >= 1 << 24) return p.failAt(where, "this index is too large", none);
    return @intCast(n);
}

/// Whether the list has a designator that C++ has no rule for.
pub fn needsRules(p: *const Parser, items: []const u32) bool {
    for (items) |e| {
        const x = p.u.tree(e);
        if (x.op == .designated and (x.sub == by_index or p.u.tree(x.b).op == .designated)) return true;
    }
    return false;
}

// ---- initializers ----

const Cursor = struct { items: []const u32, i: usize = 0 };

/// Room for the ways into anonymous members.
const max_path = 16;
const Path = struct { items: [max_path]u32 = undefined, len: u32 = 0 };

/// The numbers of the fields that lead to member `name` of `class`, through anonymous ones.
fn wayTo(p: *const Parser, class: u32, name: u32, w: *Path) bool {
    const u = p.u;
    if (w.len == max_path) return false;
    for (u.fieldsOf(class), 0..) |f, i| {
        const x = u.decl(f);
        w.items[w.len] = @intCast(i);
        w.len += 1;
        if (x.name == name) return true;
        if (x.flags.anonymous) if (u.classType(x.ty)) |c| if (wayTo(p, c, name, w)) return true;
        w.len -= 1;
    }
    return false;
}

/// The same to the unnamed one whose class is `own`.
fn wayToClass(p: *const Parser, class: u32, own: u32, w: *Path) bool {
    const u = p.u;
    if (w.len == max_path) return false;
    for (u.fieldsOf(class), 0..) |f, i| {
        if (!u.decl(f).flags.anonymous) continue;
        const c = u.classType(u.decl(f).ty) orelse continue;
        w.items[w.len] = @intCast(i);
        w.len += 1;
        if (c == own or wayToClass(p, c, own, w)) return true;
        w.len -= 1;
    }
    return false;
}

/// The object `e` of `y`, or the unnamed one in it that has the class `own`: a class with a name can be
/// a member without one in several others. Null when there is none.
pub fn throughUnnamed(p: *Parser, e: u32, y: *unit.Tree, own: u32) Error!?u32 {
    const u = p.u;
    const t = &u.types;
    const from = if (y.flags.arrow) t.pointee(u.tree(e).ty) else u.tree(e).ty;
    var class = u.classType(from) orelse return null;
    if (class == own) return e;
    var w: Path = .{};
    if (!wayToClass(p, class, own, &w)) return null;
    var r = e;
    for (w.items[0..w.len]) |i| {
        const f = u.fieldsOf(class)[i];
        const x = u.tree(r).*;
        const c = if (y.flags.arrow) t.pointee(x.ty) else x.ty;
        r = try p.make(.{ .op = .member, .a = r, .b = f, .ty = try t.withCv(u.decl(f).ty, c.is_const, c.is_volatile), .category = if (y.flags.arrow or x.category == .lvalue) .lvalue else .xvalue, .loc = y.loc, .flags = .{ .arrow = y.flags.arrow, .checked = true } });
        y.flags.arrow = false;
        class = u.classType(u.decl(f).ty).?;
    }
    return r;
}
/// How many bytes `throughUnnamed` goes.
pub fn offsetUnnamed(p: *const Parser, class: u32, own: u32) ?u64 {
    const u = p.u;
    var w: Path = .{};
    if (!wayToClass(p, class, own, &w)) return null;
    var c = class;
    var at: u64 = 0;
    for (w.items[0..w.len]) |i| {
        const f = u.fieldsOf(c)[i];
        at += u.fieldOf(f).offset;
        c = u.classType(u.decl(f).ty).?;
    }
    return at;
}

fn isMember(p: *const Parser, f: u32) bool {
    const x = p.u.decl(f);
    return x.name != none or x.flags.anonymous;
}

/// The object of type `ty`, an array or a struct without bases, from the values in its braces.
pub fn aggregate(p: *Parser, ty: Type, args: []const u32, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    const is_array = t.kind(ty) == .array;
    const class = if (is_array) none else (try convert.needClass(p, ty, where)).?;
    const open = is_array and t.node(ty).flags.unknown;
    const len: u64 = if (open) 1 << 24 else if (is_array) t.arrayLen(ty) else u.classOf(class).nfields;
    // One tree for every element or field, as it was written; none where nothing was.
    if (!is_array) for (0..len) |_| {
        _ = try u.stack.add(none);
    };
    var at: u64 = 0;
    // Where the object is a union only one of its members has a value.
    const is_union = !is_array and u.classOf(class).key == .@"union";
    var c: Cursor = .{ .items = args };
    // Values that several elements have, but which are computed once.
    var ranged: [64]u32 = undefined;
    var nranged: u32 = 0;
    while (c.i < args.len) {
        const e = args[c.i];
        const x = u.tree(e).*;
        if (x.op == .designated) {
            c.i += 1;
            var last: u64 = undefined;
            var value = x.b;
            if (is_array) {
                if (x.sub != by_index) return p.failAt(x.loc, "an array has no members", none);
                if (x.c >= len) return p.failAt(x.loc, "the index is not in the array", none);
                at = x.a;
                last = x.c;
            } else {
                if (x.sub != by_name) return p.failAt(x.loc, "only an array has elements", none);
                var w: Path = .{};
                if (!wayTo(p, class, x.a, &w)) return p.failAt(x.loc, "there is no member '{s}'", x.a);
                at = w.items[0];
                last = at;
                // The rest of the way starts in the anonymous member.
                if (w.len > 1) value = try p.make(.{ .op = .designated, .sub = by_name, .a = x.a, .b = x.b, .c = x.c, .loc = x.loc, .flags = .{ .checked = true } });
            }
            const nested = u.tree(value).op == .designated;
            if (is_array and x.a != x.c and !nested and isComputed(p, value)) {
                if (nranged == ranged.len) return p.failAt(x.loc, "too many ranges of elements with values that are computed", none);
                ranged[nranged] = value;
                nranged += 1;
            }
            while (true) : (at += 1) {
                try grow(p, mark, at + 1);
                const slot = mark + @as(u32, @intCast(at));
                if (is_union) for (u.stack.items[mark..][0..@intCast(len)], 0..) |*k, i| {
                    if (i != at) k.* = none;
                };
                const kept = u.stack.items[slot];
                if (!nested) {
                    u.stack.items[slot] = value;
                } else if (at == last and c.i < args.len and u.tree(args[c.i]).op != .designated) {
                    // What follows goes on behind the member that was named.
                    const of = if (is_array) t.node(ty).a else u.decl(u.fieldsOf(class)[@intCast(at)]).ty;
                    const more = try goOn(p, of, value, &c, x.loc);
                    u.stack.items[slot] = try into(p, kept, more, x.loc);
                } else u.stack.items[slot] = try into(p, kept, value, x.loc);
                if (at == last) break;
            }
            at += 1;
            continue;
        }
        if (!is_array) while (at < len and !isMember(p, u.fieldsOf(class)[@intCast(at)])) : (at += 1) {};
        if (at >= len or (is_union and at != 0)) {
            if (!u.options.c) return p.failAt(x.loc, "there are more initializers than members", none);
            u.log.note(.warning, x.loc, "there are more initializers than members: the others are left out", none);
            // One warning for all of them.
            while (c.i < args.len and u.tree(args[c.i]).op != .designated) c.i += 1;
            continue;
        }
        const of = if (is_array) t.node(ty).a else u.decl(u.fieldsOf(class)[@intCast(at)]).ty;
        const v = try taken(p, of, &c, where);
        try grow(p, mark, at + 1);
        u.stack.items[mark + @as(u32, @intCast(at))] = v;
        at += 1;
        if (is_union) at = len;
    }
    // All is in its place: now each becomes what is needed there.
    const n = u.stack.len - mark;
    // Behind them: which ones are done.
    if (nranged != 0) for (0..n) |_| {
        _ = try u.stack.add(0);
    };
    for (0..n) |i| {
        const slot = mark + @as(u32, @intCast(i));
        const v = u.stack.items[slot];
        if (nranged != 0 and u.stack.items[slot + n] != 0) continue;
        const of = if (is_array) t.node(ty).a else u.decl(u.fieldsOf(class)[i]).ty;
        if (v == none) {
            const is_class = u.classType(t.cvOf(of)) != null;
            if (is_array) {
                u.stack.items[slot] = if (is_class) try convert.construct(p, of, &.{}, .{ .braces = true }, where) else try convert.zero(p, of, where);
            } else if (is_class and !is_union and isMember(p, u.fieldsOf(class)[i])) {
                u.stack.items[slot] = try convert.construct(p, of, &.{}, .{ .braces = true }, where);
            }
            continue;
        }
        const y = u.tree(v);
        if (!is_array and t.kind(of) == .array and t.node(of).flags.unknown) {
            if (y.op == .braced and u.list(y.b).len == 0) {
                u.stack.items[slot] = none;
                continue;
            }
            try setTail(p, class, of, v, y.loc);
            u.stack.items[slot] = none;
            continue;
        }
        if (t.kind(of) == .array and y.op == .string) {
            u.stack.items[slot] = try convert.string(p, v, of, y.loc);
        } else if (t.kind(of) == .array and y.op != .braced) {
            return p.failAt(y.loc, "an array is initialized with a list in braces", none);
        } else u.stack.items[slot] = try convert.into(p, v, of, .{});
        if (std.mem.indexOfScalar(u32, ranged[0..nranged], v) == null) continue;
        // The same tree for all: see makeArray in gen_object.sig.
        const own = u.stack.items[slot];
        for (i + 1..n) |k| if (u.stack.items[mark + k] == v and u.stack.items[mark + n + k] == 0) {
            u.stack.items[mark + k] = own;
            u.stack.items[mark + n + k] = 1;
        };
    }
    const l = try u.makeList(u.stack.items[mark..][0..n]);
    if (!is_array) return p.make(.{ .op = .construct, .b = l, .ty = ty.bare(), .loc = where, .flags = .{ .braces = true, .checked = true } });
    const of = t.node(ty).a;
    const whole = if (open) try t.array(of, n) else ty;
    var rest: u32 = none;
    if (!open and n < len and u.classType(t.cvOf(of)) != null) {
        rest = if (u.classType(of) != null) try convert.construct(p, of, &.{}, .{ .braces = true }, where) else try aggregate(p, of, &.{}, where);
    }
    return p.make(.{ .op = .braced, .sub = @intFromBool(nranged != 0), .b = l, .c = rest, .ty = whole, .loc = where, .flags = .{ .checked = true } });
}

fn grow(p: *Parser, mark: u32, n: u64) Error!void {
    while (p.u.stack.len - mark < n) _ = try p.u.stack.add(none);
}

/// The values `v` of an array member without a length, which GNU C allows for an object that is there as
/// long as the program: they are a variable of their own to all but `Module.data`, which writes them behind
/// the object.
fn setTail(p: *Parser, class: u32, ty: Type, v: u32, where: u32) Error!void {
    const u = p.u;
    if (!p.tail.wanted or p.tail.decl != none) return p.failAt(where, "values for an array member without a length are only for a static variable of this type itself", none);
    var buf: [40]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "__flexible_{d}", .{u.decls.len}) catch unreachable;
    const d = try u.declare(.{
        .kind = .variable,
        .name = try u.symbols.intern(name),
        .loc = where,
        .scope = u.namespaceAround(p.scope),
        .ty = ty,
        .flags = .{ .static = true },
    });
    try check.initialize(p, d, .copy, v, where);
    u.decl(d).flags.defined = true;
    p.tail.class = class;
    p.tail.decl = d;
}

/// `first`, a tree `designated`, names something inside of an object of type `ty`; the values of `c` without
/// a name go on behind it, as many as this object has room for. Gives a list for the object.
fn goOn(p: *Parser, ty: Type, first: u32, c: *Cursor, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    var x = u.tree(first).*;
    const is_array = t.kind(ty) == .array;
    const class = if (is_array) null else try convert.needClass(p, ty, where);
    var at: u64 = 0;
    var n: u64 = 0;
    if (is_array and x.sub == by_index) {
        at = x.c;
        n = if (t.node(ty).flags.unknown) std.math.maxInt(u64) else t.arrayLen(ty);
    } else if (class) |k| if (x.sub == by_name) {
        var w: Path = .{};
        if (wayTo(p, k, x.a, &w)) {
            if (w.len > 1) return p.failAt(x.loc, "a value behind a member of an anonymous one inside another object is not supported", none);
            at = w.items[0];
            n = u.classOf(k).nfields;
        }
    };
    // What does not fit is an error where the list is read.
    if (at < n) {
        if (u.tree(x.b).op == .designated and (!is_array or x.a == x.c)) {
            x.b = try goOn(p, if (is_array) t.node(ty).a else u.decl(u.fieldsOf(class.?)[@intCast(at)]).ty, x.b, c, where);
            _ = try u.stack.add(try p.make(x));
        } else _ = try u.stack.add(first);
        at += 1;
        if (class) |k| if (u.classOf(k).key == .@"union") {
            at = n;
        };
        while (at < n and c.i < c.items.len and u.tree(c.items[c.i]).op != .designated) : (at += 1) {
            const f = if (is_array) none else u.fieldsOf(class.?)[@intCast(at)];
            if (f != none and !isMember(p, f)) continue;
            _ = try u.stack.add(try taken(p, if (is_array) t.node(ty).a else u.decl(f).ty, c, where));
        }
    } else _ = try u.stack.add(first);
    return p.make(.{ .op = .braced, .b = try u.makeList(u.stack.from(mark)), .ty = .basic(.braced), .loc = x.loc, .flags = .{ .checked = true } });
}

/// A list in braces that has `kept` (none, or a list from before) and then `value`, or what is in it when
/// it is a list of `goOn`.
fn into(p: *Parser, kept: u32, value: u32, where: u32) Error!u32 {
    const u = p.u;
    if (kept != none and u.tree(kept).op != .braced) return p.failAt(where, "a member of an object that has a value already is not supported", none);
    const mark = u.stack.len;
    if (kept != none) _ = try u.stack.addAll(u.list(u.tree(kept).b));
    if (u.tree(value).op == .braced) _ = try u.stack.addAll(u.list(u.tree(value).b)) else _ = try u.stack.add(value);
    return p.make(.{ .op = .braced, .b = try u.popList(mark), .ty = .basic(.braced), .loc = where, .flags = .{ .checked = true } });
}

/// The next value for something of type `ty`: one item, or a list of as many as it has members
/// when its braces were left out.
fn taken(p: *Parser, ty: Type, c: *Cursor, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const e = c.items[c.i];
    const x = u.tree(e);
    const is_array = t.kind(ty) == .array;
    const class = if (is_array) null else try convert.needClass(p, ty, where);
    var whole = x.op == .braced or (!is_array and class == null);
    if (!whole) whole = if (is_array) x.op == .string and convert.isCharacter(p, t.node(ty).a) else (try convert.sequence(p, e, ty.bare(), .{})).good();
    if (whole) {
        c.i += 1;
        return e;
    }
    const mark = u.stack.len;
    defer u.stack.len = mark;
    const loc = x.loc;
    const n: u64 = if (is_array) t.arrayLen(ty) else u.classOf(class.?).nfields;
    if (is_array and t.node(ty).flags.unknown) return p.failAt(loc, "the length of this array is not known", none);
    var i: u64 = 0;
    while (i < n and c.i < c.items.len and u.tree(c.items[c.i]).op != .designated) : (i += 1) {
        const f = if (is_array) none else u.fieldsOf(class.?)[@intCast(i)];
        if (f != none and !isMember(p, f)) continue;
        const v = try taken(p, if (is_array) t.node(ty).a else u.decl(f).ty, c, where);
        _ = try u.stack.add(v);
        if (class) |k| if (u.classOf(k).key == .@"union") break;
    }
    return p.make(.{ .op = .braced, .b = try u.makeList(u.stack.from(mark)), .ty = .basic(.braced), .loc = loc, .flags = .{ .checked = true } });
}

// ---- compound literals ----

/// What the names of those outside of functions begin with.
pub const literal_prefix = ".compoundliteral.";

pub const Storage = enum { automatic, static, thread };

/// At `{` behind `(T)`: an object of the block around, or of the program outside of functions and
/// with `static`.
pub fn compoundLiteral(p: *Parser, ty: Type, where: u32, storage: Storage) Error!u32 {
    const u = p.u;
    const l = try exprs.bracedList(p);
    if (p.isDependentTree(l) or u.types.isDependent(ty)) return p.failAt(where, "a compound literal that depends on a template parameter is not supported", none);
    var x: unit.Decl = .{ .kind = .variable, .loc = where, .scope = p.scope, .ty = ty };
    const k = u.scope(p.scope).kind;
    if (storage == .thread) return p.failAt(where, "a compound literal of every thread is not supported", none);
    if (k == .global or k == .namespace or storage == .static) {
        x.scope = u.namespaceAround(p.scope);
        // A name that no program can write.
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{s}{d}", .{ if (k == .global or k == .namespace) literal_prefix else ".staticliteral.", u.decls.len }) catch unreachable;
        x.asm_name = try u.symbols.intern(text);
        x.flags.static = true;
        x.flags.internal = true;
    }
    // One that is not evaluated is only a type.
    const v = try u.declareUnnamed(x);
    try check.initialize(p, v, .copy, l, where);
    u.decl(v).flags.defined = true;
    return p.make(.{ .op = .compound_literal, .a = v, .ty = u.decl(v).ty, .category = .lvalue, .loc = where, .flags = .{ .checked = true } });
}

/// The value inside when `e` is a compound literal of type `ty`: a variable is made from that, and
/// needs no copy of another object.
pub fn literalValue(p: *const Parser, e: u32, ty: Type) ?u32 {
    const u = p.u;
    var i = e;
    while (u.tree(i).op == .paren) i = u.tree(i).a;
    const x = u.tree(i);
    if (x.op != .compound_literal or !x.ty.sameBare(ty)) return null;
    return u.decl(x.a).init;
}

// ---- _Generic ----

/// `_Generic(e, T: x, default: y)`. Only the expression that is chosen is read.
pub fn generic(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    p.next();
    try p.expect(.l_paren);
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    p.unevaluated += 1;
    const read = exprs.assignment(p);
    p.unevaluated -= 1;
    const e = try read;
    if (p.isDependentTree(e)) return p.failAt(where, "_Generic with a type that depends on a template parameter is not supported", none);
    const ty = try u.types.withoutCv(try u.types.decay(u.tree(e).ty));
    var chosen: u32 = none;
    var other: u32 = none;
    while (p.eat(.comma)) {
        var fits = false;
        var is_default = false;
        if (p.eat(.kw_default)) is_default = true else fits = (try decls.typeId(p)) == ty;
        try p.expect(.colon);
        if (fits and chosen != none) return p.fail("two of the types are the same");
        if (fits) chosen = p.pos;
        if (is_default) other = p.pos;
        while (!p.at(.comma) and !p.at(.r_paren)) switch (p.kind()) {
            .l_paren, .l_square, .l_brace => try p.skipBalanced(),
            .eof, .semi, .r_brace, .r_square => return p.fail("')' is expected here"),
            else => p.next(),
        };
    }
    const end = p.pos;
    try p.expect(.r_paren);
    const after = p.pos;
    if (chosen == none) chosen = other;
    if (chosen == none) return p.failAt(where, "no type of _Generic fits", none);
    p.pos = chosen;
    const r = try exprs.readAssignment(p);
    if (p.pos > end or !(p.at(.comma) or p.at(.r_paren))) return p.fail("',' is expected here");
    p.pos = after;
    return p.over(.paren, where, &.{r}, .{ .op = .paren, .a = r });
}

test {
    _ = @import("c_test.sig");
}
