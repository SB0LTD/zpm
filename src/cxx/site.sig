//! @zpm/cxx: `__builtin_LINE()`, `_COLUMN()`, `_FILE()`, `_FUNCTION()` and `_FUNCSIG()`: where the
//! program is. In a default argument that is where the call stands which leaves the argument out, and
//! when that call is in a default argument itself, where the outermost one stands. So such an argument
//! is read again for every call, while others are read once (convert.sig).

const std = @import("std");
const base = @import("base.sig");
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

const What = enum { __builtin_LINE, __builtin_COLUMN, __builtin_FILE, __builtin_FUNCTION, __builtin_FUNCSIG };

pub fn isKnown(name: []const u8) bool {
    return std.meta.stringToEnum(What, name) != null;
}

/// At a name: one of these calls, or null.
pub fn primary(p: *Parser) Error!?u32 {
    if (!p.at(.ident) or p.peek(1) != .l_paren or p.peek(2) != .r_paren) return null;
    const u = p.u;
    const what = std.meta.stringToEnum(What, u.text(p.token().sym)) orelse return null;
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
    };
    const start = try u.strings.addAll(text);
    const s = try exprs.stringTree(p, here, start, @intCast(text.len), .char);
    return try checks.convert(p, s, try u.types.pointer(try u.types.withCv(.basic(.char), true, false)));
}
