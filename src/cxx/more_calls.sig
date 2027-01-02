//! @zpm/cxx: calls that the optimizer's IR cannot name in one step, on processors besides x86-64
//! and ARM: results in more than two registers, and SPARC's functions for floats of 128 bits. As
//! in cfront/Lower.sig in Sig.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const lower = @import("lower.sig");
const inline_ = @import("inline.sig");
const types = @import("types.sig");

const cabi = opt.cabi;
const V = opt.ir.V;
const Loc = opt.ir.Loc;
const none = base.none;
const Lower = lower.Lower;
const Ref = lower.Ref;
const Rep = lower.Rep;
const Value = lower.Value;
const Error = lower.Error;

/// The name of function `sym` in the text of a call, where nobody else sees that it is needed.
pub fn nameIn(l: *Lower, sym: u32) Error![]const u8 {
    if (inline_.globalOf(l.m, sym)) |g| try l.m.need(g);
    return l.m.syms.at(sym).text;
}

/// How a vector of type `ty` is passed.
pub fn vector(l: *Lower, ty: types.Type, size: u32, alignment: u32, result: bool, registers: bool, leaf: *[1]cabi.Leaf) Error!cabi.Type {
    const x = l.u.types.node(ty).*;
    // Masks have bits, not elements with an address.
    const bits = l.u.types.kind(x.a) == .bool;
    if (cabi.vector(l.abi, .{
        .bits = bits,
        .big = l.isBig(),
        .huge = l.m.x86.has(.avx512f),
        .size = size,
        .alignment = alignment,
        .count = std.math.cast(u32, x.b) orelse 0,
        .element = @intCast(try l.sizeOf(x.a)),
        .float = switch (l.repOf(x.a)) {
            .flt, .half, .x87, .quad, .twin => true,
            else => false,
        },
        .result = result,
        .registers = registers,
    }, leaf)) |t| return t else |_| return l.fail("vectors of this size as arguments or results are not supported yet on this processor");
    return l.fail("vectors of this size as arguments or results are not supported yet on this processor");
}

/// PowerPC and z/Architecture: 16 bytes for vector register `n`.
pub const Vr = struct { from: Ref, n: u32 };
/// Which vector register `loc` is there; null: another one.
pub fn vrOf(l: *const Lower, loc: u32) ?u32 {
    const x: Loc = @bitCast(loc);
    return if ((l.m.arch.isPpc() or l.m.arch == .s390x) and x.kind == .sse and x.n >= cabi.first_vr) x.n - cabi.first_vr else null;
}
/// The text of a call, and what it needs in `list`: first the vector registers get theirs from the memory
/// that r28 points at, or r8 on z/Architecture, behind which `room` bytes are for results.
const Ppc = struct { text: []const u8, results: Ref, behind: u32 };
fn jumpPpc(l: *Lower, list: *base.List([2]u32), o: *lower.Blob, sym: u32, tgt: V, vrs: []const Vr, room: u32) Error!Ppc {
    const behind: u32 = @intCast(16 * vrs.len);
    if (l.m.arch == .s390x) return jumpZ(l, list, o, sym, tgt, vrs, room);
    // Another function gives r28 back; nothing else may be in it.
    o.gp |= 1 << 28;
    const t = try l.temp(behind + room, 16);
    _ = try list.add(.{ try l.addr(t), Loc.gp(28) });
    var text: []const u8 = "";
    for (vrs, 0..) |x, k| {
        const off: u32 = @intCast(16 * k);
        try l.copy(lower.at(t, off), x.from, 16);
        text = try l.format("{s}\tli 0, {d}\n\tlvx {d}, 28, 0\n", .{ text, off, x.n });
    }
    if (l.word() == 8 and sym != none and l.m.syms.at(sym).kind == .direct) {
        text = try l.format("{s}\tbl {s}\n\tnop\n", .{ text, try nameIn(l, sym) });
    } else {
        const p = if (sym != none) try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) else tgt;
        // The function may have another table of contents.
        _ = try list.add(.{ p, Loc.gp(12) });
        text = try l.format("{s}{s}", .{ text, if (l.word() == 4)
            "\tmtctr 12\n\tbctrl\n"
        else if (l.abi == .elfv1)
            // The address is that of a descriptor.
            "\tstd 2, 40(1)\n\tld 0, 0(12)\n\tmtctr 0\n\tld 11, 16(12)\n\tld 2, 8(12)\n\tbctrl\n\tld 2, 40(1)\n"
        else
            "\tstd 2, 24(1)\n\tmtctr 12\n\tbctrl\n\tld 2, 24(1)\n" });
    }
    return .{ .text = text, .results = lower.at(t, behind), .behind = behind };
}

fn jumpZ(l: *Lower, list: *base.List([2]u32), o: *lower.Blob, sym: u32, tgt: V, vrs: []const Vr, room: u32) Error!Ppc {
    const behind: u32 = @intCast(16 * vrs.len);
    o.gp |= 1 << 8;
    const t = try l.temp(behind + room, 16);
    _ = try list.add(.{ try l.addr(t), Loc.gp(8) });
    var text: []const u8 = "";
    for (vrs, 0..) |x, k| {
        const off: u32 = @intCast(16 * k);
        try l.copy(lower.at(t, off), x.from, 16);
        text = try l.format("{s}\tvl %v{d}, {d}(%r8)\n", .{ text, x.n, off });
    }
    if (sym != none and l.m.syms.at(sym).kind == .direct) {
        text = try l.format("{s}\tbrasl %r14, {s}{s}\n", .{ text, try nameIn(l, sym), if (l.m.o.pic or l.m.o.pie) "@PLT" else "" });
    } else {
        const p = if (sym != none) try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) else tgt;
        _ = try list.add(.{ p, Loc.gp(1) });
        text = try l.format("{s}\tbasr %r14, %r1\n", .{text});
    }
    return .{ .text = text, .results = lower.at(t, behind), .behind = behind };
}

/// PowerPC and z/Architecture: up to eight floats, or elements of a vector, or vectors, in as many registers, stored right
/// behind the call.
pub fn floatsPpc(l: *Lower, sym: u32, tgt: V, r: *const cabi.Pass, args: []const [2]u32, o0: lower.Blob, dst: Ref, vrs: []const Vr) Error!Value {
    var o = o0;
    var list: base.List([2]u32) = try .init(&l.m.work, args.len + 2);
    _ = try list.addAll(args);
    const jump = try jumpPpc(l, &list, &o, sym, tgt, vrs, 128);
    var text = jump.text;
    var size: u32 = 0;
    for (r.slice()) |part| {
        const loc: Loc = @bitCast(part.loc);
        const off = jump.behind + part.off;
        if (l.m.arch == .s390x) {
            text = if (vrOf(l, part.loc)) |n| try l.format("{s}\tvst %v{d}, {d}(%r8)\n", .{ text, n, off }) else if (loc.kind == .gp and part.size >= 4) try l.format("{s}\t{s} %r{d}, {d}(%r8)\n", .{ text, if (part.size == 8) @as([]const u8, "stg") else "st", loc.n, off }) else return error.Unsupported;
        } else if (vrOf(l, part.loc)) |n| {
            text = try l.format("{s}\tli 0, {d}\n\tstvx {d}, 28, 0\n", .{ text, off, n });
        } else if (loc.kind == .gp and part.size == 8) {
            text = if (l.word() == 8) try l.format("{s}\tstd {d}, {d}(28)\n", .{ text, loc.n, off }) else try l.format("{s}\tstw {d}, {d}(28)\n\tstw {d}, {d}(28)\n", .{ text, loc.n, off, loc.n + 1, off + 4 });
        } else text = try l.format("{s}\t{s} {d}, {d}(28)\n", .{ text, if (loc.kind == .gp) @as([]const u8, if (part.size == 1) "stb" else if (part.size == 2) "sth" else "stw") else if (part.size == 4) "stfs" else "stfd", loc.n, off });
        size = @max(size, part.off + part.size);
    }
    _ = try l.blob(text, list.slice(), o);
    try l.copy(dst, jump.results, size);
    return .{ .at = dst };
}
/// The same processors: a call with vectors among its arguments, whose results `o` names.
pub fn vectorsPpc(l: *Lower, sym: u32, tgt: V, args: []const [2]u32, o0: lower.Blob, vrs: []const Vr) Error![2]V {
    var o = o0;
    var list: base.List([2]u32) = try .init(&l.m.work, args.len + 2);
    _ = try list.addAll(args);
    const jump = try jumpPpc(l, &list, &o, sym, tgt, vrs, 0);
    return l.blob(jump.text, list.slice(), o);
}
/// The same processors: moves 16 bytes between memory and each of the vector registers. Nothing else uses those, so
/// arguments wait in them until all others are in their places.
pub fn moveVectorsPpc(l: *Lower, vrs: []const Vr, store: bool) Error!void {
    for (vrs) |x| {
        const t = if (store) x.from else try l.temp(16, 16);
        if (!store) try l.copy(t, x.from, 16);
        if (l.m.arch == .s390x) {
            _ = try l.blob(try l.format("\t{s} %v{d}, 0(%r1)\n", .{ if (store) "vst" else "vl", x.n }), &.{.{ try l.addr(t), Loc.gp(1) }}, .{});
            continue;
        }
        _ = try l.blob(try l.format("\t{s} {d}, 0, 12\n", .{ if (store) "stvx" else "lvx", x.n }), &.{.{ try l.addr(t), Loc.gp(12) }}, .{});
    }
}

/// MIPS of 32 bits without float registers: a complex number of two doubles in $2 to $5.
pub fn wordsMips(l: *Lower, sym: u32, tgt: V, r: *const cabi.Pass, size: u32, args: []const [2]u32, o0: lower.Blob, dst: Ref) Error!Value {
    var o = o0;
    var list: base.List([2]u32) = try .init(&l.m.work, args.len + 2);
    _ = try list.addAll(args);
    _ = try list.add(.{ if (sym != none) try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) else tgt, Loc.gp(2) });
    // Another function gives $16 back; nothing else may be in it.
    o.gp |= 1 << 16;
    const t = try l.temp(size, 16);
    _ = try list.add(.{ try l.addr(t), Loc.gp(16) });
    // The assembler puts something behind the jump. The function wants its own address in $25.
    var text: []const u8 = "\tmove $25, $2\n\tjalr $25\n";
    for (r.slice()) |part| {
        const loc: Loc = @bitCast(part.loc);
        if (loc.kind != .gp or part.size != 4) return error.Unsupported;
        text = try l.format("{s}\tsw ${d}, {d}($16)\n", .{ text, loc.n, part.off });
    }
    _ = try l.blob(text, list.slice(), o);
    try l.copy(dst, t, size);
    return .{ .at = dst };
}

/// SPARC: up to four words of a struct, and floats besides, or the elements of a vector.
pub fn manySparc(l: *Lower, sym: u32, tgt: V, r: *const cabi.Pass, size: u32, args: []const [2]u32, o0: lower.Blob, dst: Ref) Error!Value {
    var o = o0;
    var list: base.List([2]u32) = try .init(&l.m.work, args.len + 2);
    _ = try list.addAll(args);
    var text = if (l.word() == 8 and sym != none and l.m.syms.at(sym).kind == .direct) blk: {
        // Through the table for functions of other files, which may be this one's own.
        const far = l.m.o.pic or l.m.o.pie;
        break :blk try l.format("\tcall {s}{s}\n\tnop\n", .{ try nameIn(l, sym), if (far) "@plt" else "" });
    } else blk: {
        const p = if (sym != none) try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) else tgt;
        _ = try list.add(.{ p, Loc.gp(4) });
        break :blk "\tjmpl %g4, %o7\n\tnop\n";
    };
    // %l7 outlives the call; nothing else may be in it.
    o.gp |= 1 << 23;
    const t = try l.temp(32, 16);
    _ = try list.add(.{ try l.addr(t), Loc.gp(23) });
    for (r.slice()) |part| {
        const loc: Loc = @bitCast(part.loc);
        text = if (loc.kind == .gp)
            // Only %o0 to %o5 have results. An element is the lower end of its register; one of 8 bytes
            // is in two of 32 bits.
            if (part.size == 8 and l.word() == 4)
                try l.format("{s}\tst %o{d}, [%l7+{d}]\n\tst %o{d}, [%l7+{d}]\n", .{ text, loc.n - 8, part.off, loc.n - 7, part.off + 4 })
            else
                try l.format("{s}\t{s} %o{d}, [%l7+{d}]\n", .{ text, storeSparc(&part), loc.n - 8, part.off })
        else if (part.size == 8)
            try l.format("{s}\tstd %f{d}, [%l7+{d}]\n", .{ text, 2 * loc.n, part.off })
        else
            // The first half of a register, or its second one.
            try l.format("{s}\tst %f{d}, [%l7+{d}]\n", .{ text, if (loc.n >= 16) 2 * (loc.n - 16) else 2 * loc.n + 1, part.off });
    }
    _ = try l.blob(text, list.slice(), o);
    try l.copy(dst, t, size);
    return .{ .at = dst };
}

fn storeSparc(part: *const cabi.Part) []const u8 {
    if (part.image) return "stx";
    return switch (part.size) {
        1 => "stb",
        2 => "sth",
        4 => "st",
        else => "stx",
    };
}

/// SPARC V9 has other names for what the library does with floats of 128 bits, and passes their
/// addresses.
pub const sparc_quad = std.StaticStringMap([]const u8).initComptime(.{
    .{ "__addtf3", "_Qp_add" },        .{ "__subtf3", "_Qp_sub" },         .{ "__multf3", "_Qp_mul" },       .{ "__divtf3", "_Qp_div" },
    .{ "__eqtf2", "_Qp_feq" },         .{ "__netf2", "_Qp_fne" },          .{ "__lttf2", "_Qp_flt" },        .{ "__letf2", "_Qp_fle" },
    .{ "__gttf2", "_Qp_fgt" },         .{ "__getf2", "_Qp_fge" },          .{ "__fixtfsi", "_Qp_qtoi" },     .{ "__fixtfdi", "_Qp_qtox" },
    .{ "__fixunstfsi", "_Qp_qtoui" },  .{ "__fixunstfdi", "_Qp_qtoux" },   .{ "__floatsitf", "_Qp_itoq" },   .{ "__floatditf", "_Qp_xtoq" },
    .{ "__floatunsitf", "_Qp_uitoq" }, .{ "__floatunditf", "_Qp_uxtoq" },  .{ "__trunctfsf2", "_Qp_qtos" },  .{ "__trunctfdf2", "_Qp_qtod" },
    .{ "__extendsftf2", "_Qp_stoq" },  .{ "__extenddftf2", "_Qp_dtoq" },
});

pub fn quadSparc(l: *Lower, name: []const u8, rep: Rep, xs: []const Value, reps: []const Rep) Error!Value {
    var args: [4]lower.Arg = undefined;
    var n: usize = 0;
    const place = try l.abiRep(l.ptrRep(), 0);
    var dst: Ref = undefined;
    if (rep == .quad) {
        dst = try l.temp(16, 16);
        args[0] = .{ .x = .{ .v = try l.addr(dst) }, .t = place };
        n = 1;
    }
    for (xs, reps) |x, r| {
        args[n] = if (r == .quad) .{ .x = .{ .v = try l.addr(x.at) }, .t = place } else .{ .x = x, .t = try l.abiRep(r, 0) };
        n += 1;
    }
    const to: Rep = if (rep == .quad) .none else rep;
    l.nothrow = true;
    const v = try l.call(.{ .sym = try l.m.library(name) }, false, to, try l.abiRep(to, 0), args[0..n], false, null);
    return if (rep == .quad) .{ .at = dst } else v;
}
