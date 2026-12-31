//! @zpm/cxx: what Objective-C declares: classes, protocols, categories, methods and properties, and
//! how they are found. objc_decl.sig reads them, objc_expr.sig uses them, objc_data.sig writes them.
//!
//! `@interface Foo : Bar` is a class of the front end (`Class.objc` is its `Interface`): Bar is its
//! only base and the instance variables are its fields. The other things that an object pointer can
//! point to are classes too, which are never complete: `id`, `Class`, `SEL`, a class with protocols
//! or type arguments (`NSArray<NSString *>`, `id<P>`: a variant of the plain one, each once), the
//! type parameters of a class, and `instancetype`. `stand` puts the real types in the place of
//! the last two when a method is called.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const blocks = @import("blocks.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const List = base.List;
const Unit = unit.Unit;
const Parser = parser.Parser;
const Type = types.Type;

/// What attributes say about classes, methods and parameters.
pub const Marks = struct {
    root: bool = false,
    exception: bool = false,
    weak_import: bool = false,
    returns_retained: bool = false,
    returns_unretained: bool = false,
    consumes_self: bool = false,
    consumed: bool = false,
    /// `NSObject`: a pointer of C that is an object all the same.
    object: bool = false,
    runtime_name: Sym = none,
    /// `__weak` and so on.
    own: ?types.Own = null,
    /// `objc_method_family`
    family: ?Family = null,

    pub fn join(a: *Marks, b: *const Marks) void {
        inline for (.{ "root", "exception", "weak_import", "returns_retained", "returns_unretained", "consumes_self", "consumed", "object" }) |f| {
            @field(a, f) = @field(a, f) or @field(b, f);
        }
        if (b.runtime_name != none) a.runtime_name = b.runtime_name;
        if (b.own != null) a.own = b.own;
        if (b.family != null) a.family = b.family;
    }
};

/// What the name of a method says about its result: `newFoo` gives an object that the caller has to
/// release.
pub const Family = enum {
    none,
    alloc,
    copy,
    init,
    mutable_copy,
    new,
    self,
    retain,
    autorelease,

    pub fn of(selector: []const u8) Family {
        var s = selector;
        while (s.len != 0 and s[0] == '_') s = s[1..];
        if (std.mem.eql(u8, s, "self")) return .self;
        if (std.mem.eql(u8, s, "retain")) return .retain;
        if (std.mem.eql(u8, s, "autorelease")) return .autorelease;
        for ([_][]const u8{ "alloc", "copy", "init", "mutableCopy", "new" }, [_]Family{ .alloc, .copy, .init, .mutable_copy, .new }) |w, f| {
            // The part up to the first ':' decides.
            if (std.mem.startsWith(u8, s, w) and (s.len == w.len or !std.ascii.isLower(s[w.len]))) return f;
        }
        return .none;
    }
};

/// With ARC, in `value` of a call or a cast.
pub const Mark = struct {
    /// The object it gives has been retained for whoever uses it.
    pub const given: u64 = 1;
    /// It takes an object that has been retained for it.
    pub const take: u64 = 2;
    /// The address of a variable of the caller as that of one for a result: gen_arc.sig.
    pub const write_back: u64 = 3;
};

/// Methods and properties in the order of the text, and lists of protocols.
pub const Members = struct {
    first_method: u32 = none,
    last_method: u32 = none,
    first_property: u32 = none,
    last_property: u32 = none,
    /// A list of numbers of protocols.
    protocols: u32 = none,
};

pub const Interface = struct {
    decl: u32,
    what: What = .class,
    /// Its `@interface` was seen, not only `@class`.
    defined: bool = false,
    /// `objc_root_class`; `objc_exception`; hidden; `objc_subclassing_restricted` says nothing here.
    root: bool = false,
    exception: bool = false,
    hidden: bool = false,
    /// `weak_import`, or newer than the system it is made for.
    weak: bool = false,
    /// The class above and the type arguments it is given (raw types). Of a type parameter: the class
    /// that has it.
    super: u32 = none,
    super_args: u32 = none,
    members: Members = .{},
    /// Type parameters: a list of their classes.
    params: u32 = none,
    first_category: u32 = none,
    implementation: u32 = none,
    runtime_name: Sym = none,
    // Of a variant: the plain class, its protocols and arguments (raw types); the next variant.
    of: u32 = none,
    protocols: u32 = none,
    args: u32 = none,
    first_variant: u32 = none,
    next_variant: u32 = none,
    /// Of a type parameter: its number and what every argument is.
    index: u32 = 0,
    bound: Type = types.no_type,

    pub const What = enum(u8) { class, id, meta, selector, param, instance };
};

pub const Protocol = struct {
    name: Sym,
    loc: u32,
    defined: bool = false,
    runtime_name: Sym = none,
    members: Members = .{},
};

pub const Category = struct {
    class: u32,
    /// none: an extension.
    name: Sym,
    loc: u32,
    members: Members = .{},
    next: u32 = none,
    implementation: u32 = none,
};

pub const Method = struct {
    selector: Sym,
    loc: u32,
    class_method: bool,
    optional: bool = false,
    variadic: bool = false,
    /// Declared by a property.
    of_property: bool = false,
    /// Written by the compiler for one.
    made: bool = false,
    /// Attributes about ownership.
    returns_retained: bool = false,
    returns_unretained: bool = false,
    consumes_self: bool = false,
    direct: bool = false,
    /// `.cxx_destruct`: the variables of the object end.
    destroys: bool = false,
    family: ?Family = null,
    result: Type,
    /// A list of raw types; of `in`, `out` and so on: a list of masks, the result's first, or none.
    params: u32,
    qualifiers: u32 = none,
    /// The class it is written in, or none in a protocol.
    owner: u32 = none,
    /// Of one in an `@implementation`: the function.
    function: u32 = none,
    /// Of the same container; of the same selector.
    next: u32 = none,
    same: u32 = none,
};
/// `in`, `inout`, `out`, `bycopy`, `byref`, `oneway`.
pub const qualifier_letters = "nNoORV";

pub const Property = struct {
    name: Sym,
    ty: Type,
    loc: u32,
    getter: Sym,
    setter: Sym,
    /// The getter or setter has a name of its own.
    own_getter: bool = false,
    own_setter: bool = false,
    read_only: bool = false,
    nonatomic: bool = false,
    memory: Memory = .assign,
    /// ARC says so and not the program.
    implied: bool = false,
    class_property: bool = false,
    optional: bool = false,
    dynamic: bool = false,
    /// The attributes of its getter about ownership.
    returns_retained: bool = false,
    returns_unretained: bool = false,
    /// The field with its value once it is synthesized.
    ivar: u32 = none,
    next: u32 = none,

    pub const Memory = enum { assign, retain, copy, weak, unsafe };
};

pub const Implementation = struct {
    class: u32,
    category: u32 = none,
    loc: u32,
    members: Members = .{},
    /// `@dynamic` and `@synthesize`: a list of pairs (property of the class, field or none).
    ended: bool = false,
};

pub const Caps = struct {
    interfaces: u32 = 40_000,
    protocols: u32 = 10_000,
    categories: u32 = 20_000,
    methods: u32 = 200_000,
    properties: u32 = 100_000,
    implementations: u32 = 10_000,

    pub const small: Caps = .{ .interfaces = 300, .protocols = 100, .categories = 100, .methods = 1000, .properties = 300, .implementations = 100 };
};

/// All of a file. Without Objective-C it is empty.
pub const State = struct {
    interfaces: List(Interface),
    protocols: List(Protocol),
    categories: List(Category),
    methods: List(Method),
    properties: List(Property),
    implementations: List(Implementation),
    /// Selector to its newest method; a power of two.
    by_selector: []u32,
    // The classes of `id`, `Class`, `SEL` and `instancetype`.
    object: u32 = none,
    meta: u32 = none,
    selector: u32 = none,
    instance: u32 = none,

    pub fn init(a: *base.Arena, on: bool, c: Caps) Error!State {
        const k: Caps = if (on) c else .{ .interfaces = 0, .protocols = 0, .categories = 0, .methods = 0, .properties = 0, .implementations = 0 };
        var size: u32 = 1;
        while (size < 2 * @as(u64, k.methods)) size *= 2;
        return .{
            .interfaces = try .init(a, k.interfaces),
            .protocols = try .init(a, k.protocols),
            .categories = try .init(a, k.categories),
            .methods = try .init(a, k.methods),
            .properties = try .init(a, k.properties),
            .implementations = try .init(a, k.implementations),
            .by_selector = try a.fill(u32, size, none),
        };
    }

    fn slot(s: *const State, selector: Sym) *u32 {
        const mask: u32 = @intCast(s.by_selector.len - 1);
        var i = ((selector *% 0x9e3779b1) >> 7) & mask;
        while (s.by_selector[i] != none and s.methods.at(s.by_selector[i]).selector != selector) i = (i + 1) & mask;
        return &s.by_selector[i];
    }
    /// The newest method with this selector; the others follow by `same`.
    pub fn newest(s: *const State, selector: Sym) u32 {
        return if (s.methods.items.len == 0) none else s.slot(selector).*;
    }
    pub fn addMethod(s: *State, to: *Members, m: Method) Error!u32 {
        const i = try s.methods.add(m);
        const k = s.slot(m.selector);
        s.methods.at(i).same = k.*;
        k.* = i;
        if (to.last_method == none) to.first_method = i else s.methods.at(to.last_method).next = i;
        to.last_method = i;
        return i;
    }
    pub fn addProperty(s: *State, to: *Members, x: Property) Error!u32 {
        const i = try s.properties.add(x);
        if (to.last_property == none) to.first_property = i else s.properties.at(to.last_property).next = i;
        to.last_property = i;
        return i;
    }
};

// ---- types ----

/// The interface of class `d`; null for a class of C or C++.
pub fn infoOf(u: *const Unit, d: u32) ?*Interface {
    const i = u.classOf(d).objc;
    return if (i == none) null else u.objc.interfaces.at(i);
}
/// The same for the class that `ty` is.
pub fn info(u: *const Unit, ty: Type) ?*Interface {
    return infoOf(u, u.classType(ty) orelse return null);
}
/// What an object pointer points to: a class, `id`, `Class`, a type parameter, `instancetype`.
pub fn pointee(u: *const Unit, ty: Type) ?*Interface {
    if (u.types.kind(ty) != .pointer) return null;
    const x = info(u, u.types.pointee(ty)) orelse return null;
    return if (x.what == .selector) null else x;
}
/// Whether values of the type are objects of Objective-C: blocks are as well.
pub fn isObject(u: *const Unit, ty: Type) bool {
    return pointee(u, ty) != null or blocks.functionOf(u, ty) != null;
}
/// Who keeps the object in a variable of this type, or in the elements of an array; null when the
/// compiler does not count it. `Class` needs nobody.
pub fn ownership(u: *const Unit, ty: Type) ?types.Own {
    if (!u.options.arc and !u.options.weak) return null;
    const t = u.types.cvOf(ty);
    if (!u.options.arc and t.own != .weak) return null;
    if (blocks.functionOf(u, t) == null) {
        const x = pointee(u, t) orelse return null;
        if (x.what == .meta) return null;
    }
    return t.own;
}
pub fn isWeak(u: *const Unit, ty: Type) bool {
    return (ownership(u, ty) orelse .strong) == .weak;
}
/// Whether something happens when such a variable begins and ends.
pub fn isManaged(u: *const Unit, ty: Type) bool {
    const o = ownership(u, ty) orelse return false;
    return o == .strong or o == .weak;
}
/// Whether a pointer to an `a` cannot be one to a `b`: somebody else would count the object.
pub fn ownersDiffer(u: *const Unit, a: Type, b: Type) bool {
    const x = ownership(u, a) orelse return false;
    const y = ownership(u, b) orelse return false;
    if (x == y) return false;
    return x == .weak or y == .weak or !u.types.cvOf(b).is_const;
}
/// Whether the address of an `a` can be given where a function wants to leave a `b`: then a variable
/// of its own stands between the two.
pub fn writesBack(u: *const Unit, a: Type, b: Type) bool {
    if (!isManaged(u, a) or (ownership(u, b) orelse return false) != .autoreleasing) return false;
    if (u.types.kind(a) != .pointer or u.types.kind(b) != .pointer or b.is_const or a.is_const) return false;
    if (a.sameBare(b)) return true;
    return if (fit(u, a, b)) |k| k != .unrelated else false;
}
/// Whether the result of method `m` has been retained for the caller.
pub fn gives(u: *const Unit, m: *const Method) bool {
    if (!isObject(u, m.result) or m.returns_unretained) return false;
    if (m.returns_retained) return true;
    return switch (familyOf(u, m)) {
        .alloc, .copy, .mutable_copy, .new, .init => true,
        else => false,
    };
}
pub fn familyOf(u: *const Unit, m: *const Method) Family {
    const f = m.family orelse Family.of(u.text(m.selector));
    // Only a method of an object can begin it.
    return if (f == .init and (m.class_method or !isObject(u, m.result))) .none else f;
}
/// Whether method `m` takes over the object it is called for.
pub fn takesSelf(u: *const Unit, m: *const Method) bool {
    return !m.class_method and (m.consumes_self or familyOf(u, m) == .init);
}
pub fn isSelector(u: *const Unit, ty: Type) bool {
    if (u.types.kind(ty) != .pointer) return false;
    const x = info(u, u.types.pointee(ty)) orelse return false;
    return x.what == .selector;
}
/// The class itself, of a variant of it.
pub fn plain(u: *const Unit, x: *const Interface) *Interface {
    return if (x.of == none) u.objc.interfaces.at(u.classOf(x.decl).objc) else infoOf(u, x.of).?;
}

/// The class with this name, or none.
pub fn classNamed(u: *const Unit, name: Sym) u32 {
    var d = u.named(Unit.global, name);
    while (d != none) : (d = u.decl(d).next) {
        if (u.decl(d).kind != .alias) continue;
        const x = info(u, u.decl(d).ty) orelse continue;
        if (x.what == .class and x.of == none) return x.decl;
    }
    return none;
}

/// A class that is never complete.
pub fn special(u: *Unit, name: []const u8, what: Interface.What) Error!u32 {
    const c = try u.classes.add(.{ .decl = u.decls.len, .key = .@"struct" });
    const d = try u.declareUnnamed(.{ .kind = .class, .scope = Unit.global, .x = c, .name = try u.symbols.intern(name) });
    u.decl(d).ty = try u.types.record(d);
    u.decl(d).inner = try u.newScope(.class, Unit.global, d);
    u.decl(d).flags.c_linkage = true;
    u.classOf(d).objc = try u.objc.interfaces.add(.{ .decl = d, .what = what });
    return d;
}

/// `id`, `Class`, `SEL` and `instancetype`, which need no declaration.
pub fn declare(u: *Unit) Error!void {
    const s = &u.objc;
    s.object = try special(u, "objc_object", .id);
    s.meta = try special(u, "objc_class", .meta);
    s.selector = try special(u, "objc_selector", .selector);
    s.instance = try special(u, "instancetype", .instance);
    for ([_][]const u8{ "objc_object", "objc_class", "objc_selector" }, [_]u32{ s.object, s.meta, s.selector }) |n, d| try u.makeVisible(Unit.global, try u.symbols.intern(n), d);
    for ([_][]const u8{ "id", "Class", "SEL", "instancetype" }, [_]u32{ s.object, s.meta, s.selector, s.instance }) |n, d| {
        _ = try u.declare(.{ .kind = .alias, .name = try u.symbols.intern(n), .scope = Unit.global, .ty = try u.types.pointer(u.decl(d).ty) });
    }
}
pub fn idType(u: *Unit) Error!Type {
    return u.types.pointer(u.decl(u.objc.object).ty);
}
pub fn classPointer(u: *Unit) Error!Type {
    return u.types.pointer(u.decl(u.objc.meta).ty);
}
pub fn selectorType(u: *Unit) Error!Type {
    return u.types.pointer(u.decl(u.objc.selector).ty);
}

/// The class `d` with these protocols (numbers) and type arguments (raw types).
pub fn variant(u: *Unit, d: u32, protocols: []const u32, args: []const u32) Error!u32 {
    if (protocols.len == 0 and args.len == 0) return d;
    const x = infoOf(u, d).?;
    var i = x.first_variant;
    while (i != none) : (i = u.objc.interfaces.at(i).next_variant) {
        const y = u.objc.interfaces.at(i);
        if (std.mem.eql(u32, u.list(y.protocols), protocols) and std.mem.eql(u32, u.list(y.args), args)) return y.decl;
    }
    const v = try special(u, u.text(u.decl(d).name), x.what);
    const y = infoOf(u, v).?;
    y.of = d;
    y.protocols = try u.makeList(protocols);
    y.args = try u.makeList(args);
    y.next_variant = x.first_variant;
    x.first_variant = u.classOf(v).objc;
    return v;
}

/// `ty` of a declaration in a class as it is for a receiver: type parameters become the arguments of
/// `receiver`, or what they are at least; `instancetype` becomes `own`.
pub fn stand(p: *Parser, ty: Type, receiver: ?*const Interface, own: Type) Error!Type {
    const u = p.u;
    const t = &u.types;
    if (t.kind(ty) != .pointer) return ty;
    if (blocks.functionOf(u, ty)) |f| {
        const n = t.params_of(f).len;
        const mark = u.stack.len;
        defer u.stack.len = mark;
        const result = try stand(p, t.node(f).a, receiver, own);
        for (0..n) |i| _ = try u.stack.add((try stand(p, t.params_of(f)[i], receiver, own)).raw());
        var list: [64]Type = undefined;
        if (n > list.len) return error.NoSpace;
        for (u.stack.from(mark), list[0..n]) |r, *to| to.* = .of(r);
        return keepCv(try blocks.pointerTo(p, try t.func(result, list[0..n], t.funcInfo(f))), ty);
    }
    const to = info(u, t.pointee(ty)) orelse {
        // `ObjectType __unsafe_unretained *`
        const inner = try stand(p, t.pointee(ty), receiver, own);
        return if (inner == t.pointee(ty)) ty else keepCv(try t.pointer(inner), ty);
    };
    switch (to.what) {
        .instance => return keepCv(own, ty),
        .param => {
            // The class above may have it: what this one gives it counts then.
            var r: ?*const Interface = receiver;
            while (r) |x| {
                if (x.what != .class) break;
                if (plain(u, x).decl == to.super) {
                    const args = u.list(x.args);
                    if (to.index < args.len) return keepCv(.of(args[to.index]), ty);
                    break;
                }
                r = try above(p, x);
            }
            return keepCv(to.bound, ty);
        },
        else => {},
    }
    if (to.args == none or u.list(to.args).len == 0) return ty;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    const n = u.list(to.args).len;
    for (0..n) |i| _ = try u.stack.add((try stand(p, .of(u.list(to.args)[i]), receiver, own)).raw());
    var protocols: [64]u32 = undefined;
    const from = u.list(to.protocols);
    if (from.len > protocols.len) return error.NoSpace;
    @memcpy(protocols[0..from.len], from);
    const v = try variant(u, to.of, protocols[0..from.len], u.stack.from(mark));
    return keepCv(try t.pointer(u.decl(v).ty), ty);
}
/// The class above that of `x`, with the arguments that it has for `x`.
fn above(p: *Parser, x: *const Interface) Error!?*const Interface {
    const u = p.u;
    const own = plain(u, x);
    if (own.super == none) return null;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    for (0..u.list(own.super_args).len) |i| _ = try u.stack.add((try stand(p, .of(u.list(own.super_args)[i]), x, .basic(.void))).raw());
    return infoOf(u, try variant(u, own.super, &.{}, u.stack.from(mark)));
}
fn keepCv(x: Type, from: Type) Type {
    var y = x;
    y.is_const = y.is_const or from.is_const;
    y.is_volatile = y.is_volatile or from.is_volatile;
    if (from.own != .strong) y.own = from.own;
    return y;
}

// ---- finding ----

pub fn protocolNamed(u: *const Unit, name: Sym) ?u32 {
    var i = u.objc.protocols.len;
    while (i > 0) {
        i -= 1;
        if (u.objc.protocols.at(i).name == name) return i;
    }
    return null;
}
pub fn protocolOf(u: *Unit, name: Sym, loc: u32) Error!u32 {
    return protocolNamed(u, name) orelse u.objc.protocols.add(.{ .name = name, .loc = loc });
}

pub fn methodIn(u: *const Unit, m: *const Members, selector: Sym, of_class: bool) u32 {
    var i = m.first_method;
    while (i != none) : (i = u.objc.methods.at(i).next) {
        const x = u.objc.methods.at(i);
        if (x.selector == selector and x.class_method == of_class) return i;
    }
    return methodInProtocols(u, u.list(m.protocols), selector, of_class);
}
pub fn methodInProtocols(u: *const Unit, list: []const u32, selector: Sym, of_class: bool) u32 {
    for (list) |k| {
        const i = methodIn(u, &u.objc.protocols.at(k).members, selector, of_class);
        if (i != none) return i;
    }
    return none;
}
/// The method that a message to an object of class `d`, or to the class itself, calls; none.
/// A class answers to the instance methods of the root class too.
pub fn findMethod(u: *const Unit, d: u32, selector: Sym, of_class: bool) u32 {
    // Most names are in few places: the chain of the selector says at once when there is none.
    if (u.objc.newest(selector) == none) return none;
    var c = d;
    var root = d;
    while (c != none) {
        const x = infoOf(u, c).?;
        const own = plain(u, x);
        var i = methodInProtocols(u, u.list(x.protocols), selector, of_class);
        if (i == none) i = methodIn(u, &own.members, selector, of_class);
        var k = own.first_category;
        while (i == none and k != none) : (k = u.objc.categories.at(k).next) i = methodIn(u, &u.objc.categories.at(k).members, selector, of_class);
        if (i == none and own.implementation != none) i = methodIn(u, &u.objc.implementations.at(own.implementation).members, selector, of_class);
        if (i != none) return i;
        root = c;
        c = own.super;
    }
    return if (of_class) findMethod(u, root, selector, false) else none;
}

pub fn propertyIn(u: *const Unit, m: *const Members, name: Sym, of_class: bool) u32 {
    var i = m.first_property;
    while (i != none) : (i = u.objc.properties.at(i).next) {
        const x = u.objc.properties.at(i);
        if (x.name == name and x.class_property == of_class) return i;
    }
    return propertyInProtocols(u, u.list(m.protocols), name, of_class);
}
pub fn propertyInProtocols(u: *const Unit, list: []const u32, name: Sym, of_class: bool) u32 {
    for (list) |k| {
        const i = propertyIn(u, &u.objc.protocols.at(k).members, name, of_class);
        if (i != none) return i;
    }
    return none;
}
/// The property `name` of class `d` or of what it inherits. An extension may have made it writable:
/// that one is preferred.
pub fn findProperty(u: *const Unit, d: u32, name: Sym, of_class: bool) u32 {
    var c = d;
    while (c != none) {
        const x = infoOf(u, c).?;
        const own = plain(u, x);
        var k = own.first_category;
        var in_category: u32 = none;
        while (k != none) : (k = u.objc.categories.at(k).next) {
            const i = propertyIn(u, &u.objc.categories.at(k).members, name, of_class);
            if (i == none) continue;
            if (u.objc.categories.at(k).name == none) return i;
            in_category = i;
        }
        var i = propertyIn(u, &own.members, name, of_class);
        if (i == none) i = in_category;
        if (i == none) i = propertyInProtocols(u, u.list(x.protocols), name, of_class);
        if (i != none) return i;
        c = own.super;
    }
    return none;
}

/// Whether class `d` is `of` or inherits from it.
pub fn inherits(u: *const Unit, d: u32, of: u32) bool {
    var c = d;
    while (c != none) : (c = plain(u, infoOf(u, c).?).super) if (plain(u, infoOf(u, c).?).decl == of) return true;
    return false;
}
fn listHas(u: *const Unit, list: []const u32, protocol: u32) bool {
    for (list) |k| if (k == protocol or listHas(u, u.list(u.objc.protocols.at(k).members.protocols), protocol)) return true;
    return false;
}
/// Whether objects of `x` say that they have what `protocol` asks for.
pub fn conforms(u: *const Unit, x: *const Interface, protocol: u32) bool {
    if (listHas(u, u.list(x.protocols), protocol)) return true;
    if (x.what != .class) return false;
    var c = x.decl;
    while (c != none) {
        const y = infoOf(u, c).?;
        const own = plain(u, y);
        if (listHas(u, u.list(y.protocols), protocol) or listHas(u, u.list(own.members.protocols), protocol)) return true;
        var k = own.first_category;
        while (k != none) : (k = u.objc.categories.at(k).next) if (listHas(u, u.list(u.objc.categories.at(k).members.protocols), protocol)) return true;
        c = own.super;
    }
    return false;
}

/// The name in the object file.
pub fn runtimeName(u: *const Unit, x: *const Interface) []const u8 {
    const y = plain(u, x);
    return u.text(if (y.runtime_name != none) y.runtime_name else u.decl(y.decl).name);
}

/// How `from` becomes `to`, both pointers and at least one of them to an object: null when these rules
/// say nothing about it.
pub fn isId(u: *const Unit, ty: Type) bool {
    return if (pointee(u, ty)) |x| x.what == .id else false;
}
pub const Fit = enum { exact, up, dynamic, unrelated };
pub fn fit(u: *const Unit, from: Type, to: Type) ?Fit {
    const a = pointee(u, from);
    const b = pointee(u, to);
    const from_block = blocks.functionOf(u, from) != null;
    const to_block = blocks.functionOf(u, to) != null;
    if (a == null and b == null) return null;
    if (a == null) return if (from_block and b.?.what != .meta) (if (b.?.what == .id) .up else .unrelated) else null;
    if (b == null) return if (to_block and a.?.what != .meta) (if (a.?.what == .id) .dynamic else .unrelated) else null;
    const x = a.?;
    const y = b.?;
    // Type parameters are what their bound is.
    if (x.what == .param) return if (x == y) .exact else fit(u, x.bound, to) orelse .unrelated;
    if (y.what == .param) return fit(u, from, y.bound) orelse .unrelated;
    if (x.what == .instance or y.what == .instance) return .dynamic;
    if (y.what == .meta) return if (x.what == .meta) .exact else if (x.what == .id and u.list(x.protocols).len == 0) .dynamic else .unrelated;
    const all = for (u.list(y.protocols)) |k| {
        if (!conforms(u, x, k)) break false;
    } else true;
    if (y.what == .id) return if (all) .up else if (x.what != .class and u.list(x.protocols).len == 0) .dynamic else .unrelated;
    if (x.what == .meta) return .unrelated;
    if (x.what == .id) {
        const ps = u.list(x.protocols);
        if (ps.len == 0) return .dynamic;
        return .unrelated;
    }
    // Two classes. Their type arguments are not compared.
    if (!inherits(u, x.decl, plain(u, y).decl)) return .unrelated;
    if (!all) return .unrelated;
    return if (plain(u, x) == plain(u, y)) .exact else .up;
}
