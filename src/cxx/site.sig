//! @zpm/cxx: `__builtin_LINE()`, `_COLUMN()`, `_FILE()`, `_FUNCTION()` and `_FUNCSIG()`: where the
//! program is. In a default argument that is where the call stands which leaves the argument out, and
//! when that call is in a default argument itself, where the outermost one stands. So such an argument
//! is read again for every call, while others are read once (convert.sig). The same holds for the
//! initializers of members, whose place is that of the constructor or of the list that leaves them
//! out. `__builtin_source_location()` is the address of a constant object with all four of them, of
//! the type by which <source_location> keeps them.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const constant = @import("constant.sig");
const convert = @import("convert.sig");
const pp = @import("pp.sig");
const types = @import("types.sig");
const checks = @import("check.sig");
const exprs = @import("expr.sig");
const spell = @import("spell.sig");
const Parser = @import("parser.sig").Parser;

const none = base.none;
const Error = base.Error;
const Type = types.Type;

/// The call whose default arguments are being read, and the function it is in.
pub const Site = struct { loc: u32 = none, function: u32 = none };

const What = enum { __builtin_LINE, __builtin_COLUMN, __builtin_FILE, __builtin_FUNCTION, __builtin_FUNCSIG, __builtin_source_location };

pub fn isKnown(name: []const u8) bool {
    return std.meta.stringToEnum(What, name) != null;
}
/// What C does not have.
pub fn isOfCxx(name: []const u8) bool {
    return std.mem.eql(u8, name, "__builtin_source_location");
}

/// `Tree.value` of a list for an aggregate written at `where`: the place for the initializers of the
/// members that it leaves out, which are read when the object is made.
pub fn written(p: *const Parser, where: u32) u64 {
    const s: Site = if (p.site.loc != none) p.site else .{ .loc = where, .function = p.function };
    return ((@as(u64, s.loc) + 1) << 32) | s.function;
}
/// The place in the list `x`; 0 in it: it is not from an aggregate, and has only its own place.
pub fn ofList(x: *const unit.Tree) Site {
    if (x.value == 0) return .{ .loc = x.loc };
    return .{ .loc = @intCast((x.value >> 32) - 1), .function = @truncate(x.value) };
}

/// A variable that no program can name, so that no name of a template's instance can have it.
pub fn isNameless(u: *const unit.Unit, d: u32) bool {
    const x = u.decl(d);
    return x.kind == .variable and x.name == none and x.asm_name == none;
}

/// At a name: one of these calls, or null.
pub fn primary(p: *Parser) Error!?u32 {
    if (!p.at(.ident) or p.peek(1) != .l_paren or p.peek(2) != .r_paren) return null;
    const u = p.u;
    const what = std.meta.stringToEnum(What, u.text(p.token().sym)) orelse return null;
    if (what == .__builtin_source_location and u.options.c) return null;
    const here = p.loc();
    const lines = u.lines orelse return p.fail("nobody knows the lines of the source here");
    p.next();
    p.next();
    p.next();
    u.site_uses += 1;
    const site: Site = if (p.site.loc != none) p.site else .{ .loc = here, .function = p.function };
    const at = lines.where(site.loc);
    var buf: [4096]u8 = undefined;
    const text: []const u8 = switch (what) {
        .__builtin_LINE => return try exprs.integer(p, here, at.line, .basic(.uint)),
        .__builtin_COLUMN => return try exprs.integer(p, here, at.column, .basic(.uint)),
        .__builtin_FILE => at.path,
        .__builtin_FUNCTION => if (site.function == none) "" else spell.short(u, site.function, &buf),
        .__builtin_FUNCSIG => if (site.function == none) "" else spell.pretty(u, site.function, &buf),
        .__builtin_source_location => return try placeObject(p, here, site, &at),
    };
    return try string(p, here, text);
}

fn string(p: *Parser, here: u32, text: []const u8) Error!u32 {
    const u = p.u;
    const start = try u.strings.addAll(text);
    const s = try exprs.stringTree(p, here, start, @intCast(text.len), .char);
    return checks.convert(p, s, try u.types.pointer(try u.types.withCv(.basic(.char), true, false)));
}

const unknown = "__builtin_source_location() needs the class std::source_location with its struct __impl: include <source_location>";

/// `std::source_location::__impl`, whoever may name it. The class around it may still be open.
fn implementation(p: *Parser, here: u32) Error!u32 {
    const u = p.u;
    if (u.std_scope == none) return p.failAt(here, unknown, none);
    const f = try lookup.inNamespace(u, u.std_scope, try u.symbols.intern("source_location"), lookup.anything, .types);
    const outer = f.one(u);
    u.stack.len = f.mark;
    if (outer == none or u.decl(outer).kind != .class or u.decl(outer).inner == none) return p.failAt(here, unknown, none);
    const g = try lookup.inClass(u, outer, try u.symbols.intern("__impl"), .types);
    const inner = g.one(u);
    u.stack.len = g.mark;
    if (inner == none or u.decl(inner).kind != .class or !u.classOf(inner).complete) return p.failAt(here, unknown, none);
    return inner;
}

/// The address of the object that says where `site` is: one for every place and function, so that a
/// default argument which is read twice for one call gives the same.
fn placeObject(p: *Parser, here: u32, site: Site, at: *const pp.Preprocessor.Where) Error!u32 {
    const u = p.u;
    const class = try implementation(p, here);
    const ty = try u.types.withCv(u.decl(class).ty, true, false);
    // The variable is remembered under a name that no program can write.
    var buf: [48]u8 = undefined;
    const name = try u.symbols.intern(std.fmt.bufPrint(&buf, "<place {d} {d}>", .{ site.loc, site.function }) catch unreachable);
    const old = u.named(unit.Unit.global, name);
    const v = if (old != none) u.decl(old).a else try newObject(p, here, site, at, class, ty, name);
    return p.make(.{ .op = .unary, .sub = @backingInt(lex.Kind.amp), .a = try checks.nameOf(p, v, here), .ty = try u.types.pointer(ty), .loc = here, .flags = .{ .checked = true } });
}

fn newObject(p: *Parser, here: u32, site: Site, at: *const pp.Preprocessor.Where, class: u32, ty: Type, name: base.Sym) Error!u32 {
    const u = p.u;
    const other = "std::source_location::__impl has other members than _M_file_name, _M_function_name, _M_line and _M_column";
    if (u.classOf(class).nbases != 0 or u.classOf(class).nfields != 4) return p.failAt(here, other, none);
    var items: [4]u32 = undefined;
    for (0..4) |k| {
        const d = u.fieldsOf(class)[k];
        const field = if (u.decl(d).name == none) "" else u.text(u.decl(d).name);
        items[k] = if (std.mem.eql(u8, field, "_M_file_name"))
            try string(p, here, at.path)
        else if (std.mem.eql(u8, field, "_M_function_name"))
            try functionName(p, here, site.function)
        else if (std.mem.eql(u8, field, "_M_line"))
            try exprs.integer(p, here, at.line, .basic(.uint))
        else if (std.mem.eql(u8, field, "_M_column"))
            try exprs.integer(p, here, at.column, .basic(.uint))
        else
            return p.failAt(here, other, none);
    }
    const list = try p.make(.{ .op = .braced, .b = try u.makeList(&items), .ty = .basic(.braced), .loc = here, .flags = .{ .checked = true } });
    const v = try u.declareUnnamed(.{
        .kind = .variable,
        .loc = here,
        .scope = unit.Unit.global,
        .ty = ty,
        .init = try convert.into(p, list, ty.bare(), .{}),
        .flags = .{ .constexpr = true, .static = true, .internal = true, .defined = true },
    });
    _ = try constant.object(p, v);
    const i = try u.declareUnnamed(.{ .kind = .nothing, .scope = unit.Unit.global, .a = v });
    try u.makeVisible(unit.Unit.global, name, i);
    return v;
}

/// As `__PRETTY_FUNCTION__`, but without `virtual`.
fn functionName(p: *Parser, here: u32, f: u32) Error!u32 {
    if (f == none) return string(p, here, "");
    var buf: [4096]u8 = undefined;
    const text = spell.pretty(p.u, f, &buf);
    return string(p, here, std.mem.cutPrefix(u8, text, "virtual ") orelse text);
}
