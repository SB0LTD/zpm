//! Counts which parts of a function a program has reached (`-ffuzz`, `-fsanitize-coverage=`), for both
//! front ends of C and C++.
//!
//! Every edge between two blocks is one place: where a block with several ways out leads to one with
//! several ways in, a block of its own goes between them. A place adds one to a byte in the section
//! `__sancov_cntrs`, or gives its number in the section `__sancov_guards` to
//! `__sanitizer_cov_trace_pc_guard`. The addresses of the places are in a section of their own, in the
//! same order. The names are those of LLVM: the libraries that read them are made for it.
//!
//! This is the last step in front of the code generator, since nothing may be joined afterwards. What
//! is said about comparisons, divisions and calls is said where the front end makes them. `l` is its
//! `Lower`, with the fields and functions that ubsan.sig names.

const std = @import("std");
const ir = @import("ir.sig");
const cabi = @import("cabi.sig");
const cfg = @import("cfg.sig");
const B = ir.B;
const V = ir.V;
const Ty = ir.Ty;
const none = ir.none;

pub const Options = struct {
    /// `inline-8bit-counters`
    counters: bool = false,
    /// `trace-pc-guard`
    guards: bool = false,
    /// `trace-pc`
    calls: bool = false,
    pcs: enum {
        none,
        /// An address for each counter, for lib/fuzzer.sig: `__sancov_pcs1`.
        plain,
        /// `pc-table`: with a word that says whether the function begins there.
        pairs,
    } = .none,
    /// `func`: only where functions begin.
    only_functions: bool = false,
    /// `trace-cmp`, `trace-div`, `indirect-calls`
    compare: bool = false,
    divide: bool = false,
    indirect: bool = false,

    /// Whether functions have places at all.
    pub fn places(o: Options) bool {
        return o.counters or o.guards or o.calls;
    }
    pub fn any(o: Options) bool {
        return o.places() or o.compare or o.divide or o.indirect;
    }
    /// One word of the list behind `-fsanitize-coverage=`; false: unknown here.
    pub fn turn(o: *Options, word: []const u8, on: bool) bool {
        const eql = std.mem.eql;
        if (eql(u8, word, "inline-8bit-counters")) o.counters = on else if (eql(u8, word, "trace-pc-guard")) o.guards = on else if (eql(u8, word, "trace-pc")) o.calls = on else if (eql(u8, word, "pc-table")) o.pcs = if (on) .pairs else .none else if (eql(u8, word, "func")) o.only_functions = on else if (eql(u8, word, "trace-cmp")) o.compare = on else if (eql(u8, word, "trace-div")) o.divide = on else if (eql(u8, word, "indirect-calls")) o.indirect = on else {
            // Every edge always is a place, and none is left out because another one says the same.
            return eql(u8, word, "edge") or eql(u8, word, "bb") or eql(u8, word, "no-prune");
        }
        return true;
    }
};

/// How a function of a library with addresses for arguments is called.
pub const Outside = struct {
    args: [2]u32,
    gp_clobber: u32,
    sse_clobber: u32,
    stack: u32 = 0,
};

/// Where the sections go.
pub const Target = struct {
    macho: bool,
    /// In front of `progbits`.
    sigil: u8 = '@',
    /// Every file may have the function, and the linker keeps one: the name of its group, quoted.
    group: ?[]const u8 = null,
};

/// The same for up to five numbers as wide as an address, and for one that comes back.
pub const Calls = struct { out: Outside, numbers: [5]u32, ret: u32 };
/// `start`: the front end's state for a function without variable arguments; `gp`, `sse`: what a
/// function may change.
pub fn callsOf(l: anytype, start: cabi.State, gp: u32, sse: u32) !Calls {
    var s = start;
    const word = try l.abiRep(l.ptrRep(), 0);
    var c: Calls = .{ .out = .{ .args = undefined, .gp_clobber = gp, .sse_clobber = sse }, .numbers = undefined, .ret = s.ret(word).parts[0].loc };
    for (&c.numbers, 0..) |*n, k| {
        n.* = s.arg(word, true).parts[0].loc;
        // Two addresses are the most that anything here is given.
        if (k == 1) c.out.stack = std.mem.alignForward(u32, s.stack, 16);
    }
    c.out.args = c.numbers[0..2].*;
    return c;
}

/// Gives the number of places. Leaves the order of the blocks as `cfg.analyze` makes it.
pub fn run(l: anytype, s: *ir.Scratch, o: Options, to: Target, out: *const Outside) !u32 {
    if (!o.places()) return 0;
    const f: *ir.Func = l.f;
    try cfg.analyze(f, s);
    if (!o.only_functions) {
        var split = false;
        for (f.rpo[0..f.nr]) |p| {
            const n = f.succs(p).len;
            if (n < 2 or f.insts[f.term(p)].op == .invoke) continue;
            for (0..n) |k| {
                if (f.blocks[f.succs(p)[k]].npreds < 2) continue;
                _ = try cfg.splitEdge(f, p, k);
                split = true;
            }
        }
        if (split) try cfg.analyze(f, s);
    }
    const mark = s.pos;
    defer s.pos = mark;
    // An exception arrives with its registers, and code of ours in front would change them.
    const pads = try s.fill(bool, f.nb, false);
    for (f.rpo[0..f.nr]) |b| if (f.insts[f.term(b)].op == .invoke) {
        const to_ = f.succs(b);
        if (to_.len > 1) pads[to_[1]] = true;
    };
    const m = l.m;
    const counters = if (o.counters) try m.localLabel("V") else "";
    const guards = if (o.guards) try m.localLabel("W") else "";
    const names = if (o.pcs != .none) try m.localLabel("P") else "";
    const counter_sym = if (o.counters) try m.symNamed(counters, false) else none;
    const guard_sym = if (o.guards) try m.symNamed(guards, false) else none;
    const guard_fn = if (o.guards) try m.library("__sanitizer_cov_trace_pc_guard") else none;
    const pc_fn = if (o.calls) try m.library("__sanitizer_cov_trace_pc") else none;
    var n: u32 = 0;
    for (f.rpo[0..f.nr], 0..) |b, i| {
        if (o.only_functions and i != 0) break;
        if (pads[b] and i != 0) continue;
        var at = f.blocks[b].first;
        while (f.insts[at].op == .param or f.insts[at].op == .phi) at = f.insts[at].next;
        // The way on is the only one: the block before says the same.
        if (i != 0) {
            if (f.insts[at].op == .unreach) continue;
            const preds = f.preds(b);
            if (preds.len == 1 and f.succs(preds[0]).len == 1) continue;
        }
        if (o.counters) {
            const a = try f.before(at, .{ .op = .sym, .ty = f.ptr, .aux = counter_sym });
            const old = try f.before(at, .{ .op = .load, .ty = .i8, .a = a, .imm = n });
            const new = try f.before(at, .{ .op = .add, .ty = .i8, .a = old, .imm = 1 });
            _ = try f.before(at, .{ .op = .store, .ty = .i8, .a = a, .c = new, .imm = n });
        }
        if (o.guards) {
            var a = try f.before(at, .{ .op = .sym, .ty = f.ptr, .aux = guard_sym });
            if (n != 0) a = try f.before(at, .{ .op = .add, .ty = f.ptr, .a = a, .imm = 4 * @as(i64, n) });
            try call(f, at, guard_fn, &.{a}, out);
        }
        if (o.calls) try call(f, at, pc_fn, &.{}, out);
        if (o.pcs != .none) {
            var b_: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&b_, "{s}_{d}:\n", .{ names, n }) catch return error.Unsupported;
            // Instructions as text that change nothing.
            try call(f, at, try m.blob(try kept(m, text)), &.{}, null);
        }
        n += 1;
    }
    if (n == 0) return 0;
    if (o.counters) {
        try section(m, "__sancov_cntrs", to);
        try m.print("{s}:\n\t.zero {d}\n", .{ counters, n });
    }
    if (o.guards) {
        try section(m, "__sancov_guards", to);
        try m.print("\t.p2align 2\n{s}:\n\t.zero {d}\n", .{ guards, 4 * n });
    }
    if (o.pcs != .none) {
        const wide = f.ptr.size() == 8;
        const word: []const u8 = if (wide) ".quad" else ".long";
        try section(m, if (o.pcs == .plain) "__sancov_pcs1" else "__sancov_pcs", to);
        try m.print("\t.p2align {d}\n", .{@as(u32, if (wide) 3 else 2)});
        for (0..n) |k| {
            try m.print("\t{s} {s}_{d}\n", .{ word, names, k });
            if (o.pcs == .pairs) try m.print("\t{s} {d}\n", .{ word, @intFromBool(k == 0) });
        }
    }
    f.has_call = f.has_call or o.guards or o.calls or o.pcs != .none;
    return n;
}

/// Lives as long as the module: C++ keeps the texts of blobs itself.
fn kept(m: anytype, text: []const u8) ![]const u8 {
    return if (@hasDecl(@typeInfo(@TypeOf(m)).pointer.child, "kept")) text else m.fmtText("{s}", .{text});
}

fn section(m: anytype, name: []const u8, to: Target) !void {
    // Nothing but the start and the end of the section is ever asked for.
    if (to.macho) return m.print("\t.section __DATA,{s},regular,no_dead_strip\n", .{name});
    if (to.group) |g| return m.print("\t.section {s},\"awG\",{c}progbits,{s},comdat\n", .{ name, to.sigil, g });
    try m.print("\t.section {s},\"aw\",{c}progbits\n", .{ name, to.sigil });
}

/// `out` null: instructions of ours, which change no register.
fn call(f: *ir.Func, at: V, sym: u32, args: []const V, out: ?*const Outside) !void {
    const n: u32 = @intCast(args.len);
    const info = try f.newExtra(ir.Call.words + 2 * n);
    const v = try f.before(at, .{ .op = .call, .ty = .void, .aux = sym, .info = info });
    f.call(v).* = .{
        .gp_clobber = if (out) |x| x.gp_clobber else 0,
        .sse_clobber = if (out) |x| x.sse_clobber else 0,
        .ret = .{ none, none },
        .stack_size = if (out) |x| x.stack else 0,
        .noreturn_ = 0,
        .nargs = n,
    };
    for (args, 0..) |x, k| {
        f.args(v)[2 * k] = x;
        f.args(v)[2 * k + 1] = out.?.args[k];
    }
}

// ---- what the front end says while it makes a function ----

/// Two integers `i` are about to be compared.
pub fn compared(l: anytype, i: anytype, a: V, b: V) !void {
    const size = i.ty.size();
    const first = l.f.constOf(a) != null;
    const second = l.f.constOf(b) != null;
    if (first and second) return;
    const constant = first or second;
    // The constant is the first argument.
    const x = if (second) b else a;
    const y = if (second) a else b;
    const rep = @FieldType(@TypeOf(l.*).Operand, "rep");
    const r: rep = .{ .int = .{ .ty = i.ty, .bits = @intCast(i.ty.bits()), .signed = false } };
    const name: []const u8 = switch (size) {
        1 => if (constant) "__sanitizer_cov_trace_const_cmp1" else "__sanitizer_cov_trace_cmp1",
        2 => if (constant) "__sanitizer_cov_trace_const_cmp2" else "__sanitizer_cov_trace_cmp2",
        4 => if (constant) "__sanitizer_cov_trace_const_cmp4" else "__sanitizer_cov_trace_cmp4",
        8 => if (constant) "__sanitizer_cov_trace_const_cmp8" else "__sanitizer_cov_trace_cmp8",
        else => return,
    };
    _ = try l.callNamed(name, .none, &.{ .{ .v = x }, .{ .v = y } }, &.{ r, r });
}
/// The integer `v` is about to choose among `cases`, which are sorted here.
pub fn chosen(l: anytype, i: anytype, v: V, cases: []u64) !void {
    if (cases.len == 0) return;
    for (cases) |*c| c.* = if (i.bits >= 64) c.* else c.* & ((@as(u64, 1) << @intCast(i.bits)) - 1);
    std.mem.sort(u64, cases, {}, std.sort.asc(u64));
    const m = l.m;
    const label = try m.localLabel("K");
    try m.section("", .data, false, "");
    try m.alignTo(8);
    try m.print("{s}:\n\t.quad {d}\n\t.quad {d}\n", .{ label, cases.len, i.bits });
    for (cases) |c| try m.print("\t.quad {d}\n", .{c});
    const rep = @FieldType(@TypeOf(l.*).Operand, "rep");
    const word: rep = .{ .int = .{ .ty = .i64, .bits = 64, .signed = false } };
    const wide = if (i.ty == .i64) v else try l.conv(.zext, .i64, i.ty, v);
    const table = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try m.symNamed(label, false) });
    _ = try l.callNamed("__sanitizer_cov_trace_switch", .none, &.{ .{ .v = wide }, .{ .v = table } }, &.{ word, l.ptrRep() });
}
/// Something is about to be divided by `b`.
pub fn divided(l: anytype, i: anytype, b: V) !void {
    if (l.f.constOf(b) != null) return;
    const rep = @FieldType(@TypeOf(l.*).Operand, "rep");
    const r: rep = .{ .int = .{ .ty = i.ty, .bits = @intCast(i.ty.bits()), .signed = false } };
    const name: []const u8 = switch (i.ty.size()) {
        4 => "__sanitizer_cov_trace_div4",
        8 => "__sanitizer_cov_trace_div8",
        else => return,
    };
    _ = try l.callNamed(name, .none, &.{.{ .v = b }}, &.{r});
}
/// The function at `p` is about to be called.
pub fn called(l: anytype, p: V) !void {
    _ = try l.callNamed("__sanitizer_cov_trace_pc_indir", .none, &.{.{ .v = p }}, &.{l.ptrRep()});
}

test "words of -fsanitize-coverage" {
    const expect = std.testing.expect;
    var o: Options = .{};
    try expect(!o.any());
    try expect(o.turn("trace-pc-guard", true) and o.guards and o.places());
    try expect(o.turn("trace-cmp", true) and o.compare and o.turn("edge", true));
    try expect(o.turn("trace-pc-guard", false) and !o.places() and o.any());
    try expect(!o.turn("stack-depth", true));
}

test "every edge is a place" {
    const Module = struct {
        text: [2000]u8 = undefined,
        len: usize = 0,
        n: u32 = 0,
        blobs: u32 = 0,
        const M = @This();
        pub fn print(m: *M, comptime fmt: []const u8, args: anytype) !void {
            m.len += (std.fmt.bufPrint(m.text[m.len..], fmt, args) catch return error.NoSpace).len;
        }
        pub fn fmtText(m: *M, comptime fmt: []const u8, args: anytype) ![]const u8 {
            const s = m.text[m.text.len - 100 * (m.n + 1) ..][0..100];
            m.n += 1;
            return std.fmt.bufPrint(s, fmt, args) catch error.NoSpace;
        }
        pub fn localLabel(m: *M, what: []const u8) ![]const u8 {
            return m.fmtText(".L{s}", .{what});
        }
        pub fn symNamed(_: *M, _: []const u8, _: bool) !u32 {
            return 7;
        }
        pub fn library(_: *M, _: []const u8) !u32 {
            return 8;
        }
        pub fn blob(m: *M, _: []const u8) !u32 {
            m.blobs += 1;
            return 100 + m.blobs;
        }
    };
    const L = struct { m: *Module, f: *ir.Func };
    var mem: [1 << 20]u8 align(16) = undefined;
    var s: ir.Scratch = .{ .mem = &mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 20, .extra = 400, .slots = 10 });
    // if (x) y();  : the edge around the call needs a block of its own.
    const a = try f.newBlock();
    const b = try f.newBlock();
    const c = try f.newBlock();
    const x = try f.append(a, .{ .op = .param, .ty = .i8, .aux = ir.Loc.gp(7) });
    _ = try f.append(a, .{ .op = .cbr, .a = x });
    f.blocks[a].succ = .{ b, c };
    _ = try f.append(b, .{ .op = .store, .ty = .i8, .a = try f.append(b, .{ .op = .sym, .ty = .i64, .aux = 1 }), .c = x });
    _ = try f.append(b, .{ .op = .br });
    f.blocks[b].succ = .{ c, none };
    const e = try f.newExtra(1);
    f.extra[e] = 0;
    _ = try f.append(c, .{ .op = .ret, .aux = e });
    var m: Module = .{};
    var l: L = .{ .m = &m, .f = &f };
    const out: Outside = .{ .args = .{ ir.Loc.gp(7), ir.Loc.gp(6) }, .gp_clobber = 0xfc7, .sse_clobber = 0xffff };
    const n = try run(&l, &s, .{ .counters = true, .pcs = .plain }, .{ .macho = false }, &out);
    try std.testing.expectEqual(4, n);
    try std.testing.expectEqual(4, f.nr);
    try std.testing.expectEqual(4, m.blobs);
    const text = m.text[0..m.len];
    try std.testing.expect(std.mem.indexOf(u8, text, "__sancov_cntrs,\"aw\",@progbits\n.LV:\n\t.zero 4\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\t.quad .LP_3\n") != null);
    var stores: u32 = 0;
    for (f.rpo[0..f.nr]) |k| {
        var v = f.blocks[k].first;
        while (v != none) : (v = f.insts[v].next) stores += @intFromBool(f.insts[v].op == .store and f.insts[f.insts[v].a].aux == 7);
    }
    try std.testing.expectEqual(4, stores);
}
