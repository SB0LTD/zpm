//! @zpm/cxx: code that is nothing but registers: variables that are one in the whole file
//! (`register unsigned long sp asm("rsp");`), and functions without a beginning and an end
//! (`__attribute__((naked))`).
//!
//! Such a variable can only be in a register that the code generator never gives to a value: the
//! stack pointer, that of the thread, and what the system keeps for itself. Everything else is an
//! error at its first use, as the whole program would have to be compiled without that register.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const lower = @import("lower.sig");
const module = @import("module.sig");
const inline_asm = @import("inline_asm.sig");
const wasm_calls = @import("wasm_calls.sig");
const more = @import("asm_more.sig");

const Loc = opt.ir.Loc;
const none = base.none;
const Error = lower.Error;
const Lower = lower.Lower;
const Value = lower.Value;
const LVal = lower.LVal;
const Module = module.Module;
const Global = module.Global;
const Arch = @import("target.sig").Target.Arch;

// ---- variables ----

pub fn isRegister(u: *const unit.Unit, d: u32) bool {
    return if (u.linkageOf(d)) |k| k.in_register else false;
}

const no_type = "only an integer or a pointer can be in a register outside of functions";

/// Variable `v` was declared outside of functions with `register` and a name.
pub fn declared(p: *parser.Parser, v: u32) base.Error!void {
    const u = p.u;
    const x = u.decl(v);
    const t = &u.types;
    const k = t.kind(x.ty);
    const fits = k == .pointer or k == .enum_ or (t.isInteger(x.ty) and (t.scalarSize(x.ty) orelse return p.failAt(x.loc, no_type, none)).size <= u.target.word());
    if (!fits) return p.failAt(x.loc, no_type, none);
    if (x.flags.defined) return p.failAt(x.loc, "'{s}' is declared as another variable too", x.name);
    try @import("decl.sig").setLinkage(p, v, &.{ .links = true, .linkage = .{ .in_register = true } });
    // Nobody makes memory for it.
    u.decl(v).flags.@"extern" = true;
}

/// Registers that no value is ever in.
pub fn kept(a: Arch) []const u8 {
    return switch (a) {
        .x86_64, .x86 => &.{ 4, 5 },
        .aarch64 => &.{ 18, 29, 31 },
        .arm, .thumb => &.{13},
        .riscv64, .riscv32 => &.{ 2, 3, 4 },
        .loongarch64, .loongarch32 => &.{ 2, 3, 21 },
        .mips, .mipsel, .mips64, .mips64el => &.{29},
        .powerpc => &.{ 1, 2 },
        .powerpc64, .powerpc64le => &.{ 1, 2, 13 },
        .s390x => &.{15},
        .sparc, .sparc64 => &.{ 6, 7, 14 },
        .m68k => &.{15},
        else => &.{},
    };
}

/// The number of the register of `d`.
fn numberOf(l: *Lower, d: u32) Error!u8 {
    const u = l.u;
    const no = "a variable in this register is not supported outside of functions: values are there too";
    const name = std.mem.trimStart(u8, u.text(u.decl(d).asm_name), "\x01");
    const n = blk: {
        if (l.m.arch == .aarch64 and std.mem.eql(u8, name, "sp")) break :blk 31;
        const loc: Loc = @bitCast(inline_asm.locOf(l, name) orelse return l.fail("this register is not known"));
        if (loc.kind != .gp) return l.fail(no);
        break :blk loc.n;
    };
    for (kept(l.m.arch)) |k| if (k == n) return k;
    return l.fail(no);
}

/// Its name in an `asm`.
pub fn nameOf(l: *Lower, d: u32) Error![]const u8 {
    const n = try numberOf(l, d);
    if (l.m.arch == .aarch64 and n == 31) return "sp";
    return inline_asm.regName(l, Loc.gp(n));
}

fn move(l: *Lower, d: u32, out: bool) Error![]const u8 {
    const r = try nameOf(l, d);
    const how: struct { []const u8, []const u8, []const u8 } = switch (l.m.arch) {
        .x86_64 => .{ "movq", "%", "%rax" },
        .x86 => .{ "movl", "%", "%eax" },
        .aarch64 => .{ "mov", "", "x0" },
        .arm, .thumb => .{ "mov", "", "r0" },
        .riscv64, .riscv32 => .{ "mv", "", "a0" },
        .loongarch64, .loongarch32 => .{ "move", "", "$a0" },
        .mips, .mipsel, .mips64, .mips64el => .{ "move", "", "$4" },
        .powerpc, .powerpc64, .powerpc64le => .{ "mr", "", "3" },
        .s390x => .{ "lgr", "%", "%r2" },
        .sparc, .sparc64 => .{ "mov", "%", "%o0" },
        .m68k => .{ "move.l", "%", "%d0" },
        else => return error.Unsupported,
    };
    const from_first = switch (l.m.arch) {
        .x86_64, .x86, .sparc, .sparc64, .m68k => true,
        else => false,
    };
    // The first operand is what is read there, and what is written elsewhere.
    if (from_first == out) return l.format("\t{s} {s}{s}, {s}\n", .{ how[0], how[1], r, how[2] });
    return l.format("\t{s} {s}, {s}{s}\n", .{ how[0], how[2], how[1], r });
}

pub fn read(l: *Lower, x: LVal) Error!Value {
    const i = try intOf(l, x);
    const n = try numberOf(l, x.register);
    const frame = more.pointers(l.m.arch).frame;
    const v = if (n == frame)
        // Then there has to be one.
        try l.add(.{ .op = .frame, .ty = l.ptr, .imm = 1 })
    else
        (try l.blob(try move(l, x.register, true), &.{}, .{ .ret = .{ .{ .ty = l.ptr, .loc = l.reg(0) }, .{} } }))[0];
    return .{ .v = try l.resize(v, l.ptrDiff(), i.ty) };
}
pub fn write(l: *Lower, x: LVal, v: Value) Error!void {
    const i = try intOf(l, x);
    const n = try numberOf(l, x.register);
    const own = more.pointers(l.m.arch);
    if (n == own.frame) return l.fail("the frame pointer belongs to the function: nothing can be put there");
    // The function finds its own memory from another register then.
    if (n == own.stack) l.dynamic = true;
    _ = try l.blob(try move(l, x.register, false), &.{.{ try l.resize(v.v, i, l.ptr), l.reg(0) }}, .{});
}
fn intOf(l: *Lower, x: LVal) Error!lower.Int {
    const rep = l.repOf(x.ty);
    if (rep != .int or l.u.types.kind(x.ty) == .atomic) return l.fail("a variable of this type in a register is not supported");
    return rep.int;
}

// ---- functions ----

pub fn isNaked(u: *const unit.Unit, d: u32) bool {
    return if (u.linkageOf(d)) |k| k.naked else false;
}

/// Nothing but the instructions of its `asm` statements.
pub fn writeNaked(m: *Module, g: *const Global) Error!void {
    const u = m.u;
    const d = g.decl;
    const loc = u.decl(d).loc;
    if (m.out == null) return m.fail(loc, "a naked function needs an assembler, which is not supported here", none);
    try m.readBody(d);
    m.work.pos = 0;
    // Nothing here makes code.
    var l: Lower = .{ .m = m, .p = m.p, .u = u, .f = undefined, .ptr = .int(m.wordSize()), .g = g, .abi = m.abi, .loc = loc };
    const name = try m.quoted(g.link);
    try m.linkage(g, name);
    try m.section(g.section orelse "", .text, m.o.function_sections, g.link);
    try m.alignTo(@max(g.alignment, @as(u32, switch (m.arch) {
        .x86_64, .x86 => 16,
        .bpfel, .bpfeb => 8,
        .avr => 2,
        else => 4,
    })));
    if (m.format == .elf) try m.print("\t.type {s},{c}function\n", .{ name, m.sigil() });
    if (m.arch == .thumb) try m.print("\t.thumb_func\n", .{});
    try m.print("{s}:\n", .{name});
    const wasm = m.arch.isWasm();
    if (wasm) {
        const s = try wasm_calls.defineNaked(m, g);
        try m.print("\t.functype {s} (", .{name});
        for (s.params, 0..) |v, k| try m.print("{s}{s}", .{ if (k == 0) "" else ", ", @tagName(v) });
        try m.print(") -> ({s})\n", .{if (s.ret) |v| @tagName(v) else ""});
    }
    try statements(&l, u.funcOf(d).body);
    if (wasm) try m.print("\tend_function\n", .{});
    if (m.format == .elf) try m.print("\t.size {s}, .-{s}\n", .{ name, name });
}
fn statements(l: *Lower, i: u32) Error!void {
    const u = l.u;
    const x = u.tree(i).*;
    switch (x.op) {
        .empty => {},
        .compound => for (u.list(x.b)) |s| try statements(l, s),
        .asm_stmt => try l.m.print("\t{s}\n", .{try inline_asm.naked(l, i)}),
        .@"return" => if (x.a != none) return l.no(i, only_asm),
        else => return l.no(i, only_asm),
    }
}
const only_asm = "a naked function has nothing but asm statements in it";
