//! @zpm/cxx: traits by which libc++ chooses faster code: whether `==` of two objects is that of their
//! bytes, whether `<` is made from `<=>`; and what the later standards ask, for which the library has
//! no other way: virtual bases, implicit lifetimes. The others are in traits.sig.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const features = @import("features.sig");
const classes = @import("class.sig");
const check = @import("check.sig");
const traits = @import("traits.sig");
const Parser = @import("parser.sig").Parser;

const none = base.none;
const Error = base.Error;
const Type = types.Type;

pub fn holds(p: *Parser, trait: features.Trait, as: []const types.Arg, where: u32) Error!bool {
    const u = p.u;
    const a = as[0].ty;
    switch (trait) {
        .__is_trivially_equality_comparable => return equalAsBytes(p, a, where),
        .__builtin_lt_synthesizes_from_spaceship => return isLessFromOrder(p, a, as[1].ty, where),
        .__builtin_is_virtual_base_of => {
            const of = u.classType(a) orelse return false;
            const from = u.classType(as[1].ty) orelse return false;
            if (of == from or u.classOf(from).key == .@"union") return false;
            _ = try traits.completeClass(p, as[1].ty, where);
            return hasVirtual(u, from, of);
        },
        .__builtin_is_implicit_lifetime => return isImplicit(p, a, where),
        else => return p.failAt(where, "this trait is not supported yet", none),
    }
}

/// Whether `of` is a virtual base of `from`, on whatever way.
fn hasVirtual(u: *const unit.Unit, from: u32, of: u32) bool {
    for (u.basesOf(from)) |b| {
        if (b.class == none) continue;
        if ((b.virtual and b.class == of) or hasVirtual(u, b.class, of)) return true;
    }
    return false;
}

/// [basic.types.general]/9: objects of it begin to live where their memory is made.
fn isImplicit(p: *Parser, ty: Type, where: u32) Error!bool {
    const u = p.u;
    const t = &u.types;
    if (t.kind(ty) == .array or t.isPlain(ty)) return true;
    const c = try traits.completeClass(p, ty, where) orelse return false;
    const d = try classes.special(p, c, .destructor);
    if (u.classOf(c).aggregate and (d == none or u.funcOf(d).implicit or u.funcOf(d).defaulted)) return true;
    if (d == none or !u.funcOf(d).trivial or u.funcOf(d).deleted) return false;
    for ([_]classes.Which{ .default_constructor, .copy_constructor, .move_constructor }) |which| {
        const f = try classes.special(p, c, which);
        if (f != none and u.funcOf(f).trivial and !u.funcOf(f).deleted) return true;
    }
    return false;
}

/// Whether `a == b` of two objects of type `ty` says what memcmp says of their bytes. Not for
/// enumerations, whose `==` a program can write anew.
fn equalAsBytes(p: *Parser, ty: Type, where: u32) Error!bool {
    const t = &p.u.types;
    switch (t.kind(ty)) {
        .void, .func, .lref, .rref, .array, .enum_ => return false,
        else => {},
    }
    if (try traits.completeClass(p, ty, where)) |c| if (!try hasOwnEquality(p, c, where)) return false;
    return try traits.uniqueBits(p, ty, where, false) != null;
}

/// Whether `==` of `class`, of its bases and of the classes in it is the one the compiler makes.
fn hasOwnEquality(p: *Parser, class: u32, where: u32) Error!bool {
    const u = p.u;
    const t = &u.types;
    const k = u.classOf(class).*;
    if (k.key == .@"union" or k.lambda) return false;
    const operand = try t.lref(try t.withCv(u.decl(class).ty, true, false));
    const e = try p.make(.{
        .op = .binary,
        .sub = @backingInt(lex.Kind.equal_equal),
        .a = try traits.valueOf(p, operand, where),
        .b = try traits.valueOf(p, operand, where),
        .loc = where,
    });
    if (!try traits.settles(p, e) or !traits.isOpen(p, e)) return false;
    const x = u.tree(e).*;
    if (x.op != .call) return false;
    const callee = u.tree(x.a).*;
    const f = switch (callee.op) {
        .member => callee.b,
        .name => callee.a,
        else => return false,
    };
    if (u.decl(f).kind != .function or !u.funcOf(f).defaulted or u.funcOf(f).deleted) return false;
    // By value it is a copy that is compared.
    if (!k.trivial_copy) for (t.params_of(u.decl(f).ty)) |q| if (!t.isRef(q)) return false;
    for (0..k.nbases) |i| if (!try hasOwnEquality(p, u.basesOf(class)[i].class, where)) return false;
    for (0..k.nfields) |i| {
        var ty = u.decl(u.fieldsOf(class)[i]).ty;
        while (t.kind(ty) == .array) ty = t.node(ty).a;
        if (t.isRef(ty) or t.kind(ty) == .enum_) return false;
        const c = u.classType(ty) orelse continue;
        if (!try hasOwnEquality(p, c, where)) return false;
    }
    return true;
}

/// Whether `a < b` finds no `operator<` of the program and is made from its `<=>`.
fn isLessFromOrder(p: *Parser, a: Type, b: Type, where: u32) Error!bool {
    const u = p.u;
    if (u.options.standard < 20 or u.types.kind(a) == .void or u.types.kind(b) == .void) return false;
    const args = [2]u32{ try traits.valueOf(p, a, where), try traits.valueOf(p, b, where) };
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const before = p.access;
    p.access = .nobody;
    defer p.access = before;
    const refused = u.log.refused;
    return askLess(p, &args, where) catch |err| {
        if (err == error.NoSpace) return err;
        u.log.blame(refused);
        return false;
    };
}
fn askLess(p: *Parser, args: *const [2]u32, where: u32) Error!bool {
    // With 1 only the operator itself is looked for.
    var x: unit.Tree = .{ .op = .binary, .sub = @backingInt(lex.Kind.less), .a = args[0], .b = args[1], .loc = where, .value = 1 };
    if (try check.operator(p, &x, .less, args) != null) return false;
    x.value = 0;
    return try check.rewritten(p, &x, .less, args) != null;
}
