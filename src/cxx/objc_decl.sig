//! @zpm/cxx: the declarations of Objective-C: everything that begins with `@` outside of functions.
//! objc.sig keeps what is read here.
//!
//! In an `@implementation` the bodies of methods and functions wait for `@end`: then all methods
//! and the variables of the synthesized properties are known, wherever they stand.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const classes = @import("class.sig");
const stmts = @import("stmt.sig");
const objc = @import("objc.sig");
const objc_expr = @import("objc_expr.sig");
const blocks = @import("blocks.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Parser = parser.Parser;
const Unit = unit.Unit;
const Type = types.Type;
const eql = std.mem.eql;

// ---- words ----

/// The spelling of the token `n` behind the current one: many words of the language are keywords
/// only behind an `@`.
pub fn wordAt(p: *const Parser, n: u32) []const u8 {
    const i = p.pos + n;
    if (i >= p.u.tokens.len or p.u.tokens[i].sym == none) return "";
    return p.u.text(p.u.tokens[i].sym);
}
pub fn atWord(p: *const Parser, w: []const u8) bool {
    return eql(u8, wordAt(p, 0), w);
}
/// Whether a part of a selector can stand here: any word, keywords too.
pub fn atPart(p: *const Parser) bool {
    switch (p.kind()) {
        .number, .char_lit, .string_lit, .eof => return false,
        else => {},
    }
    const s = wordAt(p, 0);
    return s.len != 0 and (std.ascii.isAlphabetic(s[0]) or s[0] == '_' or s[0] == '$' or s[0] >= 0x80);
}
fn identifier(p: *Parser, what: []const u8) Error!Sym {
    if (!p.at(.ident)) return p.fail(what);
    const s = p.token().sym;
    p.next();
    return s;
}

/// Text put together piece by piece.
pub const Text = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,

    pub fn put(t: *Text, s: []const u8) Error!void {
        if (s.len > t.buf.len - t.len) return error.NoSpace;
        @memcpy(t.buf[t.len..][0..s.len], s);
        t.len += s.len;
    }
    pub fn slice(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }
};

// ---- attributes ----

/// Those that only this language has. False: it is none of them.
pub fn attribute(p: *Parser, a: *decls.Attributes, n: []const u8, open: bool, where: u32) Error!bool {
    const u = p.u;
    const Which = enum { objc_root_class, objc_exception, objc_runtime_name, weak_import, ns_returns_retained, ns_returns_not_retained, ns_returns_autoreleased, ns_consumes_self, ns_consumed, NSObject, objc_ownership, objc_gc, objc_method_family, objc_direct, objc_direct_members, objc_class_stub };
    const which = std.meta.stringToEnum(Which, n) orelse return false;
    const x = &a.objc;
    switch (which) {
        .objc_root_class => x.root = true,
        .objc_exception => x.exception = true,
        .weak_import => x.weak_import = true,
        .ns_returns_retained => x.returns_retained = true,
        .ns_returns_not_retained, .ns_returns_autoreleased => x.returns_unretained = true,
        .ns_consumes_self => x.consumes_self = true,
        .ns_consumed => {
            if (u.options.arc and !u.tokens[p.pos].flags.system) return p.failAt(where, "parameters that take over an object (ns_consumed) are not supported yet with ARC", none);
            x.consumed = true;
        },
        .NSObject => x.object = true,
        .objc_runtime_name => {
            if (!open) return p.fail("'(' is expected here");
            p.next();
            const s = wordAt(p, 0);
            if (!p.at(.string_lit) or s.len < 3 or s[0] != '"') return p.fail("a name in quotes is expected here");
            x.runtime_name = try u.symbols.intern(s[1 .. s.len - 1]);
            p.next();
            try p.expect(.r_paren);
            return true;
        },
        .objc_ownership, .objc_gc => {
            if (!open) return p.fail("'(' is expected here");
            const w = wordAt(p, 1);
            const own: types.Own = if (eql(u8, w, "weak")) .weak else if (eql(u8, w, "autoreleasing")) .autoreleasing else if (eql(u8, w, "none")) .unsafe else .strong;
            // `id x __weak;`
            if (own != .strong and p.pos > 4 and u.tokens[p.pos - 5].kind == .ident and (p.peek(5) == .semi or p.peek(5) == .equal)) return p.failAt(where, "this has to stand in front of the name", none);
            // The headers of the system say it for those who count otherwise.
            if (u.options.arc or (u.options.weak and own == .weak)) {
                x.own = own;
            } else if (own == .weak and !u.tokens[p.pos].flags.system) return p.failAt(where, "'__weak' needs ARC (-fobjc-arc) or -fobjc-weak", none);
        },
        .objc_method_family => {
            if (!open) return p.fail("'(' is expected here");
            const w = wordAt(p, 1);
            x.family = if (eql(u8, w, "mutableCopy")) .mutable_copy else std.meta.stringToEnum(objc.Family, w) orelse return p.fail("there is no such family of methods");
        },
        // Their methods are functions that the runtime does not know: a message would not find them.
        .objc_direct, .objc_direct_members => return p.failAt(where, "methods that are called directly (objc_direct) are not supported yet", none),
        .objc_class_stub => if (!u.tokens[p.pos].flags.system) return p.failAt(where, "classes that are made when the program runs (objc_class_stub) are not supported yet", none),
    }
    if (open) try p.skipBalanced();
    return true;
}

/// Gives a variable of type `ty` the owner that the attributes `a` say. A class, or the result of a
/// block, keeps it until the declarator has made the pointer.
pub fn withOwner(p: *Parser, ty: Type, a: *const decls.Attributes) Type {
    const o = a.objc.own orelse return ty;
    if (o == .strong) p.strong_said = true;
    if (p.u.types.kind(ty) == .pointer and !objc.isObject(p.u, ty)) return ty;
    var t = ty;
    t.own = o;
    return t;
}
fn ownless(ty: Type) Type {
    var t = ty;
    t.own = .strong;
    return t;
}
/// `t *`
pub fn pointerTo(p: *Parser, t: Type) Error!Type {
    const u = p.u;
    if (t.own == .strong or u.types.kind(t) == .pointer) return u.types.pointer(t);
    var x = try u.types.pointer(ownless(t));
    if (objc.isObject(u, x)) x.own = t.own;
    return x;
}
/// A pointer to a block for the function type `t`.
pub fn blockPointerTo(p: *Parser, t: Type) Error!Type {
    const u = p.u;
    if (u.types.kind(t) != .func or u.types.node(t).a.own == .strong) return blocks.pointerTo(p, t);
    const result = u.types.node(t).a;
    var x = try blocks.pointerTo(p, try u.types.func(ownless(result), u.types.params_of(t), u.types.funcInfo(t)));
    x.own = result.own;
    return x;
}
/// `NSError **` as a parameter: whoever is called leaves an object there that nobody has to release.
pub fn outParameter(p: *Parser, ty: Type) Error!Type {
    const u = p.u;
    if (!u.options.arc or p.strong_said) return ty;
    var of = u.types.pointee(ty);
    if (u.types.kind(of) != .pointer or of.is_const or of.own != .strong or objc.ownership(u, of) == null) return ty;
    of.own = .autoreleasing;
    var x = try u.types.pointer(of);
    x.is_const = ty.is_const;
    x.is_volatile = ty.is_volatile;
    x.is_restrict = ty.is_restrict;
    return x;
}
/// At `__bridge` and its like in a cast: what they say, which is read. Null: it is none of them.
pub fn bridge(p: *Parser) ?u64 {
    if (!p.u.options.arc or !p.at(.ident)) return null;
    const w = wordAt(p, 0);
    if (!std.mem.startsWith(u8, w, "__bridge")) return null;
    const mark: u64 = if (eql(u8, w, "__bridge")) 0 else if (eql(u8, w, "__bridge_transfer")) objc.Mark.given else if (eql(u8, w, "__bridge_retained")) objc.Mark.take else return null;
    p.next();
    return mark;
}

// ---- protocols and arguments in angle brackets ----

const Angles = struct {
    protocols: [32]u32 = undefined,
    np: usize = 0,
    args: [32]u32 = undefined,
    na: usize = 0,

    fn protocol(x: *Angles, k: u32) Error!void {
        for (x.protocols[0..x.np]) |y| if (y == k) return;
        if (x.np == x.protocols.len) return error.NoSpace;
        x.protocols[x.np] = k;
        x.np += 1;
    }
};

/// At `<`: what it says is added to `x`.
fn angles(p: *Parser, x: *Angles) Error!void {
    const u = p.u;
    try p.expect(.less);
    const saved = p.greater_closes;
    defer p.greater_closes = saved;
    p.greater_closes = true;
    while (true) {
        const alone = p.at(.ident) and (p.peek(1) == .comma or p.peek(1) == .greater);
        const k = if (alone) objc.protocolNamed(u, p.token().sym) else null;
        if (k) |i| {
            try x.protocol(i);
            p.next();
        } else {
            if (alone and !try decls.atType(p)) return p.failAt(p.loc(), "there is no protocol '{s}'", p.token().sym);
            const t = try decls.typeId(p);
            if (!objc.isObject(u, t)) return p.fail("only types of objects can stand here");
            if (x.na == x.args.len) return error.NoSpace;
            x.args[x.na] = t.raw();
            x.na += 1;
        }
        if (!p.eat(.comma)) break;
    }
    return p.expect(.greater);
}

/// At `<` behind the type `t`: `id<P>`, `NSArray<NSString *>`, `Foo<P>`.
pub fn angled(p: *Parser, t: Type) Error!Type {
    const u = p.u;
    const pointer = u.types.kind(t) == .pointer;
    const of = if (pointer) u.types.pointee(t) else t;
    const x = objc.info(u, of) orelse return t;
    switch (x.what) {
        .class => if (pointer) return t,
        .id, .meta => {},
        else => return t,
    }
    var a: Angles = .{};
    for (u.list(x.protocols)) |k| try a.protocol(k);
    for (u.list(x.args)) |k| {
        if (a.na == a.args.len) return error.NoSpace;
        a.args[a.na] = k;
        a.na += 1;
    }
    while (p.at(.less)) try angles(p, &a);
    if (x.what != .class and a.na != 0) return p.fail("only protocols can stand behind 'id' and 'Class'");
    const v = try objc.variant(u, objc.plain(u, x).decl, a.protocols[0..a.np], a.args[0..a.na]);
    var r = u.decl(v).ty;
    if (pointer) r = try u.types.pointer(r);
    return u.types.withCv(r, t.is_const, t.is_volatile);
}

/// `<P, Q>` of a declaration: a list of protocols.
fn protocolList(p: *Parser) Error!u32 {
    var a: Angles = .{};
    if (!p.eat(.less)) return none;
    while (true) {
        const where = p.loc();
        const name = try identifier(p, "the name of a protocol is expected here");
        try a.protocol(objc.protocolNamed(p.u, name) orelse return p.failAt(where, "there is no protocol '{s}'", name));
        if (!p.eat(.comma)) break;
    }
    try p.expect(.greater);
    return p.u.makeList(a.protocols[0..a.np]);
}

/// `<__covariant T : NSObject *, U>` of a class: its type parameters, visible in its scope.
fn typeParameters(p: *Parser, d: u32) Error!void {
    const u = p.u;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    const x = objc.infoOf(u, d).?;
    const known = x.params != none;
    const inner = u.decl(d).inner;
    try p.expect(.less);
    const saved = p.greater_closes;
    defer p.greater_closes = saved;
    p.greater_closes = true;
    var i: u32 = 0;
    while (true) : (i += 1) {
        if (atWord(p, "__covariant") or atWord(p, "__contravariant")) p.next();
        const name = try identifier(p, "the name of a type parameter is expected here");
        var bound = try objc.idType(u);
        if (p.eat(.colon)) bound = try decls.typeId(p);
        if (!objc.isObject(u, bound)) return p.fail("a type parameter stands for objects");
        // A category may name them otherwise.
        const c = if (known) (if (i < u.list(x.params).len) u.list(x.params)[i] else return p.fail("the class has fewer type parameters")) else blk: {
            const c = try objc.special(u, u.text(name), .param);
            const y = objc.infoOf(u, c).?;
            y.super = d;
            y.index = i;
            y.bound = bound;
            break :blk c;
        };
        _ = try u.stack.add(c);
        if (u.named(inner, name) == none) _ = try u.declare(.{ .kind = .alias, .name = name, .loc = p.loc(), .scope = inner, .ty = try u.types.pointer(u.decl(c).ty) });
        if (!p.eat(.comma)) break;
    }
    try p.expect(.greater);
    if (!known) x.params = try u.makeList(u.stack.from(mark));
}
/// At `<` behind the name of a class: whether type parameters stand there, not protocols.
fn atTypeParameters(p: *Parser) Error!bool {
    const m = p.mark();
    defer p.back(m);
    var i: u32 = 1;
    while (true) : (i += 1) switch (p.peek(i)) {
        .greater, .eof, .semi => break,
        .colon => return true,
        else => if (std.mem.startsWith(u8, wordAt(p, i), "__co")) return true,
    };
    if (!try p.skipAngles()) return p.fail("'>' is missing");
    return p.at(.colon) or p.at(.l_paren);
}

// ---- directives ----

/// At `@` outside of functions. `a`: attributes in front of it.
pub fn directive(p: *Parser, a: *const decls.Attributes) Error!void {
    const u = p.u;
    if (!u.options.objc) return p.fail("'@' has no meaning outside of Objective-C");
    if (p.scope != Unit.global) return p.fail("this stands only outside of everything else");
    const Which = enum { class, interface, protocol, implementation, compatibility_alias, end };
    const which = std.meta.stringToEnum(Which, wordAt(p, 1)) orelse return p.fail("this word means nothing behind '@' here");
    const where = p.loc();
    p.next();
    p.next();
    switch (which) {
        .class => {
            while (true) {
                const at = p.loc();
                const name = try identifier(p, "the name of a class is expected here");
                _ = try classFor(p, name, at);
                if (p.at(.less) and !try p.skipAngles()) return p.fail("'>' is missing");
                if (!p.eat(.comma)) break;
            }
            return p.expect(.semi);
        },
        .compatibility_alias => {
            const name = try identifier(p, "a name is expected here");
            const at = p.loc();
            const of = try identifier(p, "the name of a class is expected here");
            const d = objc.classNamed(u, of);
            if (d == none) return p.failAt(at, "there is no class '{s}'", of);
            _ = try u.declare(.{ .kind = .alias, .name = name, .loc = at, .scope = Unit.global, .ty = u.decl(d).ty });
            return p.expect(.semi);
        },
        .interface => return interface(p, a, where),
        .protocol => return protocol(p, a),
        .implementation => return implementation(p, where),
        .end => return p.failAt(where, "'@end' ends nothing", none),
    }
}

/// The class `name`, declared here if nobody has.
fn classFor(p: *Parser, name: Sym, where: u32) Error!u32 {
    const u = p.u;
    const old = objc.classNamed(u, name);
    if (old != none) return old;
    var d = u.named(Unit.global, name);
    while (d != none) : (d = u.decl(d).next) switch (u.decl(d).kind) {
        // Tags of C have names of their own.
        .class, .enumeration => if (!u.options.c) return p.failAt(where, "'{s}' is declared as something else", name),
        else => return p.failAt(where, "'{s}' is declared as something else", name),
    };
    const c = try objc.special(u, u.text(name), .class);
    u.decl(c).loc = where;
    _ = try u.declare(.{ .kind = .alias, .name = name, .loc = where, .scope = Unit.global, .ty = u.decl(c).ty });
    return c;
}

fn interface(p: *Parser, a: *const decls.Attributes, where: u32) Error!void {
    const u = p.u;
    const at = p.loc();
    const name = try identifier(p, "the name of a class is expected here");
    if (p.at(.l_paren) or (p.at(.less) and try categoryBehind(p))) return category(p, name, at);
    const d = try classFor(p, name, at);
    const x = objc.infoOf(u, d).?;
    if (x.defined) return p.failAt(at, "the class '{s}' has two interfaces", name);
    x.root = a.objc.root;
    x.exception = a.objc.exception;
    x.weak = a.objc.weak_import;
    x.hidden = a.visibility == .hidden;
    x.runtime_name = a.objc.runtime_name;
    const c = u.classOf(d);
    u.decl(d).loc = at;
    if (p.at(.less) and try atTypeParameters(p)) try typeParameters(p, d);
    c.bases = u.bases.len;
    if (p.eat(.colon)) {
        const from = p.loc();
        const above = try identifier(p, "the name of the class above is expected here");
        const s = objc.classNamed(u, above);
        if (s == none or !objc.infoOf(u, s).?.defined) return p.failAt(from, "the class above, '{s}', has no interface here", above);
        // The one behind `@compatibility_alias`.
        x.super = s;
        _ = try u.bases.add(.{ .class = s, .ty = u.decl(s).ty });
        c.nbases = 1;
        if (p.at(.less)) {
            var b: Angles = .{};
            const saved = p.scope;
            p.scope = u.decl(d).inner;
            defer p.scope = saved;
            const generic = objc.infoOf(u, s).?.params != none;
            try angles(p, &b);
            if (p.at(.less)) try angles(p, &b);
            if (b.na != 0 and !generic) return p.failAt(from, "the class '{s}' has no type parameters", above);
            x.super_args = try u.makeList(b.args[0..b.na]);
            x.members.protocols = try u.makeList(b.protocols[0..b.np]);
        }
    } else if (p.at(.less)) x.members.protocols = try protocolList(p);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    if (p.at(.l_brace)) try variables(p, d);
    const fields = u.stack.from(mark);
    c.fields = u.extra.len;
    c.nfields = @intCast(fields.len);
    _ = try u.extra.addAll(fields);
    u.stack.len = mark;
    c.standard_layout = true;
    c.complete = true;
    x.defined = true;
    return members(p, &x.members, d, where);
}
/// At `<`: `@interface NSArray<T> (More)`
fn categoryBehind(p: *Parser) Error!bool {
    const m = p.mark();
    defer p.back(m);
    if (!try p.skipAngles()) return p.fail("'>' is missing");
    return p.at(.l_paren);
}

/// The variables between the braces, on the stack.
fn variables(p: *Parser, d: u32) Error!void {
    const u = p.u;
    const mark = u.stack.len;
    try classes.instanceVariables(p, d);
    for (u.stack.from(mark)) |f| {
        const x = u.decl(f);
        if (x.kind != .field) return p.failAt(x.loc, "an unnamed structure among the variables of an object is not supported yet", none);
        if (u.types.isRef(x.ty)) return p.failAt(x.loc, "a variable of an object cannot be a reference", none);
        if (!x.init_tokens.empty()) return p.failAt(x.loc, "a variable of an object has no initializer", none);
        var t = x.ty;
        while (u.types.kind(t) == .array) {
            if (u.types.node(t).flags.unknown) return p.failAt(x.loc, "a variable of an object needs a size", none);
            t = u.types.node(t).a;
        }
        const c = u.classType(t) orelse continue;
        if (objc.infoOf(u, c) != null) return p.failAt(x.loc, "an object is only reached through a pointer: '*' is missing", none);
        const k = u.classOf(c);
        if (!u.options.c and !(k.trivial_copy and k.trivial_destructor and !k.has_user_constructor and !k.polymorphic)) return p.failAt(x.loc, "a variable of an object with a constructor or destructor is not supported yet", none);
    }
}
/// Adds the variables on the stack from `mark` to the class.
fn addVariables(p: *Parser, d: u32, mark: u32) Error!void {
    const u = p.u;
    const c = u.classOf(d);
    const more = u.stack.from(mark);
    if (more.len == 0) return;
    const first = u.extra.len;
    _ = try u.extra.addAll(u.fieldsOf(d));
    for (more, 0..) |f, i| u.fieldOf(f).index = c.nfields + @as(u32, @intCast(i));
    _ = try u.extra.addAll(more);
    c.fields = first;
    c.nfields += @intCast(more.len);
    c.laid_out = false;
    u.stack.len = mark;
}

/// Behind the name: `(Name) <P> { variables }`.
fn category(p: *Parser, class: Sym, at: u32) Error!void {
    const u = p.u;
    const d = objc.classNamed(u, class);
    if (d == none or !objc.infoOf(u, d).?.defined) return p.failAt(at, "the class '{s}' has no interface here", class);
    const x = objc.infoOf(u, d).?;
    if (p.at(.less)) try typeParameters(p, d);
    p.next();
    const name = if (p.at(.r_paren)) none else try identifier(p, "the name of a category is expected here");
    try p.expect(.r_paren);
    if (name == none and x.implementation != none) return p.failAt(at, "an extension stands in front of the implementation of its class", none);
    const i = try u.objc.categories.add(.{ .class = d, .name = name, .loc = at, .next = x.first_category });
    x.first_category = i;
    const c = u.objc.categories.at(i);
    if (p.at(.less)) c.members.protocols = try protocolList(p);
    if (p.at(.l_brace)) {
        if (name != none) return p.fail("a category has no variables");
        const mark = u.stack.len;
        try variables(p, d);
        try addVariables(p, d, mark);
    }
    return members(p, &c.members, d, at);
}

fn protocol(p: *Parser, a: *const decls.Attributes) Error!void {
    const u = p.u;
    const at = p.loc();
    const name = try identifier(p, "the name of a protocol is expected here");
    const i = try objc.protocolOf(u, name, at);
    if (p.at(.comma) or p.at(.semi)) {
        while (p.eat(.comma)) {
            const where = p.loc();
            _ = try objc.protocolOf(u, try identifier(p, "the name of a protocol is expected here"), where);
        }
        return p.expect(.semi);
    }
    const x = u.objc.protocols.at(i);
    // Only the first one counts.
    var second: objc.Members = .{};
    const to = if (x.defined) &second else &x.members;
    if (!x.defined) x.runtime_name = a.objc.runtime_name;
    if (p.at(.less)) to.protocols = try protocolList(p);
    try members(p, to, none, at);
    x.defined = true;
}

/// Methods and properties up to `@end`, of class `d` or of a protocol.
fn members(p: *Parser, to: *objc.Members, d: u32, where: u32) Error!void {
    const u = p.u;
    var optional = false;
    while (true) switch (p.kind()) {
        .eof => return p.failAt(where, "'@end' is missing", none),
        .plus, .minus => {
            var h: Head = .{};
            const m = try head(p, d, optional, &h);
            _ = try u.objc.addMethod(to, m);
            try p.expect(.semi);
        },
        .at => {
            const w = wordAt(p, 1);
            if (eql(u8, w, "end")) {
                p.next();
                p.next();
                return;
            }
            const is_optional = eql(u8, w, "optional");
            if (is_optional or eql(u8, w, "required")) {
                if (d != none) return p.fail("this stands only in a protocol");
                optional = is_optional;
                p.next();
                p.next();
            } else if (eql(u8, w, "property")) {
                p.next();
                p.next();
                try property(p, to, d, optional);
            } else return p.fail("this word means nothing behind '@' here");
        },
        else => try decls.declaration(p),
    };
}

// ---- methods ----

/// The parameters of a method that is being read.
pub const Head = struct {
    names: [128]Sym = undefined,
    types: [128]Type = undefined,
    locs: [128]u32 = undefined,
    marks: [128]objc.Marks = undefined,
    n: usize = 0,
};

/// At `-` or `+`: the method up to its `;` or `{`.
fn head(p: *Parser, d: u32, optional: bool, h: *Head) Error!objc.Method {
    const u = p.u;
    const where = p.loc();
    // Its types see the type parameters of the class.
    const saved = p.scope;
    defer p.scope = saved;
    if (d != none) p.scope = u.decl(d).inner;
    const of_class = p.at(.plus);
    p.next();
    var masks: [129]u32 = undefined;
    masks[0] = 0;
    var a: decls.Attributes = .{};
    const result = if (p.at(.l_paren)) try methodType(p, &masks[0]) else try objc.idType(u);
    if (u.types.kind(result) == .array or u.types.kind(result) == .func) return p.failAt(where, "a method cannot return an array or a function", none);
    try decls.attributes(p, &a);
    var selector: Text = .{};
    if (!atPart(p) and !p.at(.colon)) return p.fail("the name of a method is expected here");
    if (atPart(p)) {
        try selector.put(wordAt(p, 0));
        p.next();
    }
    var variadic = false;
    while (p.at(.colon)) {
        try selector.put(":");
        p.next();
        if (h.n == h.names.len) return error.NoSpace;
        masks[h.n + 1] = 0;
        p.strong_said = false;
        var t = if (p.at(.l_paren)) try methodType(p, &masks[h.n + 1]) else try objc.idType(u);
        switch (u.types.kind(t)) {
            .array => t = try u.types.pointer(u.types.node(t).a),
            .func => t = try u.types.pointer(t),
            .void => return p.fail("a parameter cannot be void"),
            .pointer => t = try outParameter(p, t),
            else => {},
        }
        var b: decls.Attributes = .{};
        try decls.attributes(p, &b);
        h.types[h.n] = t;
        h.locs[h.n] = p.loc();
        h.marks[h.n] = b.objc;
        h.names[h.n] = try identifier(p, "the name of a parameter is expected here");
        h.n += 1;
        if (p.eat(.comma)) {
            if (!p.eat(.ellipsis)) return p.unsupported("parameters of a method behind a ',' are not supported");
            variadic = true;
            break;
        }
        if (atPart(p) and !p.at(.kw___attribute__)) {
            try selector.put(wordAt(p, 0));
            p.next();
            if (!p.at(.colon)) return p.fail("':' is expected here");
        }
    }
    try decls.attributes(p, &a);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    for (h.types[0..h.n]) |t| _ = try u.stack.add(t.raw());
    var m: objc.Method = .{
        .selector = try u.symbols.intern(selector.slice()),
        .loc = where,
        .class_method = of_class,
        .optional = optional,
        .variadic = variadic,
        .returns_retained = a.objc.returns_retained,
        .returns_unretained = a.objc.returns_unretained,
        .consumes_self = a.objc.consumes_self,
        .family = a.objc.family,
        .result = result,
        .params = try u.makeList(u.stack.from(mark)),
        .owner = d,
    };
    for (masks[0 .. h.n + 1]) |x| if (x != 0) {
        m.qualifiers = try u.makeList(masks[0 .. h.n + 1]);
        break;
    };
    return m;
}

/// `(in nullable T)`
fn methodType(p: *Parser, mask: *u32) Error!Type {
    p.next();
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    words: while (true) {
        const w = wordAt(p, 0);
        // In the order of `qualifier_letters`.
        for ([_][]const u8{ "in", "inout", "out", "bycopy", "byref", "oneway" }, 0..) |x, i| if (eql(u8, w, x)) {
            mask.* |= @as(u32, 1) << @intCast(i);
            p.next();
            continue :words;
        };
        if (!isNullability(w)) break;
        p.next();
    }
    // `(in)`: of type id.
    const t = if (p.at(.r_paren)) try objc.idType(p.u) else try decls.typeId(p);
    try p.expect(.r_paren);
    return t;
}
fn isNullability(w: []const u8) bool {
    for ([_][]const u8{ "nullable", "nonnull", "null_unspecified", "null_resettable" }) |x| if (eql(u8, w, x)) return true;
    return false;
}

// ---- properties ----

fn property(p: *Parser, to: *objc.Members, d: u32, optional: bool) Error!void {
    const u = p.u;
    const saved = p.scope;
    defer p.scope = saved;
    if (d != none) p.scope = u.decl(d).inner;
    var x: objc.Property = .{ .name = none, .ty = types.no_type, .loc = p.loc(), .getter = none, .setter = none, .optional = optional };
    var said = false;
    var writable = false;
    if (p.eat(.l_paren)) while (!p.eat(.r_paren)) {
        if (p.eat(.comma)) continue;
        const Word = enum { getter, setter, readonly, readwrite, assign, retain, strong, copy, weak, unsafe_unretained, nonatomic, atomic, class, direct };
        const w = wordAt(p, 0);
        if (isNullability(w)) {
            p.next();
            continue;
        }
        const word = std.meta.stringToEnum(Word, w) orelse return p.fail("this word says nothing about a property");
        p.next();
        switch (word) {
            .getter, .setter => {
                try p.expect(.equal);
                var s: Text = .{};
                if (!atPart(p)) return p.fail("the name of a method is expected here");
                while (atPart(p)) {
                    try s.put(wordAt(p, 0));
                    p.next();
                    if (!p.at(.colon)) break;
                    try s.put(":");
                    p.next();
                }
                const y = try u.symbols.intern(s.slice());
                const colons = std.mem.count(u8, s.slice(), ":");
                if (colons != @intFromBool(word == .setter)) return p.fail("this method has the wrong number of parameters for a property");
                if (word == .getter) {
                    x.getter = y;
                    x.own_getter = true;
                } else {
                    x.setter = y;
                    x.own_setter = true;
                }
            },
            .readonly => x.read_only = true,
            .readwrite => writable = true,
            .assign, .unsafe_unretained => {
                x.memory = if (word == .assign) .assign else .unsafe;
                said = true;
            },
            .retain, .strong => {
                x.memory = .retain;
                said = true;
            },
            .copy => {
                x.memory = .copy;
                said = true;
            },
            .weak => {
                x.memory = .weak;
                said = true;
            },
            .nonatomic => x.nonatomic = true,
            .atomic => {},
            .class => x.class_property = true,
            .direct => return p.fail("properties that are called directly (direct) are not supported yet"),
        }
    };
    if (writable and x.read_only) return p.fail("a property is not 'readonly' and 'readwrite' at once");
    const s = try decls.specifiers(p, false);
    if (s.ty == types.no_type) return p.fail("the type of a property is expected here");
    while (true) {
        const e = try decls.declarator(p, s.ty, .named);
        var a = s.attributes;
        try decls.attributes(p, &a);
        var y = x;
        y.name = e.name.sym;
        y.loc = e.loc;
        y.ty = try decls.vectorType(p, &a, e.ty, e.loc);
        y.returns_retained = a.objc.returns_retained;
        y.returns_unretained = a.objc.returns_unretained;
        var known = said;
        if (y.ty.own != .strong) {
            // `@property __weak id x;`
            const memory: objc.Property.Memory = if (y.ty.own == .weak) .weak else .unsafe;
            if (said and !(y.memory == memory or (memory == .unsafe and y.memory == .assign))) return p.failAt(y.loc, "the type of the property '{s}' names another owner than its attributes", y.name);
            if (!said) y.memory = memory;
            known = true;
            y.ty.own = .strong;
        }
        switch (u.types.kind(y.ty)) {
            .array, .func, .void => return p.failAt(y.loc, "the property '{s}' cannot have this type", y.name),
            else => {},
        }
        if (u.types.isRef(y.ty)) return p.failAt(y.loc, "the property '{s}' cannot have this type", y.name);
        try declareProperty(p, to, d, &y, known);
        if (!p.eat(.comma)) break;
    }
    return p.expect(.semi);
}

fn declareProperty(p: *Parser, to: *objc.Members, d: u32, from: *const objc.Property, said: bool) Error!void {
    const u = p.u;
    var x = from.*;
    const name = u.text(x.name);
    if (d != none and ownProperty(u, to, x.name, x.class_property)) return p.failAt(x.loc, "the property '{s}' is declared twice", x.name);
    if (!said and u.options.arc and objc.ownership(u, x.ty) != null) {
        x.memory = .retain;
        x.implied = true;
    }
    // An extension makes it writable and leaves the rest as the class says.
    const old = if (d == none) none else objc.propertyIn(u, &objc.infoOf(u, d).?.members, x.name, x.class_property);
    if (old != none) {
        const o = u.objc.properties.at(old);
        if (!said) {
            x.memory = o.memory;
            x.implied = o.implied;
        }
        if (!x.own_getter) {
            x.getter = o.getter;
            x.own_getter = o.own_getter;
        }
    }
    if (x.getter == none) x.getter = x.name;
    if (x.setter == none) {
        var s: Text = .{};
        try s.put("set");
        try s.put(&.{std.ascii.toUpper(name[0])});
        try s.put(name[1..]);
        try s.put(":");
        x.setter = try u.symbols.intern(s.slice());
    }
    if ((x.memory == .retain or x.memory == .copy or x.memory == .weak) and !objc.isObject(u, x.ty) and !isCounted(u, x.ty)) return p.failAt(x.loc, "the property '{s}' is no object that could be kept", x.name);
    _ = try u.objc.addProperty(to, x);
    if (ownMethod(u, to, x.getter, x.class_property) == none) {
        _ = try u.objc.addMethod(to, .{ .selector = x.getter, .loc = x.loc, .class_method = x.class_property, .optional = x.optional, .of_property = true, .returns_retained = x.returns_retained, .returns_unretained = x.returns_unretained, .result = x.ty.bare(), .params = try u.makeList(&.{}), .owner = d });
    }
    if (!x.read_only and ownMethod(u, to, x.setter, x.class_property) == none) {
        _ = try u.objc.addMethod(to, .{ .selector = x.setter, .loc = x.loc, .class_method = x.class_property, .optional = x.optional, .of_property = true, .result = .basic(.void), .params = try u.makeList(&.{x.ty.bare().raw()}), .owner = d });
    }
}
/// `@property (retain) __attribute__((NSObject)) CFStringRef s;`: a pointer that is an object too.
fn isCounted(u: *const Unit, ty: Type) bool {
    return u.types.kind(ty) == .pointer;
}

fn ownProperty(u: *const Unit, m: *const objc.Members, name: Sym, of_class: bool) bool {
    var i = m.first_property;
    while (i != none) : (i = u.objc.properties.at(i).next) if (u.objc.properties.at(i).name == name and u.objc.properties.at(i).class_property == of_class) return true;
    return false;
}

/// The method in `m` itself, not in its protocols.
fn ownMethod(u: *const Unit, m: *const objc.Members, selector: Sym, of_class: bool) u32 {
    var i = m.first_method;
    while (i != none) : (i = u.objc.methods.at(i).next) {
        const x = u.objc.methods.at(i);
        if (x.selector == selector and x.class_method == of_class) return i;
    }
    return none;
}

// ---- implementations ----

/// What `@synthesize` and `@dynamic` say, until `@end`.
const Said = struct {
    property: Sym,
    /// none: the property's name.
    variable: Sym,
    dynamic: bool,
    loc: u32,
};

fn implementation(p: *Parser, where: u32) Error!void {
    const u = p.u;
    const at = p.loc();
    const name = try identifier(p, "the name of a class is expected here");
    const d = objc.classNamed(u, name);
    if (d == none or !objc.infoOf(u, d).?.defined) return p.failAt(at, "the class '{s}' has no interface here", name);
    const x = objc.infoOf(u, d).?;
    var k: u32 = none;
    if (p.eat(.l_paren)) {
        const c = try identifier(p, "the name of a category is expected here");
        try p.expect(.r_paren);
        k = x.first_category;
        while (k != none and u.objc.categories.at(k).name != c) k = u.objc.categories.at(k).next;
        // One that nobody declared is possible.
        if (k == none) {
            k = try u.objc.categories.add(.{ .class = d, .name = c, .loc = at, .next = x.first_category });
            x.first_category = k;
        }
        if (u.objc.categories.at(k).implementation != none) return p.failAt(at, "the category '{s}' is implemented twice", c);
    } else {
        if (x.implementation != none) return p.failAt(at, "the class '{s}' is implemented twice", name);
        if (p.eat(.colon)) {
            const s = try identifier(p, "the name of the class above is expected here");
            if (objc.classNamed(u, s) != x.super) return p.failAt(at, "the interface names another class above", none);
        }
        if (x.super == none and !x.root) u.log.note(.warning, at, "the class '{s}' has no class above it", name);
        if (p.at(.l_brace)) {
            const mark = u.stack.len;
            try variables(p, d);
            try addVariables(p, d, mark);
        }
    }
    const n = try u.objc.implementations.add(.{ .class = d, .category = k, .loc = where });
    if (k == none) x.implementation = n else u.objc.categories.at(k).implementation = n;
    const to = &u.objc.implementations.at(n).members;
    const late = p.late.len;
    defer p.late.len = late;
    p.aside = true;
    defer p.aside = false;
    var said: [512]Said = undefined;
    var ns: usize = 0;
    while (true) switch (p.kind()) {
        .eof => return p.failAt(where, "'@end' is missing", none),
        .plus, .minus => try define(p, n, to),
        .at => {
            const w = wordAt(p, 1);
            const dynamic = eql(u8, w, "dynamic");
            if (eql(u8, w, "end")) break;
            if (!dynamic and !eql(u8, w, "synthesize")) return p.fail("this word means nothing behind '@' here");
            p.next();
            p.next();
            // `@dynamic (class) x;`
            if (dynamic and p.at(.l_paren)) try p.skipBalanced();
            while (true) {
                if (ns == said.len) return error.NoSpace;
                const y = &said[ns];
                y.* = .{ .property = none, .variable = none, .dynamic = dynamic, .loc = p.loc() };
                y.property = try identifier(p, "the name of a property is expected here");
                if (!dynamic and p.eat(.equal)) y.variable = try identifier(p, "the name of a variable is expected here");
                ns += 1;
                if (!p.eat(.comma)) break;
            }
            try p.expect(.semi);
        },
        else => try decls.declaration(p),
    };
    p.aside = false;
    p.next();
    p.next();
    const end = p.pos;
    try properties(p, n, to, said[0..ns]);
    u.objc.implementations.at(n).ended = true;
    // Now the bodies: an error in one says nothing about the next.
    var i = late;
    while (i < p.late.len) : (i += 1) {
        const l = p.late.at(i).*;
        if (l.kind != .body or p.u.log.quiet != 0) continue;
        stmts.functionBody(p, l.decl) catch |e| {
            if (e == error.NoSpace) return e;
        };
    }
    p.pos = end;
}

/// A method with its body, which is put aside.
fn define(p: *Parser, n: u32, to: *objc.Members) Error!void {
    const u = p.u;
    var h: Head = .{};
    const d = u.objc.implementations.at(n).class;
    const m = try head(p, d, false, &h);
    _ = p.eat(.semi);
    if (!p.at(.l_brace)) return p.fail("the body of the method is expected here");
    if (ownMethod(u, to, m.selector, m.class_method) != none) return p.failAt(m.loc, "the method '{s}' is implemented twice", m.selector);
    var whole = m;
    const told = objc.findMethod(u, d, m.selector, m.class_method);
    if (told != none) {
        // What its declaration says about ownership counts here as well.
        const x = u.objc.methods.at(told);
        whole.returns_retained = m.returns_retained or x.returns_retained;
        whole.returns_unretained = m.returns_unretained or x.returns_unretained;
        whole.consumes_self = m.consumes_self or x.consumes_self;
        if (m.family == null) whole.family = x.family;
    }
    const i = try u.objc.addMethod(to, whole);
    const f = try functionFor(p, n, i, &h);
    const start = p.pos;
    try p.skipBalanced();
    u.funcOf(f).body_tokens = .{ .start = start, .end = p.pos };
    _ = try p.late.add(.{ .kind = .body, .decl = f });
}

/// The function of method `i` in implementation `n`: `self` and `_cmd` come first.
fn functionFor(p: *Parser, n: u32, i: u32, h: *const Head) Error!u32 {
    const u = p.u;
    const im = u.objc.implementations.at(n).*;
    const m = u.objc.methods.at(i);
    const own = if (m.class_method) try objc.classPointer(u) else try u.types.pointer(u.decl(im.class).ty);
    const scope = try u.newScope(.params, u.decl(im.class).inner, none);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    var ts: [130]Type = undefined;
    ts[0] = own;
    ts[1] = try objc.selectorType(u);
    for ([_][]const u8{ "self", "_cmd" }, ts[0..2], 0..) |s, t, k| {
        _ = try u.stack.add(try u.declare(.{ .kind = .parameter, .name = try u.symbols.intern(s), .loc = m.loc, .scope = scope, .ty = t, .a = @intCast(k) }));
    }
    for (h.names[0..h.n], h.types[0..h.n], h.locs[0..h.n], 2..) |s, t, at, k| {
        ts[k] = t;
        _ = try u.stack.add(try u.declare(.{ .kind = .parameter, .name = s, .loc = at, .scope = scope, .ty = t, .a = @intCast(k) }));
    }
    const own_result = m.result;
    // `instancetype` is an object of this class.
    const result = if (objc.pointee(u, own_result)) |r| (if (r.what == .instance) (if (m.class_method) try u.types.pointer(u.decl(im.class).ty) else own) else own_result) else own_result;
    const ty = try u.types.func(result, ts[0 .. h.n + 2], .{ .variadic = m.variadic });
    var name: Text = .{};
    try name.put(&.{ 1, if (m.class_method) '+' else '-', '[' });
    try name.put(u.text(u.decl(im.class).name));
    if (im.category != none) {
        try name.put("(");
        try name.put(u.text(u.objc.categories.at(im.category).name));
        try name.put(")");
    }
    try name.put(" ");
    try name.put(u.text(m.selector));
    try name.put("]");
    const list = try u.makeList(u.stack.from(mark));
    const f = try u.newFunction(.{
        .kind = .function,
        .name = try u.symbols.intern(name.slice()[1..]),
        .loc = m.loc,
        .scope = Unit.global,
        .ty = ty,
        .flags = .{ .static = true, .internal = true, .c_linkage = true, .defined = true },
        .asm_name = try u.symbols.intern(name.slice()),
    }, .{ .method = i });
    try decls.adoptParameters(p, f, .{ .params = list, .scope = scope }, false);
    u.objc.methods.at(i).function = f;
    return f;
}

/// `functionBody` is about to read the method `f`: its class is known then.
pub fn enterMethod(p: *Parser, f: u32) Error!void {
    const u = p.u;
    const m = u.objc.methods.at(u.funcOf(f).method);
    if (!m.class_method) p.this_type = try u.types.pointer(u.decl(m.owner).ty);
}
/// The method that contains what is being read, through blocks too; none.
pub fn methodAround(p: *const Parser) u32 {
    const u = p.u;
    var s = p.scope;
    while (s != none) : (s = u.scope(s).parent) {
        const x = u.scope(s);
        if (x.kind != .function or x.decl == none or u.decl(x.decl).kind != .function) continue;
        const m = u.funcOf(x.decl).method;
        if (m != none) return m;
    }
    return none;
}

// ---- synthesized properties ----

/// Finds what holds each property of the class, and makes the methods that nobody wrote.
fn properties(p: *Parser, n: u32, to: *objc.Members, said: []const Said) Error!void {
    const u = p.u;
    const im = u.objc.implementations.at(n).*;
    for (said) |*s| {
        const found = objc.findProperty(u, im.class, s.property, false);
        const other = if (found == none) objc.findProperty(u, im.class, s.property, true) else none;
        if (found == none and other == none) return p.failAt(s.loc, "the class has no property '{s}'", s.property);
        if (s.dynamic) continue;
        if (im.category != none) return p.failAt(s.loc, "a category cannot synthesize a property", none);
        if (found == none) return p.failAt(s.loc, "a property of the class itself cannot be synthesized", none);
    }
    if (im.category != none) return;
    const x = objc.infoOf(u, im.class).?;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    // First the variables, so that offsets are only asked for when all are there.
    try each(p, n, to, said, &x.members, mark, false);
    var k = x.first_category;
    while (k != none) : (k = u.objc.categories.at(k).next) if (u.objc.categories.at(k).name == none) try each(p, n, to, said, &u.objc.categories.at(k).members, mark, false);
    // Named by `@synthesize`, though a protocol declares it.
    for (said) |*s| {
        if (s.dynamic or inClass(u, x, s.property)) continue;
        try synthesize(p, n, objc.findProperty(u, im.class, s.property, false), s.variable, s.loc, mark);
    }
    try addVariables(p, im.class, mark);
    try each(p, n, to, said, &x.members, mark, true);
    k = x.first_category;
    while (k != none) : (k = u.objc.categories.at(k).next) if (u.objc.categories.at(k).name == none) try each(p, n, to, said, &u.objc.categories.at(k).members, mark, true);
    for (said) |*s| {
        if (s.dynamic or inClass(u, x, s.property)) continue;
        try accessors(p, n, to, objc.findProperty(u, im.class, s.property, false));
    }
    // The runtime calls this one when the object is gone.
    for (u.fieldsOf(im.class)) |f| if (objc.isManaged(u, u.decl(f).ty)) {
        const h: Head = .{};
        const m = try u.objc.addMethod(to, .{
            .selector = try u.symbols.intern(".cxx_destruct"),
            .loc = im.loc,
            .class_method = false,
            .made = true,
            .destroys = true,
            .result = .basic(.void),
            .params = try u.makeList(&.{}),
            .owner = im.class,
        });
        const g = try functionFor(p, n, m, &h);
        const b = try p.make(.{ .op = .compound, .b = try u.makeList(&.{}), .loc = im.loc });
        u.funcOf(g).body = b;
        break;
    };
}
fn inClass(u: *const Unit, x: *const objc.Interface, name: Sym) bool {
    if (ownProperty(u, &x.members, name, false)) return true;
    var k = x.first_category;
    while (k != none) : (k = u.objc.categories.at(k).next) if (u.objc.categories.at(k).name == none and ownProperty(u, &u.objc.categories.at(k).members, name, false)) return true;
    return false;
}
fn each(p: *Parser, n: u32, to: *objc.Members, said: []const Said, from: *const objc.Members, mark: u32, methods: bool) Error!void {
    const u = p.u;
    const im = u.objc.implementations.at(n).*;
    const x = objc.infoOf(u, im.class).?;
    var i = from.first_property;
    next: while (i != none) : (i = u.objc.properties.at(i).next) {
        const y = u.objc.properties.at(i);
        // The extension says more about the same one.
        if (objc.findProperty(u, im.class, y.name, y.class_property) != i) continue;
        var variable: Sym = none;
        var explicit = false;
        for (said) |*s| if (s.property == y.name) {
            if (s.dynamic) {
                y.dynamic = true;
                continue :next;
            }
            variable = s.variable;
            explicit = true;
        };
        if (y.class_property) continue;
        if (methods) {
            if (y.ivar != none) try accessors(p, n, to, i);
            continue;
        }
        if (!explicit) {
            // Written by hand, or done by the class above.
            const getter = ownMethod(u, to, y.getter, false) != none;
            if (getter and (y.read_only or ownMethod(u, to, y.setter, false) != none)) continue;
            if (x.super != none and objc.findProperty(u, x.super, y.name, false) != none) continue;
            var s: Text = .{};
            try s.put("_");
            try s.put(u.text(y.name));
            variable = try u.symbols.intern(s.slice());
        }
        try synthesize(p, n, i, variable, y.loc, mark);
    }
}

/// The variable of property `i`: one that is there, or a new one, which goes on the stack.
fn synthesize(p: *Parser, n: u32, i: u32, name: Sym, where: u32, mark: u32) Error!void {
    const u = p.u;
    const class = u.objc.implementations.at(n).class;
    const y = u.objc.properties.at(i);
    const own = if (name == none) y.name else name;
    var c = class;
    while (c != none) : (c = objc.infoOf(u, c).?.super) {
        var f = u.named(u.decl(c).inner, own);
        while (f != none and u.decl(f).kind != .field) f = u.decl(f).next;
        // What a class above synthesized is its own.
        if (f == none or (c != class and u.decl(f).flags.internal)) continue;
        const exact = u.decl(f).ty.sameBare(y.ty);
        const as_object = if (objc.fit(u, y.ty, u.decl(f).ty)) |k| k != .unrelated else false;
        if (!exact and !as_object) return p.failAt(where, "the variable '{s}' has another type than its property", own);
        if (objc.ownership(u, u.decl(f).ty)) |o| {
            const wanted: types.Own = switch (y.memory) {
                .weak => .weak,
                .assign, .unsafe => .unsafe,
                .retain, .copy => .strong,
            };
            if (y.implied and o != .autoreleasing) {
                y.memory = switch (o) {
                    .weak => .weak,
                    .unsafe => .unsafe,
                    else => .retain,
                };
            } else if (o != wanted) return p.failAt(where, "the variable '{s}' has another owner than its property", own);
        }
        if (u.fieldOf(f).is_bits) return p.failAt(where, "a property that is a bit-field is not supported yet", none);
        y.ivar = f;
        return;
    }
    if (u.classType(y.ty)) |k| {
        const z = u.classOf(k);
        if (!u.options.c and !(z.trivial_copy and z.trivial_destructor and !z.has_user_constructor)) return p.failAt(where, "a property with a constructor or destructor is not supported yet", none);
    }
    var ty = y.ty.bare();
    if (objc.isObject(u, ty)) switch (y.memory) {
        .weak => if (u.options.arc or u.options.weak) {
            ty.own = .weak;
        },
        .assign, .unsafe => if (u.options.arc) {
            ty.own = .unsafe;
        },
        .retain, .copy => {},
    };
    const f = try u.declare(.{ .kind = .field, .name = own, .loc = where, .scope = u.decl(class).inner, .ty = ty, .x = try u.fields.add(.{ .index = u.stack.len - mark }) });
    // Nobody else has it: a class below cannot name it.
    u.decl(f).flags.internal = true;
    _ = try u.stack.add(f);
    y.ivar = f;
}

/// The methods of property `i` that nobody wrote.
fn accessors(p: *Parser, n: u32, to: *objc.Members, i: u32) Error!void {
    const u = p.u;
    const y = u.objc.properties.at(i).*;
    const class = u.objc.implementations.at(n).class;
    if (y.ivar == none) return;
    for ([_]bool{ false, true }) |sets| {
        if (sets and y.read_only) break;
        const s = if (sets) y.setter else y.getter;
        if (ownMethod(u, to, s, false) != none) continue;
        var h: Head = .{};
        if (sets) {
            h.names[0] = try u.symbols.intern("value");
            h.types[0] = y.ty.bare();
            h.locs[0] = y.loc;
            h.n = 1;
        }
        const m = try u.objc.addMethod(to, .{
            .selector = s,
            .loc = y.loc,
            .class_method = false,
            .made = true,
            .returns_retained = !sets and y.returns_retained,
            .returns_unretained = !sets and y.returns_unretained,
            .result = if (sets) .basic(.void) else y.ty.bare(),
            .params = if (sets) try u.makeList(&.{y.ty.bare().raw()}) else try u.makeList(&.{}),
            .owner = class,
        });
        if (u.options.arc and !sets and !y.returns_retained and objc.gives(u, u.objc.methods.at(m))) return p.failAt(y.loc, "the name of the property '{s}' says that its getter gives a new object: ns_returns_not_retained", y.name);
        const f = try functionFor(p, n, m, &h);
        const saved = p.*;
        defer p.* = saved;
        p.enterScope(u.decl(f).inner);
        p.function = f;
        p.class = none;
        p.lambda = none;
        p.deduced = none;
        p.returns = none;
        try enterMethod(p, f);
        const b = try objc_expr.accessorBody(p, i, sets);
        u.funcOf(f).body = b;
    }
}

// ---- after an error ----

/// The declaration at the current token goes on to `@end`: steps over all of it.
pub fn skipWhole(p: *Parser) bool {
    if (!p.u.options.objc) return false;
    const start = p.pos;
    while (p.at(.kw___attribute__)) {
        p.next();
        p.skipBalanced() catch break;
    }
    const w = wordAt(p, 1);
    const forward = p.peek(3) == .comma or p.peek(3) == .semi;
    if (!p.at(.at) or !(eql(u8, w, "interface") or eql(u8, w, "implementation") or (eql(u8, w, "protocol") and !forward))) {
        p.pos = start;
        return false;
    }
    while (!p.at(.eof)) : (p.next()) if (p.at(.at) and eql(u8, wordAt(p, 1), "end")) {
        p.next();
        p.next();
        return true;
    };
    return true;
}
