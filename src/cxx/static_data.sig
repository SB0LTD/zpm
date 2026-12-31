//! @zpm/cxx: the values of a large static object of C, written from its tree straight into its bytes.
//!
//! constant.sig keeps a cell for every number of an object, which is too much for tables of megabytes. What
//! C allows there needs no cells: each value stands alone. An object that is made another way, a copy or
//! a vector, still gets some, but only for itself.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const layout = @import("layout.sig");
const constant = @import("constant.sig");
const module = @import("module.sig");
const wide = @import("wide.sig");
const number_table = @import("number_table.sig");

const none = base.none;
const Error = @import("module.sig").Error;
const Module = module.Module;
const Type = types.Type;
const Relocs = base.List(module.Reloc);

/// Objects with more bytes than this are written here.
pub const limit = number_table.large;

/// What an array of numbers begins with, without a copy of its bytes.
pub const Whole = struct {
    bytes: []const u8,
    /// The others have this value, of `width` bytes; 0: they are zero.
    width: u8 = 0,
    fill: u64 = 0,
};
/// Of a variable with the initializer `e` and `size` bytes; null when it is another one, or one for `write`.
pub fn numbers(m: *Module, e: u32, size: u64, loc: u32) Error!?Whole {
    const u = m.u;
    const x = u.tree(e).*;
    if (x.op != .bytes or x.b > size) return null;
    const bytes = u.strings.items[x.a..][0..x.b];
    if (x.c == none) return .{ .bytes = bytes };
    const of = number_table.elementOf(u, x.ty);
    const n: usize = @intCast((try layout.sizeOf(u, of, loc)).size);
    var one: [16]u8 = @splat(0);
    var relocs: Relocs = .{ .items = &.{} };
    try write(m, one[0..n], &relocs, x.c, of, 0, loc);
    // The assembler takes no more than 4 bytes for a value.
    var w: usize = 1;
    while (w <= @min(n, 4)) : (w *= 2) {
        if (!std.mem.eql(u8, one[0 .. n - w], one[w..n])) continue;
        var v: u64 = 0;
        for (0..w) |k| v = (v << 8) | one[if (m.u.target.isBig()) k else w - 1 - k];
        return .{ .bytes = bytes, .width = @intCast(w), .fill = v };
    }
    return null;
}

/// Writes the value of tree `e` for the object of type `ty` that begins at byte `at`. What is not constant
/// is an error.
pub fn write(m: *Module, bytes: []u8, relocs: *Relocs, e: u32, ty: Type, at: u64, loc: u32) Error!void {
    const folding = m.p.folding;
    m.p.folding = true;
    defer m.p.folding = folding;
    return part(m, bytes, relocs, e, ty, at, loc);
}

fn part(m: *Module, bytes: []u8, relocs: *Relocs, e: u32, whole: Type, at: u64, loc: u32) Error!void {
    if (e == none) return;
    const u = m.u;
    const ty = wide.valueType(&u.types, whole);
    var i = e;
    while (u.tree(i).op == .paren) i = u.tree(i).a;
    const x = u.tree(i).*;
    const where = if (x.loc != 0) x.loc else loc;
    switch (u.types.kind(ty)) {
        .array => {
            const of = u.types.node(ty).a;
            const len = u.types.arrayLen(ty);
            const size = (try layout.sizeOf(u, of, where)).size;
            switch (x.op) {
                .string => {
                    const n = @min(x.b, len * size);
                    const from = u.strings.items[x.a..][0..@intCast(n)];
                    const to = bytes[@intCast(at)..][0..@intCast(n)];
                    @memcpy(to, from);
                    // The units of a string are kept with the low byte first.
                    if (size > 1 and m.u.target.isBig()) {
                        var k: usize = 0;
                        while (k + size <= n) : (k += @intCast(size)) std.mem.reverse(u8, to[k..][0..@intCast(size)]);
                    }
                    return;
                },
                .bytes => {
                    const all: usize = @intCast(len * size);
                    const given: usize = @min(all, x.b);
                    const to = bytes[@intCast(at)..][0..all];
                    @memcpy(to[0..given], u.strings.items[x.a..][0..given]);
                    if (x.c == none or given == all) return;
                    const n: usize = @intCast(size);
                    try part(m, bytes, relocs, x.c, of, at + given, where);
                    var k = given + n;
                    while (k < all) : (k += n) @memcpy(to[k..][0..n], to[given..][0..n]);
                    return;
                },
                .braced => {
                    const xs = u.list(x.b);
                    if (x.c == none) {
                        for (xs[0..@intCast(@min(xs.len, len))], 0..) |v, k| try part(m, bytes, relocs, v, of, at + k * size, where);
                        return;
                    }
                    for (0..@intCast(len)) |k| try part(m, bytes, relocs, if (k < xs.len) xs[k] else x.c, of, at + k * size, where);
                    return;
                },
                else => {},
            }
        },
        .record => if (x.op == .construct and x.a == none) {
            const class = u.classType(ty).?;
            const xs = u.list(x.b);
            // C has no bases: a value for each member, or none.
            for (u.fieldsOf(class), 0..) |d, k| {
                if (k >= xs.len or xs[k] == none) continue;
                const f = u.fieldOf(d).*;
                if (!f.is_bits) {
                    try part(m, bytes, relocs, xs[k], u.decl(d).ty, at + f.offset, where);
                    continue;
                }
                const v = try constant.value(m.p, xs[k]);
                if (v != .int) return m.fail(where, "an address does not fit a bit-field", none);
                try m.writeCell(bytes, relocs, &.{ .value = v, .at = (at + f.offset) * 8 + f.bit, .bits = f.bits, .ty = u.decl(d).ty.bare(), .set = true, .is_bits = true }, where);
            }
            return;
        },
        .vector, .complex => {},
        else => {
            const v = try constant.value(m.p, i);
            const size = (try layout.sizeOf(u, ty, where)).size;
            return m.writeCell(bytes, relocs, &.{ .value = v, .at = at * 8, .bits = @intCast(size * 8), .ty = ty.bare(), .set = true }, where);
        },
    }
    const o = u.objects.at(try constant.objectMade(m.p, i)).*;
    for (0..o.n) |k| {
        var c = u.constants.at(o.first + @as(u32, @intCast(k))).*;
        c.at += at * 8;
        if (c.set and c.value != .nothing) try m.writeCell(bytes, relocs, &c, where);
    }
}
