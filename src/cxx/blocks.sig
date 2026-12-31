//! @zpm/cxx: blocks, `^(int x) { ... }`: what the parser and the checks know about them.
//!
//! A block is a lambda that captures by copy and whose object begins with the five words that the
//! runtime library knows (isa, flags, invoke, descriptor). Its class is made here; lambda.sig finds
//! what the body captures. The value of `^{ }` is a pointer to that object. The type of such pointers
//! is a pointer to a class that is never complete, one for every type of function (`Class.block_of`):
//! so everything that works with pointers works with these.
//!
//! A `__block` variable is a record of the same library with the variable at its end: it moves to
//! the heap with the first block that is copied. `Decl.b` of the variable says `byref`; its name is a
//! tree `byref`: `a` the variable, `b` the pointer to the record, or none in the function that has it.

const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const classes = @import("class.sig");
const lambdas = @import("lambda.sig");
const check = @import("check.sig");
const objc = @import("objc.sig");

const none = base.none;
const Error = base.Error;
const Parser = parser.Parser;
const Unit = unit.Unit;
const Type = types.Type;

/// In `Decl.b` of a variable: it is a `__block` one.
pub const byref: u32 = none - 2;
/// The fields every block has: isa, flags, a number for the library, invoke, descriptor.
pub const head_fields: u32 = 5;

pub fn isByref(u: *const Unit, d: u32) bool {
    const x = u.decl(d);
    return x.kind == .variable and x.b == byref;
}

// ---- types ----

/// `R (^)(A)`, for the type of the function.
pub fn pointerTo(p: *Parser, function: Type) Error!Type {
    const u = p.u;
    const t = &u.types;
    if (t.kind(function) != .func) return p.fail("'^' makes a pointer to a block from the type of a function only");
    if (t.isDependent(function)) return p.fail("a block whose type depends on a template parameter is not supported yet");
    var info = t.funcInfo(function);
    if (info.ref != .none) return p.fail("the type of a block has no '&'");
    info.cv = 0;
    info.noexcept = false;
    const fty = try t.func(t.node(function).a, t.params_of(function), info);
    for (u.block_types.slice()) |d| if (u.classOf(d).block_of == fty) return t.pointer(u.decl(d).ty);
    const x = try u.classes.add(.{ .decl = u.decls.len, .key = .@"struct", .block_of = fty });
    const d = try u.declareUnnamed(.{ .kind = .class, .scope = Unit.global, .x = x });
    u.decl(d).ty = try t.record(d);
    u.decl(d).inner = try u.newScope(.class, Unit.global, d);
    _ = try u.block_types.add(d);
    return t.pointer(u.decl(d).ty);
}

/// The type of the function when `ty` is a pointer to a block.
pub fn functionOf(u: *const Unit, ty: Type) ?Type {
    if (u.types.kind(ty) != .pointer) return null;
    const c = u.classType(u.types.pointee(ty)) orelse return null;
    // The class of a literal says so too, but nothing points to it.
    const x = u.classOf(c);
    return if (x.block or x.block_of == types.no_type) null else x.block_of;
}

// ---- the expression ----

/// At `^`: the class of the block, with its body read. lambda.sig calls this as it does for its own.
pub fn read(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    const o = try lambdas.open(p);
    const c = o.class;
    u.classOf(c).block = true;
    u.classOf(c).default_capture = .copy;
    // Every file has its own.
    u.decl(c).flags.internal = true;
    p.next();
    const pointer = try u.types.pointer(.basic(.void));
    for ([_]Type{ pointer, .basic(.int), .basic(.int), pointer, pointer }) |t| _ = try lambdas.addField(p, c, none, t, none, where);
    p.scope = u.decl(c).inner;
    var s: decls.Spec = .{ .loc = where, .ty = .basic(.auto) };
    var d: decls.Declarator = .{ .ty = .basic(.auto), .loc = where };
    if (!p.at(.l_paren) and !p.at(.l_brace)) {
        s = try decls.specifiers(p, false);
        if (s.ty == types.no_type) return p.fail("the result or the parameters of a block are expected here");
        d = try decls.declarator(p, s.ty, .abstract);
    }
    if (d.func == null) {
        if (u.types.kind(d.ty) == .func or u.types.kind(d.ty) == .array) return p.failAt(where, "a block cannot give this back", none);
        d.closure = .{};
        try decls.functionSuffix(p, &d);
        d.closure = null;
    } else try decls.attributes(p, &d.attributes);
    if (!p.at(.l_brace)) return p.fail("the body of the block is expected here");
    d.loc = where;
    d.name = .{ .loc = where, .sym = try u.symbols.intern("operator()"), .special = .operator, .op = .l_paren };
    // What is captured does not change.
    var info = u.types.funcInfo(d.ty);
    info.cv = 1;
    d.ty = try u.types.func(u.types.node(d.ty).a, u.types.params_of(d.ty), info);
    s.flags = .{ .@"inline" = true };
    try lambdas.callBody(p, c, &s, d);
    info = u.types.funcInfo(u.decl(u.classOf(c).call).ty);
    info.cv = 0;
    info.noexcept = false;
    const whole = u.decl(u.classOf(c).call).ty;
    u.classOf(c).block_of = try u.types.func(u.types.node(whole).a, u.types.params_of(whole), info);
    try lambdas.close(p, c);
    return c;
}

/// Whether the block captures nothing: then there is one for the whole program.
pub fn isGlobal(u: *const Unit, class: u32) bool {
    return u.classOf(class).nfields == head_fields;
}

// ---- __block variables ----

/// `__block` in front of the variable `d`, which was just declared.
pub fn declareByref(p: *Parser, d: u32, local: bool) Error!void {
    const u = p.u;
    const x = u.decl(d);
    const where = x.loc;
    if (!local or x.flags.static or x.flags.@"extern" or x.flags.thread_local) return p.failAt(where, "only variables of a function that end with it are '__block'", none);
    if (u.types.isRef(x.ty)) return p.failAt(where, "a reference is not '__block'", none);
    if (p.lambda != none and !u.classOf(p.lambda).block) return p.failAt(where, "a __block variable in a lambda is not supported yet", none);
    x.b = byref;
}
/// The same when its type is complete.
pub fn checkByref(p: *Parser, d: u32) Error!void {
    const u = p.u;
    const x = u.decl(d);
    const c = u.classType(u.types.cvOf(x.ty)) orelse return;
    const k = u.classOf(c);
    if (!k.trivial_copy or !k.trivial_destructor) return p.failAt(x.loc, "a __block variable of a class that is not copied as bytes is not supported yet", none);
}

/// The name of a `__block` variable.
pub fn name(p: *Parser, d: u32, where: u32) Error!u32 {
    const u = p.u;
    const o = try record(p, d, where);
    return p.make(.{ .op = .byref, .a = d, .b = o, .ty = u.decl(d).ty, .category = .lvalue, .loc = where, .flags = .{ .checked = true } });
}

/// The pointer to its record that the function being read has; none: the record itself.
fn record(p: *Parser, d: u32, where: u32) Error!u32 {
    const u = p.u;
    const c = p.lambda;
    if (c == none or p.unevaluated != 0 or lambdas.ownerOf(u, d) == p.function) return none;
    var f = lambdas.field(u, c, d);
    if (f == none) {
        const x = u.classOf(c);
        if (x.complete or !x.block) return p.failAt(where, "the __block variable '{s}' in a lambda is not supported yet", u.decl(d).name);
        const outer = u.tree(try lambdas.outerValue(p, c, d, where)).b;
        const pointer = try u.types.pointer(.basic(.void));
        const from = try p.make(.{ .op = .byref_record, .a = d, .b = outer, .ty = pointer, .loc = where, .flags = .{ .checked = true } });
        f = try lambdas.addField(p, c, d, pointer, from, where);
    }
    const e = try lambdas.fieldTree(p, c, f, where);
    try check.settle(p, e);
    return e;
}

/// How the library copies a field of a block, or destroys it.
pub const Kept = enum {
    /// Its bytes are enough.
    plain,
    byref,
    block,
    /// An object of Objective-C, which the copy retains.
    object,
    /// A `__weak` variable: the runtime knows where it is.
    weak,
    /// A C++ object with a constructor or destructor of its own.
    class,

    /// What `_Block_object_assign` and `_Block_object_dispose` are told.
    pub fn flags(k: Kept) i64 {
        return switch (k) {
            .byref => 8,
            .block => 7,
            .object => 3,
            .plain, .weak, .class => 0,
        };
    }
};

pub fn keptAs(u: *const Unit, f: u32) Kept {
    const x = u.decl(f);
    if (x.a < lambdas.this_mark and isByref(u, x.a)) return .byref;
    if (objc.ownership(u, x.ty)) |o| if (o != .strong) return if (o == .weak) .weak else .plain;
    if (functionOf(u, x.ty) != null) return .block;
    if (objc.pointee(u, x.ty) != null) return .object;
    const c = u.classType(u.types.cvOf(x.ty)) orelse return .plain;
    const k = u.classOf(c);
    return if (k.trivial_copy and k.trivial_destructor) .plain else .class;
}
/// Whether one of the fields needs functions to copy and destroy it; and whether one is an object of C++.
pub fn helpers(u: *const Unit, class: u32) struct { any: bool, class: bool } {
    var any = false;
    var with_class = false;
    for (u.fieldsOf(class)[head_fields..]) |f| {
        const k = keptAs(u, f);
        any = any or k != .plain;
        with_class = with_class or k == .class;
    }
    return .{ .any = any, .class = with_class };
}

test {
    _ = @import("blocks_test.sig");
    _ = @import("objc_test.sig");
    _ = @import("arc_test.sig");
}
