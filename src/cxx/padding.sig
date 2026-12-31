//! @zpm/cxx: `__builtin_clear_padding(p)`: the bits of `*p` that belong to no value become zero, so that
//! equal objects have equal bytes; std::atomic_ref compares them that way.
//!
//! Every bit that a member uses is marked; what is left is written: whole bytes with zeros, in others
//! only the bits. In a union a bit is padding when it is that for all its members.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const template = @import("template.sig");
const convert = @import("convert.sig");
const checks = @import("check.sig");
const constant = @import("constant.sig");
const lower = @import("lower.sig");
const wide = @import("wide.sig");
const Parser = @import("parser.sig").Parser;

const none = base.none;
const Type = types.Type;
const Tree = unit.Tree;

/// Bytes of the largest object: they are marked one by one.
const largest = 4096;

pub fn check(p: *Parser, x: *const Tree, args: []const u32) base.Error!Tree {
    const u = p.u;
    const t = &u.types;
    const v = try convert.rvalue(p, args[0]);
    if (t.kind(u.tree(v).ty) != .pointer) return p.failAt(x.loc, "a pointer is expected here", none);
    const ty = t.pointee(u.tree(v).ty);
    if (t.cvOf(ty).is_const) return p.failAt(x.loc, "the padding of an object that is const cannot be written", none);
    var of = t.unatomic(ty);
    while (t.kind(of) == .array) of = t.node(of).a;
    if (u.classType(of)) |c| {
        try template.complete(p, c, x.loc);
        if (!u.classOf(c).trivial_copy) return p.failAt(x.loc, "only an object that can be copied as bytes has padding to clear", none);
    } else if (!t.isPlain(of)) return p.failAt(x.loc, "this type has no padding to clear", none);
    if ((try layout.sizeOf(u, ty, x.loc)).size > largest) return p.failAt(x.loc, "clearing the padding of an object of more than 4096 bytes is not supported", none);
    var used: Used = .{};
    try mark(u, ty, 0, &used, x.loc);
    return checks.builtinCall(p, x, .__builtin_clear_padding, &.{v}, .basic(.void));
}

/// In a constant an object has only its values.
pub fn value(r: *constant.Runner, i: u32, args: []const u32) base.Error!constant.Value {
    const v = try r.eval(args[0]);
    if (v != .address or v.address.isNull()) return r.fail(i, "a null pointer is followed");
    return .nothing;
}

/// A bit for each of the object, as memory has them.
const Used = struct {
    bytes: [largest]u8 = @splat(0),

    /// The bits of a byte are counted from its highest where bytes are.
    fn set(s: *Used, big: bool, at: u64, n: u64) void {
        for (0..@intCast(n)) |k| {
            const i = at + k;
            s.bytes[@intCast(i / 8)] |= if (big) @as(u8, 0x80) >> @intCast(i % 8) else @as(u8, 1) << @intCast(i % 8);
        }
    }
};

/// Marks what an object of type `ty` that lies at bit `at` uses.
fn mark(u: *unit.Unit, whole: Type, at: u64, used: *Used, where: u32) base.Error!void {
    const t = &u.types;
    const ty = t.unatomic(whole);
    const big = u.target.isBig();
    const size = (try layout.sizeOf(u, ty, where)).size;
    switch (t.kind(ty)) {
        .array => {
            const of = t.node(ty).a;
            if (t.node(ty).flags.unknown) return;
            const step = (try layout.sizeOf(u, of, where)).size * 8;
            for (0..@intCast(t.arrayLen(ty))) |k| try mark(u, of, at + k * step, used, where);
        },
        .record => {
            const class = t.node(ty).b;
            // Room for a pointer to a table is no padding; a class with one is not copied as bytes.
            for (0..u.classOf(class).nbases) |k| {
                const b = u.basesOf(class)[k];
                if (!u.classOf(b.class).empty) try mark(u, u.decl(b.class).ty, at + b.offset * 8, used, where);
            }
            for (0..u.classOf(class).nfields) |k| {
                const d = u.fieldsOf(class)[k];
                const f = u.fieldOf(d).*;
                const own = u.decl(d).ty;
                if (f.is_bits) {
                    if (u.decl(d).name != none) used.set(big, at + f.offset * 8 + f.bit, f.bits);
                } else if (t.isRef(own)) {
                    used.set(big, at + f.offset * 8, @as(u64, u.target.word()) * 8);
                } else try mark(u, own, at + f.offset * 8, used, where);
            }
        },
        .vector, .complex => {
            const v: wide.Lanes = try .get(u, ty, where);
            for (0..v.n) |k| {
                const to = at + v.place(@intCast(k));
                if (v.bits) used.set(big, to, 1) else try mark(u, v.of, to, used, where);
            }
        },
        .ldouble => {
            if (u.target.longDoubleBits() != 80) return used.set(big, at, size * 8);
            // On the m68k 16 bits lie between the exponent and the fraction.
            if (u.target.arch == .m68k) {
                used.set(big, at, 16);
                return used.set(big, at + 32, 64);
            }
            used.set(big, at, 80);
        },
        .bitint => {
            if (t.intBits(ty) != size * 8) return u.log.fail(where, "clearing the padding of a _BitInt is not supported", none);
            used.set(big, at, size * 8);
        },
        else => used.set(big, at, size * 8),
    }
}

pub fn code(l: *lower.Lower, i: u32, args: []const u32) lower.Error!lower.Value {
    const u = l.u;
    const ty = u.types.pointee(u.tree(args[0]).ty);
    const z = try layout.sizeOf(u, ty, u.tree(i).loc);
    var used: Used = .{};
    try mark(u, ty, 0, &used, u.tree(i).loc);
    const to: lower.Ref = .{ .p = (try l.expr(args[0])).v };
    const word: u64 = @min(8, l.m.wordSize());
    var at: u64 = 0;
    while (at < z.size) {
        const b = used.bytes[@intCast(at)];
        if (b == 0xff) {
            at += 1;
            continue;
        }
        const place = lower.at(to, @intCast(at));
        if (b != 0) {
            const v = try l.load(.i8, place, false);
            try l.store(.i8, place, try l.binc(.@"and", .i8, v, b), false);
            at += 1;
            continue;
        }
        var n: u64 = 1;
        while (n < word and at % (2 * n) == 0 and 2 * n <= z.alignment and at + 2 * n <= z.size and isFree(used.bytes[@intCast(at)..@intCast(at + 2 * n)])) n *= 2;
        const whole: opt.ir.Ty = .int(@intCast(n));
        try l.store(whole, place, try l.con(whole, 0), false);
        at += n;
    }
    return .none;
}
fn isFree(bytes: []const u8) bool {
    return std.mem.allEqual(u8, bytes, 0);
}
