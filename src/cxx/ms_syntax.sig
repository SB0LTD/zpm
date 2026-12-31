//! @zpm/cxx: what only Visual C++ can read: `__uuidof(T)`, `__if_exists`.

const std = @import("std");
const ms_test = @import("ms_test.sig");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const convert_ = @import("convert.sig");

const none = base.none;
const Error = base.Error;
const Type = types.Type;
const Unit = unit.Unit;
const Parser = @import("parser.sig").Parser;

/// What `Tree.sub` of `type_id` is for `__uuidof`.
pub const uuid_of = 1;

/// The class whose GUID is meant: the type itself, or what a pointer, reference or array is of.
fn classOf(u: *const Unit, ty: Type) ?u32 {
    var t = u.types.cvOf(u.types.deref(ty));
    if (u.types.kind(t) == .pointer) t = u.types.pointee(t);
    return u.classType(u.types.cvOf(t));
}

/// The settled `__uuidof` of a type, or of what an expression has: an object of type `_GUID` with
/// the name that Visual C++ gives it, which every file that needs it brings along.
pub fn uuidOf(p: *Parser, ty: Type, where: u32) Error!u32 {
    const u = p.u;
    const class = classOf(u, ty) orelse return p.failAt(where, "this type has no GUID", none);
    const text = blk: {
        if (u.linkageOf(class)) |k| if (k.uuid != none) break :blk u.text(k.uuid);
        return p.failAt(where, "'{s}' has no __declspec(uuid)", u.decl(class).name);
    };
    const shape = u.named(Unit.global, try u.symbols.intern("_GUID"));
    if (shape == none or u.decl(shape).kind != .class or !u.classOf(shape).complete) return p.failAt(where, "__uuidof needs <guiddef.h>", none);
    var buf: [42]u8 = undefined;
    @memcpy(buf[0..6], "_GUID_");
    @memcpy(buf[6..42], text[0..36]);
    for (&buf) |*c| if (c.* == '-') {
        c.* = '_';
    };
    const name = try u.symbols.intern(&buf);
    var d = u.named(Unit.global, name);
    if (d == none) {
        const guid = u.decl(shape).ty;
        // 00000000-1111-2222-3344-445566778899: a number of 32 bits, two of 16, eight of 8.
        const places = [_][2]u8{ .{ 0, 8 }, .{ 9, 4 }, .{ 14, 4 }, .{ 19, 2 }, .{ 21, 2 }, .{ 24, 2 }, .{ 26, 2 }, .{ 28, 2 }, .{ 30, 2 }, .{ 32, 2 }, .{ 34, 2 } };
        var parts: [places.len]u32 = undefined;
        for (places, &parts) |x, *e| {
            const v = std.fmt.parseInt(u32, text[x[0]..][0..x[1]], 16) catch return p.failAt(where, "this is no GUID", none);
            e.* = try exprs.integer(p, where, v, .basic(.uint));
        }
        const init = try convert_.construct(p, guid, &parts, .{ .braces = true }, where);
        d = try u.declare(.{ .kind = .variable, .name = name, .loc = where, .scope = Unit.global, .ty = try u.types.withCv(guid, true, false), .init = init, .flags = .{ .defined = true, .@"inline" = true, .constexpr = true, .c_linkage = true } });
    }
    return p.make(.{ .op = .name, .a = d, .ty = u.decl(d).ty, .category = .lvalue, .loc = where, .flags = .{ .checked = true } });
}

/// `__uuidof(...)`, whose name has been read.
pub fn expression(p: *Parser, where: u32) Error!u32 {
    if (try exprs.typeInParens(p)) |t| {
        const f = exprs.dependence(p, t);
        if (!f.dependent) return uuidOf(p, t, where);
        return p.make(.{ .op = .type_id, .sub = uuid_of, .a = t.raw(), .ty = .basic(.dependent), .flags = f, .loc = where });
    }
    try p.expect(.l_paren);
    const e = try exprs.expression(p);
    try p.expect(.r_paren);
    if (p.isDependentTree(e)) return p.make(.{ .op = .type_id, .sub = uuid_of, .a = e, .b = 0, .ty = .basic(.dependent), .flags = .{ .dependent = true, .open_pack = p.isOpen(e) }, .loc = where });
    return uuidOf(p, p.u.tree(e).ty, where);
}

/// Whether the next name is one of those that only Visual C++ has a meaning for.
fn atWord(p: *const Parser, word: u32) bool {
    return p.at(.ident) and p.token().sym == word;
}

/// An expression that starts with a word of Visual C++, or null.
pub fn primary(p: *Parser) Error!?u32 {
    if (!p.u.target.msvc() or !atWord(p, p.u.known.__uuidof)) return null;
    const where = p.loc();
    p.next();
    return try expression(p, where);
}

/// `__if_exists(name)` or `__if_not_exists(name)`. True: what is in the braces is read next, up to
/// and with its `}`; false: it was passed over. Null: something else is here.
pub fn condition(p: *Parser) Error!?bool {
    const u = p.u;
    if (!u.target.msvc()) return null;
    const wanted = atWord(p, u.known.__if_exists);
    if (!wanted and !atWord(p, u.known.__if_not_exists)) return null;
    p.next();
    if (!p.at(.l_paren)) return p.fail("'(' is expected here");
    const start = p.mark();
    p.next();
    const there: ?bool = blk: {
        const log = u.log;
        const refused = log.refused;
        log.quiet += 1;
        defer {
            log.quiet -= 1;
            log.refused = refused;
        }
        const n = p.name(.{}) catch |e| {
            if (e != error.Invalid) return e;
            break :blk false;
        };
        if (n.dependent(u)) break :blk null;
        break :blk n.found() or n.ambiguous or n.as_type != types.no_type;
    };
    const known = there orelse return p.fail("whether this name exists depends on a template parameter: that is not supported");
    p.back(start);
    try p.skipBalanced();
    if (!p.at(.l_brace)) return p.fail("'{' is expected here");
    if (known == wanted) {
        p.next();
        return true;
    }
    try p.skipBalanced();
    return false;
}

/// Refuses the statements of structured exception handling, which would read as calls and blocks.
pub fn refuseTry(p: *Parser) Error!void {
    if (!p.u.target.msvc()) return;
    if (atWord(p, p.u.known.__try) or atWord(p, p.u.known.__leave)) return p.fail("structured exceptions (__try, __leave) are not supported yet in C++");
}

const guiddef =
    \\extern "C" { typedef struct _GUID { unsigned long Data1; unsigned short Data2; unsigned short Data3; unsigned char Data4[8]; } GUID; }
    \\struct __declspec(uuid("00000000-0000-0000-C000-000000000046")) IUnknown { virtual long __stdcall QueryInterface(const GUID &, void **) = 0; };
    \\
;

test "__uuidof" {
    try ms_test.good(ms_test.x64, guiddef ++
        \\struct __declspec(uuid("{12345678-9ABC-DEF0-1234-56789ABCDEF0}")) other {};
        \\template <class T> const GUID &of(T **) { return __uuidof(T); }
        \\template <class T> const GUID &by(T *p) { return __uuidof(p); }
        \\const GUID &a = __uuidof(IUnknown), &b = __uuidof(IUnknown *), &c = of((other **)0), &d = by((other *)0);
        \\static_assert(__uuidof(other).Data1 == 0x12345678 && __uuidof(other).Data2 == 0x9abc && __uuidof(other).Data3 == 0xdef0);
        \\static_assert(__uuidof(other).Data4[0] == 0x12 && __uuidof(other).Data4[7] == 0xf0 && __uuidof(IUnknown).Data4[0] == 0xc0);
        \\static_assert(&__uuidof(other) == &__uuidof(other *) && sizeof(__uuidof(other)) == 16);
    );
    try ms_test.names(ms_test.x64, guiddef ++ "const GUID *p = &__uuidof(IUnknown);", &.{"_GUID_00000000_0000_0000_c000_000000000046"});
    try ms_test.bad(ms_test.x64, guiddef ++ "struct plain {}; const GUID &g = __uuidof(plain);", "has no __declspec(uuid)");
    try ms_test.bad(ms_test.x64, "struct __declspec(uuid(\"00000000-0000-0000-C000-000000000046\")) A {}; auto *p = &__uuidof(A);", "guiddef.h");
}

test "__if_exists" {
    try ms_test.good(ms_test.x64,
        \\struct A { int x; __if_exists(A::x) { int y; } __if_not_exists(A::x) { nonsense here; } };
        \\__if_exists(B) { this { is } not read } __if_not_exists(B) { struct B { int z; }; }
        \\static_assert(sizeof(A) == 8 && sizeof(B) == 4);
        \\int f(A a) { int r = 0; __if_exists(A::y) { r += a.y; } __if_exists(A::q) { r += a.q; } return r; }
    );
}

test "statements of structured exceptions are refused" {
    try ms_test.bad(ms_test.x64, "void f() { __try { } __except (1) { } }", "__try");
}
