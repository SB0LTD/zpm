//! @zpm/cxx: vectors as arguments and results of functions, where a call does not have them as memory
//! does. `opt.cabi.vector` knows how each processor wants them: elements one by one, or in a register with
//! more bytes for each than they have in memory, as the bits of a vector of bool.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const lower = @import("lower.sig");
const types = @import("types.sig");
const vectors = @import("vectors.sig");

const cabi = opt.cabi;
const ir = opt.ir;
const V = ir.V;
const Loc = ir.Loc;
const none = base.none;
const Lower = lower.Lower;
const Ref = lower.Ref;
const Arg = lower.Arg;
const Error = lower.Error;

/// A parameter whose lanes wait for the vector registers to be stored.
pub const Late = struct { t: cabi.Type, image: u32, slot: u32 };

/// How much of the `size` bytes of a result in memory is written: a caller in another language may have
/// room for the elements of a vector only, not for what makes its size a power of two.
pub fn filled(l: *Lower, ty: types.Type, size: u32) Error!u32 {
    const t = &l.u.types;
    if (t.kind(ty) != .vector) return size;
    const x = t.node(ty.bare()).*;
    if (t.kind(x.a) == .bool) return size;
    return @min(size, std.math.cast(u32, x.b * try l.sizeOf(x.a)) orelse size);
}

/// The vector at `from`, with its elements `t.lane` bytes apart.
pub fn lanes(l: *Lower, t: *const cabi.Type, from: Ref) Error!Ref {
    const r = try l.temp(t.size, 16);
    const to: ir.Ty = .int(t.lane);
    // What belongs to no element is 0.
    if (t.count * t.lane < t.size) try l.clear(r, t.size);
    for (0..t.count) |n| {
        const k: u32 = @intCast(n);
        const own: ir.Ty = .int(@max(1, t.element));
        const x = if (t.element == 0) try bit(l, from, k) else try l.load(own, lower.at(from, k * t.element), false);
        try l.store(to, lower.at(r, k * t.lane), if (own == to) x else try l.conv(.zext, to, own, x), false);
    }
    return r;
}
/// Element `k` of the vector of bool at `r`.
fn bit(l: *Lower, r: Ref, k: u32) Error!V {
    const byte = try l.load(.i8, lower.at(r, k / 8), false);
    const n = vectors.bitOf(l, k);
    return l.binc(.@"and", .i8, if (n == 0) byte else try l.binc(.shr, .i8, byte, n), 1);
}
/// Back: from the lanes at `from` to a vector as in memory. Of a bool only its lowest bit counts.
pub fn narrow(l: *Lower, t: *const cabi.Type, from: Ref, to: Ref) Error!void {
    const wide: ir.Ty = .int(t.lane);
    const own: ir.Ty = .int(@max(1, t.element));
    var byte: V = none;
    for (0..t.count) |n| {
        const k: u32 = @intCast(n);
        const y = try l.load(wide, lower.at(from, k * t.lane), false);
        const x = if (own == wide) y else try l.conv(.trunc, own, wide, y);
        if (t.element != 0) {
            try l.store(own, lower.at(to, k * t.element), x, false);
            continue;
        }
        const up = vectors.bitOf(l, k);
        const low = try l.binc(.@"and", .i8, x, 1);
        const set = if (up == 0) low else try l.binc(.shl, .i8, low, up);
        byte = if (k % 8 == 0) set else try l.bin(.@"or", .i8, byte, set);
        if (k % 8 == 7 or k + 1 == t.count) try l.store(.i8, lower.at(to, k / 8), byte, false);
    }
}

fn isSplit(a: *const Arg) bool {
    // Windows: `va_arg` wants one address.
    return a.t.vector == .split and (a.named or !a.t.win);
}
/// The arguments `args` with a vector that has a place for each element as so many of them, and one with
/// lanes as these are.
pub fn spread(l: *Lower, args: []const Arg) Error![]const Arg {
    var all: usize = 0;
    var plain = true;
    for (args) |*a| {
        const split = isSplit(a);
        all += if (split) a.t.count else 1;
        if (split or a.t.lane != 0) plain = false;
    }
    if (plain) return args;
    const out = try l.m.work.take(Arg, all);
    var n: usize = 0;
    for (args) |*a| {
        const split = isSplit(a);
        if (!split and a.t.lane == 0) {
            out[n] = a.*;
            n += 1;
            continue;
        }
        if (a.x != .at) return error.Unsupported;
        const from = if (a.t.lane != 0) try lanes(l, &a.t, a.x.at) else a.x.at;
        if (!split) {
            out[n] = a.*;
            out[n].x = .{ .at = from };
            n += 1;
            continue;
        }
        const e = a.t.leaves[0];
        const ty = lower.partType(e.size, e.kind == .float);
        for (0..a.t.count) |k| {
            const part = lower.at(from, @intCast(k * e.size));
            out[n] = .{ .x = if (e.kind == .vector) .{ .at = part } else .{ .v = try l.load(ty, part, false) }, .t = a.t.one(), .named = a.named, .begins = if (k == 0) &a.t else null };
            n += 1;
        }
    }
    return out;
}

/// Parameter `d` of type `ty`, a vector of which `t` says that it has lanes or is split.
pub fn parameter(l: *Lower, s: *cabi.State, d: u32, ty: types.Type, t: *const cabi.Type) Error!void {
    if (s.isOther(t.*)) return foreign(l);
    const z = try l.measure(ty);
    const slot = try l.marked(try l.newSlot(@max(16, z.size + 7), @max(8, z.alignment)), ty);
    const image = if (t.lane != 0) try l.newSlot(t.size + 16, 16) else slot;
    const before = l.nvrs;
    if (t.vector == .split) {
        s.begin(t.*);
        const one = t.one();
        for (0..t.count) |k| {
            var pass = s.arg(one, true);
            // A word of the stack, whose end a small number is at.
            if (pass.kind == .stack) pass.kind = .parts;
            if (pass.kind == .pointer) {
                const p = try l.add(.{ .op = .param, .ty = l.ptr, .aux = pass.parts[0].loc });
                try l.copy(lower.at(try l.slotRef(image), @intCast(k * one.size)), .{ .p = p }, one.size);
                continue;
            }
            try l.partsIn(s, &pass, image, @intCast(k * one.size));
        }
    } else {
        var pass = s.arg(t.*, true);
        if (pass.kind == .stack and t.leaves[0].kind == .int) pass.kind = .parts;
        if (pass.kind != .parts) return error.Unsupported;
        try l.partsIn(s, &pass, image, 0);
    }
    if (t.lane != 0) {
        if (l.nvrs != before) {
            l.late[l.nlate] = .{ .t = t.*, .image = image, .slot = slot };
            l.nlate += 1;
        } else try narrow(l, t, try l.slotRef(image), try l.slotRef(slot));
    }
    try l.setLocal(d, .{ .slot = slot });
}
/// When all parameters are in memory.
pub fn finish(l: *Lower) Error!void {
    for (l.late[0..l.nlate]) |*x| try narrow(l, &x.t, try l.slotRef(x.image), try l.slotRef(x.slot));
    l.nlate = 0;
}
pub fn foreign(l: *Lower) Error {
    return l.fail("a vector of this type as an argument of a function with the convention of another system is not supported here");
}
