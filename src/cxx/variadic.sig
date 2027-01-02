//! @zpm/cxx: arguments behind `...` for the function that has them: the type `va_list`,
//! `va_start`, `va_arg`, `va_end` and `va_copy`, from the checks to the IR.
//!
//! `va_list` is what the system's C library has in its functions: on x86-64 (not Windows) an
//! array of one structure, on ARM64 Linux the structure std::__va_list, on ARM a structure of that
//! name around a pointer, elsewhere a pointer to the next argument. The function saves the registers that may have arguments when it begins.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const features = @import("features.sig");
const parser = @import("parser.sig");
const classes = @import("class.sig");
const convert_ = @import("convert.sig");
const checks = @import("check.sig");
const lower = @import("lower.sig");
const Target = @import("target.sig").Target;

const cabi = opt.cabi;
const V = opt.ir.V;
const Ty = opt.ir.Ty;
const Loc = opt.ir.Loc;
const none = base.none;
const Type = types.Type;
const Tree = unit.Tree;
const Parser = parser.Parser;
const Lower = lower.Lower;
const Ref = lower.Ref;
const Value = lower.Value;
const at = lower.at;

const Kind = enum { pointer, sysv, aapcs, arm, ppc32, s390x };

fn kindOf(t: Target) Kind {
    if (t.os == .windows) return .pointer;
    if (t.arch == .x86_64) return .sysv;
    if (t.arch.isArm()) return .arm;
    if (t.arch == .powerpc) return .ppc32;
    if (t.arch == .s390x) return .s390x;
    return if (t.os == .macos or t.arch != .aarch64) .pointer else .aapcs;
}
/// Whether it is an array of one structure, which a parameter of the type is a pointer to.
fn isArray(k: Kind) bool {
    return k == .sysv or k == .ppc32 or k == .s390x;
}
/// What the pointer points at, which says how functions with one are named.
fn pointee(t: Target) Type {
    if (t.os != .linux) return .basic(.char);
    return switch (t.arch) {
        .x86, .powerpc64, .powerpc64le => .basic(.char),
        else => .basic(.void),
    };
}

// ---- the type ----

/// Declares `__builtin_va_list` where the program names it.
pub fn declare(p: *Parser) base.Error!void {
    const u = p.u;
    // Of functions with `ms_abi`.
    if (u.target.arch == .x86_64) if (u.symbols.find("__builtin_ms_va_list")) |ms| {
        _ = try u.declare(.{ .kind = .alias, .name = ms, .loc = 0, .scope = unit.Unit.global, .ty = try u.types.pointer(.basic(.char)) });
    };
    const t = &u.types;
    const name = u.symbols.find("__builtin_va_list") orelse {
        // The headers of Visual C++ write the type themselves.
        if (u.target.msvc() and kindOf(u.target) == .pointer) u.va_list = try t.pointer(pointee(u.target));
        return;
    };
    const global = unit.Unit.global;
    const any = try t.pointer(.basic(.void));
    const int = Type.basic(.int);
    const uint = Type.basic(.uint);
    u.va_list = switch (kindOf(u.target)) {
        .pointer => try t.pointer(pointee(u.target)),
        .sysv => try t.array(try record(p, global, "__va_list_tag", &.{ "gp_offset", "fp_offset", "overflow_arg_area", "reg_save_area" }, &.{ uint, uint, any, any }), 1),
        .ppc32 => blk: {
            const byte = Type.basic(.uchar);
            break :blk try t.array(try record(p, global, "__va_list_tag", &.{ "gpr", "fpr", "reserved", "overflow_arg_area", "reg_save_area" }, &.{ byte, byte, .basic(.ushort), any, any }), 1);
        },
        .s390x => blk: {
            const long = Type.basic(.long);
            break :blk try t.array(try record(p, global, "__va_list_tag", &.{ "__gpr", "__fpr", "__overflow_arg_area", "__reg_save_area" }, &.{ long, long, any, any }), 1);
        },
        .aapcs => blk: {
            if (u.std_scope == none) _ = try u.newNamespace(global, u.known.std, false, 0);
            break :blk try record(p, u.std_scope, "__va_list", &.{ "__stack", "__gr_top", "__vr_top", "__gr_offs", "__vr_offs" }, &.{ any, any, any, int, int });
        },
        .arm => blk: {
            if (u.std_scope == none) _ = try u.newNamespace(global, u.known.std, false, 0);
            break :blk try record(p, u.std_scope, "__va_list", &.{"__ap"}, &.{any});
        },
    };
    _ = try u.declare(.{ .kind = .alias, .name = name, .loc = 0, .scope = global, .ty = u.va_list });
}

fn record(p: *Parser, scope: u32, name: []const u8, names: []const []const u8, tys: []const Type) base.Error!Type {
    const u = p.u;
    const d = try u.newClass(scope, try u.symbols.intern(name), .@"struct", 0);
    u.classOf(d).being_defined = true;
    const mark = u.stack.len;
    for (names, tys, 0..) |n, t, i| {
        const x = try u.fields.add(.{ .index = @intCast(i) });
        const f = try u.declare(.{ .kind = .field, .name = try u.symbols.intern(n), .loc = 0, .scope = u.decl(d).inner, .ty = t, .x = x });
        _ = try u.stack.add(f);
    }
    try classes.finishKnown(p, d, mark, true);
    return u.decl(d).ty;
}

// ---- checks ----

/// A `__builtin_ms_va_list`, by its type.
pub fn isMs(u: *const unit.Unit, e: u32) bool {
    const x = u.tree(e);
    return u.target.arch == .x86_64 and x.category != .prvalue and u.types.kind(x.ty) == .pointer and u.types.kind(u.types.pointee(x.ty)) == .char;
}

/// The tree that names a list, as the code wants it: the address of the structure where the type is
/// an array, and a parameter of that type a pointer already; elsewhere the variable.
pub fn list(p: *Parser, e: u32, where: u32) base.Error!u32 {
    const u = p.u;
    const t = &u.types;
    const wrong = "a va_list is expected here";
    if (isMs(u, e)) return e;
    if (u.va_list == types.no_type) return p.failAt(where, wrong, none);
    if (isArray(kindOf(u.target))) {
        const v = try convert_.rvalue(p, e);
        const ty = u.tree(v).ty;
        if (t.kind(ty) != .pointer or !t.pointee(ty).sameBare(t.node(u.va_list).a)) return p.failAt(where, wrong, none);
        return v;
    }
    const x = u.tree(e);
    if (x.category == .prvalue or !x.ty.sameBare(u.va_list)) return p.failAt(where, wrong, none);
    return e;
}

pub fn check(p: *Parser, x: *const Tree, b: features.Builtin, args: []const u32) base.Error!Tree {
    const few = "this built-in function has another number of arguments";
    var out: [2]u32 = undefined;
    const n: usize = if (b == .__builtin_va_copy) 2 else 1;
    // The parameter before `...` says nothing; since C++26 it may be left out.
    if (args.len != n and !(b == .__builtin_va_start and args.len == 2)) return p.failAt(x.loc, few, none);
    for (args[0..n], out[0..n]) |a, *o| {
        if (isArray(kindOf(p.u.target)) and isMs(p.u, a)) return p.failAt(x.loc, "a __builtin_ms_va_list has functions of its own: __builtin_ms_va_start", none);
        o.* = try list(p, a, x.loc);
    }
    return checks.builtinCall(p, x, b, out[0..n], .basic(.void));
}

// ---- code ----

/// Bytes from `frame` with imm 1 to the arguments on the stack.
pub fn stackArguments(l: *const Lower, variadic: bool) i64 {
    // The registers of a variadic function are saved right below them.
    return switch (l.m.arch) {
        .x86_64, .aarch64 => if (l.abi == .win_arm64 and variadic) 16 + 64 else 16,
        .x86, .m68k => 8,
        .arm, .thumb => if (variadic) 8 + 16 else 8,
        .riscv64, .loongarch64, .mips64, .mips64el => if (variadic) 64 else 0,
        .riscv32, .loongarch32 => if (variadic) 32 else 0,
        // AVR: `Lower.incoming` is right there. BPF: every one of them is a parameter.
        .mips, .mipsel, .wasm32, .wasm64, .avr, .bpfel, .bpfeb => 0,
        // Behind the caller's own words.
        .powerpc => 8,
        .powerpc64, .powerpc64le => if (l.abi == .elfv1) 48 else 32,
        .s390x => 160,
        // Without the 2047 bytes that its stack pointer is away.
        .sparc64 => 176,
        // Behind the saved registers, the address of a result and the words of six arguments.
        .sparc => 92,
    };
}

/// Everything `va_arg` may ask for goes to memory at once. `s`: behind the parameters with a name.
pub fn save(l: *Lower, s: *const cabi.State) lower.Error!void {
    l.va = .{ .on = true, .gp = s.gp, .sse = s.sse, .stack = s.stack };
    switch (l.m.arch) {
        .x86_64, .aarch64 => {},
        // The prologue stores all of them.
        .riscv64, .riscv32, .loongarch64, .loongarch32 => {
            if (s.gp < 8) l.va.stack = -@as(i64, (8 - s.gp) * l.word());
            return;
        },
        .arm, .thumb => {
            if (s.gp < 4) l.va.stack = -@as(i64, (4 - s.gp) * 4);
            return;
        },
        // The caller has all of them in memory, and the last parameter says where.
        .wasm32, .wasm64 => {
            l.va.area = try l.newSlot(8, 8);
            const v = try l.add(.{ .op = .param, .ty = l.ptr, .aux = Loc.gp(s.gp) });
            try l.store(l.ptr, try l.slotRef(l.va.area), v, false);
            return;
        },
        // Where the words of the first arguments would be.
        .mips, .mipsel => {
            l.va.stack = 4 * @as(i64, s.gp);
            return;
        },
        .mips64, .mips64el => {
            l.va.stack = 8 * @as(i64, s.gp) - 64;
            return;
        },
        .powerpc64, .powerpc64le => {
            const home: Ref = .{ .p = try l.incoming(), .off = stackArguments(l, true) };
            for (@min(8, s.gp)..8) |k| {
                const v = try l.add(.{ .op = .param, .ty = .i64, .aux = Loc.gp(@intCast(3 + k)) });
                try l.store(.i64, at(home, @intCast(8 * k)), v, true);
            }
            l.va.stack = 8 * @as(i64, s.gp);
            return;
        },
        .powerpc => {
            l.va.area = try l.newSlot(32 + 64, 8);
            for (@min(8, s.gp)..8) |k| {
                const v = try l.add(.{ .op = .param, .ty = .i32, .aux = Loc.gp(@intCast(3 + k)) });
                try l.store(.i32, at(try l.slotRef(l.va.area), @intCast(4 * k)), v, true);
            }
            if (!l.m.o.general_only) for (@min(8, s.sse)..8) |k| {
                const v = try l.add(.{ .op = .param, .ty = .f64, .aux = Loc.sse(@intCast(1 + k)) });
                try l.store(.f64, at(try l.slotRef(l.va.area), @intCast(32 + 8 * k)), v, true);
            };
            return;
        },
        // The prologue stores all of them: r2 to r6 and the floats 16 and 128 bytes above `frame`.
        .s390x => return,
        // Here too, where the words of the first arguments would be.
        .sparc64 => {
            l.va.stack = 8 * @as(i64, s.gp) - 48;
            return;
        },
        .sparc => {
            l.va.stack = 4 * @as(i64, s.gp) - 24;
            return;
        },
        // No argument is in a register.
        .x86, .m68k, .avr => return,
        .bpfel, .bpfeb => return l.fail("a function with variable arguments ('...') is not supported on this processor"),
    }
    const abi = l.foreign orelse l.abi;
    switch (abi) {
        .win64, .win_arm64 => {
            const regs: []const u8 = if (abi == .win64) &.{ 1, 2, 8, 9 } else &.{ 0, 1, 2, 3, 4, 5, 6, 7 };
            const home: Ref = .{ .p = try l.add(.{ .op = .frame, .ty = .i64, .imm = 1 }), .off = 16 };
            for (regs, 0..) |r, i| if (i >= s.gp) {
                const v = try l.add(.{ .op = .param, .ty = .i64, .aux = Loc.gp(r) });
                try l.store(.i64, at(home, @intCast(8 * i)), v, true);
            };
            // On x86-64 their places are the first 32 bytes of the arguments.
            if (s.gp < regs.len) l.va.stack = 8 * @as(i64, s.gp) - @as(i64, if (abi == .win64) 0 else 64);
        },
        .apple_arm64 => l.va.stack = std.mem.alignForward(u32, s.stack, 8),
        else => {
            const x86 = abi == .sysv;
            const regs: []const u8 = if (x86) &.{ 7, 6, 2, 1, 8, 9 } else &.{ 0, 1, 2, 3, 4, 5, 6, 7 };
            const floats: u32 = @intCast(8 * regs.len);
            l.va.area = try l.newSlot(floats + 128, 16);
            for (regs, 0..) |r, i| if (i >= s.gp) {
                const v = try l.add(.{ .op = .param, .ty = .i64, .aux = Loc.gp(r) });
                try l.store(.i64, at(try l.slotRef(l.va.area), @intCast(8 * i)), v, true);
            };
            if (!l.m.o.general_only) for (0..8) |i| if (i >= s.sse) {
                const v = try l.add(.{ .op = .param, .ty = .v2i64, .aux = Loc.sse(@intCast(i)) });
                try l.store(.v2i64, at(try l.slotRef(l.va.area), floats + @as(i64, @intCast(16 * i))), v, true);
            };
        },
    }
}

fn listOf(l: *Lower, e: u32) lower.Error!Ref {
    if (isArray(kindOf(l.u.target))) return .{ .p = (try l.expr(e)).v };
    return (try l.place(e)).ref;
}

pub fn code(l: *Lower, i: u32, x: *const Tree, b: features.Builtin) lower.Error!Value {
    const args = l.u.list(x.b);
    switch (b) {
        .__builtin_va_start => try start(l, i, args[0]),
        .__builtin_va_copy => {
            const to = try listOf(l, args[0]);
            const size: u64 = switch (kindOf(l.u.target)) {
                .pointer, .arm => l.word(),
                .sysv => 24,
                .aapcs, .s390x => 32,
                .ppc32 => 12,
            };
            try l.copy(to, try listOf(l, args[1]), size);
        },
        else => try l.discard(args[0]),
    }
    return .none;
}

/// `__builtin_ms_va_start`
pub fn startMs(l: *Lower, i: u32, e: u32) lower.Error!void {
    if (!l.va.on or (l.foreign orelse l.abi) != .win64) return l.no(i, "__builtin_ms_va_start stands only in a function with 'ms_abi' and variable arguments");
    const p = (try l.place(e)).ref;
    return l.store(l.ptr, p, try l.binc(.add, l.ptr, try l.incoming(), stackArguments(l, true) + l.va.stack), false);
}

fn start(l: *Lower, i: u32, e: u32) lower.Error!void {
    const va = l.va;
    if (!va.on) return l.no(i, "va_start in a function without variable arguments");
    if (l.foreign) |f| if (f == .win64 or f == .sysv) return l.no(i, "va_start in a function that is called as on another system: __builtin_ms_va_start is for 'ms_abi'");
    const p = try listOf(l, e);
    if (l.m.arch.isWasm()) return l.store(l.ptr, p, try l.load(l.ptr, try l.slotRef(va.area), false), false);
    const stack = try l.binc(.add, l.ptr, try l.incoming(), stackArguments(l, true) + va.stack);
    switch (l.abi) {
        .sysv => {
            try l.store(.i32, p, try l.con(.i32, 8 * @as(i64, va.gp)), false);
            try l.store(.i32, at(p, 4), try l.con(.i32, 48 + 16 * @as(i64, va.sse)), false);
            try l.store(.i64, at(p, 8), stack, false);
            try l.store(.i64, at(p, 16), (try l.slotRef(va.area)).p, false);
        },
        .aapcs64 => {
            // Offsets count up to 0, where the registers end.
            const area = (try l.slotRef(va.area)).p;
            try l.store(.i64, p, stack, false);
            try l.store(.i64, at(p, 8), try l.binc(.add, .i64, area, 64), false);
            try l.store(.i64, at(p, 16), try l.binc(.add, .i64, area, 64 + 128), false);
            try l.store(.i32, at(p, 24), try l.con(.i32, -8 * (8 - @as(i64, @min(8, va.gp)))), false);
            // None of the others was stored where they may not be used.
            try l.store(.i32, at(p, 28), try l.con(.i32, if (l.m.o.general_only) 0 else -16 * (8 - @as(i64, @min(8, va.sse)))), false);
        },
        .ppc32 => {
            // How many registers are used up.
            try l.store(.i8, p, try l.con(.i8, va.gp), false);
            try l.store(.i8, at(p, 1), try l.con(.i8, va.sse), false);
            try l.store(.i32, at(p, 4), stack, false);
            try l.store(.i32, at(p, 8), (try l.slotRef(va.area)).p, false);
        },
        .s390x => {
            // The same, and where the caller has room for all of them.
            try l.store(.i64, p, try l.con(.i64, va.gp), false);
            try l.store(.i64, at(p, 8), try l.con(.i64, va.sse), false);
            try l.store(.i64, at(p, 16), stack, false);
            try l.store(.i64, at(p, 24), try l.add(.{ .op = .frame, .ty = .i64, .imm = 2 }), false);
        },
        else => try l.store(l.ptr, p, stack, false),
    }
}

/// `va_arg`. An object stays where the argument is: whoever wants it copies it at once.
pub fn next(l: *Lower, i: u32, x: *const Tree) lower.Error!Value {
    const ty = x.ty.bare();
    const mark = l.m.work.pos;
    defer l.m.work.pos = mark;
    const t = try l.abiType(ty, false);
    if (kindOf(l.u.target) == .sysv and isMs(l.u, x.a)) {
        const from = (try l.place(x.a)).ref;
        if (t.size == 0) return if (l.repOf(ty) == .mem) .{ .at = try l.temp(1, 1) } else .none;
        var w: cabi.State = .init(.win64, true);
        w.soft = l.m.o.soft;
        const by_ref = w.arg(t, true).kind == .pointer;
        const here = try l.load(.i64, from, false);
        try l.store(.i64, from, try l.binc(.add, .i64, here, 8), false);
        return own(l, ty, .{ .p = if (by_ref) try l.load(.i64, .{ .p = here }, false) else here });
    }
    const p = try listOf(l, x.a);
    // Two arguments, each in words of its own.
    if (l.abi == .elfv1 and t.complex and t.size < 16) {
        const of = l.u.types.node(ty).a;
        const n: u32 = t.size / 2;
        const cur = try l.load(l.ptr, p, false);
        try l.store(l.ptr, p, try l.binc(.add, l.ptr, cur, 16), false);
        const both = try l.tempFor(ty);
        for (0..2) |k| try l.write(of, at(both, @intCast(k * n)), try l.read(of, .{ .p = cur, .off = @intCast(8 * k + 8 - n) }));
        return .{ .at = both };
    }
    if (kindOf(l.u.target) == .s390x and t.vector == .simd and t.element == t.lane) {
        // Those behind `...` are on the stack, whatever registers there are.
        const stack = try l.load(.i64, at(p, 16), false);
        try l.store(.i64, at(p, 16), try l.binc(.add, .i64, stack, if (t.lane != 0) 8 else 16), false);
        return own(l, ty, .{ .p = stack });
    }
    if (!cabi.vectorInRow(l.m.abi, t)) return l.no(i, "va_arg for this vector is not supported on this processor");
    if (t.size == 0) return if (l.repOf(ty) == .mem) .{ .at = try l.temp(1, 1) } else .none;
    const kind = kindOf(l.u.target);
    var s = l.newState(kind != .sysv and kind != .aapcs);
    // RISC-V and LoongArch of 32 bits: two doubles are in memory of their own here.
    const pass = s.arg(t, l.m.abi != .apple_arm64 and !l.m.abi.isRisc());
    if (kind == .s390x) return ofZ(l, ty, p, &pass, t);
    if (kind == .ppc32) return ofPpc(l, i, ty, p, &pass, t);
    if (l.m.cpu != null) {
        // One pointer over words, the first of which came in registers.
        const by_ref = pass.kind == .pointer;
        // Nothing is rounded up on AVR, and WebAssembly counts in fours whatever an address has.
        const w: u32 = if (l.m.arch == .avr) 1 else if (l.m.arch.isWasm()) 4 else l.word();
        var alignment = w;
        if (l.m.arch == .x86) {
            for (t.leaves) |y| if (y.size == 16 and y.kind != .int) {
                alignment = 16;
            };
        } else if (l.m.arch.isWasm()) {
            alignment = @max(w, if (by_ref) l.word() else t.alignment);
        } else if (l.abi == .elfv2 or l.abi == .elfv1) {
            if (!by_ref and cabi.evenPpc(l.abi, t)) alignment = 2 * w;
        } else if (l.m.arch != .avr and !by_ref and l.m.arch != .m68k and l.m.arch != .sparc and t.alignment >= 2 * w) alignment = 2 * w;
        var cur = try l.load(l.ptr, p, false);
        if (alignment > w) cur = try l.binc(.@"and", l.ptr, try l.binc(.add, l.ptr, cur, alignment - 1), -@as(i64, alignment));
        const size = if (by_ref) l.word() else std.mem.alignForward(u32, t.size, w);
        try l.store(l.ptr, p, try l.binc(.add, l.ptr, cur, size), false);
        if (by_ref) cur = try l.load(l.ptr, .{ .p = cur }, false);
        const inset: i64 = if (l.isBig() and !by_ref) cabi.State.inset(l.abi, t) else 0;
        return own(l, ty, l.placed(.{ .p = cur, .off = inset }, if (by_ref) @max(1, t.alignment) else w));
    }
    switch (kind) {
        .pointer => {
            const win = l.m.abi == .win64;
            var cur = try l.load(.i64, p, false);
            const by_ref = pass.kind == .pointer;
            if (!by_ref and t.alignment > 8 and !win) cur = try l.binc(.@"and", .i64, try l.binc(.add, .i64, cur, 15), -16);
            const size = if (by_ref or win) 8 else std.mem.alignForward(u32, t.size, 8);
            try l.store(.i64, p, try l.binc(.add, .i64, cur, size), false);
            if (by_ref) cur = try l.load(.i64, .{ .p = cur }, false);
            return own(l, ty, .{ .p = cur });
        },
        .sysv => {
            if (pass.kind != .parts) return own(l, ty, .{ .p = try onStack(l, at(p, 8), t.size, t.alignment) });
            return inRegisters(l, ty, p, &pass, t);
        },
        .aapcs => {},
        // Not without a `cpu`.
        .arm, .ppc32, .s390x => return error.Unsupported,
    }
    const by_ref = pass.kind == .pointer;
    if (pass.kind != .parts and !by_ref) return l.no(i, "va_arg for this type is not supported yet");
    const sse = @as(Loc, @bitCast(pass.parts[0].loc)).kind == .sse;
    const found = try l.newSlot(8, 8);
    const joined = try l.newSlot(@max(16, t.size), 16);
    const offs = at(p, if (sse) 28 else 24);
    const maybe = try l.newBlock();
    const regs = try l.newBlock();
    const mem = try l.newBlock();
    const end = try l.newBlock();
    var off = try l.load(.i32, offs, false);
    try l.branch(try l.cmpc(.sge, .i32, off, 0), mem, maybe, 0);
    l.cur = maybe;
    if (!sse and !by_ref and t.alignment >= 16) off = try l.binc(.@"and", .i32, try l.binc(.add, .i32, off, 15), -16);
    const after = try l.binc(.add, .i32, off, if (sse) 16 * @as(i64, pass.n) else 8 * @as(i64, pass.n));
    try l.store(.i32, offs, after, false);
    try l.branch(try l.cmpc(.sgt, .i32, after, 0), mem, regs, 0);
    l.cur = regs;
    const top = try l.load(.i64, at(p, if (sse) 16 else 8), false);
    const here = try l.bin(.add, .i64, top, try l.conv(.sext, .i64, .i32, off));
    // Highest byte first, what is smaller is at the end of its register, and of its word on the stack.
    const inset: i64 = if (l.isBig() and !by_ref) cabi.State.inset(l.abi, t) else 0;
    const back: i64 = if (l.isBig() and sse) 16 - @as(i64, pass.parts[0].size) else 0;
    if (sse and pass.n > 1) {
        // Each in a register of its own.
        for (pass.slice(), 0..) |part, k| {
            const w: Ty = if (part.size == 16) .v2i64 else .int(part.size);
            try l.store(w, at(try l.slotRef(joined), part.off), try l.load(w, .{ .p = here, .off = 16 * @as(i64, @intCast(k)) + back }, false), false);
        }
        try l.store(.i64, try l.slotRef(found), (try l.slotRef(joined)).p, false);
    } else try l.store(.i64, try l.slotRef(found), try l.binc(.add, .i64, here, if (sse) back else inset), false);
    try l.enter(end);
    l.cur = mem;
    const stack = try onStack(l, p, if (by_ref) 8 else t.size, if (by_ref) 8 else t.alignment);
    try l.store(.i64, try l.slotRef(found), try l.binc(.add, .i64, stack, inset), false);
    try l.enter(end);
    var from = try l.load(.i64, try l.slotRef(found), false);
    if (by_ref) from = try l.load(.i64, .{ .p = from }, false);
    return own(l, ty, .{ .p = from });
}

/// z/Architecture: how many registers are used up, and where all of them are.
fn ofZ(l: *Lower, ty: Type, p: Ref, pass: *const cabi.Pass, t: cabi.Type) lower.Error!Value {
    const by_ref = pass.kind == .pointer;
    const float = !by_ref and @as(Loc, @bitCast(pass.parts[0].loc)).kind == .sse;
    const inset: i64 = if (by_ref) 0 else cabi.State.inset(l.abi, t);
    const used = at(p, if (float) 8 else 0);
    const place = try l.newSlot(8, 8);
    const regs = try l.newBlock();
    const mem = try l.newBlock();
    const end = try l.newBlock();
    const k = try l.load(.i64, used, false);
    try l.branch(try l.cmpc(.ult, .i64, k, if (float) 4 else 5), regs, mem, 0);
    l.cur = regs;
    const area = try l.load(.i64, at(p, 24), false);
    const word = try l.bin(.add, .i64, area, try l.binc(.shl, .i64, k, 3));
    // A small float is at the beginning of its register, and of its place there.
    try l.store(.i64, try l.slotRef(place), try l.binc(.add, .i64, word, if (float) 128 else 16 + inset), false);
    try l.store(.i64, used, try l.binc(.add, .i64, k, 1), false);
    try l.enter(end);
    l.cur = mem;
    const stack = try l.load(.i64, at(p, 16), false);
    try l.store(.i64, try l.slotRef(place), try l.binc(.add, .i64, stack, inset), false);
    try l.store(.i64, at(p, 16), try l.binc(.add, .i64, stack, 8), false);
    try l.enter(end);
    var from = try l.load(.i64, try l.slotRef(place), false);
    if (by_ref) from = try l.load(.i64, .{ .p = from }, false);
    return own(l, ty, .{ .p = from });
}
/// PowerPC of 32 bits, in the same way.
fn ofPpc(l: *Lower, i: u32, ty: Type, p: Ref, pass: *const cabi.Pass, t: cabi.Type) lower.Error!Value {
    const by_ref = pass.kind == .pointer;
    const float = @as(Loc, @bitCast(pass.parts[0].loc)).kind == .sse;
    if (float and t.size != 8 and t.size != 16) return l.no(i, "va_arg for this type is not supported yet");
    // A long double is two of `double`.
    const n: u32 = if (float) t.size / 8 else if (!by_ref and t.size == 8) 2 else 1;
    const size: u32 = if (float) t.size else if (!by_ref and t.size == 8) 8 else 4;
    const used = at(p, if (float) 1 else 0);
    const place = try l.newSlot(4, 4);
    const regs = try l.newBlock();
    const mem = try l.newBlock();
    const end = try l.newBlock();
    var k = try l.conv(.zext, .i32, .i8, try l.load(.i8, used, false));
    if (n == 2 and !float) k = try l.binc(.@"and", .i32, try l.binc(.add, .i32, k, 1), -2);
    try l.branch(try l.cmpc(.ule, .i32, k, 8 - n), regs, mem, 0);
    l.cur = regs;
    const area = try l.load(.i32, at(p, 8), false);
    const off = try l.binc(.shl, .i32, k, if (float) 3 else 2);
    try l.store(.i32, try l.slotRef(place), try l.binc(.add, .i32, try l.bin(.add, .i32, area, off), if (float) 32 else 0), false);
    try l.store(.i8, used, try l.conv(.trunc, .i8, .i32, try l.binc(.add, .i32, k, n)), false);
    try l.enter(end);
    l.cur = mem;
    // A pair that did not fit leaves nothing for those behind it.
    try l.store(.i8, used, try l.con(.i8, 8), false);
    var stack = try l.load(.i32, at(p, 4), false);
    if (size >= 8) stack = try l.binc(.@"and", .i32, try l.binc(.add, .i32, stack, 7), -8);
    try l.store(.i32, try l.slotRef(place), stack, false);
    try l.store(.i32, at(p, 4), try l.binc(.add, .i32, stack, size), false);
    try l.enter(end);
    var from = try l.load(.i32, try l.slotRef(place), false);
    if (by_ref) from = try l.load(.i32, .{ .p = from }, false);
    return own(l, ty, .{ .p = from, .off = if (by_ref) 0 else cabi.State.inset(l.abi, t) });
}

/// x86-64: all parts are in registers, or all of it is on the stack.
fn inRegisters(l: *Lower, ty: Type, p: Ref, pass: *const cabi.Pass, t: cabi.Type) lower.Error!Value {
    var ng: i64 = 0;
    var nx: i64 = 0;
    for (pass.slice()) |part| {
        if (@as(Loc, @bitCast(part.loc)).kind == .gp) ng += 1 else nx += 1;
    }
    const joined = try l.newSlot(16, 16);
    const regs = try l.newBlock();
    const mem = try l.newBlock();
    const end = try l.newBlock();
    const gp = try l.load(.i32, p, false);
    const fp = try l.load(.i32, at(p, 4), false);
    var ok: V = none;
    if (ng != 0) ok = try l.cmpc(.ule, .i32, gp, 48 - 8 * ng);
    if (nx != 0) {
        const c = try l.cmpc(.ule, .i32, fp, 176 - 16 * nx);
        ok = if (ng != 0) try l.bin(.@"and", .i8, ok, c) else c;
    }
    try l.branch(ok, regs, mem, 0);
    l.cur = regs;
    const area = try l.load(.i64, at(p, 16), false);
    const g = try l.bin(.add, .i64, area, try l.conv(.zext, .i64, .i32, gp));
    const f = try l.bin(.add, .i64, area, try l.conv(.zext, .i64, .i32, fp));
    var ig: i64 = 0;
    var ix: i64 = 0;
    for (pass.slice()) |part| {
        const to = at(try l.slotRef(joined), part.off);
        if (@as(Loc, @bitCast(part.loc)).kind == .gp) {
            try l.store(.i64, to, try l.load(.i64, .{ .p = g, .off = 8 * ig }, false), false);
            ig += 1;
        } else {
            const w: Ty = if (part.size == 16) .v2i64 else .i64;
            try l.store(w, to, try l.load(w, .{ .p = f, .off = 16 * ix }, false), false);
            ix += 1;
        }
    }
    if (ng != 0) try l.store(.i32, p, try l.binc(.add, .i32, gp, 8 * ig), false);
    if (nx != 0) try l.store(.i32, at(p, 4), try l.binc(.add, .i32, fp, 16 * ix), false);
    try l.enter(end);
    l.cur = mem;
    const from = try onStack(l, at(p, 8), t.size, t.alignment);
    try l.copy(try l.slotRef(joined), .{ .p = from }, t.size);
    try l.enter(end);
    return l.read(ty, try l.slotRef(joined));
}

/// The next argument on the stack, by the pointer at `p`, which moves on.
fn onStack(l: *Lower, p: Ref, size: u32, alignment: u32) lower.Error!V {
    var cur = try l.load(.i64, p, false);
    if (alignment > 8) cur = try l.binc(.@"and", .i64, try l.binc(.add, .i64, cur, 15), -16);
    try l.store(.i64, p, try l.binc(.add, .i64, cur, std.mem.alignForward(u32, size, 8)), false);
    return cur;
}
/// A long double is copied: what comes after it in the expression may write there.
fn own(l: *Lower, ty: Type, r: Ref) lower.Error!Value {
    const rep = l.repOf(ty);
    if (rep == .mem or !rep.isMem()) return l.read(ty, r);
    const t = try l.tempFor(ty);
    try l.copy(t, r, try l.sizeOf(ty));
    return .{ .at = t };
}
