//! @zpm/cxx: what the source says beside what it means, for a reader that writes the program in
//! another language: the names of typedefs in types, the order of declarations, expressions before
//! they are settled. Only with `features.Options.keep`; without it nothing here is filled.
//!
//! A type has no memory of how it was written: `size_t` is `unsigned long`. A `Shape` is that
//! memory. It stands beside a type and never decides anything: a reader follows both, and where
//! they do not fit each other the type is right.

const std = @import("std");
const base = @import("base.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");

const none = base.none;
const Error = base.Error;
const Parser = parser.Parser;

/// How a type was written. Types that have only their own name have none.
pub const Shape = struct {
    kind: Kind,
    /// The shape of the type inside; of `alias` the declaration, of `value_of` the expression.
    a: u32 = none,
    /// Of `function`: a list of the shapes of its parameters; `a` is that of the result.
    b: u32 = none,

    pub const Kind = enum(u8) { alias, value_of, pointer, array, function, atomic };
};

/// A declaration at its place in the source.
pub const Item = struct {
    kind: Kind,
    /// The declaration; of `static_assert` the condition, of `file_asm` the string.
    a: u32,
    /// Of `static_assert`: the text, with its quotes, or none.
    b: u32 = none,
    loc: u32,
    /// The scope it belongs to. A struct in a struct belongs to the one around both.
    scope: u32,
    /// A function has its body here, or a variable its value, a struct its members.
    defines: bool = false,
    /// `inline` was written.
    says_inline: bool = false,

    pub const Kind = enum(u8) { alias, class, enumeration, function, variable, static_assert, file_asm };
};

pub const State = struct {
    on: bool,
    shapes: base.List(Shape),
    items: base.List(Item),
    /// By declaration: the shape of its type. By tree: the shape of the type that is written in it
    /// (casts, sizeof, va_arg); what it was before it was settled.
    decls: []u32,
    trees: []u32,
    originals: []u32,

    pub fn init(a: *base.Arena, on: bool, decls: u32, trees: u32) Error!State {
        return .{
            .on = on,
            .shapes = try .init(a, if (on) decls else 0),
            .items = try .init(a, if (on) decls else 0),
            .decls = try a.fill(u32, if (on) decls else 1, none),
            .trees = try a.fill(u32, if (on) trees else 1, none),
            .originals = try a.fill(u32, if (on) trees else 1, none),
        };
    }
};

fn state(p: *const Parser) *State {
    return &p.u.kept;
}

/// The type being read becomes a pointer to what it was, and so on.
pub fn around(p: *Parser, kind: Shape.Kind) Error!void {
    if (!state(p).on or p.written == none) return;
    p.written = try state(p).shapes.add(.{ .kind = kind, .a = p.written });
}
/// The type being read is that of the declaration or expression `a`.
pub fn from(p: *Parser, kind: Shape.Kind, a: u32) Error!void {
    if (!state(p).on) return;
    p.written = try state(p).shapes.add(.{ .kind = kind, .a = a });
}
/// It is what the name of declaration `d` means, without `struct` in front.
pub fn named(p: *Parser, d: u32) Error!void {
    p.written = none;
    if (!state(p).on) return;
    if (p.u.decl(d).kind == .alias) return from(p, .alias, d);
    p.written = state(p).decls[d];
}
/// `typedef struct S S;` of the struct or enumeration `d`: the name means it already. For a reader
/// there is a typedef all the same, which nobody finds; `decls` has its shape for `d`.
pub fn sameName(p: *Parser, d: u32, where: u32) Error!void {
    const u = p.u;
    const k = state(p);
    if (!k.on or k.decls[d] != none) return;
    const x = u.decl(d).*;
    const alias = try u.declareUnnamed(.{ .kind = .alias, .name = x.name, .loc = where, .scope = x.scope, .ty = x.ty });
    k.decls[d] = try k.shapes.add(.{ .kind = .alias, .a = alias });
    return item(p, .{ .kind = .alias, .a = alias, .loc = where, .scope = x.scope });
}
/// It becomes a function with these parameters; `result`: the shape of what it gives.
pub fn function(p: *Parser, result: u32, params: []const u32) Error!void {
    const k = state(p);
    if (!k.on) return;
    var any = result != none;
    for (params) |d| any = any or k.decls[d] != none;
    p.written = none;
    if (!any) return;
    const mark = p.u.stack.len;
    for (0..params.len) |i| _ = try p.u.stack.add(k.decls[params[i]]);
    p.written = try k.shapes.add(.{ .kind = .function, .a = result, .b = try p.u.popList(mark) });
}
/// Declaration `d` has the shape `shape`.
pub fn declared(p: *Parser, d: u32, shape: u32) void {
    if (state(p).on) state(p).decls[d] = shape;
}
/// Tree `e` has a type written in it: `shape`. Gives the tree.
pub fn said(p: *Parser, e: u32, shape: u32) u32 {
    if (state(p).on) state(p).trees[e] = shape;
    return e;
}

/// The next declaration of the source.
pub fn item(p: *Parser, x: Item) Error!void {
    const u = p.u;
    if (!state(p).on or u.log.quiet != 0) return;
    var y = x;
    // Structs and lists of parameters have scopes, but their declarations are seen outside.
    while (true) {
        const s = u.scope(y.scope);
        const passes = switch (s.kind) {
            .class, .enumeration => true,
            // Not the parameters of the function whose body is read.
            .params => p.function == none or u.decl(p.function).inner != y.scope,
            else => false,
        };
        if (!passes or s.parent == none) break;
        y.scope = s.parent;
    }
    _ = try state(p).items.add(y);
}

/// `x` is what tree `i` was; it is about to be replaced by `y`. Remembered where the new one no
/// longer says what was written.
pub fn settled(p: *Parser, i: u32, x: *const unit.Tree, y: *const unit.Tree) Error!void {
    const k = state(p);
    if (!k.on or k.originals[i] != none) return;
    const lost = switch (x.op) {
        // An enumerator is a number.
        .name, .member => y.op != x.op,
        .sizeof_value, .sizeof_type, .alignof_type, .index => true,
        // `a ?: b`
        .conditional => x.b == none,
        // Of a function that only the compiler knows.
        .call => blk: {
            if (y.op != .call) break :blk true;
            var c = x.a;
            while (p.u.tree(c).op == .paren) c = p.u.tree(c).a;
            break :blk p.u.tree(c).op == .overloads and p.u.tree(c).a == none;
        },
        else => false,
    };
    if (!lost) return;
    var z = x.*;
    z.flags.checked = true;
    k.originals[i] = try p.make(z);
}

test {
    _ = @import("kept_test.sig");
}
