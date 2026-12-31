//! @zpm/cxx: calls that the optimizer's IR cannot name in one step, on processors besides x86-64
//! and ARM: results in more than two registers, and SPARC's functions for floats of 128 bits. As
//! in cfront/Lower.sig in Sig.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const lower = @import("lower.sig");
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

/// How a vector of type `ty` is passed on processors besides x86-64 and ARM64.
pub fn vector(l: *Lower, ty: types.Type, size: u32, alignment: u32, result: bool, registers: bool, leaf: *[1]cabi.Leaf) Error!cabi.Type {
    const x = l.u.types.node(ty).*;
    // Masks have bits, not elements with an address.
    if (l.u.types.kind(x.a) != .bool) if (cabi.vector(l.abi, .{
        .size = size,
        .alignment = alignment,
        .count = std.math.cast(u32, x.b) orelse 0,
        .element = @intCast(try l.sizeOf(x.a)),
        .float = switch (l.repOf(x.a)) {
            .flt, .half, .x87, .quad => true,
            else => false,
        },
        .result = result,
        .registers = registers,
    }, leaf)) |t| return t else |_| {};
    return l.fail("vectors of this size as arguments or results are not supported yet on this processor");
}

/// PowerPC: up to eight floats, or elements of a vector, in as many registers, stored right behind
/// the call.
pub fn floatsPpc(l: *Lower, sym: u32, tgt: V, r: *const cabi.Pass, args: []const [2]u32, o0: lower.Blob, dst: Ref) Error!Value {
    var o = o0;
    var list: base.List([2]u32) = try .init(&l.m.work, args.len + 2);
    _ = try list.addAll(args);
    const wide = l.word() == 8;
    var text = if (wide and sym != none and l.m.syms.at(sym).kind == .direct) try l.format("\tbl {s}\n\tnop\n", .{l.m.syms.at(sym).text}) else blk: {
        const p = if (sym != none) try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) else tgt;
        // The function may have another table of contents.
        _ = try list.add(.{ p, Loc.gp(12) });
        break :blk if (wide) "\tstd 2, 24(1)\n\tmtctr 12\n\tbctrl\n\tld 2, 24(1)\n" else "\tmtctr 12\n\tbctrl\n";
    };
    // Another function gives r28 back; nothing else may be in it.
    o.gp |= 1 << 28;
    const t = try l.temp(64, 16);
    _ = try list.add(.{ try l.addr(t), Loc.gp(28) });
    var size: u32 = 0;
    for (r.slice()) |part| {
        const loc: Loc = @bitCast(part.loc);
        if (loc.kind == .gp and part.size == 8) {
            text = try l.format("{s}\tstw {d}, {d}(28)\n\tstw {d}, {d}(28)\n", .{ text, loc.n, part.off, loc.n + 1, part.off + 4 });
        } else text = try l.format("{s}\t{s} {d}, {d}(28)\n", .{ text, if (loc.kind == .gp) @as([]const u8, if (part.size == 1) "stb" else if (part.size == 2) "sth" else "stw") else if (part.size == 4) "stfs" else "stfd", loc.n, part.off });
        size = @max(size, part.off + part.size);
    }
    _ = try l.blob(text, list.slice(), o);
    try l.copy(dst, t, size);
    return .{ .at = dst };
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
        break :blk try l.format("\tcall {s}{s}\n\tnop\n", .{ l.m.syms.at(sym).text, if (far) "@plt" else "" });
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
