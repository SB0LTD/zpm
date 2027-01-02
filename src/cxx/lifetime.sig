//! @zpm/cxx: `__builtin_is_within_lifetime(p)`, for std::is_within_lifetime of C++26: whether the
//! object at `p` lives while a constant is computed. It has no other use, and no code.
//!
//! Which member of a union is there is only known by the values its cells have (constant.sig). Where
//! those cannot tell, the answer is an error.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const template = @import("template.sig");
const convert = @import("convert.sig");
const checks = @import("check.sig");
const constant = @import("constant.sig");
const wide = @import("wide.sig");
const Parser = @import("parser.sig").Parser;

const none = base.none;
const Type = types.Type;
const Runner = constant.Runner;

pub fn check(p: *Parser, x: *const unit.Tree, args: []const u32) base.Error!unit.Tree {
    const u = p.u;
    const t = &u.types;
    const v = try convert.rvalue(p, args[0]);
    const ty = u.tree(v).ty;
    if (t.kind(ty) != .pointer or t.kind(t.pointee(ty)) == .void or t.kind(t.pointee(ty)) == .func) return p.failAt(x.loc, "a pointer to an object is expected here", none);
    if (u.classType(t.pointee(ty))) |c| try template.complete(p, c, x.loc);
    return checks.builtinCall(p, x, .__builtin_is_within_lifetime, &.{v}, .basic(.bool));
}

fn answer(yes: bool) constant.Value {
    return .{ .int = @intFromBool(yes) };
}

pub fn value(r: *Runner, i: u32, args: []const u32) base.Error!constant.Value {
    const p = r.p;
    const u = p.u;
    const v = try r.eval(args[0]);
    if (v != .address or v.address.isNull()) return r.fail(i, "a null pointer is followed");
    const a = v.address;
    const ty = u.types.pointee(u.tree(args[0]).ty);
    var whole: Type = types.no_type;
    switch (a.base) {
        .nothing => return r.fail(i, "a null pointer is followed"),
        .string => {
            if (a.offset < 0 or a.offset > u.tree(a.x).b) return r.fail(i, "this is outside of the string");
            return answer(true);
        },
        .type_info, .record => return answer(true),
        .local => {
            if (a.x >= p.locals.len or p.locals.at(a.x).serial != a.serial) return answer(false);
            whole = p.locals.at(a.x).ty;
        },
        .heap => {
            if (a.x >= p.heap.len or p.heap.at(a.x).serial != a.serial) return answer(false);
            if (p.heap.at(a.x).ty == types.no_type) return answer(false);
        },
        .object => whole = u.objects.at(a.x).ty,
        .decl => {
            const d = u.decl(a.x);
            if (d.kind != .variable) return r.fail(i, "a pointer to an object is expected here");
            whole = d.ty;
            // One that is a number has no cells.
            if (!wide.isObject(&u.types, d.ty)) {
                _ = try r.load(i, .{ .address = a }, ty.bare());
                return answer(true);
            }
        },
    }
    const cells = try r.cellsOf(i, a, false);
    const size = (try layout.sizeOf(u, ty, u.tree(i).loc)).size;
    if (a.offset < 0 or a.offset >= 1 << 60) return r.fail(i, "this is outside of the object");
    const from = @as(u64, @intCast(a.offset)) * 8;
    if (whole != types.no_type) {
        if (from + size * 8 > (try layout.sizeOf(u, whole, u.tree(i).loc)).size * 8) return r.fail(i, "this is outside of the object");
        if (from == 0 and whole.sameBare(ty)) return answer(true);
    }
    return among(r, i, a.base == .heap, cells, ty, from, from + size * 8);
}

/// Whether an object of type `ty` is there, between the bits `from` and `to` of the whole that has these cells.
fn among(r: *Runner, i: u32, on_heap: bool, cells: []const constant.Cell, ty: Type, from: u64, to: u64) base.Error!constant.Value {
    const p = r.p;
    const unknown = "whether this object lives is not known here: neither it nor another in its place has a value";
    // The cells it would have.
    const mark = p.cells.len;
    defer p.cells.len = mark;
    try r.shape(p.u.tree(i).loc, ty, from, false);
    const own = p.cells.items[mark..p.cells.len];
    var filled = false;
    // Whether it is a member of a union; a union inside of it does not matter.
    var is_member = false;
    var plain = false;
    for (own) |*o| {
        var same: u32 = 0;
        for (cells) |*c| {
            if (c.at != o.at or !c.ty.sameBare(o.ty)) continue;
            same += 1;
            filled = filled or c.set;
            is_member = is_member or (c.shared and !o.shared);
        }
        if (same == 0) return r.fail(i, "there is no object of this type");
        if (same > 1 and !o.shared) return r.fail(i, "which of several members of a union lives, all of one type, is not known here");
        plain = plain or !o.shared;
    }
    if (filled) return answer(true);
    const in_union = for (cells) |*c| {
        if (c.shared) break true;
    } else false;
    if (!on_heap and (!in_union or (plain and !is_member))) return answer(true);
    if (is_member) for (cells) |*c| if (c.set and c.shared and c.at < to and from < c.at + c.bits) return answer(false);
    return r.fail(i, unknown);
}
