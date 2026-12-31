//! What `-fsanitize=undefined` looks for, for the front ends of C and C++: which checks a function
//! has, the instructions of each, and the static data the run-time library reads to say what was
//! wrong (the functions `__ubsan_handle_*`, which Sig has in lib/ubsan_rt.sig).
//!
//! The functions take the `Lower` of a front end, which has besides its usual methods
//!
//!     san: Options                                    the checks of this function
//!     pub const SanType, Operand                      its types; a value with its `Rep`: `x`, `rep`
//!     fn sanPlace(l) Error!Place                      where the source is that is being compiled
//!     fn sanType(l, t: SanType) Error!Type            a type as the library knows it
//!     fn check(l, c: V) Error!void                    traps when `c` holds
//!
//! Every check has one of three ends: it traps (`trap`), it reports and the program goes on, or it
//! reports for the last time (`stop`). Sig's own library never goes on.

const std = @import("std");
const ir = @import("ir.sig");
const V = ir.V;
const Ty = ir.Ty;

pub const Check = enum(u5) {
    alignment,
    bool,
    builtin,
    array_bounds,
    @"enum",
    float_cast_overflow,
    integer_divide_by_zero,
    nonnull_attribute,
    null,
    object_size,
    pointer_overflow,
    @"return",
    returns_nonnull_attribute,
    shift_base,
    shift_exponent,
    signed_integer_overflow,
    @"unreachable",
    vla_bound,
    /// Not undefined, but asked for by name.
    unsigned_integer_overflow,

    const count = @backingInt(Check.unsigned_integer_overflow) + 1;
};

pub const Set = struct {
    bits: u32 = 0,

    pub const none: Set = .{};
    /// `-fsanitize=undefined`
    pub const undefined_: Set = .{ .bits = (@as(u32, 1) << @backingInt(Check.unsigned_integer_overflow)) - 1 };
    pub const all: Set = .{ .bits = (@as(u32, 1) << Check.count) - 1 };

    pub fn of(list: []const Check) Set {
        var s: Set = .{};
        for (list) |c| s.bits |= @as(u32, 1) << @backingInt(c);
        return s;
    }
    pub fn has(s: Set, c: Check) bool {
        return ((s.bits >> @backingInt(c)) & 1) != 0;
    }
    pub fn with(s: Set, o: Set) Set {
        return .{ .bits = s.bits | o.bits };
    }
    pub fn without(s: Set, o: Set) Set {
        return .{ .bits = s.bits & ~o.bits };
    }
    pub fn empty(s: Set) bool {
        return s.bits == 0;
    }
};

pub const Options = struct {
    on: Set = .{},
    trap: Set = .{},
    /// After these reports the program does not go on.
    stop: Set = .of(&.{ .@"unreachable", .@"return" }),

    /// `-f[no-]sanitize=`
    pub fn turn(o: *Options, s: Set, yes: bool) void {
        o.on = if (yes) o.on.with(s) else o.on.without(s);
    }
    /// `-f[no-]sanitize-trap=`
    pub fn turnTrap(o: *Options, s: Set, yes: bool) void {
        o.trap = if (yes) o.trap.with(s) else o.trap.without(s);
    }
    /// `-f[no-]sanitize-recover=`; behind these two nothing is left to go on with.
    pub fn turnRecover(o: *Options, s: Set, yes: bool) void {
        const apart: Set = .of(&.{ .@"unreachable", .@"return" });
        o.stop = if (yes) o.stop.without(s.without(apart)) else o.stop.with(s);
    }
};

/// What a name behind `-fsanitize=` or in `no_sanitize("...")` stands for.
pub const Name = union(enum) {
    set: Set,
    /// Other compilers have it, and nothing here looks for it: fine to switch off.
    absent,
    unknown,
};
pub fn named(name: []const u8) Name {
    const eql = std.mem.eql;
    if (eql(u8, name, "undefined") or eql(u8, name, "undefined-trap")) return .{ .set = .undefined_ };
    if (eql(u8, name, "all")) return .{ .set = .all };
    if (eql(u8, name, "shift")) return .{ .set = .of(&.{ .shift_base, .shift_exponent }) };
    if (eql(u8, name, "bounds")) return .{ .set = .of(&.{.array_bounds}) };
    for (0..Check.count) |i| {
        const c: Check = @fromBackingInt(@as(u5, @intCast(i)));
        const tag = @tagName(c);
        if (tag.len != name.len) continue;
        for (tag, name) |a, b| {
            if (b != (if (a == '_') '-' else a)) break;
        } else return .{ .set = .of(&.{c}) };
    }
    const others = [_][]const u8{
        "function",                      "vptr",                                       "local-bounds",             "float-divide-by-zero",
        "nullability",                   "nullability-arg",                            "nullability-assign",       "nullability-return",
        "implicit-conversion",           "implicit-integer-conversion",                "implicit-bitfield-conversion", "implicit-integer-truncation",
        "implicit-signed-integer-truncation", "implicit-unsigned-integer-truncation",  "implicit-integer-sign-change", "integer",
        "unsigned-shift-base",           "integer-arithmetic-value-change",            "implicit-integer-arithmetic-value-change",
    };
    for (others) |x| if (eql(u8, x, name)) return .absent;
    return .unknown;
}

/// A type as the library reads it: how to print a value of it, and its name.
pub const Type = struct {
    kind: Kind,
    info: u16 = 0,
    /// Of `bit_int`.
    bits: u32 = 0,
    name: []const u8,

    pub const Kind = enum(u16) { int = 0, float = 1, bit_int = 2, unknown = 0xffff };

    pub fn int(bits: u32, signed: bool, name: []const u8) Type {
        const up = std.math.log2_int_ceil(u32, @max(8, bits));
        return .{ .kind = if (std.math.isPowerOfTwo(bits) and bits >= 8) .int else .bit_int, .info = (@as(u16, up) << 1) | @intFromBool(signed), .bits = bits, .name = name };
    }
    pub fn float(bits: u16, name: []const u8) Type {
        return .{ .kind = .float, .info = bits, .name = name };
    }
    pub fn other(name: []const u8) Type {
        return .{ .kind = .unknown, .name = name };
    }

    pub const room = 400;
    /// `kind`, `info`, the name in quotes with its zero; behind it the width of an odd `_BitInt`.
    pub fn write(t: Type, to: *[room]u8, big: bool) []const u8 {
        const e: std.lang.Endian = if (big) .big else .little;
        std.mem.writeInt(u16, to[0..2], @backingInt(t.kind), e);
        std.mem.writeInt(u16, to[2..4], t.info, e);
        const most = room - 16;
        const name = t.name[0..@min(t.name.len, most)];
        to[4] = '\'';
        @memcpy(to[5..][0..name.len], name);
        var n = 5 + name.len;
        // The names of some templates have no end.
        if (name.len != t.name.len) @memcpy(to[n - 3 ..][0..3], "...");
        to[n] = '\'';
        to[n + 1] = 0;
        n += 2;
        if (t.kind == .bit_int) {
            std.mem.writeInt(u32, to[n..][0..4], t.bits, e);
            n += 4;
        }
        return to[0..n];
    }
};

pub const Place = struct { path: []const u8 = "", line: u32 = 0, column: u32 = 0 };

/// What comes behind the place and the types in the data of a report.
pub const Field = union(enum) { place: Place, byte: u8, long: u32 };

/// How an address is used, as the library counts.
pub const Use = enum(u8) {
    load,
    store,
    reference_binding,
    member_access,
    member_call,
    constructor_call,
    downcast_pointer,
    downcast_reference,
    upcast,
    upcast_to_virtual_base,
    nonnull_assign,
    dynamic_operation,
};
pub const Builtin = enum(u8) { ctz, clz, assume };

fn Of(comptime L: type) type {
    return @typeInfo(L).pointer.child;
}

pub fn on(l: anytype, c: Check) bool {
    return l.san.on.has(c);
}

// ---- reports ----

fn putPlace(m: anytype, word: []const u8, p: Place, link: []const u8) !void {
    try m.print("\t{s} {s}\n\t.long {d}\n\t.long {d}\n", .{ word, link, p.line, p.column });
}
fn pathOf(m: anytype, p: Place) ![]const u8 {
    if (p.path.len == 0) return "0";
    return nameOf(m, p.path, 1);
}
/// The symbol of these bytes, with a zero behind them if they are a text.
fn nameOf(m: anytype, bytes: []const u8, alignment: u32) ![]const u8 {
    if (alignment != 1) return m.syms.items[try m.constant(bytes, alignment)].text;
    var b: [4096]u8 = undefined;
    // The end of a path says more than its beginning.
    const s = if (bytes.len < b.len) bytes else bytes[bytes.len - (b.len - 1) ..];
    @memcpy(b[0..s.len], s);
    b[s.len] = 0;
    return m.syms.items[try m.constant(b[0 .. s.len + 1], 1)].text;
}

/// The static data of a report: the place, these types, these fields. It may be written to: some
/// libraries mark there what they have reported. Taken back with the function's text if that is.
pub fn data(l: anytype, tys: []const Of(@TypeOf(l)).SanType, tail: []const Field) !u32 {
    const m = l.m;
    const word: []const u8 = switch (l.ptr.size()) {
        8 => ".quad",
        4 => ".long",
        else => ".word",
    };
    const here = try l.sanPlace();
    const file = try pathOf(m, here);
    var types: [2][]const u8 = undefined;
    for (tys, 0..) |t, k| {
        var b: [Type.room]u8 = undefined;
        const d = try l.sanType(t);
        types[k] = try nameOf(m, d.write(&b, l.isBig()), 2);
    }
    var other: []const u8 = "0";
    for (tail) |x| if (x == .place) {
        other = try pathOf(m, x.place);
    };
    const label = try m.localLabel("U");
    try m.section("", .data, false, "");
    try m.alignTo(8);
    try m.print("{s}:\n", .{label});
    try putPlace(m, word, here, file);
    for (types[0..tys.len]) |t| try m.print("\t{s} {s}\n", .{ word, t });
    for (tail) |x| switch (x) {
        .place => |p| try putPlace(m, word, p, other),
        .byte => |n| try m.print("\t.byte {d}\n", .{n}),
        .long => |n| try m.print("\t.long {d}\n", .{n}),
    };
    return m.symNamed(label, false);
}

/// A value as the library takes it: a number no wider than an address itself, others where they are.
fn handle(l: anytype, x: Of(@TypeOf(l)).Operand) !V {
    const p = l.ptr;
    switch (x.rep) {
        .int => |i| {
            if (i.ty == p) return x.x.v;
            if (i.ty.size() < p.size()) return l.conv(if (i.signed) .sext else .zext, p, i.ty, x.x.v);
            const r = try l.temp(8, 8);
            try l.store(i.ty, r, x.x.v, false);
            return l.addr(r);
        },
        .flt => |t| {
            if (t.size() <= p.size()) {
                const n: Ty = .int(t.size());
                const v = try l.conv(.bitcast, n, t, x.x.v);
                return if (n == p) v else l.conv(.zext, p, n, v);
            }
            const r = try l.temp(8, 8);
            try l.store(t, r, x.x.v, false);
            return l.addr(r);
        },
        .half => return if (p == .i16) x.x.v else l.conv(.zext, p, .i16, x.x.v),
        .wide => {
            const r = try l.temp(16, 16);
            var q = r;
            q.off += 8;
            try l.store(.i64, if (l.isBig()) q else r, x.x.pair[0], false);
            try l.store(.i64, if (l.isBig()) r else q, x.x.pair[1], false);
            return l.addr(r);
        },
        .none => return l.con(p, 0),
        // Every other kind lies in memory.
        else => return l.addr(x.x.at),
    }
}

/// Calls the library; what follows is reached only if it comes back.
fn say(l: anytype, comptime name: []const u8, tys: []const Of(@TypeOf(l)).SanType, tail: []const Field, xs: []const Of(@TypeOf(l)).Operand) !void {
    const Value = @TypeOf(xs[0].x);
    const Rep = @TypeOf(xs[0].rep);
    const sym = try data(l, tys, tail);
    var values: [3]Value = undefined;
    values[0] = .{ .v = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) };
    for (xs, 1..) |x, k| values[k] = .{ .v = try handle(l, x) };
    const reps: [3]Rep = @splat(l.ptrRep());
    const n = xs.len + 1;
    // It ends the program, or comes back: no exception leaves it.
    if (@hasField(Of(@TypeOf(l)), "nothrow")) l.nothrow = true;
    _ = try l.callNamed(name, .none, values[0..n], reps[0..n]);
}

/// Reports `c` when `bad` (0 or 1 in 8 bits) holds, in the way the options say.
pub fn report(l: anytype, c: Check, bad: V, comptime name: []const u8, tys: []const Of(@TypeOf(l)).SanType, tail: []const Field, xs: []const Of(@TypeOf(l)).Operand) !void {
    if (l.san.trap.has(c)) return l.check(bad);
    const fails = try l.newBlock();
    const ok = try l.newBlock();
    try l.branch(bad, fails, ok, 1);
    l.cur = fails;
    if (l.san.stop.has(c)) {
        try say(l, "__ubsan_handle_" ++ name ++ "_abort", tys, tail, xs);
        _ = try l.add(.{ .op = .unreach });
        l.cur = ok;
    } else {
        try say(l, "__ubsan_handle_" ++ name, tys, tail, xs);
        try l.enter(ok);
    }
}

// ---- the checks ----

/// This place is never reached: `__builtin_unreachable()`, or the end of a function that returns a
/// value. Ends the block.
pub fn never(l: anytype, comptime c: Check) !void {
    comptime std.debug.assert(c == .@"unreachable" or c == .@"return");
    if (!on(l, c)) return l.stop(.unreach);
    if (l.san.trap.has(c)) return l.stop(.trap);
    try say(l, if (c == .@"return") "__ubsan_handle_missing_return" else "__ubsan_handle_builtin_unreachable", &.{}, &.{}, &.{});
    return l.stop(.unreach);
}

fn least(bits: u32) i64 {
    return @as(i64, std.math.minInt(i64)) >> @intCast(64 - bits);
}

/// Of `a / b` and `a % b` with integers `i` of up to 64 bits.
pub fn division(l: anytype, i: anytype, a: V, b: V, ty: Of(@TypeOf(l)).SanType) !void {
    const Operand = Of(@TypeOf(l)).Operand;
    const xs = [2]Operand{ .{ .x = .{ .v = a }, .rep = .{ .int = i } }, .{ .x = .{ .v = b }, .rep = .{ .int = i } } };
    if (on(l, .integer_divide_by_zero)) try report(l, .integer_divide_by_zero, try l.cmpc(.eq, i.ty, b, 0), "divrem_overflow", &.{ty}, &.{}, &xs);
    if (!i.signed or !on(l, .signed_integer_overflow)) return;
    const low = try l.cmp(.eq, i.ty, a, try l.con(i.ty, least(i.bits)));
    try report(l, .signed_integer_overflow, try l.bin(.@"and", .i8, low, try l.cmpc(.eq, i.ty, b, -1)), "divrem_overflow", &.{ty}, &.{}, &xs);
}
/// The same with 128 bits.
pub fn wideDivision(l: anytype, i: anytype, a: [2]V, b: [2]V, ty: Of(@TypeOf(l)).SanType) !void {
    const Operand = Of(@TypeOf(l)).Operand;
    const xs = [2]Operand{ .{ .x = .{ .pair = a }, .rep = .{ .wide = i } }, .{ .x = .{ .pair = b }, .rep = .{ .wide = i } } };
    const t: Ty = .i64;
    if (on(l, .integer_divide_by_zero)) try report(l, .integer_divide_by_zero, try l.cmpc(.eq, t, try l.bin(.@"or", t, b[0], b[1]), 0), "divrem_overflow", &.{ty}, &.{}, &xs);
    if (!i.signed or !on(l, .signed_integer_overflow)) return;
    const top = try l.bin(.xor, t, a[1], try l.con(t, least(i.bits - 64)));
    const low = try l.cmpc(.eq, t, try l.bin(.@"or", t, a[0], top), 0);
    try report(l, .signed_integer_overflow, try l.bin(.@"and", .i8, low, try l.cmpc(.eq, t, try l.bin(.@"and", t, b[0], b[1]), -1)), "divrem_overflow", &.{ty}, &.{}, &xs);
}

pub const Operation = enum { add, sub, mul };
/// The check that looks at sums, differences and products of integers like this, if it is on.
pub fn overflowCheck(l: anytype, signed: bool) ?Check {
    const c: Check = if (signed) .signed_integer_overflow else .unsigned_integer_overflow;
    return if (on(l, c)) c else null;
}
/// `bad`: the result of `a op b` does not fit.
pub fn overflow(l: anytype, op: Operation, signed: bool, a: Of(@TypeOf(l)).Operand, b: Of(@TypeOf(l)).Operand, bad: V, ty: Of(@TypeOf(l)).SanType) !void {
    const c = overflowCheck(l, signed) orelse return;
    switch (op) {
        inline else => |o| try report(l, c, bad, @tagName(o) ++ "_overflow", &.{ty}, &.{}, &.{ a, b }),
    }
}
/// Whether `r`, all 128 bits of `a op b`, is not the true result.
pub fn wideWrong(l: anytype, op: Operation, signed: bool, a: [2]V, b: [2]V, r: [2]V) !V {
    const t: Ty = .i64;
    switch (op) {
        .add, .sub => {
            if (!signed) return if (op == .add) wideLess(l, r, a) else wideLess(l, a, b);
            const x = try l.bin(.xor, t, a[1], r[1]);
            const y = try l.bin(.xor, t, if (op == .add) r[1] else a[1], b[1]);
            return l.cmpc(.slt, t, try l.bin(.@"and", t, x, y), 0);
        },
        .mul => {
            const Rep = @FieldType(Of(@TypeOf(l)).Operand, "rep");
            const wide: Rep = .{ .wide = .{ .ty = .i64, .bits = 128, .signed = signed } };
            if (signed) {
                const flag = try l.temp(8, 8);
                _ = try l.callNamed("__muloti4", wide, &.{ .{ .pair = a }, .{ .pair = b }, .{ .v = try l.addr(flag) } }, &.{ wide, wide, l.ptrRep() });
                return l.cmpc(.ne, .i32, try l.load(.i32, flag, false), 0);
            }
            // The product divided by one factor is the other one, or that factor is 0.
            const zero = try l.cmpc(.eq, t, try l.bin(.@"or", t, b[0], b[1]), 0);
            const by = [2]V{ try l.bin(.@"or", t, b[0], try l.conv(.zext, t, .i8, zero)), b[1] };
            const q = (try l.callNamed("__udivti3", wide, &.{ .{ .pair = r }, .{ .pair = by } }, &.{ wide, wide })).pair;
            const other = try l.bin(.@"or", t, try l.bin(.xor, t, q[0], a[0]), try l.bin(.xor, t, q[1], a[1]));
            return l.bin(.@"and", .i8, try l.cmpc(.ne, t, other, 0), try l.binc(.xor, .i8, zero, 1));
        },
    }
}
fn wideLess(l: anytype, a: [2]V, b: [2]V) !V {
    const t: Ty = .i64;
    return l.sel(.i8, try l.cmp(.eq, t, a[1], b[1]), try l.cmp(.ult, t, a[0], b[0]), try l.cmp(.ult, t, a[1], b[1]));
}
/// Of `-x`; `rep` is its type, of up to 128 bits.
pub fn negation(l: anytype, x: Of(@TypeOf(l)).Operand, ty: Of(@TypeOf(l)).SanType) !void {
    const bad = switch (x.rep) {
        .int => |i| blk: {
            if (overflowCheck(l, i.signed) == null) return;
            break :blk if (i.signed) try l.cmp(.eq, i.ty, x.x.v, try l.con(i.ty, least(i.bits))) else try l.cmpc(.ne, i.ty, x.x.v, 0);
        },
        .wide => |i| blk: {
            if (overflowCheck(l, i.signed) == null) return;
            const hi = if (i.signed) try l.bin(.xor, .i64, x.x.pair[1], try l.con(.i64, least(i.bits - 64))) else x.x.pair[1];
            break :blk try l.cmpc(if (i.signed) .eq else .ne, .i64, try l.bin(.@"or", .i64, x.x.pair[0], hi), 0);
        },
        else => return,
    };
    const signed = switch (x.rep) {
        .int, .wide => |i| i.signed,
        else => unreachable,
    };
    try report(l, overflowCheck(l, signed).?, bad, "negate_overflow", &.{ty}, &.{}, &.{x});
}

/// The count `n` of a shift of an integer of `bits` bits: before the shift.
pub fn shiftCount(l: anytype, bits: u32, a: Of(@TypeOf(l)).Operand, n: Of(@TypeOf(l)).Operand, tys: *const [2]Of(@TypeOf(l)).SanType) !void {
    if (!on(l, .shift_exponent)) return;
    const bad = switch (n.rep) {
        // Numbers below zero are large ones here.
        .int => |i| try l.cmpc(.uge, i.ty, n.x.v, bits),
        .wide => try l.bin(.@"or", .i8, try l.cmpc(.ne, .i64, n.x.pair[1], 0), try l.cmpc(.uge, .i64, n.x.pair[0], bits)),
        else => return,
    };
    try report(l, .shift_exponent, bad, "shift_out_of_bounds", tys, &.{}, &.{ a, n });
}
/// `lost`: the shift to the left, taken back, does not give the number again; what is negative has
/// no meaning there either.
pub fn shiftLeft(l: anytype, a: Of(@TypeOf(l)).Operand, n: Of(@TypeOf(l)).Operand, lost: V, tys: *const [2]Of(@TypeOf(l)).SanType) !void {
    const negative = switch (a.rep) {
        .int => |i| try l.cmpc(.slt, i.ty, a.x.v, 0),
        .wide => try l.cmpc(.slt, .i64, a.x.pair[1], 0),
        else => return,
    };
    try report(l, .shift_base, try l.bin(.@"or", .i8, negative, lost), "shift_out_of_bounds", tys, &.{}, &.{ a, n });
}

/// Element `k` (an offset as wide as an address) of an array of `len`. `edge`: only an address is
/// made, and that of the end is fine.
pub fn bounds(l: anytype, k: V, len: V, edge: bool, index: Of(@TypeOf(l)).Operand, tys: *const [2]Of(@TypeOf(l)).SanType) !void {
    if (!on(l, .array_bounds)) return;
    try report(l, .array_bounds, try l.cmp(if (edge) .ugt else .uge, l.ptr, k, len), "out_of_bounds", tys, &.{}, &.{index});
}

/// Whether `p` is part of something that is there: nothing about it has to be asked.
pub fn isThere(l: anytype, p: V) bool {
    var v = p;
    while (true) {
        const i = l.f.insts[v];
        switch (i.op) {
            .slot, .sym, .frame => return true,
            .add => if (i.b != ir.none) return false else {
                v = i.a;
            },
            else => return false,
        }
    }
}

/// Null becomes null there: nothing is wrong with that.
fn mayBeNull(use: Use) bool {
    return switch (use) {
        .downcast_pointer, .upcast, .upcast_to_virtual_base, .dynamic_operation => true,
        else => false,
    };
}
/// The address `p` is used for an object of type `ty` that wants this alignment.
pub fn address(l: anytype, use: Use, p: V, alignment: u32, ty: Of(@TypeOf(l)).SanType) !void {
    if (isThere(l, p)) return;
    const zero = if (on(l, .null) and !mayBeNull(use)) try l.cmpc(.eq, l.ptr, p, 0) else ir.none;
    const askew = if (on(l, .alignment) and alignment > 1) try l.cmpc(.ne, l.ptr, try l.binc(.@"and", l.ptr, p, alignment - 1), 0) else ir.none;
    const tail = [2]Field{ .{ .byte = std.math.log2_int(u32, @max(1, alignment)) }, .{ .byte = @backingInt(use) } };
    const x: Of(@TypeOf(l)).Operand = .{ .x = .{ .v = p }, .rep = l.ptrRep() };
    // One report for both, where they end alike: the library sees which it is.
    if (zero != ir.none and askew != ir.none and l.san.trap.has(.null) == l.san.trap.has(.alignment) and l.san.stop.has(.null) == l.san.stop.has(.alignment)) {
        return report(l, .null, try l.bin(.@"or", .i8, zero, askew), "type_mismatch_v1", &.{ty}, &tail, &.{x});
    }
    if (zero != ir.none) try report(l, .null, zero, "type_mismatch_v1", &.{ty}, &tail, &.{x});
    if (askew != ir.none) try report(l, .alignment, askew, "type_mismatch_v1", &.{ty}, &tail, &.{x});
}
/// Fewer bytes than the type has are left of the object behind `p`: known while compiling.
pub fn tooSmall(l: anytype, use: Use, p: V, alignment: u32, ty: Of(@TypeOf(l)).SanType) !void {
    if (!on(l, .object_size)) return;
    const tail = [2]Field{ .{ .byte = std.math.log2_int(u32, @max(1, alignment)) }, .{ .byte = @backingInt(use) } };
    try report(l, .object_size, try l.con(.i8, 1), "type_mismatch_v1", &.{ty}, &tail, &.{.{ .x = .{ .v = p }, .rep = l.ptrRep() }});
}

/// Whether an offset is below zero.
pub const Sign = union(enum) {
    up,
    down,
    /// 1 in 8 bits: below.
    value: V,
};
/// `r` is `base` plus an offset: it goes the right way, and neither from nor to nothing. `large`: the
/// number of bytes itself did not fit, 0 or 1 in 8 bits, or none.
pub fn offset(l: anytype, base: V, r: V, sign: Sign, large: V) !void {
    if (!on(l, .pointer_overflow) or isThere(l, base)) return;
    const p = l.ptr;
    const around = switch (sign) {
        .up => try l.cmp(.ult, p, r, base),
        .down => try l.cmp(.ugt, p, r, base),
        .value => |n| try l.bin(.xor, .i8, try l.cmp(.ult, p, r, base), n),
    };
    const nothing = try l.bin(.xor, .i8, try l.cmpc(.eq, p, base, 0), try l.cmpc(.eq, p, r, 0));
    const rep = l.ptrRep();
    var bad = try l.bin(.@"or", .i8, around, nothing);
    if (large != ir.none) bad = try l.bin(.@"or", .i8, bad, large);
    try report(l, .pointer_overflow, bad, "pointer_overflow", &.{}, &.{}, &.{ .{ .x = .{ .v = base }, .rep = rep }, .{ .x = .{ .v = r }, .rep = rep } });
}

/// The length `n` of an array, a number as wide as an address with a sign.
pub fn length(l: anytype, n: V, ty: Of(@TypeOf(l)).SanType, x: Of(@TypeOf(l)).Operand) !void {
    if (on(l, .vla_bound)) try report(l, .vla_bound, try l.cmpc(.sle, l.ptr, n, 0), "vla_bound_not_positive", &.{ty}, &.{}, &.{x});
}

/// A `bool` was read: its byte.
pub fn boolean(l: anytype, v: V, ty: Of(@TypeOf(l)).SanType) !void {
    const t = l.f.typeOf(v);
    if (on(l, .bool)) try report(l, .bool, try l.cmpc(.ugt, t, v, 1), "load_invalid_value", &.{ty}, &.{}, &.{.{ .x = .{ .v = v }, .rep = .{ .int = .{ .ty = t, .bits = @intCast(t.bits()), .signed = false } } }});
}
/// An enumeration was read whose values need `width` bits.
pub fn enumeration(l: anytype, v: V, i: anytype, width: u32, ty: Of(@TypeOf(l)).SanType) !void {
    if (!on(l, .@"enum") or width >= i.bits) return;
    const spare = i.ty.bits() - width;
    // The same number again when only that many bits of it are kept.
    const back = try l.binc(if (i.signed) .sar else .shr, i.ty, try l.binc(.shl, i.ty, v, spare), spare);
    try report(l, .@"enum", try l.cmp(.ne, i.ty, back, v), "load_invalid_value", &.{ty}, &.{}, &.{.{ .x = .{ .v = v }, .rep = .{ .int = i } }});
}

/// `v`, the argument of `__builtin_clz` and `__builtin_ctz`.
pub fn zeros(l: anytype, which: Builtin, v: V) !void {
    if (on(l, .builtin)) try report(l, .builtin, try l.cmpc(.eq, l.f.typeOf(v), v, 0), "invalid_builtin", &.{}, &.{.{ .byte = @backingInt(which) }}, &.{});
}
/// `__builtin_assume(c)`; `not`: it does not hold.
pub fn assumption(l: anytype, not: V) !void {
    if (on(l, .builtin)) try report(l, .builtin, not, "invalid_builtin", &.{}, &.{.{ .byte = @backingInt(Builtin.assume) }}, &.{});
}

/// The arguments of a function of the C library that are never null: the first is bit 0. `size`: the
/// argument that says how many bytes there are; with none of them null is fine.
pub const Wanted = struct {
    mask: u8,
    size: ?u8 = null,

    pub fn has(w: Wanted, k: usize) bool {
        return k < 8 and (w.mask >> @intCast(k)) & 1 != 0;
    }
};
/// What the C standard says of the function `name`, whatever its declaration says.
pub fn wanted(name: []const u8) ?Wanted {
    const Known = struct { []const u8, Wanted };
    const list = [_]Known{
        .{ "memcpy", .{ .mask = 0b11, .size = 2 } },
        .{ "memmove", .{ .mask = 0b11, .size = 2 } },
        .{ "mempcpy", .{ .mask = 0b11, .size = 2 } },
        .{ "memset", .{ .mask = 0b1, .size = 2 } },
        .{ "memcmp", .{ .mask = 0b11, .size = 2 } },
        .{ "memchr", .{ .mask = 0b1, .size = 2 } },
        .{ "strlen", .{ .mask = 0b1 } },
        .{ "strnlen", .{ .mask = 0b1, .size = 1 } },
        .{ "strcpy", .{ .mask = 0b11 } },
        .{ "stpcpy", .{ .mask = 0b11 } },
        .{ "strcat", .{ .mask = 0b11 } },
        .{ "strcmp", .{ .mask = 0b11 } },
        .{ "strncpy", .{ .mask = 0b11, .size = 2 } },
        .{ "stpncpy", .{ .mask = 0b11, .size = 2 } },
        .{ "strncat", .{ .mask = 0b11, .size = 2 } },
        .{ "strncmp", .{ .mask = 0b11, .size = 2 } },
        .{ "strchr", .{ .mask = 0b1 } },
        .{ "strrchr", .{ .mask = 0b1 } },
        .{ "strstr", .{ .mask = 0b11 } },
        .{ "strpbrk", .{ .mask = 0b11 } },
        .{ "strspn", .{ .mask = 0b11 } },
        .{ "strcspn", .{ .mask = 0b11 } },
        .{ "strdup", .{ .mask = 0b1 } },
        .{ "strndup", .{ .mask = 0b1, .size = 1 } },
    };
    for (list) |x| if (std.mem.eql(u8, x[0], name)) return x[1];
    return null;
}

/// Argument `n` (from 1) is null and its function says that it is not. `at`: where it says so.
/// `size`: only if this number is not 0; or none.
pub fn argument(l: anytype, v: V, n: u32, at: Place, size: V) !void {
    if (!on(l, .nonnull_attribute) or isThere(l, v)) return;
    var bad = try l.cmpc(.eq, l.ptr, v, 0);
    if (size != ir.none) {
        // Nothing has been folded yet: 0 as an `int` that became a `size_t` is 0 too.
        var i = l.f.insts[size];
        while (i.op == .zext or i.op == .sext or i.op == .trunc) i = l.f.insts[i.a];
        if (i.op == .iconst and i.imm == 0) return;
        if (l.f.insts[size].op != .iconst) bad = try l.bin(.@"and", .i8, bad, try l.cmpc(.ne, l.f.typeOf(size), size, 0));
    }
    try report(l, .nonnull_attribute, bad, "nonnull_arg", &.{}, &.{ .{ .place = at }, .{ .long = n } }, &.{});
}
/// The function returns null and says that it does not. Its data begins with where it says so; the
/// place of the `return` is another argument.
pub fn returned(l: anytype, v: V, at: Place) !void {
    if (!on(l, .returns_nonnull_attribute) or isThere(l, v)) return;
    const m = l.m;
    const c: Check = .returns_nonnull_attribute;
    const bad = try l.cmpc(.eq, l.ptr, v, 0);
    if (l.san.trap.has(c)) return l.check(bad);
    const fails = try l.newBlock();
    const ok = try l.newBlock();
    try l.branch(bad, fails, ok, 1);
    l.cur = fails;
    const place = try data(l, &.{}, &.{});
    const said = try m.localLabel("U");
    const file = try pathOf(m, at);
    try m.section("", .data, false, "");
    try m.alignTo(8);
    try m.print("{s}:\n", .{said});
    try putPlace(m, if (l.ptr.size() == 8) ".quad" else if (l.ptr.size() == 4) ".long" else ".word", at, file);
    const Operand = Of(@TypeOf(l)).Operand;
    const Value = @FieldType(Operand, "x");
    const values = [2]Value{ .{ .v = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try m.symNamed(said, false) }) }, .{ .v = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = place }) } };
    if (@hasField(Of(@TypeOf(l)), "nothrow")) l.nothrow = true;
    const stops = l.san.stop.has(c);
    _ = try l.callNamed(if (stops) "__ubsan_handle_nonnull_return_v1_abort" else "__ubsan_handle_nonnull_return_v1", .none, &values, &.{ l.ptrRep(), l.ptrRep() });
    if (!stops) return l.enter(ok);
    _ = try l.add(.{ .op = .unreach });
    l.cur = ok;
}

fn power(t: Ty, n: u32) u64 {
    // 2^128 is no float: the infinity it becomes serves as well.
    return if (t == .f32) @as(u64, 127 + n) << 23 else @as(u64, 1023 + n) << 52;
}
fn bitsOf(t: Ty, x: f64) u64 {
    return if (t == .f32) @as(u32, @bitCast(@as(f32, @floatCast(x)))) else @bitCast(x);
}
/// A `float` or `double` becomes an integer `to` of up to 128 bits: its whole part has to fit.
pub fn floatToInt(l: anytype, x: V, t: Ty, said: Of(@TypeOf(l)).Operand, to: anytype, tys: *const [2]Of(@TypeOf(l)).SanType) !void {
    if (!on(l, .float_cast_overflow)) return;
    const n: u32 = if (to.signed) to.bits - 1 else to.bits;
    const below = try l.cmp(.ult, t, x, try l.floatCon(t, power(t, n)));
    // More than one less than the least; where there is no such number, no less than that.
    const exact = !to.signed or to.bits <= @as(u32, if (t == .f32) 24 else 53);
    const above = if (exact)
        try l.cmp(.ugt, t, x, try l.floatCon(t, bitsOf(t, if (to.signed) -@as(f64, @floatFromInt(@as(u64, 1) << @intCast(n))) - 1 else -1)))
    else
        try l.cmp(.uge, t, x, try l.floatCon(t, power(t, n) | (if (t == .f32) @as(u64, 1) << 31 else @as(u64, 1) << 63)));
    const bad = try l.binc(.xor, .i8, try l.bin(.@"and", .i8, above, below), 1);
    try report(l, .float_cast_overflow, bad, "float_cast_overflow", tys, &.{}, &.{said});
}
/// The same for a `long double`. `how`: the front end's names of `>`, `>=`, `<` and `-`.
pub fn longToInt(l: anytype, x: Of(@TypeOf(l)).Operand, to: anytype, how: anytype, tys: *const [2]Of(@TypeOf(l)).SanType) !void {
    if (!on(l, .float_cast_overflow)) return;
    const Rep = @TypeOf(x.rep);
    const f64_: Rep = .{ .flt = .f64 };
    const n: u32 = if (to.signed) to.bits - 1 else to.bits;
    const Value = @TypeOf(x.x);
    const top: Value = .{ .v = try l.floatCon(.f64, power(.f64, n)) };
    const below = try l.compare(how.lt, x.rep, x.x, try l.convert(top, f64_, x.rep));
    const one = try l.convert(Value{ .v = try l.floatCon(.f64, power(.f64, 0)) }, f64_, x.rep);
    var least_ = try l.convert(Value{ .v = try l.floatCon(.f64, if (to.signed) power(.f64, n) | (@as(u64, 1) << 63) else 0) }, f64_, x.rep);
    const exact = !to.signed or to.bits <= @as(u32, if (x.rep == .x87) 64 else 113);
    if (exact) least_ = try l.arith(how.minus, x.rep, least_, one);
    const above = try l.compare(if (exact) how.gt else how.ge, x.rep, x.x, least_);
    const bad = try l.binc(.xor, .i8, try l.bin(.@"and", .i8, above, below), 1);
    try report(l, .float_cast_overflow, bad, "float_cast_overflow", tys, &.{}, &.{x});
}

test "names of checks" {
    const expect = std.testing.expect;
    try expect(named("signed-integer-overflow").set.has(.signed_integer_overflow));
    try expect(named("null").set.has(.null) and !named("null").set.has(.nonnull_attribute));
    try expect(named("shift").set.has(.shift_base) and named("shift").set.has(.shift_exponent));
    try expect(!named("undefined").set.has(.unsigned_integer_overflow) and named("all").set.has(.unsigned_integer_overflow));
    try expect(named("vptr") == .absent and named("adress") == .unknown);
    var o: Options = .{};
    o.turn(named("undefined").set, true);
    o.turn(named("alignment").set, false);
    try expect(o.on.has(.null) and !o.on.has(.alignment));
    o.turnRecover(.all, false);
    try expect(o.stop.has(.null));
    o.turnRecover(.all, true);
    try expect(!o.stop.has(.null) and o.stop.has(.@"unreachable"));
}
test "what functions of the C library want" {
    const expect = std.testing.expect;
    const copy = wanted("memcpy").?;
    try expect(copy.has(0) and copy.has(1) and !copy.has(2) and !copy.has(40) and copy.size.? == 2);
    const fill = wanted("memset").?;
    try expect(fill.has(0) and !fill.has(1));
    try expect(wanted("strlen").?.size == null and wanted("free") == null);
}
test "types as the library reads them" {
    var b: [Type.room]u8 = undefined;
    try std.testing.expectEqualSlices(u8, "\x00\x00\x0b\x00'int'\x00", Type.int(32, true, "int").write(&b, false));
    try std.testing.expectEqualSlices(u8, "\x00\x01\x00\x40'double'\x00", Type.float(64, "double").write(&b, true));
    try std.testing.expectEqualSlices(u8, "\x02\x00\x08\x00'unsigned _BitInt(9)'\x00\x09\x00\x00\x00", Type.int(9, false, "unsigned _BitInt(9)").write(&b, false));
    try std.testing.expectEqualSlices(u8, "\xff\xff\x00\x00'int *'\x00", Type.other("int *").write(&b, false));
    const long: [500]u8 = @splat('x');
    const t = Type.other(&long).write(&b, false);
    try std.testing.expect(std.mem.endsWith(u8, t, "x...'\x00"));
}
