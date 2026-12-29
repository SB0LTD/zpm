//! @zpm/cxx: the values of constant expressions: checked trees are carried out, constexpr
//! functions included. Numbers, addresses and arrays of numbers are supported; objects of
//! classes are not yet, and are an error where a constant is needed.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const features = @import("features.sig");
const parser = @import("parser.sig");
const exprs = @import("expr.sig");
const stmts = @import("stmt.sig");
const template = @import("template.sig");
const check = @import("check.sig");

const none = base.none;
const Error = base.Error;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Type = types.Type;

pub const Address = struct {
    /// Of a declaration, or of a string's tree; none: null.
    decl: u32 = none,
    string: u32 = none,
    /// Which call's variable, by its place in `Parser.locals`; none: not a local one.
    local: u32 = none,
    /// Bytes from its start.
    offset: i64 = 0,

    fn sameObject(a: Address, b: Address) bool {
        return a.decl == b.decl and a.string == b.string and a.local == b.local;
    }
    pub fn isNull(a: Address) bool {
        return a.decl == none and a.string == none and a.offset == 0;
    }
};

pub const Value = union(enum) {
    /// As wide as its type and extended: with the sign for signed types.
    int: i128,
    real: f128,
    /// A pointer's value, or where an lvalue is.
    address: Address,
    nothing,
};

pub const Local = struct { decl: u32, value: Value, set: bool };

/// What a computation may cost before it is an error.
const max_steps = 4_000_000;

// ---- asking ----

pub fn value(p: *Parser, e: u32) Error!Value {
    var r: Runner = .{ .p = p, .frame = p.locals.len };
    defer p.locals.len = r.frame;
    return r.eval(e);
}

pub fn integer(p: *Parser, e: u32) Error!i128 {
    const where = p.u.tree(e).loc;
    const v = try value(p, e);
    if (v != .int) return p.failAt(where, "an integer is expected here", none);
    return v.int;
}

pub fn unsigned(p: *Parser, e: u32) Error!u64 {
    const n = try integer(p, e);
    if (n < 0 or n > std.math.maxInt(u64)) return p.failAt(p.u.tree(e).loc, "this number is out of range", none);
    return @intCast(n);
}

pub fn truth(p: *Parser, e: u32) Error!bool {
    const c = try check.toBool(p, e);
    return try integer(p, c) != 0;
}

/// A number brought to the width and sign of type `t`.
pub fn wrap(p: *const Parser, t: Type, x: i128) i128 {
    const v = check.valueType(p, t);
    const bits = p.u.types.intBits(v);
    if (p.u.types.kind(v) == .bool) return @intFromBool(x != 0);
    if (bits == 0 or bits >= 128) return x;
    const n: u7 = @intCast(128 - bits);
    if (p.u.types.isSigned(v)) return (x << n) >> n;
    return @bitCast((@as(u128, @bitCast(x)) << n) >> n);
}

fn isUnsigned128(p: *const Parser, t: Type) bool {
    const v = check.valueType(p, t);
    return p.u.types.intBits(v) == 128 and !p.u.types.isSigned(v);
}

/// The call operator of a lambda without captures.
fn isPlainLambda(u: *const unit.Unit, f: u32) bool {
    const c = u.memberOf(f) orelse return false;
    return u.classOf(c).lambda and u.classOf(c).nfields == 0 and u.funcOf(f).role == .operator;
}

const Flow = enum { next, breaks, continues, returns };

const Runner = struct {
    p: *Parser,
    /// The variables of the function being run begin here in `Parser.locals`.
    frame: u32,
    steps: u32 = 0,
    depth: u32 = 0,
    result: Value = .nothing,

    fn fail(r: *Runner, e: u32, message: []const u8) error{Invalid} {
        return r.p.failAt(r.p.u.tree(e).loc, message, none);
    }
    fn step(r: *Runner, e: u32) Error!void {
        r.steps += 1;
        if (r.steps > max_steps) return r.fail(e, "this constant takes too long to compute");
    }

    // ---- expressions ----

    /// The value, or for an lvalue where it is.
    fn eval(r: *Runner, i: u32) Error!Value {
        const p = r.p;
        const u = p.u;
        try r.step(i);
        const t = u.tree(i).*;
        if (t.flags.dependent) return r.fail(i, "this value depends on a template parameter");
        switch (t.op) {
            .int => return .{ .int = wrap(p, t.ty, @bitCast(exprs.integerOf(&t))) },
            .real => return .{ .real = u.reals.at(t.a).* },
            .null_ptr => return .{ .address = .{} },
            .string => return .{ .address = .{ .string = i } },
            .paren => return r.eval(t.a),
            .name => return r.name(i, t.a),
            .member => {
                // A static member; the object is only evaluated.
                if (t.flags.set) return r.fail(i, "this is no constant");
                if (u.decl(t.b).kind == .field) {
                    const o = try r.eval(t.a);
                    if (o != .address) return r.fail(i, "objects of classes in constants are not supported yet");
                    const f = u.fieldOf(t.b);
                    if (f.is_bits) return r.fail(i, "a bit-field in a constant is not supported yet");
                    const class = u.memberOf(t.b).?;
                    try layout.layOut(u, class);
                    var a = o.address;
                    if (a.isNull()) return r.fail(i, "a null pointer is followed");
                    a.offset +|= @intCast(u.fieldOf(t.b).offset);
                    return .{ .address = a };
                }
                return r.name(i, t.b);
            },
            .unary => return r.unary(i, &t),
            .postfix => {
                const at = try r.eval(t.a);
                const old = try r.load(t.a, at, u.tree(t.a).ty);
                try r.store(i, at, try r.stepped(i, old, u.tree(t.a).ty, t.sub == @backingInt(Kind.plus_plus)));
                return old;
            },
            .binary => return r.binary(i, &t),
            .assign => {
                const v = try r.eval(t.b);
                const at = try r.eval(t.a);
                const k: Kind = @fromBackingInt(t.sub);
                if (k == .equal) {
                    try r.store(i, at, v);
                    return at;
                }
                // check.sig left the common type in `c`.
                const ty = u.tree(t.a).ty;
                const old = try r.load(t.a, at, ty);
                const common: Type = .of(t.c);
                const x = if (u.types.kind(ty) == .pointer) old else try r.convert(i, old, ty, common);
                const y = try r.arithmetic(i, compound(k), x, v, common, common);
                try r.store(i, at, if (u.types.kind(ty) == .pointer) y else try r.convert(i, y, common, ty));
                return at;
            },
            .conditional => return r.eval(if (try r.truthOf(t.a)) t.b else t.c),
            .cast => return r.cast(i, &t),
            .index => return r.fail(i, "this is no constant"),
            .materialize => {
                const v = try r.eval(t.a);
                const l = try p.locals.add(.{ .decl = none, .value = v, .set = true });
                return .{ .address = .{ .decl = i, .local = l } };
            },
            .default_arg => return r.eval(u.decl(t.a).init),
            .call => return r.call(i, &t),
            .construct => {
                if (u.types.kind(t.ty) == .void) return .nothing;
                return r.fail(i, "objects of classes in constants are not supported yet");
            },
            .noexcept_value, .sizeof_type, .sizeof_value, .sizeof_pack, .alignof_type, .trait, .fold => return r.fail(i, "this is no constant"),
            .throw => return r.fail(i, "an exception is thrown while a constant is computed"),
            .this => return r.fail(i, "'this' is no constant"),
            else => return r.fail(i, "this is no constant"),
        }
    }

    fn name(r: *Runner, i: u32, d: u32) Error!Value {
        const p = r.p;
        const u = p.u;
        const x = u.decl(d);
        switch (x.kind) {
            .enumerator => {
                const bits: u128 = x.a | (@as(u64, x.b) << 32);
                return .{ .int = wrap(p, x.ty, @bitCast(bits)) };
            },
            .function => return .{ .address = .{ .decl = d } },
            .variable, .parameter => {
                // Of the function being run.
                var k = p.locals.len;
                while (k > r.frame) {
                    k -= 1;
                    const l = p.locals.at(k);
                    if (l.decl != d) continue;
                    // A reference is what it refers to.
                    if (u.types.isRef(x.ty)) return l.value;
                    return .{ .address = .{ .decl = d, .local = k } };
                }
                if (x.kind == .parameter) return r.fail(i, "a parameter is no constant");
                if (u.types.isRef(x.ty)) {
                    if (x.init == none) return r.fail(i, "this reference is no constant");
                    return r.eval(x.init);
                }
                return .{ .address = .{ .decl = d } };
            },
            .binding => return r.fail(i, "a structured binding in a constant is not supported yet"),
            else => return r.fail(i, "this is no constant"),
        }
    }

    /// The value of type `ty` at `v`.
    fn load(r: *Runner, i: u32, v: Value, ty: Type) Error!Value {
        const p = r.p;
        const u = p.u;
        if (v != .address) return r.fail(i, "this is no constant");
        const a = v.address;
        if (a.isNull()) return r.fail(i, "a null pointer is followed");
        if (u.classType(ty) != null) return r.fail(i, "objects of classes in constants are not supported yet");
        if (a.string != none) {
            const s = u.tree(a.string).*;
            const size: i64 = @intCast((try layout.sizeOf(u, ty, s.loc)).size);
            if (a.offset < 0 or a.offset > s.b or @mod(a.offset, size) != 0) return r.fail(i, "this is outside of the string");
            // The zero at the end is not stored.
            if (a.offset == s.b) return .{ .int = 0 };
            var x: u128 = 0;
            for (0..@intCast(size)) |k| x |= @as(u128, u.strings.items[s.a + @as(usize, @intCast(a.offset)) + k]) << @intCast(8 * k);
            return .{ .int = wrap(p, ty, @bitCast(x)) };
        }
        if (a.local != none) {
            const l = p.locals.at(a.local);
            if (l.decl != none and u.types.kind(u.decl(l.decl).ty) == .array) return r.fail(i, "local arrays in constants are not supported yet");
            if (a.offset != 0) return r.fail(i, "this is outside of the object");
            if (!l.set) return r.fail(i, "a variable without a value is read");
            if (l.decl != none and !u.decl(l.decl).ty.sameBare(ty)) return r.fail(i, "the variable is read as another type than its own");
            return l.value;
        }
        const d = u.decl(a.decl);
        if (d.kind != .variable) return r.fail(i, "this is no constant");
        const cv = u.types.cvOf(d.ty);
        if (!d.flags.constexpr and !(cv.is_const and !cv.is_volatile and (u.types.isInteger(ty) or u.types.kind(ty) == .enum_))) return r.fail(i, "this variable is no constant");
        if (d.init == none) return r.fail(i, "the value of this variable is not known here");
        return r.element(i, d.init, d.ty, a.offset, ty);
    }

    /// The value at `offset` in an object of type `object` initialized by `init`.
    fn element(r: *Runner, i: u32, init: u32, object: Type, offset: i64, ty: Type) Error!Value {
        const u = r.p.u;
        if (u.types.kind(object) == .array) {
            const of = u.types.node(object).a;
            const size: i64 = @intCast((try layout.sizeOf(u, of, u.tree(i).loc)).size);
            const n = @divFloor(offset, size);
            if (offset < 0 or n >= u.types.arrayLen(object)) return r.fail(i, "this is outside of the array");
            const t = u.tree(init).*;
            if (t.op == .string) return r.load(i, .{ .address = .{ .string = init, .offset = offset } }, ty);
            if (t.op != .braced) return r.fail(i, "the elements of this array are not known here");
            const xs = u.list(t.b);
            // What is not given is zero.
            if (n >= xs.len) return r.zero(i, ty);
            return r.element(i, xs[@intCast(n)], of, @mod(offset, size), ty);
        }
        if (offset != 0) return r.fail(i, "this is outside of the object");
        if (!object.sameBare(ty)) return r.fail(i, "the variable is read as another type than its own");
        return r.eval(init);
    }

    fn zero(r: *Runner, i: u32, ty: Type) Error!Value {
        const t = &r.p.u.types;
        if (t.isFloat(ty)) return .{ .real = 0 };
        if (t.isInteger(ty) or t.kind(ty) == .enum_) return .{ .int = 0 };
        if (t.kind(ty) == .pointer or t.kind(ty) == .nullptr) return .{ .address = .{} };
        return r.fail(i, "this type in a constant is not supported yet");
    }

    fn store(r: *Runner, i: u32, at: Value, v: Value) Error!void {
        if (at != .address or at.address.local == none) return r.fail(i, "a constant changes something outside of itself");
        const l = r.p.locals.at(at.address.local);
        if (at.address.offset != 0) return r.fail(i, "this is outside of the object");
        l.value = v;
        l.set = true;
    }

    fn truthOf(r: *Runner, i: u32) Error!bool {
        const v = try r.eval(i);
        return switch (v) {
            .int => |x| x != 0,
            else => r.fail(i, "this is no constant"),
        };
    }

    fn stepped(r: *Runner, i: u32, v: Value, ty: Type, up: bool) Error!Value {
        return switch (v) {
            .int => |x| blk: {
                const y, const over = if (up) @addWithOverflow(x, 1) else @subWithOverflow(x, 1);
                if (over != 0 and !isUnsigned128(r.p, ty)) break :blk r.fail(i, "this overflows");
                break :blk r.whole(i, ty, y);
            },
            .real => |x| .{ .real = r.round(ty, if (up) x + 1 else x - 1) },
            .address => |a| blk: {
                const size: i64 = @intCast((try layout.sizeOf(r.p.u, r.p.u.types.pointee(ty), r.p.u.tree(i).loc)).size);
                var b = a;
                b.offset +|= if (up) size else -size;
                break :blk .{ .address = b };
            },
            .nothing => r.fail(i, "this is no constant"),
        };
    }

    /// The result of an operation on integers: outside of a signed type it is no constant.
    fn whole(r: *Runner, i: u32, ty: Type, x: i128) Error!Value {
        const y = wrap(r.p, ty, x);
        const v = check.valueType(r.p, ty);
        if (r.p.u.types.isSigned(v) and y != x and r.p.u.types.rank(v) >= 4) return r.fail(i, "this overflows");
        return .{ .int = y };
    }

    fn round(r: *const Runner, ty: Type, x: f128) f128 {
        return switch (r.p.u.types.kind(ty)) {
            .float16 => @floatCast(@as(f16, @floatCast(x))),
            .float => @floatCast(@as(f32, @floatCast(x))),
            .double => @floatCast(@as(f64, @floatCast(x))),
            .ldouble => switch (r.p.u.target.longDoubleBits()) {
                64 => @floatCast(@as(f64, @floatCast(x))),
                80 => @floatCast(@as(f80, @floatCast(x))),
                else => x,
            },
            else => x,
        };
    }

    fn unary(r: *Runner, i: u32, t: *const unit.Tree) Error!Value {
        const u = r.p.u;
        const k: Kind = @fromBackingInt(t.sub);
        const v = try r.eval(t.a);
        switch (k) {
            .plus => return v,
            .minus => return switch (v) {
                .int => |x| r.whole(i, t.ty, -%x),
                .real => |x| .{ .real = -x },
                else => r.fail(i, "this is no constant"),
            },
            .tilde => return if (v == .int) .{ .int = wrap(r.p, t.ty, ~v.int) } else r.fail(i, "this is no constant"),
            .bang => return if (v == .int) .{ .int = @intFromBool(v.int == 0) } else r.fail(i, "this is no constant"),
            // Between a pointer's value and an lvalue's place there is no difference here.
            .amp, .star => return if (v == .address) v else r.fail(i, "this is no constant"),
            .plus_plus, .minus_minus => {
                const ty = u.tree(t.a).ty;
                const old = try r.load(t.a, v, ty);
                try r.store(i, v, try r.stepped(i, old, ty, k == .plus_plus));
                return v;
            },
            else => return r.fail(i, "this is no constant"),
        }
    }

    fn compound(k: Kind) Kind {
        return switch (k) {
            .plus_equal => .plus,
            .minus_equal => .minus,
            .star_equal => .star,
            .slash_equal => .slash,
            .percent_equal => .percent,
            .caret_equal => .caret,
            .amp_equal => .amp,
            .pipe_equal => .pipe,
            .less_less_equal => .less_less,
            else => .greater_greater,
        };
    }

    fn binary(r: *Runner, i: u32, t: *const unit.Tree) Error!Value {
        const u = r.p.u;
        const k: Kind = @fromBackingInt(t.sub);
        switch (k) {
            .comma => {
                _ = try r.eval(t.a);
                return r.eval(t.b);
            },
            .amp_amp => return .{ .int = @intFromBool(try r.truthOf(t.a) and try r.truthOf(t.b)) },
            .pipe_pipe => return .{ .int = @intFromBool(try r.truthOf(t.a) or try r.truthOf(t.b)) },
            else => {},
        }
        const a = try r.eval(t.a);
        const b = try r.eval(t.b);
        return r.arithmetic(i, k, a, b, u.tree(t.a).ty, t.ty);
    }

    /// Both sides have been brought to one type, `ty`, except in shifts and with pointers.
    fn arithmetic(r: *Runner, i: u32, k: Kind, a: Value, b: Value, ty: Type, result: Type) Error!Value {
        const p = r.p;
        const u = p.u;
        if (a == .address or b == .address) return r.pointers(i, k, a, b, ty);
        if (a == .real and b == .real) {
            const x = a.real;
            const y = b.real;
            const v: f128 = switch (k) {
                .plus => x + y,
                .minus => x - y,
                .star => x * y,
                .slash => if (y == 0) return r.fail(i, "a division by zero") else x / y,
                .equal_equal => return .{ .int = @intFromBool(x == y) },
                .bang_equal => return .{ .int = @intFromBool(x != y) },
                .less => return .{ .int = @intFromBool(x < y) },
                .less_equal => return .{ .int = @intFromBool(x <= y) },
                .greater => return .{ .int = @intFromBool(x > y) },
                .greater_equal => return .{ .int = @intFromBool(x >= y) },
                else => return r.fail(i, "this is no constant"),
            };
            return .{ .real = r.round(result, v) };
        }
        if (a != .int or b != .int) return r.fail(i, "this is no constant");
        const x = a.int;
        const y = b.int;
        const big = isUnsigned128(p, ty);
        const ux: u128 = @bitCast(x);
        const uy: u128 = @bitCast(y);
        switch (k) {
            .equal_equal => return .{ .int = @intFromBool(x == y) },
            .bang_equal => return .{ .int = @intFromBool(x != y) },
            .less => return .{ .int = @intFromBool(if (big) ux < uy else x < y) },
            .less_equal => return .{ .int = @intFromBool(if (big) ux <= uy else x <= y) },
            .greater => return .{ .int = @intFromBool(if (big) ux > uy else x > y) },
            .greater_equal => return .{ .int = @intFromBool(if (big) ux >= uy else x >= y) },
            .amp => return .{ .int = wrap(p, result, x & y) },
            .pipe => return .{ .int = wrap(p, result, x | y) },
            .caret => return .{ .int = wrap(p, result, x ^ y) },
            .slash, .percent => {
                if (y == 0) return r.fail(i, "a division by zero");
                if (big) return .{ .int = @bitCast(if (k == .slash) ux / uy else ux % uy) };
                if (y == -1) return if (k == .slash) r.whole(i, result, -%x) else .{ .int = 0 };
                return .{ .int = if (k == .slash) @divTrunc(x, y) else @rem(x, y) };
            },
            .less_less, .greater_greater => {
                const bits = u.types.intBits(check.valueType(p, result));
                if (y < 0 or y >= bits) return r.fail(i, "a shift by more bits than the number has");
                const n: u7 = @intCast(y);
                if (k == .less_less) return .{ .int = wrap(p, result, @bitCast(ux << n)) };
                return .{ .int = if (isUnsigned128(p, result)) @bitCast(ux >> n) else x >> n };
            },
            .plus, .minus, .star => {
                const signed128 = u.types.intBits(check.valueType(p, result)) == 128 and !isUnsigned128(p, result);
                const v, const over = switch (k) {
                    .plus => @addWithOverflow(x, y),
                    .minus => @subWithOverflow(x, y),
                    else => @mulWithOverflow(x, y),
                };
                // Products of two 64-bit unsigned numbers do not fit i128, but wrap right.
                if (over != 0 and signed128) return r.fail(i, "this overflows");
                return r.whole(i, result, v);
            },
            else => return r.fail(i, "this is no constant"),
        }
    }

    fn pointers(r: *Runner, i: u32, k: Kind, a: Value, b: Value, ty: Type) Error!Value {
        const u = r.p.u;
        const where = u.tree(i).loc;
        if (a == .address and b == .address) {
            const x = a.address;
            const y = b.address;
            const same = x.sameObject(y);
            switch (k) {
                .equal_equal, .bang_equal => {
                    const equal = same and x.offset == y.offset;
                    return .{ .int = @intFromBool(equal == (k == .equal_equal)) };
                },
                else => {},
            }
            if (!same) return r.fail(i, "pointers into different objects have no order");
            switch (k) {
                .less => return .{ .int = @intFromBool(x.offset < y.offset) },
                .less_equal => return .{ .int = @intFromBool(x.offset <= y.offset) },
                .greater => return .{ .int = @intFromBool(x.offset > y.offset) },
                .greater_equal => return .{ .int = @intFromBool(x.offset >= y.offset) },
                .minus => {
                    const size: i64 = @intCast((try layout.sizeOf(u, u.types.pointee(ty), where)).size);
                    return .{ .int = @divTrunc(x.offset -| y.offset, @max(size, 1)) };
                },
                else => return r.fail(i, "this is no constant"),
            }
        }
        // `n + p`: check.sig puts the pointer first.
        if (a != .address or b != .int) return r.fail(i, "this is no constant");
        const size: i64 = @intCast((try layout.sizeOf(u, u.types.pointee(ty), where)).size);
        if (b.int > 1 << 40 or b.int < -(1 << 40) or size > 1 << 20) return r.fail(i, "this is outside of the object");
        var x = a.address;
        const n = @as(i64, @intCast(b.int)) * size;
        x.offset +|= if (k == .plus) n else if (k == .minus) -n else return r.fail(i, "this is no constant");
        return .{ .address = x };
    }

    fn convert(r: *Runner, i: u32, v: Value, from: Type, to: Type) Error!Value {
        const p = r.p;
        const u = p.u;
        const t = &u.types;
        if (from.sameBare(to)) return v;
        if (t.kind(to) == .void) return .nothing;
        const integral = t.isInteger(to) or t.kind(to) == .enum_;
        switch (v) {
            .int => |x| {
                if (integral) return .{ .int = wrap(p, to, x) };
                if (t.isFloat(to)) {
                    const y: f128 = if (isUnsigned128(p, from)) @floatFromInt(@as(u128, @bitCast(x))) else @floatFromInt(x);
                    return .{ .real = r.round(to, y) };
                }
                if (t.kind(to) == .pointer and x == 0) return .{ .address = .{} };
            },
            .real => |x| {
                if (t.isFloat(to)) return .{ .real = r.round(to, x) };
                if (t.kind(to) == .bool) return .{ .int = @intFromBool(x != 0) };
                if (integral) {
                    const y = @trunc(x);
                    if (!(y > -0x1p127 and y < 0x1p127)) return r.fail(i, "this number is out of range");
                    const n: i128 = @intFromFloat(y);
                    if (wrap(p, to, n) != n) return r.fail(i, "this number is out of range");
                    return .{ .int = n };
                }
            },
            .address => |a| {
                if (t.kind(to) == .bool) return .{ .int = @intFromBool(!a.isNull()) };
                if (t.kind(to) == .pointer or t.kind(to) == .nullptr) return v;
            },
            .nothing => {},
        }
        return r.fail(i, "this conversion in a constant is not supported");
    }

    fn cast(r: *Runner, i: u32, t: *const unit.Tree) Error!Value {
        const u = r.p.u;
        const from = u.tree(t.a);
        const v = try r.eval(t.a);
        if (t.sub == @backingInt(unit.CastKind.reinterpret) or t.sub == @backingInt(unit.CastKind.dynamic)) return r.fail(i, "this cast is not allowed in a constant");
        if (t.sub == @backingInt(unit.CastKind.bit)) return r.fail(i, "__builtin_bit_cast in a constant is not supported yet");
        if (u.types.kind(t.ty) == .void) return .nothing;
        if (from.category == .prvalue) {
            const both = u.types.kind(from.ty) == .pointer and u.types.kind(t.ty) == .pointer;
            if (both and u.classType(u.types.pointee(from.ty)) != null and u.types.kind(u.types.pointee(t.ty)) != .void and !u.types.pointee(from.ty).sameBare(u.types.pointee(t.ty))) return r.fail(i, "pointers to bases in constants are not supported yet");
            return r.convert(i, v, from.ty, t.ty);
        }
        // Arrays and functions become pointers; lvalues stay where they are, or give their value.
        const k = u.types.kind(from.ty);
        if (k == .array and t.category == .prvalue) return v;
        if (k == .func) return v;
        if (t.category != .prvalue) {
            if (!from.ty.sameBare(t.ty)) return r.fail(i, "this cast in a constant is not supported yet");
            return v;
        }
        return r.convert(i, try r.load(t.a, v, from.ty), from.ty, t.ty);
    }

    // ---- calls ----

    fn call(r: *Runner, i: u32, t: *const unit.Tree) Error!Value {
        const p = r.p;
        const u = p.u;
        const callee = u.tree(t.a).*;
        if (callee.op == .nothing) return r.builtin(i, t, @fromBackingInt(@as(u8, @intCast(callee.a))));
        var f: u32 = none;
        if (callee.op == .name and u.decl(callee.a).kind == .function) {
            f = callee.a;
        } else if (callee.op == .member and u.decl(callee.b).flags.static) {
            f = callee.b;
        } else if (callee.op == .member and isPlainLambda(u, callee.b)) {
            // Without captures the object says nothing.
            f = callee.b;
        } else {
            if (callee.op == .member) return r.fail(i, "calls of member functions in constants are not supported yet");
            const v = try r.eval(t.a);
            if (v != .address or v.address.decl == none or v.address.local != none or u.decl(v.address.decl).kind != .function) return r.fail(i, "this function is not known");
            f = v.address.decl;
        }
        if (!u.decl(f).flags.constexpr) return p.failAt(u.tree(i).loc, "'{s}' is not constexpr", u.decl(f).name);
        if (r.depth >= 200) return r.fail(i, "functions call each other too deeply in this constant");
        try template.define(p, f, u.tree(i).loc);
        if (u.funcOf(f).body == none) try stmts.functionBody(p, f);
        const body = u.funcOf(f).body;
        if (body == none) return p.failAt(u.tree(i).loc, "'{s}' has no body here", u.decl(f).name);
        // The arguments belong to the caller's variables, so they are computed first.
        const start = p.locals.len;
        const args = u.list(t.b);
        const params = u.paramsOf(f);
        const mark = u.stack.len;
        defer u.stack.len = mark;
        for (args) |a| {
            const v = try r.eval(a);
            // Temporaries of the arguments stand between.
            _ = try u.stack.add(try p.locals.add(.{ .decl = none, .value = v, .set = true }));
        }
        // Only now they have names: in a recursion the caller's parameters have the same.
        for (u.stack.from(mark), 0..) |l, k| if (k < params.len) {
            p.locals.at(l).decl = params[k];
        };
        const given = p.locals.len;
        const frame = r.frame;
        r.frame = start;
        r.depth += 1;
        const flow = try r.run(body);
        r.depth -= 1;
        r.frame = frame;
        const v = r.result;
        r.result = .nothing;
        if (flow != .returns and u.types.kind(t.ty) != .void) return r.fail(i, "the function ends without a value");
        if (v == .address and v.address.local != none and v.address.local >= start) {
            // A temporary among the arguments lives on until the caller's expression ends.
            if (v.address.local >= given or p.locals.at(v.address.local).decl != none) return r.fail(i, "the function returns the address of its variable");
            for (start..given) |l| p.locals.at(@intCast(l)).decl = none;
            p.locals.len = given;
        } else p.locals.len = start;
        return v;
    }

    fn builtin(r: *Runner, i: u32, t: *const unit.Tree, b: features.Builtin) Error!Value {
        const p = r.p;
        const u = p.u;
        const args = u.list(t.b);
        switch (b) {
            .__builtin_is_constant_evaluated => return .{ .int = 1 },
            .__builtin_constant_p => {
                u.log.quiet += 1;
                const saved = .{ r.frame, r.depth, p.locals.len };
                defer {
                    u.log.quiet -= 1;
                    r.frame = saved[0];
                    r.depth = saved[1];
                    p.locals.len = saved[2];
                }
                const v = r.eval(args[0]) catch |e| return if (e == error.NoSpace) e else .{ .int = 0 };
                return .{ .int = @intFromBool(v == .int or v == .real) };
            },
            .__builtin_expect, .__builtin_launder, .__builtin_assume_aligned => return r.eval(args[0]),
            .__builtin_addressof => return r.eval(args[0]),
            .__builtin_unreachable, .__builtin_trap, .__builtin_abort => return r.fail(i, "the end of what is allowed is reached in this constant"),
            .__builtin_huge_val, .__builtin_huge_valf, .__builtin_huge_vall => return .{ .real = std.math.inf(f128) },
            .__builtin_nan, .__builtin_nanf, .__builtin_nanl => return .{ .real = std.math.nan(f128) },
            .__builtin_strlen => {
                const v = try r.eval(args[0]);
                if (v != .address) return r.fail(i, "this is no constant");
                var a = v.address;
                var n: i128 = 0;
                while (true) : (n += 1) {
                    try r.step(i);
                    const c = try r.load(i, .{ .address = a }, .basic(.char));
                    if (c != .int) return r.fail(i, "this is no constant");
                    if (c.int == 0) return .{ .int = n };
                    a.offset += 1;
                }
            },
            else => {},
        }
        if (args.len != 1) return r.fail(i, "this function is no constant");
        const v = try r.eval(args[0]);
        if (v != .int) return r.fail(i, "this is no constant");
        const ty = u.tree(args[0]).ty;
        const bits = u.types.intBits(ty);
        const x: u128 = @as(u128, @bitCast(v.int)) & exprs.maskOf(bits);
        switch (b) {
            .__builtin_bswap16 => return .{ .int = @byteSwap(@as(u16, @truncate(x))) },
            .__builtin_bswap32 => return .{ .int = @byteSwap(@as(u32, @truncate(x))) },
            .__builtin_bswap64 => return .{ .int = @byteSwap(@as(u64, @truncate(x))) },
            .__builtin_clz, .__builtin_clzl, .__builtin_clzll => {
                if (x == 0) return r.fail(i, "zero has no first bit");
                return .{ .int = @as(i128, @clz(x)) - (128 - @as(i128, bits)) };
            },
            .__builtin_ctz, .__builtin_ctzl, .__builtin_ctzll => {
                if (x == 0) return r.fail(i, "zero has no last bit");
                return .{ .int = @ctz(x) };
            },
            .__builtin_popcount, .__builtin_popcountl, .__builtin_popcountll => return .{ .int = @popCount(x) },
            else => return r.fail(i, "this function is no constant"),
        }
    }

    // ---- statements ----

    fn run(r: *Runner, s: u32) Error!Flow {
        const p = r.p;
        const u = p.u;
        if (s == none) return .next;
        try r.step(s);
        const t = u.tree(s).*;
        switch (t.op) {
            .empty => return .next,
            .compound => {
                const mark = p.locals.len;
                defer p.locals.len = mark;
                for (u.list(t.b)) |x| {
                    const f = try r.run(x);
                    if (f != .next) return f;
                }
                return .next;
            },
            .expr_stmt => {
                const mark = p.locals.len;
                defer p.locals.len = mark;
                _ = try r.eval(t.a);
                return .next;
            },
            .decl_stmt => {
                try r.variables(t.b);
                return .next;
            },
            .@"return" => {
                r.result = if (t.a == none) .nothing else try r.eval(t.a);
                return .returns;
            },
            .@"if" => {
                const mark = p.locals.len;
                defer p.locals.len = mark;
                return r.run(if (try r.condition(t.a)) t.b else t.c);
            },
            .@"while", .do => {
                var first = t.op == .do;
                while (true) {
                    try r.step(s);
                    const mark = p.locals.len;
                    defer p.locals.len = mark;
                    if (!first and !try r.condition(t.a)) return .next;
                    first = false;
                    const f = try r.run(t.b);
                    if (f == .returns) return f;
                    if (f == .breaks) return .next;
                }
            },
            .@"for" => {
                const mark = p.locals.len;
                defer p.locals.len = mark;
                const xs = u.list(t.b);
                _ = try r.run(xs[0]);
                while (true) {
                    try r.step(s);
                    const inner = p.locals.len;
                    defer p.locals.len = inner;
                    if (xs[1] != none and !try r.condition(xs[1])) return .next;
                    const f = try r.run(xs[3]);
                    if (f == .returns) return f;
                    if (f == .breaks) return .next;
                    if (xs[2] != none) _ = try r.eval(xs[2]);
                }
            },
            .@"switch" => return r.fail(s, "'switch' in a constant is not supported yet"),
            .@"break" => return .breaks,
            .@"continue" => return .continues,
            else => return r.fail(s, "this statement in a constant is not supported yet"),
        }
    }

    fn condition(r: *Runner, e: u32) Error!bool {
        const t = r.p.u.tree(e).*;
        if (t.op != .decl_stmt) return r.truthOf(e);
        try r.variables(t.b);
        return r.truthOf(t.a);
    }

    fn variables(r: *Runner, l: u32) Error!void {
        const p = r.p;
        const u = p.u;
        for (u.list(l)) |d| {
            const x = u.decl(d);
            if (x.flags.static or x.flags.thread_local) return p.failAt(x.loc, "a static variable in a constant", none);
            if (x.init == none) {
                _ = try p.locals.add(.{ .decl = d, .value = .nothing, .set = false });
                continue;
            }
            if (u.types.kind(x.ty) == .array) return p.failAt(x.loc, "local arrays in constants are not supported yet", none);
            const v = try r.eval(x.init);
            _ = try p.locals.add(.{ .decl = d, .value = v, .set = true });
        }
    }
};
