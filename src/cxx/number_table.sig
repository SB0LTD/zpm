//! @zpm/cxx: arrays of numbers as bytes: a tree `bytes` instead of a tree for every element, so that tables
//! of millions of elements take the room they have in the object file. `array` makes one when the values are
//! constant; everything else goes the way of all initializers. Lists may have trees `table` for the tokens
//! of pp_tables.sig: only where `Parser.list_type` says that an object of numbers is made, and
//! `expanded` turns them into the elements they stand for.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const layout = @import("layout.sig");
const exprs = @import("expr.sig");
const check = @import("check.sig");
const convert = @import("convert.sig");
const constant = @import("constant.sig");
const pp_tables = @import("pp_tables.sig");

const none = base.none;
const Error = base.Error;
const Parser = parser.Parser;
const Tree = unit.Tree;
const Type = types.Type;

/// Lists with fewer elements stay trees, unless they have a table or name elements far away.
const least = pp_tables.least;

/// Constant objects with more bytes have no cells, when `isData` says that they need none.
pub const large = 1 << 16;

fn tableAt(p: *const Parser, n: u32) pp_tables.Table {
    return p.u.lines.?.tables.at(n).*;
}

// ---- lists ----

/// At a token `table` of a list in braces: puts it on the stack as one item or, where not only numbers are
/// made, as all its elements.
pub fn item(p: *Parser) Error!void {
    const u = p.u;
    const where = p.loc();
    if (u.lines == null) return p.fail("a value is expected here");
    const n = u.symbols.list.at(p.token().sym).file;
    p.next();
    // `std::array` may not have its members yet.
    if (p.list_type != types.no_type and !u.types.isDependent(p.list_type)) _ = try convert.needClass(p, p.list_type, where);
    if (isPlain(p, p.list_type)) {
        _ = try u.stack.add(try p.make(.{ .op = .table, .a = n, .ty = .basic(.int), .loc = where, .flags = .{ .checked = true } }));
    } else try push(p, n);
}

/// The elements of table `n`, as trees on the stack.
fn push(p: *Parser, n: u32) Error!void {
    var w: pp_tables.Walk = .{ .t = tableAt(p, n) };
    while (w.next()) |it| _ = try p.u.stack.add(try number(p, &it));
}

fn number(p: *Parser, it: *const pp_tables.Item) Error!u32 {
    if (it.text.len == 0) return exprs.integer(p, it.loc, it.byte, .basic(.int));
    const e = try exprs.numberFrom(p, it.text, it.loc);
    if (it.sign == 0) return e;
    const s = try p.over(.unary, it.loc, &.{e}, .{ .op = .unary, .sub = @backingInt(if (it.sign == '-') lex.Kind.minus else lex.Kind.plus), .a = e });
    try check.settle(p, s);
    return s;
}

/// The same list without trees `table`.
pub fn expanded(p: *Parser, items: []const u32) Error![]const u32 {
    const u = p.u;
    for (items) |e| {
        if (u.tree(e).op == .table) break;
    } else return items;
    const mark = u.stack.len;
    for (items) |e| {
        const x = u.tree(e).*;
        if (x.op == .table) try push(p, x.a) else _ = try u.stack.add(e);
    }
    return u.list(try u.popList(mark));
}

/// Whether `ty` is an array or a class of numbers, pointers and the like, whose values are read by `array`
/// or by those who know trees `table`.
pub fn isPlain(p: *const Parser, ty: Type) bool {
    if (ty == types.no_type) return false;
    return switch (p.u.types.kind(ty)) {
        .array, .record => isPart(p, ty),
        else => false,
    };
}
fn isPart(p: *const Parser, ty: Type) bool {
    const u = p.u;
    const t = &u.types;
    switch (t.kind(ty)) {
        .array => return !t.node(ty).flags.by_expr and isPart(p, t.node(ty).a),
        .record => {
            const class = u.classType(ty) orelse return false;
            const c = u.classOf(class).*;
            if (!c.complete) return false;
            if (u.options.c) return true;
            if (!c.aggregate or c.nbases != 0) return false;
            for (u.fieldsOf(class)) |f| if (!isPart(p, u.decl(f).ty)) return false;
            return true;
        },
        .pointer, .enum_ => return true,
        else => return t.isArithmetic(ty),
    }
}

/// How much there was before an element was read.
pub const Before = struct { trees: u32, reals: u32 };
pub fn before(p: *const Parser) Before {
    return .{ .trees = p.u.trees.len, .reals = p.u.reals.len };
}

/// The last element of a long list, on the stack: a cast or a calculation with numbers becomes one number,
/// and the trees that were made since `m` are given back.
pub fn fold(p: *Parser, m: Before) Error!void {
    const u = p.u;
    const at = u.stack.len - 1;
    const e = u.stack.items[at];
    if (e < m.trees or !isSimple(u, e)) return;
    switch (u.tree(e).op) {
        .int, .real => return,
        else => {},
    }
    try check.settle(p, e);
    const x = u.tree(e).*;
    if (x.category != .prvalue or !u.types.isArithmetic(x.ty)) return;
    const v = try quietly(p, e) orelse return;
    switch (v) {
        .int => |n| {
            u.trees.len = m.trees;
            u.reals.len = m.reals;
            u.stack.items[at] = try exprs.integer(p, x.loc, @as(u128, @bitCast(n)) & exprs.maskOf(u.types.intBits(x.ty)), x.ty.bare());
        },
        .real => |r| {
            u.trees.len = m.trees;
            u.reals.len = m.reals;
            u.stack.items[at] = try p.make(.{ .op = .real, .a = try u.reals.add(r), .ty = x.ty.bare(), .loc = x.loc, .flags = .{ .checked = true } });
        },
        else => {},
    }
}

/// Whether there are only numbers in it: nothing else has its trees then.
fn isSimple(u: *const unit.Unit, e: u32) bool {
    const x = u.tree(e);
    return switch (x.op) {
        .int, .real => true,
        .paren => isSimple(u, x.a),
        .cast => !u.types.isDependent(x.ty) and u.types.isArithmetic(x.ty) and isSimple(u, x.a),
        .unary => switch (@as(lex.Kind, @fromBackingInt(x.sub))) {
            .plus, .minus, .tilde, .bang => isSimple(u, x.a),
            else => false,
        },
        .binary => x.sub != @backingInt(lex.Kind.comma) and isSimple(u, x.a) and isSimple(u, x.b),
        else => false,
    };
}

/// The value of `e`, without a word when it has none.
fn quietly(p: *Parser, e: u32) Error!?constant.Value {
    const log = p.u.log;
    const refused = log.refused;
    log.quiet += 1;
    defer {
        log.quiet -= 1;
        log.refused = refused;
    }
    return constant.value(p, e) catch |err| if (err == error.NoSpace) return err else null;
}

// ---- arrays ----

/// The array that is being made: its elements stand at the end of `Unit.strings`.
const Out = struct {
    p: *Parser,
    of: Type,
    size: u32,
    float: bool,
    is_bool: bool,
    signed: bool,
    /// The largest value of an integer.
    most: u64,
    first: u32,
    /// So many elements have bytes; those behind them are zero.
    n: u64 = 0,
    /// Something else was put behind the bytes.
    broken: bool = false,
    other: [16]u8 = undefined,

    fn place(o: *Out, i: u64) Error![]u8 {
        const s = &o.p.u.strings;
        if (o.broken or @as(u64, o.first) + o.n * o.size != s.len) {
            o.broken = true;
            return o.other[0..o.size];
        }
        if (i >= o.n) {
            const more = std.math.mul(u64, i + 1 - o.n, o.size) catch return error.NoSpace;
            if (more > std.math.maxInt(u32) - s.len) return error.NoSpace;
            const at = try s.grow(@intCast(more));
            // Every element is written, but for a gap.
            if (i != o.n) @memset(s.items[at..][0..@intCast(more)], 0);
            o.n = i + 1;
        }
        return s.items[@intCast(o.first + i * o.size)..][0..o.size];
    }
    fn write(o: *Out, i: u64, x: u128) Error!void {
        const to = try o.place(i);
        const big = o.p.u.target.isBig();
        for (0..to.len) |k| to[if (big) to.len - 1 - k else k] = @truncate(x >> @intCast(8 * k));
    }
    /// The bits of an element with the value `v`; null when bytes cannot say it.
    fn bits(o: *const Out, v: constant.Value) ?u128 {
        switch (v) {
            .int => |x| return if (o.float) null else @as(u128, @bitCast(x)),
            .real => |x| {
                if (!o.float) return null;
                // Which bits one has is not the same everywhere.
                if (std.math.isNan(x)) return null;
                return o.realBits(x);
            },
            else => return null,
        }
    }
    fn realBits(o: *const Out, x: f128) u128 {
        return if (o.size == 4) @as(u32, @bitCast(@as(f32, @floatCast(x)))) else @as(u64, @bitCast(@as(f64, @floatCast(x))));
    }

    /// The bits of `e` as an element; null when it is not constant. An error is said.
    fn valueOf(o: *Out, e: u32) Error!?u128 {
        const p = o.p;
        const m = before(p);
        const given_back = isSimple(p.u, e);
        try convert.refuseNarrowing(p, e, o.of);
        const v = try quietly(p, try convert.into(p, e, o.of, .{})) orelse return null;
        if (given_back) {
            p.u.trees.len = m.trees;
            p.u.reals.len = m.reals;
        }
        return o.bits(v);
    }
    /// The same of an element of a table.
    fn itemValue(o: *Out, it: *const pp_tables.Item) Error!?u128 {
        if (o.quick(it)) |x| return x;
        const p = o.p;
        const m = before(p);
        const e = try number(p, it);
        const given_back = isSimple(p.u, e);
        const x = try o.valueOf(e);
        if (given_back and x != null) {
            p.u.trees.len = m.trees;
            p.u.reals.len = m.reals;
        }
        return x;
    }

    /// The usual ones, where nothing is lost and nothing has to be said.
    fn quick(o: *const Out, it: *const pp_tables.Item) ?u128 {
        const minus = it.sign == '-';
        const x: Whole = if (it.text.len == 0) .{ .v = it.byte } else whole(it.text) orelse {
            if (!o.float) return null;
            const r = fraction(it.text) orelse return null;
            return o.realBits(if (minus) -r else r);
        };
        if (o.float) {
            // As much as every kind of them holds.
            if (x.v > 1 << 24 or (minus and !x.signed)) return null;
            const r: f128 = @floatFromInt(x.v);
            return o.realBits(if (minus and x.v != 0) -r else r);
        }
        if (!minus or x.v == 0) return if (x.v <= o.most) x.v else null;
        if (o.is_bool or !x.signed) return null;
        if (o.signed) {
            if (x.v > o.most + 1) return null;
        } else if (!o.p.u.options.c or x.v > o.most) return null;
        return 0 -% @as(u128, x.v);
    }
};

/// `signed`: its type is, whatever the value: it is decimal and has no `u`.
const Whole = struct { v: u64, signed: bool = true };

/// An integer that every compiler gives the same value: not more than 60 bits.
fn whole(text: []const u8) ?Whole {
    var i: usize = 0;
    var x: Whole = .{ .v = 0 };
    if (text[0] != '0' or text.len == 1) {
        while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {
            if (x.v >= 1 << 56) return null;
            x.v = x.v * 10 + (text[i] - '0');
        }
        if (i == 0) return null;
    } else if (text[1] == 'x' or text[1] == 'X') {
        x.signed = false;
        i = 2;
        while (i < text.len) : (i += 1) {
            const d: u64 = switch (text[i]) {
                '0'...'9' => |c| c - '0',
                'a'...'f' => |c| c - 'a' + 10,
                'A'...'F' => |c| c - 'A' + 10,
                else => break,
            };
            if (x.v >= 1 << 56) return null;
            x.v = x.v * 16 + d;
        }
        if (i == 2) return null;
    } else {
        x.signed = false;
        i = 1;
        while (i < text.len and text[i] >= '0' and text[i] <= '7') : (i += 1) {
            if (x.v >= 1 << 56) return null;
            x.v = x.v * 8 + (text[i] - '0');
        }
        // `0u`
        if (i == 1) x.signed = true;
    }
    if (i == text.len) return x;
    const suffix = text[i..];
    if (suffix.len > 3) return null;
    for ([_][]const u8{ "l", "L", "ll", "LL" }) |s| if (std.mem.eql(u8, s, suffix)) return x;
    x.signed = false;
    for ([_][]const u8{ "u", "U", "ul", "UL", "uL", "Ul", "ull", "ULL", "uLL", "Ull" }) |s| if (std.mem.eql(u8, s, suffix)) return x;
    return null;
}

/// A decimal `double` or `float`, as literal.sig reads it.
fn fraction(text: []const u8) ?f128 {
    const single = text[text.len - 1] == 'f' or text[text.len - 1] == 'F';
    const s = if (single) text[0 .. text.len - 1] else text;
    var point = false;
    var exponent = false;
    for (s, 0..) |c, i| switch (c) {
        '0'...'9' => {},
        '.' => {
            if (point or exponent or i == 0 or i + 1 == s.len or !std.ascii.isDigit(s[i + 1])) return null;
            point = true;
        },
        'e', 'E' => {
            if (exponent or i == 0) return null;
            exponent = true;
        },
        '+', '-' => if (i == 0 or (s[i - 1] != 'e' and s[i - 1] != 'E')) return null,
        else => return null,
    };
    if (!(point or exponent) or !std.ascii.isDigit(s[s.len - 1])) return null;
    if (single) return @as(f128, std.fmt.parseFloat(f32, s) catch return null);
    return @as(f128, std.fmt.parseFloat(f64, s) catch return null);
}

/// The array `ty` from the values in its braces, when it is worth it and all of them are constant numbers;
/// null: the caller has to do it. Several dimensions are only read here without inner braces.
pub fn array(p: *Parser, ty: Type, items: []const u32, where: u32) Error!?u32 {
    const u = p.u;
    const t = &u.types;
    if (u.options.keep) return null;
    var of = t.node(ty).a;
    var row: u64 = 1;
    while (t.kind(of) == .array) {
        if (t.node(of).flags.unknown or t.node(of).flags.by_expr) return null;
        row *|= t.arrayLen(of);
        of = t.node(of).a;
    }
    if (row == 0) return null;
    of = of.bare();
    const kind = t.kind(of);
    const float = kind == .float or kind == .double;
    if (kind == .bitint or !(float or t.isInteger(of))) return null;
    var worth = items.len >= least;
    for (items) |e| {
        const x = u.tree(e);
        switch (x.op) {
            .table => worth = true,
            .designated => {
                if (x.sub != 1 or row != 1) return null;
                switch (u.tree(x.b).op) {
                    .designated, .braced, .string => return null,
                    else => {},
                }
                if (x.c >= least) worth = true;
            },
            .braced, .string => return null,
            else => {},
        }
    }
    if (!worth) return null;
    const size: u32 = @intCast((try layout.sizeOf(u, of, where)).size);
    if (size > 16) return null;
    const n_bits = if (float) 32 else t.intBits(of);
    const signed = t.isSigned(of);
    var o: Out = .{
        .p = p,
        .of = of,
        .size = size,
        .float = float,
        .is_bool = kind == .bool,
        .signed = signed,
        .most = if (kind == .bool) 1 else if (n_bits >= 64) std.math.maxInt(i64) else (@as(u64, 1) << @intCast(n_bits - @intFromBool(signed))) - 1,
        .first = u.strings.len,
    };
    const folding = p.folding;
    p.folding = folding or u.options.c;
    defer p.folding = folding;

    const open = t.node(ty).flags.unknown;
    const len: u64 = if (open) std.math.maxInt(u64) else std.math.mul(u64, t.arrayLen(ty), row) catch return error.NoSpace;
    var at: u64 = 0;
    // Behind the last element that was named.
    var high: u64 = 0;
    // What the elements from `o.n` on have, to the end.
    var rest: u32 = none;
    const good = scan: for (items, 0..) |e, k| {
        const x = u.tree(e).*;
        if (x.op == .designated) {
            if (x.c >= len) return p.failAt(x.loc, "the index is not in the array", none);
            const v = try o.valueOf(x.b) orelse break :scan false;
            at = @as(u64, x.c) + 1;
            high = @max(high, at);
            if (v == 0) {
                for (x.a..@intCast(@max(x.a, @min(o.n, at)))) |i| try o.write(i, 0);
                continue;
            }
            // A long one that goes on to the end is not written down.
            const last = k + 1 == items.len and high == at and (open or at == len) and at - @min(at, @max(o.n, x.a)) >= 4 * least;
            if (last and x.a > o.n) _ = try o.write(x.a - 1, 0);
            const end = if (last) o.n else at;
            for (x.a..@intCast(@max(x.a, end))) |i| try o.write(i, v);
            if (last) {
                // What there is to say was said by `valueOf`.
                p.u.log.quiet += 1;
                defer p.u.log.quiet -= 1;
                rest = try convert.into(p, x.b, of, .{});
            }
            continue;
        }
        if (x.op != .table) {
            if (at >= len) break :scan try leaveOut(p, items[k + 1 ..], x.loc);
            try o.write(at, try o.valueOf(e) orelse break :scan false);
            at += 1;
            high = @max(high, at);
            continue;
        }
        var w: pp_tables.Walk = .{ .t = tableAt(p, x.a) };
        while (w.next()) |it| {
            if (at >= len) {
                high = @max(high, at);
                break :scan try leaveOut(p, items[k + 1 ..], it.loc);
            }
            try o.write(at, try o.itemValue(&it) orelse break :scan false);
            at += 1;
        }
        high = @max(high, at);
    } else true;
    if (!good or o.broken or @as(u64, o.first) + o.n * size != u.strings.len) {
        if (!o.broken) u.strings.len = o.first;
        return null;
    }
    // Zeros at the end are not kept.
    if (rest == none) {
        const bytes = u.strings.items[o.first..u.strings.len];
        var end = bytes.len;
        while (end != 0 and bytes[end - 1] == 0) end -= 1;
        o.n = std.math.divCeil(u64, end, size) catch unreachable;
        u.strings.len = o.first + @as(u32, @intCast(o.n * size));
    }
    const made = if (!open) ty else try t.array(t.node(ty).a, std.math.divCeil(u64, high, row) catch unreachable);
    return try p.make(.{ .op = .bytes, .a = o.first, .b = @intCast(o.n * size), .c = rest, .ty = made, .loc = where, .flags = .{ .checked = true } });
}

/// The array has no room for the value at `where`, and `more` is what comes after it. false: some of that
/// says where it belongs, which is left to the caller of `array`.
fn leaveOut(p: *Parser, more: []const u32, where: u32) Error!bool {
    for (more) |e| if (p.u.tree(e).op == .designated) return false;
    if (!p.u.options.c) return p.failAt(where, "there are more initializers than members", none);
    p.u.log.note(.warning, where, "there are more initializers than members: the others are left out", none);
    return true;
}

// ---- the values ----

/// The type of the elements of the array `ty`, behind all dimensions.
pub fn elementOf(u: *const unit.Unit, ty: Type) Type {
    var of = ty;
    while (u.types.kind(of) == .array) of = u.types.node(of).a;
    return of.bare();
}

/// Element `k` of the tree `bytes` `x`, whose elements are of type `of` and have `size` bytes; null: it is
/// what tree `x.c` says.
pub fn valueAt(p: *const Parser, x: *const Tree, of: Type, size: u64, k: u64) ?constant.Value {
    const u = p.u;
    const float = u.types.isFloat(of);
    const at = k * size;
    var v: u128 = 0;
    if (at < x.b) {
        const from = u.strings.items[@intCast(x.a + at)..][0..@intCast(size)];
        for (from, 0..) |b, i| v |= @as(u128, b) << @intCast(8 * (if (u.target.isBig()) from.len - 1 - i else i));
    } else if (x.c != none) return null;
    if (!float) return .{ .int = constant.wrap(p, of, @bitCast(v)) };
    return .{ .real = if (size == 4) @as(f32, @bitCast(@as(u32, @truncate(v)))) else @as(f64, @bitCast(@as(u64, @truncate(v)))) };
}

/// Whether everything in the object that tree `e` makes is constant and stands there as it is written:
/// static_data.sig can write it, and nothing needs to be computed before the program runs.
pub fn isData(p: *Parser, e: u32) Error!bool {
    const u = p.u;
    const x = u.tree(e).*;
    switch (x.op) {
        .bytes, .int, .real => return true,
        .string => return u.types.kind(x.ty) == .array,
        .paren => return isData(p, x.a),
        .braced => {
            if (u.types.kind(x.ty) != .array) return false;
            for (0..u.list(x.b).len) |k| if (!try isData(p, u.list(x.b)[k])) return false;
            return x.c == none or try isData(p, x.c);
        },
        .construct => {
            if (x.a != none or x.flags.alt) return false;
            const class = u.classType(x.ty) orelse return false;
            const c = u.classOf(class).*;
            if (c.nbases != 0 or c.polymorphic or u.list(x.b).len != c.nfields) return false;
            for (0..c.nfields) |k| {
                const d = u.fieldsOf(class)[k];
                const v = u.list(x.b)[k];
                if (v == none) {
                    if (!u.decl(d).init_tokens.empty()) return false;
                } else if (u.types.isRef(u.decl(d).ty) or !try isData(p, v)) return false;
            }
            return true;
        },
        else => {},
    }
    if (!u.types.isScalar(x.ty) or x.category != .prvalue) return false;
    return switch (try quietly(p, e) orelse return false) {
        .int, .real => true,
        .address => |a| switch (a.base) {
            .nothing => true,
            // The address of what is in a DLL is only known to the running program.
            .decl => switch (u.decl(a.x).kind) {
                .function => true,
                .variable => !u.target.msvc() and isStatic(u, a.x),
                else => false,
            },
            .string => true,
            else => false,
        },
        .nothing => false,
    };
}
pub fn isStatic(u: *const unit.Unit, d: u32) bool {
    const x = u.decl(d);
    if (x.flags.static or x.flags.@"extern") return true;
    return switch (u.scope(x.scope).kind) {
        .global, .namespace => true,
        else => false,
    };
}

/// What is read in an object without the cells of all of it.
pub const Found = union(enum) { value: constant.Value, tree: u32 };

/// The value of type `want` that is `offset` bytes from the start of the object of type `ty` that tree `e`
/// makes; null: whoever asks has to make the object.
pub fn find(p: *Parser, e_: u32, ty_: Type, offset: u64, want: Type) Error!?Found {
    const u = p.u;
    const t = &u.types;
    var e = e_;
    var ty = ty_;
    var at = offset;
    while (e != none) {
        const x = u.tree(e).*;
        if (x.op == .paren) {
            e = x.a;
            continue;
        }
        switch (t.kind(ty)) {
            .array => {
                if (x.op == .bytes) {
                    const of = elementOf(u, x.ty);
                    const size = (try layout.sizeOf(u, of, x.loc)).size;
                    if (at % size != 0 or at / size >= (try layout.sizeOf(u, x.ty, x.loc)).size / size or !of.sameBare(want)) return null;
                    return if (valueAt(p, &x, of, size, at / size)) |v| .{ .value = v } else .{ .tree = x.c };
                }
                if (x.op != .braced) return null;
                const of = t.node(ty).a;
                const size = (try layout.sizeOf(u, of, x.loc)).size;
                if (size == 0 or at / size >= t.arrayLen(ty)) return null;
                const k: usize = @intCast(at / size);
                if (k >= u.list(x.b).len and x.c == none and t.isArithmetic(want)) return .{ .value = if (t.isFloat(want)) .{ .real = 0 } else .{ .int = 0 } };
                e = if (k < u.list(x.b).len) u.list(x.b)[k] else x.c;
                ty = of;
                at %= size;
            },
            .record => {
                if (x.op != .construct or x.a != none) return null;
                const class = u.classType(ty) orelse return null;
                const c = u.classOf(class).*;
                if (c.nbases != 0 or c.key == .@"union" or u.list(x.b).len != c.nfields) return null;
                var next: ?usize = null;
                for (0..c.nfields) |k| {
                    const d = u.fieldsOf(class)[k];
                    const f = u.fieldOf(d).*;
                    if (u.types.isRef(u.decl(d).ty)) return null;
                    if (at < f.offset or at - f.offset >= (try layout.sizeOf(u, u.decl(d).ty, x.loc)).size) continue;
                    if (f.is_bits) return null;
                    next = k;
                }
                const k = next orelse return null;
                const d = u.fieldsOf(class)[k];
                e = u.list(x.b)[k];
                ty = u.decl(d).ty;
                at -= u.fieldOf(d).offset;
            },
            else => return if (at == 0 and ty.sameBare(want) and t.isArithmetic(ty)) .{ .tree = e } else null,
        }
    }
    return null;
}

test {
    _ = @import("number_table_test.sig");
}
