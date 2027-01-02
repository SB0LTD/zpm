//! @zpm/cxx: `memcpy`, `memmove` and `memset` of a known, small size as loads and stores. The
//! kernel that runs programs for BPF has none of these functions, nor `memcmp`: there larger ones
//! are done in place too, and what is too large is an error.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const lower = @import("lower.sig");
const ubsan = @import("ubsan.sig");

const none = base.none;
const Error = lower.Error;
const Lower = lower.Lower;
const Ref = lower.Ref;
const Value = lower.Value;
const V = opt.ir.V;
const Ty = opt.ir.Ty;

/// The most bytes that are copied or filled at once without a function, for the kernel.
const most_in_place = 1024;
/// The same for `memcmp`.
const most_compared = 256;

const Name = enum { memcpy, memmove, memset, memcmp, bcmp };

/// A call of the function `f`, or null: it is called as it is.
pub fn call(l: *Lower, i: u32, f: u32, args: []const u32) Error!?Value {
    const u = l.u;
    const x = u.decl(f);
    if (!l.m.o.builtins or !x.flags.c_linkage or x.flags.defined or x.flags.static or u.memberOf(f) != null) return null;
    const g = u.funcOf(f);
    if (g.body != none or !g.body_tokens.empty()) return null;
    // What the program says of its arguments is checked where it is called.
    if (u.linkageOf(f)) |k| if (k.nonnull != 0) return null;
    return code(l, i, u.text(x.name), args);
}

/// The function `name` of the C library, or null: it is called.
pub fn code(l: *Lower, i: u32, name: []const u8, args: []const u32) Error!?Value {
    const which = std.meta.stringToEnum(Name, name) orelse return null;
    if (args.len != 3) return null;
    const u = l.u;
    if (u.types.kind(u.tree(args[0]).ty) != .pointer) return null;
    const kernel = l.inKernel();
    const compares = which == .memcmp or which == .bcmp;
    if (compares and !kernel) return null;
    if (which != .memset and u.types.kind(u.tree(args[1]).ty) != .pointer) return null;
    const n = try numberOf(l, args[2]) orelse {
        if (compares) return l.no(i, "for the kernel, memcmp needs a size that is constant");
        return null;
    };
    if (compares) {
        if (n < 0 or n > most_compared) return l.no(i, "for the kernel, memcmp of more than 256 bytes is not supported");
        return .{ .v = try compare(l, args, n) };
    }
    if (n < 0 or n > @as(i64, if (kernel) most_in_place else 64)) return null;
    var to_loose = looseOf(l, args[0]);
    if (which == .memset) {
        const byte = (try numberOf(l, args[1]) orelse return null) & 0xff;
        if (byte != 0 and !kernel) return null;
        const d = (try l.expr(args[0])).v;
        try ubsan.libraryArguments(l, name, &.{ .{ .v = d }, .{ .v = try l.con(.i32, byte) }, .{ .v = try l.con(l.ptr, n) } });
        const to: Ref = .{ .p = d, .loose = placeOf(l, d, to_loose) };
        if (byte == 0) {
            try l.clear(to, @intCast(n));
            return .{ .v = d };
        }
        const pattern: i64 = @bitCast(@as(u64, @intCast(byte)) *% 0x0101_0101_0101_0101);
        var off: i64 = 0;
        while (off < n) {
            const w: u32 = if (n - off >= 8) 8 else if (n - off >= 4) 4 else if (n - off >= 2) 2 else 1;
            try l.store(.int(w), lower.at(to, off), try l.con(.int(w), opt.ir.signExtend(pattern, 8 * w)), false);
            off += w;
        }
        return .{ .v = d };
    }
    var from_loose = looseOf(l, args[1]);
    // More than this is not read before the first byte is written.
    var least = leastOf(l, to_loose, from_loose);
    if (which == .memmove and n > @min(64, 20 * least)) return null;
    const d = (try l.expr(args[0])).v;
    const s = (try l.expr(args[1])).v;
    try ubsan.libraryArguments(l, name, &.{ .{ .v = d }, .{ .v = s }, .{ .v = try l.con(l.ptr, n) } });
    to_loose = placeOf(l, d, to_loose);
    from_loose = placeOf(l, s, from_loose);
    least = leastOf(l, to_loose, from_loose);
    const to: Ref = .{ .p = d, .loose = to_loose };
    const from: Ref = .{ .p = s, .loose = from_loose };
    // The kernel's processor has few registers, and a small stack for what is in none.
    if (kernel and which == .memcpy and n > 4 * least) {
        try copyParts(l, to, from, @intCast(n), @intCast(least));
    } else try l.copy(to, from, @intCast(n));
    return .{ .v = d };
}

/// As `looseOf`, when the address `v` itself says more: that of a variable in the frame.
fn placeOf(l: *const Lower, v: V, loose: u32) u32 {
    if (!l.inKernel()) return loose;
    const i = &l.f.insts[v];
    return if (i.op == .slot and l.f.slots[i.aux].log2_align >= 3 and i.imm & 7 == 0) 0 else loose;
}
/// How much is moved with one load.
fn leastOf(l: *const Lower, to: u32, from: u32) i64 {
    if (!l.m.o.strict_align) return 8;
    return @min(@as(i64, if (to == 0) 8 else to), @as(i64, if (from == 0) 8 else from));
}

fn numberOf(l: *Lower, i: u32) Error!?i64 {
    return switch (try l.m.tryValue(i) orelse return null) {
        .int => |n| std.math.cast(i64, n),
        else => null,
    };
}

/// What the place behind an argument of type `void *` is a multiple of: for BPF, where nothing else
/// may be loaded, the type without the conversion says it. As in `Ref.loose`: 0 is enough for all.
fn looseOf(l: *Lower, start: u32) u32 {
    if (!l.m.arch.isBpf()) return 1;
    const u = l.u;
    var i = start;
    while (true) {
        const x = u.tree(i).*;
        const of = switch (u.types.kind(x.ty)) {
            .pointer, .array => u.types.node(x.ty).a,
            else => return 1,
        };
        const alignment: u32 = switch (u.types.kind(of)) {
            .void, .func => 1,
            else => blk: {
                l.m.u.log.quiet += 1;
                defer l.m.u.log.quiet -= 1;
                break :blk (l.measure(of) catch break :blk 1).alignment;
            },
        };
        if (alignment >= 8) return 0;
        if (alignment > 1) return alignment;
        i = switch (x.op) {
            .paren, .cast => x.a,
            else => return 1,
        };
    }
}

/// Words from the last to the first one, each of which decides if it differs.
fn compare(l: *Lower, args: []const u32, n: i64) Error!V {
    const a: Ref = .{ .p = (try l.expr(args[0])).v, .loose = looseOf(l, args[0]) };
    const b: Ref = .{ .p = (try l.expr(args[1])).v, .loose = looseOf(l, args[1]) };
    var r = try l.con(.i32, 0);
    var end = n;
    while (end > 0) {
        const w: u32 = if (@mod(end, 8) == 0) 8 else if (@mod(end, 4) == 0) 4 else if (@mod(end, 2) == 0) 2 else 1;
        end -= w;
        const t: Ty = if (w == 8) .i64 else .i32;
        var x = try l.load(.int(w), lower.at(a, end), false);
        var y = try l.load(.int(w), lower.at(b, end), false);
        if (w < 4) {
            x = try l.conv(.zext, t, .int(w), x);
            y = try l.conv(.zext, t, .int(w), y);
        }
        const same = try l.cmp(.eq, t, x, y);
        // The first byte counts most.
        if (w > 1 and !l.isBig()) {
            x = try l.un(.bswap, t, x);
            y = try l.un(.bswap, t, y);
        }
        const other = try l.sel(.i32, try l.cmp(.ult, t, x, y), try l.con(.i32, -1), try l.con(.i32, 1));
        r = try l.sel(.i32, same, r, other);
    }
    return r;
}

/// For the kernel: one part after the other. The two are the same object, or have nothing in common.
pub fn copyParts(l: *Lower, to: Ref, from: Ref, size: u64, part: u64) Error!void {
    try inPlace(l, size, "a copy");
    var off: u64 = 0;
    while (off < size) : (off += part) try l.copy(lower.at(to, @intCast(off)), lower.at(from, @intCast(off)), @min(part, size - off));
}
/// An error when the kernel would need a function for so much.
pub fn inPlace(l: *Lower, size: u64, comptime what: []const u8) Error!void {
    if (size <= most_in_place) return;
    const number = try l.u.symbols.intern(try l.m.fmtText("{d}", .{size}));
    return l.m.fail(l.loc, "not supported for the kernel: " ++ what ++ " of {s} bytes at once (at most 1024)", number);
}
