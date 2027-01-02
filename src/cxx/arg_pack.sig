//! @zpm/cxx: `__builtin_va_arg_pack()` and `__builtin_va_arg_pack_len()` of GNU C: in a function that
//! is always copied to its callers they are the arguments behind the last parameter with a name, and
//! how many there are.
//!
//! For every list of types such a function is called with there is one of its own, whose parameters
//! are all of those. Its body is read again from the same tokens. What the program wrote is never
//! made: only an address can lead to it, and with GCC that is an error too.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const checks = @import("check.sig");
const exprs = @import("expr.sig");
const convert_ = @import("convert.sig");

const none = base.none;
const Error = base.Error;
const Type = types.Type;
const Parser = parser.Parser;
const Range = unit.Range;

/// More parameters than this no call has.
const max_params = 64;
/// One that calls itself with one more argument each time would never end.
const max_made = 1000;

/// Whether the body of `f` names the arguments, which is remembered.
pub fn look(p: *Parser, f: u32, body: Range) void {
    const u = p.u;
    if (!u.types.node(u.decl(f).ty).flags.variadic) return;
    const all = u.symbols.find("__builtin_va_arg_pack") orelse none;
    const length = u.symbols.find("__builtin_va_arg_pack_len") orelse none;
    if (all == none and length == none) return;
    for (u.tokens[body.start..body.end]) |t| {
        if (t.kind != .ident or (t.sym != all and t.sym != length)) continue;
        u.funcOf(f).pack_tokens = body;
        return;
    }
}

/// The function that a call of `f` with `args` means instead, or null.
pub fn called(p: *Parser, f: u32, args: []const u32, where: u32) Error!?u32 {
    const u = p.u;
    const from = u.funcOf(f).*;
    // A translation of the source keeps the call as it is.
    if (from.pack_tokens.empty() or u.options.keep or args.len < from.nparams) return null;
    if (args.len > max_params) return error.NoSpace;
    const x = u.decl(f).*;
    var tys: [max_params]Type = undefined;
    for (args, 0..) |a, i| {
        tys[i] = if (i < from.nparams) u.types.params_of(x.ty)[i] else blk: {
            const e = try convert_.promotedArgument(p, a);
            break :blk (try u.types.withoutCv(u.tree(e).ty)).bare();
        };
    }
    var known = from.packed_as;
    var made: u32 = 0;
    while (known != none) : (known = u.funcOf(known).packed_as) {
        if (std.mem.eql(Type, u.types.params_of(u.decl(known).ty), tys[0..args.len])) return known;
        made += 1;
    }
    if (made == max_made) return p.failAt(where, "'{s}' is called with too many different arguments", x.name);

    var info = u.types.funcInfo(x.ty);
    info.variadic = false;
    const ty = try u.types.func(u.types.node(x.ty).a, tys[0..args.len], info);
    var buf: [512]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "{s}.pack{d}", .{ u.text(x.name), u.decls.len }) catch return error.NoSpace;
    var flags = x.flags;
    flags.static = true;
    flags.internal = true;
    flags.@"extern" = false;
    flags.@"inline" = true;
    flags.weak = false;
    flags.used = false;
    flags.wanted = false;
    flags.linkage = false;
    flags.defined = true;
    const g = try u.newFunction(.{
        .kind = .function,
        .name = try u.symbols.intern(name),
        .loc = x.loc,
        .scope = x.scope,
        .ty = ty,
        .flags = flags,
    }, .{
        .target = from.target,
        .body_tokens = from.pack_tokens,
        .sees = from.sees,
        .pack_from = from.nparams,
        .packed_as = from.packed_as,
    });
    const scope = try u.newScope(.function, u.scope(x.inner).parent, g);
    u.decl(g).inner = scope;
    var params: [max_params]u32 = undefined;
    for (0..args.len) |i| {
        var y: unit.Decl = .{ .kind = .parameter, .loc = x.loc, .scope = scope, .ty = tys[i], .a = @intCast(i) };
        if (i < from.nparams) {
            const z = u.decl(u.paramsOf(f)[i]);
            y.name = z.name;
            y.loc = z.loc;
            y.ty = z.ty;
            y.flags = z.flags;
        }
        params[i] = try u.declare(y);
    }
    const list = try u.makeList(params[0..args.len]);
    const h = u.funcOf(g);
    h.params = list + 1;
    h.nparams = @intCast(args.len);
    u.funcOf(f).packed_as = g;
    return g;
}

/// In a list of arguments: puts those of the call on the stack.
pub fn spread(p: *Parser) Error!bool {
    const u = p.u;
    if (!p.at(.ident) or p.peek(1) != .l_paren or !std.mem.eql(u8, u.text(p.token().sym), "__builtin_va_arg_pack")) return false;
    const where = p.loc();
    const first = try firstOf(p);
    p.next();
    p.next();
    try p.expect(.r_paren);
    if (!p.at(.r_paren)) return p.failAt(where, "'__builtin_va_arg_pack()' is the last argument of a call", none);
    const n = u.funcOf(p.function).nparams;
    for (first..n) |i| _ = try u.stack.add(try checks.nameOf(p, u.paramsOf(p.function)[i], where));
    return true;
}
/// `__builtin_va_arg_pack_len()`
pub fn count(p: *Parser) Error!u32 {
    const where = p.loc();
    const first = try firstOf(p);
    p.next();
    p.next();
    try p.expect(.r_paren);
    return exprs.integer(p, where, p.u.funcOf(p.function).nparams - first, .basic(.int));
}
/// The first of the arguments without a name.
fn firstOf(p: *Parser) Error!u32 {
    if (p.function != none) {
        const n = p.u.funcOf(p.function).pack_from;
        if (n != none) return n;
    }
    return p.failAt(p.loc(), "'{s}' is only known in a function with '...' that is called by its name", p.token().sym);
}
