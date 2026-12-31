//! @zpm/cxx: warnings about functions whose bodies have been read and are right. diagnostic.sig says
//! which are on. Nothing here changes the program or refuses it, unless -Werror asks for that.
//!
//! Each looks only at the finished trees and tokens, and is silent where it is not sure: a warning
//! that is wrong costs more than one that is missing.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const pp = @import("pp.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const classes = @import("class.sig");
const check = @import("check.sig");
const constant = @import("constant.sig");
const features = @import("features.sig");
const diagnostic = @import("diagnostic.sig");

const none = base.none;
const Sym = base.Sym;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Type = types.Type;
const Tree = unit.Tree;
const Range = unit.Range;
const Group = diagnostic.Group;

/// What there is to say about the body of `f`: its member initializers and its block are these tokens.
pub fn body(p: *Parser, f: u32, inits: Range, block: Range) void {
    const u = p.u;
    const state = u.warnings orelse return;
    if (block.empty() or u.tokens[block.start].flags.system) return;
    var w: Walk = .{ .p = p, .state = state, .f = f, .start = if (inits.empty()) block.start else inits.start, .end = block.end };
    const of = u.funcOf(f);
    w.jumps = w.has(of.body, .label) or w.has(of.body, .asm_stmt);
    w.result();
    if (!p.isInstance()) w.parameters();
    const l = u.list(of.inits);
    var i: usize = 1;
    while (i < l.len) : (i += 2) w.visit(l[i]);
    w.visit(of.body);
}

/// `written`: pairs of a member or base and its initializer as the program has them; `all`: in the order
/// in which they run.
pub fn order(p: *Parser, written: []const u32, all: []const u32) void {
    const u = p.u;
    const state = u.warnings orelse return;
    if (p.pos == 0 or u.tokens[p.pos - 1].flags.system) return;
    var w: Walk = .{ .p = p, .state = state, .f = p.function, .start = p.pos - 1, .end = p.pos };
    var last: usize = 0;
    var before: u32 = none;
    var i: usize = 0;
    while (i + 1 < written.len) : (i += 2) {
        var k: usize = 0;
        while (k < all.len and all[k] != written[i]) k += 2;
        if (k >= all.len) continue;
        if (before != none and k < last) return w.say(.reorder_ctor, u.tree(written[i + 1]).loc, "'{s}' is initialized earlier than this order suggests: members follow their order in the class, after the bases", u.decl(written[i]).name);
        last = k;
        before = written[i];
    }
}

/// The trees below one, in the order in which they are evaluated: `one`, then `list`.
const Kids = struct {
    one: [3]u32 = .{ none, none, none },
    list: u32 = none,
};

/// How a variable without a value is met first.
const Met = enum {
    not,
    /// Its value is taken.
    read,
    /// Something else: it may have a value afterwards.
    other,
};

const Walk = struct {
    p: *Parser,
    state: *const diagnostic.State,
    f: u32,
    /// The function's tokens.
    start: u32,
    end: u32,
    /// It has labels or asm: what runs after what is not followed.
    jumps: bool = false,
    /// Where a value was read.
    at: u32 = 0,

    // ---- telling ----

    /// Whether it can be on anywhere; asked before what costs time.
    fn may(w: *const Walk, g: Group) bool {
        return w.state.changes.len != 0 or w.state.first.has(g);
    }

    /// The token at a position; the first of the function if it is none of its own.
    fn tokenAt(w: *const Walk, loc: u32) u32 {
        for (w.p.u.tokens[w.start..w.end], w.start..) |t, i| if (t.loc == loc) return @intCast(i);
        return w.start;
    }

    fn say(w: *Walk, g: Group, loc: u32, text: []const u8, arg: Sym) void {
        if (!w.may(g)) return;
        const set = if (w.state.changes.len == 0) &w.state.first else w.state.at(w.tokenAt(loc));
        if (!set.has(g)) return;
        const log = w.p.u.log;
        // Every instance of a template has the same text.
        for (log.list.slice()) |m| if (m.loc == loc and m.arg == arg and std.mem.eql(u8, m.text, text)) return;
        const fatal = set.isFatal(g);
        // Errors must find room.
        if (!fatal and log.list.len >= log.list.items.len / 2) return;
        if (fatal) log.errors += 1;
        _ = log.list.add(.{ .severity = if (fatal) .err else .warning, .loc = loc, .text = text, .arg = arg }) catch {};
    }

    // ---- trees ----

    fn tree(w: *const Walk, i: u32) Tree {
        return w.p.u.tree(i).*;
    }
    fn kind(w: *const Walk, t: Type) types.Kind {
        return w.p.u.types.kind(t);
    }

    fn kids(w: *const Walk, x: *const Tree) Kids {
        const u = w.p.u;
        return switch (x.op) {
            .paren, .unary, .postfix, .cast, .throw, .materialize, .va_arg, .member, .pseudo_destroy, .delete, .expr_stmt, .@"return" => .{ .one = .{ x.a, none, none } },
            .binary, .@"while", .do => .{ .one = .{ x.a, x.b, none } },
            // The right side comes first.
            .assign => .{ .one = .{ x.b, x.a, none } },
            .index => .{ .one = .{ x.a, x.b, none }, .list = x.c },
            .conditional, .@"if" => .{ .one = .{ x.a, x.b, x.c } },
            .@"switch" => .{ .one = .{ x.c, x.a, x.b } },
            .new => .{ .one = .{ x.b, x.c, x.a } },
            .designated => .{ .one = .{ x.b, none, none } },
            .braced => .{ .one = .{ x.c, none, none }, .list = x.b },
            .construct, .lambda, .compound, .@"for" => .{ .list = x.b },
            .call => .{ .one = .{ x.a, none, none }, .list = x.b },
            .case, .default, .label => .{ .one = .{ x.c, none, none } },
            .handler => .{ .one = .{ x.b, none, none } },
            .try_block => .{ .one = .{ x.a, none, none }, .list = x.b },
            // What compare.sig made is nothing the program wrote.
            .statement_expr => if (x.flags.alt) .{} else .{ .one = .{ x.a, none, none }, .list = x.b },
            .range_for => blk: {
                const l = u.list(x.b);
                break :blk .{ .one = .{ l[0], if (l[1] == none) none else u.decl(l[1]).init, l[7] } };
            },
            else => .{},
        };
    }

    /// Behind conversions that nobody wrote.
    fn plain(w: *const Walk, i: u32) u32 {
        var e = i;
        while (e != none) {
            const x = w.p.u.tree(e);
            if (x.op != .cast or x.sub != @backingInt(unit.CastKind.implicit)) break;
            e = x.a;
        }
        return e;
    }
    /// Behind all conversions and brackets.
    fn bare(w: *const Walk, i: u32) u32 {
        var e = i;
        while (e != none) {
            const x = w.p.u.tree(e);
            if (x.op != .cast and x.op != .paren) break;
            e = x.a;
        }
        return e;
    }
    fn isName(w: *const Walk, i: u32, d: u32) bool {
        var e = i;
        while (e != none and w.p.u.tree(e).op == .paren) e = w.p.u.tree(e).a;
        return e != none and w.p.u.tree(e).op == .name and w.p.u.tree(e).a == d;
    }

    /// Whether a statement has one of this kind inside.
    fn has(w: *const Walk, i: u32, op: unit.Op) bool {
        if (i == none) return false;
        const x = w.tree(i);
        if (x.op == op or (op == .label and x.op == .goto)) return true;
        const k = w.kids(&x);
        switch (x.op) {
            .compound, .@"if", .@"while", .do, .@"switch", .@"for", .range_for, .case, .default, .label, .handler, .try_block => {},
            else => return false,
        }
        for (k.one) |e| if (w.has(e, op)) return true;
        for (w.p.u.list(k.list)) |e| if (w.has(e, op)) return true;
        return false;
    }

    /// The value of a simple constant. Nothing is made or read for it.
    fn number(w: *const Walk, i: u32) ?i128 {
        if (i == none) return null;
        const u = w.p.u;
        const x = w.tree(i);
        const t = &u.types;
        const whole = t.isInteger(x.ty) or t.kind(x.ty) == .enum_;
        if (!whole) return null;
        switch (x.op) {
            .int => return constant.wrap(w.p, x.ty, @bitCast(x.value | (@as(u128, x.a) << 64) | (@as(u128, x.b) << 96))),
            .paren => return w.number(x.a),
            .cast => return constant.wrap(w.p, x.ty, w.number(x.a) orelse return null),
            .name => {
                const d = u.decl(x.a);
                if (d.kind != .variable or !(d.flags.constexpr or x.ty.is_const) or x.ty.is_volatile) return null;
                // Not further: a variable can be named in its own initializer.
                const e = w.bare(d.init);
                return if (e != none and u.tree(e).op == .int) w.number(d.init) else null;
            },
            .unary => {
                const v = w.number(x.a) orelse return null;
                return switch (@as(Kind, @fromBackingInt(x.sub))) {
                    .minus => constant.wrap(w.p, x.ty, 0 -% v),
                    .plus => v,
                    .tilde => constant.wrap(w.p, x.ty, ~v),
                    .bang => @intFromBool(v == 0),
                    else => null,
                };
            },
            else => return null,
        }
    }

    // ---- the end of the function ----

    fn result(w: *Walk) void {
        const u = w.p.u;
        const x = u.funcOf(w.f);
        const d = u.decl(w.f);
        if (!w.may(.return_type) or w.jumps or x.co != none or x.role == .constructor or x.role == .destructor or d.flags.noreturn) return;
        const r = u.types.node(d.ty).a;
        if (u.types.isDependent(r) or w.kind(r) == .void or w.kind(r) == .auto or w.kind(r) == .decltype_auto) return;
        if (d.scope == unit.Unit.global and std.mem.eql(u8, u.text(d.name), "main")) return;
        if (w.falls(x.body)) w.say(.return_type, u.tokens[w.end - 1].loc, "this function returns a value, but not on every way to its end", none);
    }

    /// Whether what follows statement `i` can be reached through it.
    fn falls(w: *Walk, i: u32) bool {
        if (i == none) return true;
        const u = w.p.u;
        const x = w.tree(i);
        switch (x.op) {
            .@"return", .co_return, .goto, .@"break", .@"continue", .asm_stmt => return false,
            .compound => {
                var live = true;
                for (u.list(x.b)) |s| {
                    if (isCase(u.tree(s).op)) live = true;
                    if (live) live = w.falls(s);
                }
                return live;
            },
            .expr_stmt => return !w.stops(x.a),
            .decl_stmt => {
                for (u.list(x.b)) |d| if (w.stops(u.decl(d).init)) return false;
                return true;
            },
            .@"if" => {
                const c = w.condition(x.a);
                if (w.stops(c)) return false;
                if (w.taken(&x)) |v| return w.falls(if (v) x.b else x.c);
                return w.falls(x.b) or w.falls(x.c);
            },
            .@"while" => {
                const c = w.condition(x.a);
                if (w.stops(c)) return false;
                return (w.number(c) orelse 0) == 0 or w.leaves(x.b, .@"break");
            },
            .do => {
                if (w.leaves(x.b, .@"break")) return true;
                if (!w.falls(x.b) and !w.leaves(x.b, .@"continue")) return false;
                return (w.number(x.a) orelse 0) == 0 and !w.stops(x.a);
            },
            .@"for" => {
                const l = u.list(x.b);
                if (l[1] != none) {
                    const c = w.condition(l[1]);
                    if (w.stops(c)) return false;
                    if ((w.number(c) orelse 0) == 0) return true;
                }
                return w.leaves(l[3], .@"break");
            },
            .@"switch" => {
                if (w.stops(w.condition(x.a))) return false;
                return !w.complete(&x) or w.leaves(x.b, .@"break") or w.falls(x.b);
            },
            .case, .default, .label => return w.falls(x.c),
            .try_block => {
                if (w.falls(x.a)) return true;
                for (u.list(x.b)) |h| if (w.falls(u.tree(h).b)) return true;
                return false;
            },
            else => return true,
        }
    }

    /// Which way an `if` always goes. That of `if constexpr` was computed when it was read.
    fn taken(w: *Walk, x: *const Tree) ?bool {
        const c = w.condition(x.a);
        if (w.number(c)) |v| return v != 0;
        if (!x.flags.alt) return null;
        const log = w.p.u.log;
        const refused = log.refused;
        log.quiet += 1;
        defer {
            log.quiet -= 1;
            log.refused = refused;
        }
        return constant.truth(w.p, c) catch null;
    }

    /// The destructor of a class, or none.
    fn destructor(w: *Walk, c: u32) u32 {
        const log = w.p.u.log;
        const refused = log.refused;
        log.quiet += 1;
        defer {
            log.quiet -= 1;
            log.refused = refused;
        }
        return classes.special(w.p, c, .destructor) catch none;
    }

    fn isCase(op: unit.Op) bool {
        return op == .case or op == .default;
    }

    /// The value asked for: behind the variable a condition declares.
    fn condition(w: *const Walk, i: u32) u32 {
        return if (i != none and w.p.u.tree(i).op == .decl_stmt) w.p.u.tree(i).a else i;
    }

    /// Whether a `break` or `continue` that can be reached in `i` belongs to the statement around it.
    fn leaves(w: *Walk, i: u32, op: unit.Op) bool {
        if (i == none) return false;
        const u = w.p.u;
        const x = w.tree(i);
        if (x.op == op) return true;
        switch (x.op) {
            .compound => {
                var live = true;
                for (u.list(x.b)) |s| {
                    if (isCase(u.tree(s).op)) live = true;
                    if (!live) continue;
                    if (w.leaves(s, op)) return true;
                    live = w.falls(s);
                }
                return false;
            },
            .@"if" => {
                if (w.taken(&x)) |v| return w.leaves(if (v) x.b else x.c, op);
                return w.leaves(x.b, op) or w.leaves(x.c, op);
            },
            .@"switch" => return op == .@"continue" and w.leaves(x.b, op),
            .case, .default, .label => return w.leaves(x.c, op),
            .try_block => {
                if (w.leaves(x.a, op)) return true;
                for (u.list(x.b)) |h| if (w.leaves(u.tree(h).b, op)) return true;
                return false;
            },
            else => return false,
        }
    }

    /// Whether an expression surely ends in something that does not come back.
    fn stops(w: *Walk, i: u32) bool {
        if (i == none) return false;
        const u = w.p.u;
        const x = w.tree(i);
        switch (x.op) {
            .throw => return true,
            .conditional => return w.stops(x.a) or (w.stops(x.b) and w.stops(x.c)),
            .binary => switch (@as(Kind, @fromBackingInt(x.sub))) {
                .amp_amp, .pipe_pipe => return w.stops(x.a),
                else => {},
            },
            .statement_expr => {
                if (x.flags.alt) return false;
                for (u.list(x.b)) |s| if (!w.falls(s)) return true;
                return w.stops(x.a);
            },
            .lambda => return false,
            .call => {
                const c = u.tree(x.a).*;
                switch (c.op) {
                    .nothing => switch (@as(features.Builtin, @fromBackingInt(@as(u8, @intCast(c.a))))) {
                        .__builtin_abort, .__builtin_trap, .__builtin_unreachable, .__builtin_verbose_trap => return true,
                        else => {},
                    },
                    .name => if (u.decl(c.a).flags.noreturn) return true,
                    .member => if (!c.flags.set and u.decl(c.b).flags.noreturn) return true,
                    else => {},
                }
            },
            else => {},
        }
        // An object whose destructor never returns, as those of LOG(FATAL) are.
        if (x.category == .prvalue and (x.op == .call or x.op == .construct)) if (u.classType(x.ty)) |c| if (u.classOf(c).complete) {
            const d = w.destructor(c);
            if (d != none and u.decl(d).flags.noreturn) return true;
        };
        const k = w.kids(&x);
        for (k.one) |e| if (w.stops(e)) return true;
        for (u.list(k.list)) |e| if (w.stops(e)) return true;
        return false;
    }

    // ---- switch ----

    /// The enumeration a switch is about.
    fn enumOf(w: *const Walk, x: *const Tree) ?u32 {
        const u = w.p.u;
        const ty = u.tree(w.condition(x.a)).ty;
        if (w.kind(ty) != .enum_) return null;
        const d = u.types.node(ty).b;
        return if (u.decl(d).inner == none) null else d;
    }

    /// The first enumerator behind `after` (none: from the beginning) that no `case` names.
    fn missing(w: *const Walk, x: *const Tree, e: u32, after: u32) u32 {
        const u = w.p.u;
        var d = if (after == none) u.scope(u.decl(e).inner).first else u.decl(after).sibling;
        while (d != none) : (d = u.decl(d).sibling) {
            const y = u.decl(d);
            if (y.kind == .enumerator and !w.handled(x.b, constant.wrap(w.p, y.ty, @as(i128, y.a | (@as(u64, y.b) << 32))))) return d;
        }
        return none;
    }

    fn handled(w: *const Walk, i: u32, v: i128) bool {
        if (i == none) return false;
        const x = w.tree(i);
        if (x.op == .case) {
            // What is not understood is nothing to warn about.
            const lo = w.number(x.a) orelse return true;
            const hi = if (x.b == none) lo else w.number(x.b) orelse return true;
            return (v >= lo and v <= hi) or w.handled(x.c, v);
        }
        switch (x.op) {
            .compound, .@"if", .@"while", .do, .@"for", .range_for, .default, .label, .try_block, .handler => {},
            else => return false,
        }
        const k = w.kids(&x);
        for (k.one) |e| if (w.handled(e, v)) return true;
        for (w.p.u.list(k.list)) |e| if (w.handled(e, v)) return true;
        return false;
    }

    fn hasDefault(w: *const Walk, i: u32) bool {
        if (i == none) return false;
        const x = w.tree(i);
        switch (x.op) {
            .default => return true,
            .compound, .@"if", .@"while", .do, .@"for", .range_for, .case, .label, .try_block, .handler => {},
            else => return false,
        }
        const k = w.kids(&x);
        for (k.one) |e| if (w.hasDefault(e)) return true;
        for (w.p.u.list(k.list)) |e| if (w.hasDefault(e)) return true;
        return false;
    }

    /// Whether one of the cases is always taken.
    fn complete(w: *const Walk, x: *const Tree) bool {
        if (w.hasDefault(x.b)) return true;
        const e = w.enumOf(x) orelse return false;
        return w.missing(x, e, none) == none;
    }

    fn cases(w: *Walk, x: *const Tree) void {
        if (!w.may(.@"switch") or w.hasDefault(x.b)) return;
        const e = w.enumOf(x) orelse return;
        var d: u32 = none;
        for (0..3) |_| {
            d = w.missing(x, e, d);
            if (d == none) return;
            w.say(.@"switch", x.loc, "this switch does not handle '{s}'", w.p.u.decl(d).name);
        }
    }

    // ---- variables ----

    /// Whether these tokens have the word `[[maybe_unused]]` or `__attribute__((unused))`. A variable
    /// may have such a name itself.
    fn marked(w: *const Walk, name: Sym, tokens: []const pp.Token) bool {
        const u = w.p.u;
        for (tokens) |t| if (t.kind == .ident and t.sym != name) for ([_][]const u8{ "maybe_unused", "unused", "__unused__", "used", "__used__", "cleanup", "__cleanup__" }) |x| {
            if (std.mem.eql(u8, u.text(t.sym), x)) return true;
        };
        return false;
    }

    fn times(w: *const Walk, from: u32, to: u32, name: Sym) u32 {
        var n: u32 = 0;
        for (w.p.u.tokens[from..to]) |t| if (t.sym == name and t.kind == .ident) {
            n += 1;
            if (n == 2) break;
        };
        return n;
    }

    fn parameters(w: *Walk) void {
        if (!w.may(.unused_parameter)) return;
        const u = w.p.u;
        // Back to where the declaration begins.
        var from = w.start;
        while (from > 0 and w.start - from < 5000) : (from -= 1) switch (u.tokens[from - 1].kind) {
            .semi, .l_brace, .r_brace => break,
            else => {},
        };
        if (w.marked(none, u.tokens[from..w.start])) return;
        for (u.paramsOf(w.f)) |d| {
            const x = u.decl(d).*;
            if (x.name == none or x.flags.pack or w.times(w.start, w.end, x.name) != 0) continue;
            // It can be named by the types of the others, or behind `->`.
            if (w.times(from, w.start, x.name) == 1) w.say(.unused_parameter, x.loc, "the parameter '{s}' is not used", x.name);
        }
    }

    fn variable(w: *Walk, d: u32) void {
        if (d == none) return;
        const u = w.p.u;
        const x = u.decl(d).*;
        if (x.kind != .variable or x.name == none) return;
        if (w.may(.shadow)) w.hides(d);
        if (!w.may(.unused_variable) or w.p.isInstance() or x.flags.used) return;
        var of = x.ty;
        while (w.kind(of) == .array) of = u.types.node(of).a;
        // Objects of classes can be there for what their constructors and destructors do.
        if (!u.types.isScalar(of)) return;
        for (w.start..w.end) |k| {
            const i: u32 = @intCast(k);
            if (u.tokens[i].loc != x.loc or u.tokens[i].sym != x.name) continue;
            if (w.times(w.start, w.end, x.name) != 1) return;
            var a = i;
            while (a > w.start) : (a -= 1) switch (u.tokens[a - 1].kind) {
                .semi, .l_brace, .r_brace => break,
                else => {},
            };
            var b = i;
            while (b < w.end) : (b += 1) switch (u.tokens[b].kind) {
                .semi, .l_brace, .r_brace => break,
                else => {},
            };
            if (!w.marked(x.name, u.tokens[a..b])) w.say(.unused_variable, x.loc, "the variable '{s}' is not used", x.name);
            return;
        }
    }

    /// A variable with the name of another that could be seen here.
    fn hides(w: *Walk, d: u32) void {
        const u = w.p.u;
        const x = u.decl(d).*;
        var s = u.scope(x.scope).parent;
        while (s != none) : (s = u.scope(s).parent) {
            const y = u.scope(s).*;
            const other = u.named(s, x.name);
            if (other == none or other == d) {
                // What a lambda does not capture is out of reach.
                if (y.kind == .class and y.decl != none and u.classOf(y.decl).lambda) return;
                continue;
            }
            const o = u.decl(other).*;
            switch (o.kind) {
                .variable, .parameter => if (y.kind == .class or other < d) w.say(.shadow, x.loc, "'{s}' hides another variable with this name", x.name),
                .field => if (!u.decl(w.f).flags.static) w.say(.shadow, x.loc, "'{s}' hides a member with this name", x.name),
                else => {},
            }
            return;
        }
    }

    // ---- values that are not there ----

    fn mentions(w: *const Walk, i: u32, d: u32) bool {
        if (i == none) return false;
        const u = w.p.u;
        const x = w.tree(i);
        switch (x.op) {
            .name => return x.a == d,
            .asm_stmt, .co_await, .co_return, .co_unhandled => return true,
            .decl_stmt => {
                for (u.list(x.b)) |v| if (w.mentions(u.decl(v).init, d)) return true;
                return w.mentions(x.a, d);
            },
            else => {},
        }
        const k = w.kids(&x);
        for (k.one) |e| if (w.mentions(e, d)) return true;
        for (u.list(k.list)) |e| if (w.mentions(e, d)) return true;
        return false;
    }

    /// How `i` meets the variable `d` first.
    fn first(w: *Walk, i: u32, d: u32) Met {
        if (i == none) return .not;
        const u = w.p.u;
        const x = w.tree(i);
        switch (x.op) {
            .name => return if (x.a == d) .other else .not,
            .cast => if (x.sub == @backingInt(unit.CastKind.implicit) and x.category == .prvalue and w.kind(x.ty) != .void and w.isName(x.a, d)) return w.reads(x.a),
            .unary, .postfix => switch (@as(Kind, @fromBackingInt(x.sub))) {
                .plus_plus, .minus_minus => if (w.isName(x.a, d)) return w.reads(x.a),
                else => {},
            },
            .assign => {
                const r = w.first(x.b, d);
                if (r != .not) return r;
                if (w.isName(x.a, d) and x.sub != @backingInt(Kind.equal)) return w.reads(x.a);
                return w.first(x.a, d);
            },
            .conditional, .@"if" => {
                const r = w.first(w.condition(x.a), d);
                if (r != .not) return r;
                if (x.op == .@"if" and u.tree(x.a).op == .decl_stmt and w.mentions(x.a, d)) return .other;
                const a = w.first(x.b, d);
                const b = w.first(x.c, d);
                // Whichever is taken, it has no value there.
                return if (a == .read or b == .read) .read else if (a == .other or b == .other) .other else .not;
            },
            .decl_stmt => {
                for (u.list(x.b)) |v| {
                    const r = w.first(u.decl(v).init, d);
                    if (r != .not) return r;
                }
                return w.first(x.a, d);
            },
            .statement_expr, .try_block, .lambda, .asm_stmt, .co_await, .co_return, .co_unhandled => return if (w.mentions(i, d)) .other else .not,
            else => {},
        }
        const k = w.kids(&x);
        const in_order = switch (x.op) {
            .compound, .expr_stmt, .@"while", .do, .@"for", .range_for, .@"switch", .@"return", .case, .default => true,
            .binary => switch (@as(Kind, @fromBackingInt(x.sub))) {
                .comma, .amp_amp, .pipe_pipe => true,
                else => false,
            },
            else => false,
        };
        var r: Met = .not;
        for ([2][]const u32{ &k.one, u.list(k.list) }) |l| for (l) |e| {
            const m = w.first(e, d);
            if (m == .not) continue;
            if (in_order or m == .other) return m;
            r = m;
        };
        return r;
    }

    fn reads(w: *Walk, i: u32) Met {
        w.at = w.p.u.tree(i).loc;
        return .read;
    }

    /// The variables that statement `n` of a block declares without a value.
    fn withoutValue(w: *Walk, l: []const u32, n: usize) void {
        const u = w.p.u;
        if (!w.may(.uninitialized) or w.jumps or u.funcOf(w.f).co != none) return;
        const ds = u.list(u.tree(l[n]).b);
        for (ds, 0..) |d, k| {
            const x = u.decl(d).*;
            if (x.kind != .variable or x.name == none or x.init != none or !x.init_tokens.empty()) continue;
            if (x.flags.static or x.flags.thread_local or x.flags.@"extern" or x.ty.is_volatile or !u.types.isScalar(x.ty)) continue;
            var m: Met = .not;
            for (ds[k + 1 ..]) |v| if (m == .not) {
                m = w.first(u.decl(v).init, d);
            };
            for (l[n + 1 ..]) |s| if (m == .not) {
                m = w.first(s, d);
            };
            if (m == .read) w.say(.uninitialized, w.at, "'{s}' has no value yet", x.name);
        }
    }

    // ---- expressions ----

    fn visit(w: *Walk, i: u32) void {
        if (i == none) return;
        const u = w.p.u;
        const x = w.tree(i);
        switch (x.op) {
            .decl_stmt => {
                for (u.list(x.b)) |d| {
                    w.variable(d);
                    w.visit(u.decl(d).init);
                }
                return w.visit(x.a);
            },
            .compound => for (u.list(x.b), 0..) |s, n| {
                if (u.tree(s).op == .decl_stmt) w.withoutValue(u.list(x.b), n);
            },
            .@"if", .@"while", .do => w.asked(x.a),
            .@"for" => w.asked(u.list(x.b)[1]),
            .range_for => w.variable(u.list(x.b)[6]),
            .@"switch" => w.cases(&x),
            .expr_stmt => w.unused(x.a),
            .binary => w.binary(&x),
            .assign => if (x.sub == @backingInt(Kind.equal)) {
                const a = u.tree(x.a).*;
                if (a.op == .name and !a.ty.is_volatile and w.isName(w.plain(x.b), a.a)) w.say(.self_assign, x.loc, "'{s}' is given its own value", u.decl(a.a).name);
            },
            .delete => w.deleted(&x),
            .call => w.format(&x),
            else => {},
        }
        const k = w.kids(&x);
        for (k.one) |e| w.visit(e);
        for (u.list(k.list)) |e| w.visit(e);
    }

    fn asked(w: *Walk, c: u32) void {
        const e = w.plain(c);
        if (e == none) return;
        const x = w.tree(e);
        if (x.op == .assign and x.sub == @backingInt(Kind.equal)) w.say(.parentheses, x.loc, "this is an assignment, not a comparison: write it in brackets if that is meant", none);
    }

    fn unused(w: *Walk, i: u32) void {
        if (i == none) return;
        const x = w.tree(i);
        if (x.op != .binary) return;
        switch (@as(Kind, @fromBackingInt(x.sub))) {
            .equal_equal, .bang_equal, .less, .greater, .less_equal, .greater_equal => w.say(.unused_comparison, x.loc, "nobody uses the result of this comparison", none),
            .plus, .minus, .star, .slash, .percent, .amp, .pipe, .caret, .less_less, .greater_greater => w.say(.unused_value, x.loc, "nobody uses this value", none),
            else => {},
        }
    }

    fn isComparison(k: Kind) bool {
        return switch (k) {
            .equal_equal, .bang_equal, .less, .greater, .less_equal, .greater_equal => true,
            else => false,
        };
    }

    fn binary(w: *Walk, x: *const Tree) void {
        const u = w.p.u;
        const k: Kind = @fromBackingInt(x.sub);
        switch (k) {
            .slash, .percent => if (w.p.u.types.isInteger(x.ty) and w.number(x.b) == 0) w.say(.division_by_zero, x.loc, "this divides by zero", none),
            .pipe_pipe, .pipe, .amp, .caret => {
                var inner: [2]Kind = .{ .eof, .eof };
                for ([2]u32{ x.a, x.b }, &inner) |e, *to| {
                    const y = u.tree(w.plain(e));
                    if (y.op != .binary) continue;
                    to.* = @fromBackingInt(y.sub);
                    // `a || b && "why"`
                    if (k == .pipe_pipe and (u.tree(w.bare(y.a)).op == .string or u.tree(w.bare(y.b)).op == .string)) to.* = .eof;
                }
                for (inner) |y| {
                    if (k == .pipe_pipe and y == .amp_amp) w.say(.logical_op_parentheses, x.loc, "'&&' goes before '||': brackets would say so", none);
                    if ((k == .pipe or k == .caret) and y == .amp) w.say(.bitwise_op_parentheses, x.loc, "'&' goes before this operator: brackets would say so", none);
                    if (k == .pipe and y == .caret) w.say(.bitwise_op_parentheses, x.loc, "'^' goes before '|': brackets would say so", none);
                }
                if (k != .pipe_pipe and isComparison(inner[0]) != isComparison(inner[1])) {
                    // `flags & 1 == 0`, but not `a & (b == c)` nor bools on both sides.
                    const other = u.tree(w.plain(if (isComparison(inner[0])) x.b else x.a)).ty;
                    if (w.kind(other) != .bool) w.say(.parentheses, x.loc, "the comparison goes before this operator: brackets would say so", none);
                }
            },
            else => if (isComparison(k)) w.signs(x, k == .equal_equal or k == .bang_equal),
        }
    }

    /// A signed value that is compared as an unsigned one.
    fn signs(w: *Walk, x: *const Tree, equality: bool) void {
        if (!w.may(.sign_compare)) return;
        const u = w.p.u;
        const t = &u.types;
        for ([2][2]u32{ .{ x.a, x.b }, .{ x.b, x.a } }) |e| {
            const c = w.tree(e[0]);
            if (c.op != .cast or c.sub != @backingInt(unit.CastKind.implicit) or !t.isInteger(c.ty) or t.isSigned(c.ty)) continue;
            const from = u.tree(c.a).ty;
            if (!t.isInteger(from) or !t.isSigned(from) or !w.maybeNegative(c.a)) continue;
            if (equality) {
                // No negative number becomes one so small.
                const bits = t.intBits(c.ty);
                if (w.number(e[1])) |v| if (bits < 128 and v < @as(i128, 1) << @intCast(bits - 1)) continue;
                const o = w.tree(e[1]);
                if (o.op == .cast and t.isInteger(u.tree(o.a).ty) and !t.isSigned(u.tree(o.a).ty) and t.intBits(u.tree(o.a).ty) < bits) continue;
            }
            w.say(.sign_compare, x.loc, "this compares a signed value with an unsigned one: negative values become large", none);
        }
    }

    fn maybeNegative(w: *const Walk, i: u32) bool {
        const u = w.p.u;
        const t = &u.types;
        if (w.number(i)) |v| return v < 0;
        const x = w.tree(i);
        if (!t.isInteger(x.ty) or !t.isSigned(x.ty)) return w.kind(x.ty) == .enum_ and t.isSigned(check.valueType(w.p, x.ty));
        return switch (x.op) {
            .paren => w.maybeNegative(x.a),
            .cast => blk: {
                const from = u.tree(x.a).ty;
                const v = if (w.kind(from) == .enum_) check.valueType(w.p, from) else from;
                if (!t.isInteger(v)) break :blk true;
                if (t.intBits(v) < t.intBits(x.ty) and !t.isSigned(v)) break :blk false;
                if (t.intBits(v) > t.intBits(x.ty) or !t.isSigned(v)) break :blk true;
                break :blk w.maybeNegative(x.a);
            },
            .conditional => w.maybeNegative(x.b) or w.maybeNegative(x.c),
            .binary => switch (@as(Kind, @fromBackingInt(x.sub))) {
                .amp => w.maybeNegative(x.a) and w.maybeNegative(x.b),
                .comma => w.maybeNegative(x.b),
                .percent, .greater_greater => w.maybeNegative(x.a),
                .plus, .star, .slash, .pipe, .caret => w.maybeNegative(x.a) or w.maybeNegative(x.b),
                else => true,
            },
            else => true,
        };
    }

    fn deleted(w: *Walk, x: *const Tree) void {
        if (!w.may(.delete_non_virtual_dtor) and !w.may(.delete_abstract_non_virtual_dtor)) return;
        const u = w.p.u;
        const c = u.classType(u.types.pointee(u.tree(x.a).ty)) orelse return;
        const k = u.classOf(c).*;
        if (!k.polymorphic or k.final or x.flags.braces) return;
        const d = w.destructor(c);
        if (d != none and (u.funcOf(d).virtual or u.funcOf(d).final)) return;
        w.say(if (k.abstract) .delete_abstract_non_virtual_dtor else .delete_non_virtual_dtor, x.loc, "'{s}' has virtual functions but no virtual destructor: only the part of this class is destroyed if the object is of a derived one", u.decl(c).name);
    }

    // ---- printf ----

    const printers = [_]struct { []const u8, u32 }{
        .{ "printf", 0 },     .{ "fprintf", 1 },           .{ "sprintf", 1 },       .{ "snprintf", 2 },
        .{ "dprintf", 1 },    .{ "asprintf", 1 },          .{ "syslog", 1 },        .{ "__printf_chk", 1 },
        .{ "__fprintf_chk", 2 },
    };

    fn format(w: *Walk, x: *const Tree) void {
        if (!w.may(.format) and !w.may(.format_security)) return;
        const u = w.p.u;
        const c = u.tree(x.a).*;
        if (c.op != .name or u.decl(c.a).kind != .function or !u.decl(c.a).flags.c_linkage) return;
        const name = u.text(u.decl(c.a).name);
        const at = for (printers) |f| {
            if (std.mem.eql(u8, f[0], name)) break f[1];
        } else return;
        const args = u.list(x.b);
        if (at >= args.len) return;
        const s = u.tree(w.bare(args[at])).*;
        if (s.op != .string) {
            // An array is a text that is in the program, whatever its name.
            if (args.len == at + 1 and w.kind(s.ty) == .pointer and s.op != .conditional) w.say(.format_security, x.loc, "the format is no text of the program, and nothing follows it: use \"%s\"", none);
            return;
        }
        if (s.sub != 0) return;
        w.conversions(u.strings.items[s.a..][0..s.b], args[at + 1 ..], x.loc);
    }

    fn conversions(w: *Walk, text: []const u8, args: []const u32, where: u32) void {
        const u = w.p.u;
        var used: usize = 0;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == 0) break;
            if (text[i] != '%') continue;
            const start = i;
            i += 1;
            while (i < text.len and std.mem.indexOfScalar(u8, "-+ #0'", text[i]) != null) i += 1;
            for (0..2) |part| {
                if (part == 1) {
                    if (i >= text.len or text[i] != '.') break;
                    i += 1;
                }
                if (i < text.len and text[i] == '*') {
                    i += 1;
                    if (used < args.len and !w.fits(args[used], 'd', 4)) w.say(.format, u.tree(args[used]).loc, "'*' in the format needs an int", none);
                    used += 1;
                } else while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
            }
            const word = u.target.word();
            var size: u32 = 4;
            if (i < text.len) switch (text[i]) {
                'h' => {
                    i += 1;
                    if (i < text.len and text[i] == 'h') i += 1;
                },
                'l' => {
                    i += 1;
                    size = u.target.longSize();
                    if (i < text.len and text[i] == 'l') {
                        i += 1;
                        size = 8;
                    }
                },
                'j', 'q' => {
                    i += 1;
                    size = 8;
                },
                'z', 't' => {
                    i += 1;
                    size = word;
                },
                'L' => {
                    i += 1;
                    size = 16;
                },
                'I' => {
                    if (!std.mem.startsWith(u8, text[i..], "I64")) return;
                    i += 3;
                    size = 8;
                },
                else => {},
            };
            if (i >= text.len) return w.say(.format, where, "the format ends within a conversion", none);
            switch (text[i]) {
                '%', 'm' => continue,
                'd', 'i', 'o', 'u', 'x', 'X', 'c', 's', 'p', 'n', 'f', 'F', 'e', 'E', 'g', 'G', 'a', 'A' => {},
                // Others are known to some libraries: nothing is certain from here on.
                else => return,
            }
            if (used >= args.len) return w.say(.format, where, "the format needs more values than there are", none);
            if (!w.fits(args[used], text[i], size)) {
                const own = u.symbols.intern(text[start .. i + 1]) catch return;
                w.say(.format, u.tree(args[used]).loc, "'{s}' in the format does not fit the type of this value", own);
            }
            used += 1;
        }
        if (used < args.len) w.say(.format, u.tree(args[used]).loc, "the format does not use this value", none);
    }

    fn fits(w: *const Walk, e: u32, conversion: u8, size: u32) bool {
        const u = w.p.u;
        const t = &u.types;
        const ty = u.tree(e).ty;
        const k = w.kind(ty);
        switch (conversion) {
            'd', 'i', 'o', 'u', 'x', 'X' => {
                const v = check.valueType(w.p, ty);
                return t.isInteger(v) and t.intBits(v) <= size * 8 and (t.intBits(v) == size * 8 or size == 4);
            },
            'c' => return t.isInteger(ty) and t.intBits(ty) <= 32,
            'f', 'F', 'e', 'E', 'g', 'G', 'a', 'A' => return if (size == 16) k == .ldouble or k == .float128 else k == .double,
            's' => {
                if (k != .pointer) return false;
                return switch (w.kind(t.pointee(ty))) {
                    .char, .schar, .uchar, .char8, .void => true,
                    // `%ls`
                    .wchar => size != 4 or u.target.longSize() == 4,
                    else => false,
                };
            },
            'p', 'n' => return k == .pointer or k == .nullptr,
            else => return true,
        }
    }
};
