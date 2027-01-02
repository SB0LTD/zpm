//! Unwind tables: `.cfi_*` (DWARF, for `.eh_frame` and `.debug_frame`) and `.seh_*` (Windows,
//! `.pdata` and `.xdata`, for x86-64 and ARM64).

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const lines = @import("lines.sig");
const x86 = @import("x86.sig");
const arm64 = @import("arm64.sig");
const riscv = @import("riscv.sig");
const s390x = @import("s390x.sig");
const avr = @import("avr.sig");
const bpf = @import("bpf.sig");
const m68k = @import("m68k.sig");
const mips = @import("mips.sig");
const loongarch = @import("loongarch.sig");
const arm = @import("arm.sig");
const powerpc = @import("powerpc.sig");
const sparc64 = @import("sparc64.sig");
const directives = @import("directives.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const none = types.none;
const eql = std.mem.eql;

pub const Kind = enum {
    def_cfa,
    def_cfa_register,
    def_cfa_offset,
    adjust_cfa_offset,
    offset,
    rel_offset,
    val_offset,
    undefined,
    same_value,
    register,
    restore,
    remember_state,
    restore_state,
    /// Bytes given as they are.
    escape,
    negate_ra_state,
};
pub const Op = struct { kind: Kind, at: u32, reg: u32 = 0, reg2: u32 = 0, off: i64 = 0, data: []const u8 = "" };
pub const Frame = struct {
    start: u32,
    end: u32 = none,
    first: u32,
    count: u32 = 0,
    ra: u32,
    simple: bool,
    signal: bool = false,
    b_key: bool = false,
    personality: u32 = none,
    personality_enc: u8 = 0xff,
    lsda: u32 = none,
    lsda_enc: u8 = 0xff,
    line: u32,
    /// Where its CIE is, in the two tables.
    cie: u32 = none,
};

const map = std.StaticStringMap(Kind).initComptime(.{
    .{ ".cfi_def_cfa", .def_cfa },
    .{ ".cfi_def_cfa_register", .def_cfa_register },
    .{ ".cfi_def_cfa_offset", .def_cfa_offset },
    .{ ".cfi_adjust_cfa_offset", .adjust_cfa_offset },
    .{ ".cfi_offset", .offset },
    .{ ".cfi_rel_offset", .rel_offset },
    .{ ".cfi_val_offset", .val_offset },
    .{ ".cfi_undefined", .undefined },
    .{ ".cfi_same_value", .same_value },
    .{ ".cfi_register", .register },
    .{ ".cfi_restore", .restore },
    .{ ".cfi_remember_state", .remember_state },
    .{ ".cfi_restore_state", .restore_state },
    .{ ".cfi_escape", .escape },
    .{ ".cfi_window_save", .negate_ra_state },
    .{ ".cfi_negate_ra_state", .negate_ra_state },
});

fn register(a: *Asm, l: *Lex) Error!u32 {
    const c = l.peek();
    if (c >= '0' and c <= '9') {
        const n = try a.absolute(l);
        if (n < 0 or n > 0xffff) return a.fail("{d} is no register", .{n});
        return @intCast(n);
    }
    if (c == '%') l.i += 1;
    const w = l.word();
    return switch (a.arch()) {
        .x86_64, .x86 => blk: {
            // %st(1)
            if (std.ascii.eqlIgnoreCase(w, "st") and l.eat('(')) {
                const n = try a.absolute(l);
                if (!l.eat(')') or n < 0 or n > 7) return a.fail("not a register", .{});
                break :blk @as(u32, if (a.arch() == .x86_64) 33 else if (a.macho()) 12 else 11) + @as(u32, @intCast(n));
            }
            break :blk x86.dwarf(a, w);
        },
        .aarch64 => arm64.dwarf(a, w),
        .riscv64, .riscv32 => riscv.dwarf(w),
        .s390x => s390x.dwarf(w),
        .mips, .mipsel, .mips64, .mips64el => mips.dwarf(w, a.arch().is64()),
        .loongarch64, .loongarch32 => loongarch.dwarf(w),
        .arm, .thumb => arm.dwarf(a, w),
        .powerpc64, .powerpc64le, .powerpc, .powerpcle => powerpc.dwarf(w),
        .sparc64, .sparc => sparc64.dwarf(w),
        .avr => avr.dwarf(w),
        .m68k => m68k.dwarf(w),
        .bpfel, .bpfeb => bpf.dwarf(w),
        .wasm32, .wasm64 => null,
    } orelse return a.fail("not a register: '{s}'", .{w});
}

/// Where the code is now.
fn here(a: *Asm) Error!u32 {
    return a.here();
}

pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!void {
    if (eql(u8, w, ".cfi_startproc")) {
        if (a.frame != none) return a.fail(".cfi_startproc inside of a .cfi_startproc", .{});
        if (a.arch().isWasm()) return a.fail("the stack of WebAssembly is not described", .{});
        const simple = l.eatWord("simple");
        a.frame = try a.frames.add(&a.arena, .{
            .start = try here(a),
            .first = a.cfi_ops.len,
            .ra = switch (a.arch()) {
                .x86_64 => 16,
                .x86 => 8,
                .aarch64 => 30,
                .arm, .thumb => 14,
                .riscv64, .riscv32, .loongarch64, .loongarch32 => 1,
                .s390x => 14,
                .mips, .mipsel, .mips64, .mips64el => 31,
                .powerpc64, .powerpc64le, .powerpc, .powerpcle => 65,
                .sparc64, .sparc => 15,
                .avr => 36,
                .m68k => m68k.return_column,
                // No register has it: the machine keeps it.
                .bpfel, .bpfeb => 11,
                .wasm32, .wasm64 => unreachable,
            },
            .simple = simple,
            .line = a.line,
        });
        return end(a, w, l);
    }
    if (eql(u8, w, ".cfi_sections")) {
        a.eh_frame = false;
        a.debug_frame = false;
        while (!l.done()) {
            const s = l.word();
            if (eql(u8, s, ".eh_frame")) a.eh_frame = true else if (eql(u8, s, ".debug_frame")) a.debug_frame = true else return a.unsupported("unwind section '{s}' is not supported", .{s});
            if (!l.eat(',')) break;
        }
        return end(a, w, l);
    }
    if (a.frame == none) return a.fail("{s} outside of .cfi_startproc and .cfi_endproc", .{w});
    const f = a.frames.at(a.frame);
    if (eql(u8, w, ".cfi_endproc")) {
        f.end = try here(a);
        f.count = a.cfi_ops.len - f.first;
        a.frame = none;
        return end(a, w, l);
    }
    if (eql(u8, w, ".cfi_signal_frame")) {
        f.signal = true;
        return end(a, w, l);
    }
    if (eql(u8, w, ".cfi_b_key_frame")) {
        f.b_key = true;
        return end(a, w, l);
    }
    if (eql(u8, w, ".cfi_return_column")) {
        f.ra = try register(a, l);
        return end(a, w, l);
    }
    if (eql(u8, w, ".cfi_personality") or eql(u8, w, ".cfi_lsda")) {
        const enc = try a.absolute(l);
        if (enc < 0 or enc > 255) return a.fail("{d} is no encoding of a pointer", .{enc});
        if (enc == 0xff) return end(a, w, l);
        if (!l.eat(',')) return a.fail("{s} needs a symbol", .{w});
        const e = try a.expr(l);
        if (w[5] == 'p') {
            f.personality = e;
            f.personality_enc = @intCast(enc);
        } else {
            f.lsda = e;
            f.lsda_enc = @intCast(enc);
        }
        return end(a, w, l);
    }
    if (eql(u8, w, ".cfi_label")) {
        try a.defineLabel(try a.name(l));
        return end(a, w, l);
    }
    if (eql(u8, w, ".cfi_gnu_args_size")) {
        const n = try a.absolute(l);
        if (n < 0) return a.fail("{d} is no size", .{n});
        var b: [11]u8 = undefined;
        b[0] = 0x2e;
        const len = putUleb(b[1..], @intCast(n));
        _ = try a.cfi_ops.add(&a.arena, .{ .kind = .escape, .at = try here(a), .data = try a.arena.dupe(b[0 .. 1 + len]) });
        return end(a, w, l);
    }
    const k = map.get(w) orelse return a.unsupported("'{s}' is not supported", .{w});
    var op: Op = .{ .kind = k, .at = try here(a) };
    switch (k) {
        .def_cfa, .offset, .rel_offset, .val_offset => {
            op.reg = try register(a, l);
            _ = l.eat(',');
            op.off = try a.absolute(l);
        },
        .def_cfa_register, .undefined, .same_value, .restore => {
            op.reg = try register(a, l);
            while (l.eat(',')) {
                if (k == .def_cfa_register) return a.fail("{s} has one register", .{w});
                _ = try a.cfi_ops.add(&a.arena, op);
                op.reg = try register(a, l);
            }
        },
        .def_cfa_offset, .adjust_cfa_offset => op.off = try a.absolute(l),
        .register => {
            op.reg = try register(a, l);
            _ = l.eat(',');
            op.reg2 = try register(a, l);
        },
        .remember_state, .restore_state, .negate_ra_state => {},
        .escape => {
            var b: [256]u8 = undefined;
            var n: usize = 0;
            while (true) {
                const v = try a.absolute(l);
                if (v < -128 or v > 255) return a.fail("{d} is no byte", .{v});
                if (n == b.len) return a.fail(".cfi_escape is too long", .{});
                b[n] = @truncate(@as(u64, @bitCast(v)));
                n += 1;
                if (!l.eat(',')) break;
            }
            op.data = try a.arena.dupe(b[0..n]);
        },
    }
    _ = try a.cfi_ops.add(&a.arena, op);
    return end(a, w, l);
}
fn end(a: *Asm, w: []const u8, l: *Lex) Error!void {
    if (!l.done()) return a.fail("unexpected '{s}' after {s}", .{ l.rest(), w });
}
fn putUleb(b: []u8, v0: u64) usize {
    var v = v0;
    var n: usize = 0;
    while (true) {
        b[n] = @intCast(v & 127);
        v >>= 7;
        n += 1;
        if (v == 0) return n;
        b[n - 1] |= 128;
    }
}

/// Called once the code has its addresses.
pub fn write(a: *Asm) Error!void {
    if (a.frames.len == 0) return;
    // 64-bit Windows has tables of its own (.seh_*).
    if (a.coff() and a.arch() != .x86) return;
    if (a.eh_frame) try table(a, true);
    if (a.debug_frame) try table(a, false);
}

fn addressOf(a: *Asm, sym: u32) u64 {
    const s = a.symbols.at(sym);
    return a.frags.at(s.frag).addr + s.off;
}

fn table(a: *Asm, eh: bool) Error!void {
    const want: types.Section = switch (a.target.format) {
        .elf => .{ .name = if (eh) ".eh_frame" else ".debug_frame", .kind = 1, .flags = if (eh) 2 else 0 },
        .coff => .{ .name = if (eh) ".eh_frame" else ".debug_frame", .flags = if (eh) 0x4000_0040 else 0x4200_0040 },
        .macho => .{ .name = if (eh) "__eh_frame" else "__debug_frame", .segment = if (eh) "__TEXT" else "__DWARF", .kind = if (eh) 11 else 0, .flags = if (eh) 0x6800_0000 else 0x0200_0000 },
    };
    const i = try a.findSection(want, 0);
    a.sections.at(i).synthetic = true;
    try a.enterSection(i, 0);
    const ptr = a.pointerSize();
    try a.alignTo(ptr, 0, 1, 0);
    const code_align: u64 = if (a.arch() == .aarch64) 4 else 1;
    const data_align: i64 = if (a.arch() == .avr) -1 else -@as(i64, ptr);
    const macho = a.macho();
    var leaders: [32]u32 = undefined;
    var leaders_len: usize = 0;
    for (0..a.frames.len) |k| {
        const f = a.frames.at(@intCast(k));
        a.line = f.line;
        f.cie = for (leaders[0..leaders_len]) |x| {
            const g = a.frames.at(x);
            if (g.ra == f.ra and g.simple == f.simple and g.signal == f.signal and g.b_key == f.b_key and
                g.lsda_enc == f.lsda_enc and g.personality_enc == f.personality_enc and samePersonality(a, g, f)) break g.cie;
        } else none;
        if (f.cie == none) {
            const cie = try a.here();
            f.cie = cie;
            if (leaders_len < leaders.len) {
                leaders[leaders_len] = @intCast(k);
                leaders_len += 1;
            }
            const stop = try a.anonymous();
            try a.data(try a.combine(.sub, try lines.difference(a, stop, cie), try a.constant(4)), 4);
            try a.int(if (eh) 0 else 0xffff_ffff, 4);
            try a.int(if (eh) 1 else 4, 1);
            if (eh) {
                try a.bytes("z");
                if (f.personality != none) try a.bytes("P");
                if (f.lsda != none) try a.bytes("L");
                try a.bytes("R");
                if (f.signal) try a.bytes("S");
                if (f.b_key) try a.bytes("B");
            }
            try a.int(0, 1);
            if (!eh) try a.bytes(&.{ ptr, 0 });
            try a.uleb(code_align);
            try a.sleb(data_align);
            try a.uleb(f.ra);
            if (eh) {
                const p_size: u32 = if (f.personality == none) 0 else 1 + @as(u32, try encodedSize(a, f.personality_enc));
                try a.uleb(p_size + @as(u32, @intFromBool(f.lsda != none)) + 1);
                if (f.personality != none) {
                    try a.int(f.personality_enc, 1);
                    try pointer(a, f.personality, f.personality_enc);
                }
                if (f.lsda != none) try a.int(f.lsda_enc, 1);
                try a.int(if (macho) 0x10 else 0x1b, 1);
            }
            if (!f.simple) switch (a.arch()) {
                .x86_64 => try a.bytes(&.{ 0x0c, 7, 8, 0x90, 1 }), // CFA = rsp + 8, return address at CFA - 8
                .x86 => try a.bytes(&.{ 0x0c, 4, 4, 0x88, 1 }),
                .aarch64 => try a.bytes(&.{ 0x0c, 31, 0 }),
                .riscv64, .riscv32 => try a.bytes(&.{ 0x0c, 2, 0 }),
                .s390x => try a.bytes(&.{ 0x0c, 15, 0xa0, 1 }), // CFA = r15 + 160
                .mips, .mipsel, .mips64, .mips64el => try a.bytes(&.{ 0x0c, 29, 0 }),
                .loongarch64, .loongarch32 => try a.bytes(&.{ 0x0c, 3, 0 }),
                .powerpc64, .powerpc64le, .powerpc, .powerpcle => try a.bytes(&.{ 0x0c, 1, 0 }),
                .sparc64 => try a.bytes(&.{ 0x0c, 14, 0xff, 0x0f }), // CFA = %sp + 2047
                .sparc => try a.bytes(&.{ 0x0c, 14, 0 }),
                .arm, .thumb => try a.bytes(&.{ 0x0c, 13, 0 }),
                // The stack pointer is below the last byte: CFA = SP + 3, the return address at CFA - 2.
                .avr => try a.bytes(&.{ 0x0c, 32, 3, 0x80 | 36, 2 }),
                // The return address is on top of the stack: CFA = %sp + 4.
                .m68k => try a.bytes(&.{ 0x0c, 15, 4, 0x80 | m68k.return_column, 1 }),
                // Have no frames in memory to describe; here the CFA is r10.
                .bpfel, .bpfeb => try a.bytes(&.{ 0x0c, 10, 0 }),
                .wasm32, .wasm64 => {},
            };
            try a.alignTo(ptr, 0, 1, 0);
            try a.defineHere(stop);
        }
        // FDE
        const stop = try a.anonymous();
        const start = try a.here();
        try a.data(try a.combine(.sub, try lines.difference(a, stop, start), try a.constant(4)), 4);
        const length = addressOf(a, f.end) - addressOf(a, f.start);
        if (eh) {
            const at = try a.here();
            try a.data(try lines.difference(a, at, f.cie), 4);
            const size: u32 = if (macho) 8 else 4;
            try a.int(0, size);
            try a.fixup(if (macho) .p64 else .p32, size, try a.refer(f.start), 0, 0);
            try a.int(length, size);
            if (f.lsda != none) {
                try a.uleb(try encodedSize(a, f.lsda_enc));
                try pointer(a, f.lsda, f.lsda_enc);
            } else try a.int(0, 1);
        } else {
            // The offset of the CIE in the section.
            try a.int(0, 4);
            try a.fixup(.d32, 4, try a.refer(f.cie), 0, 0);
            try a.data(try a.refer(f.start), ptr);
            try a.int(length, ptr);
        }
        var addr = addressOf(a, f.start);
        var cfa: i64 = switch (a.arch()) {
            .x86_64 => 8,
            .x86 => 4,
            .s390x => 160,
            .sparc64 => 2047,
            .avr => 3,
            .m68k => 4,
            else => 0,
        };
        if (f.simple) cfa = 0;
        var saved: [16]i64 = undefined;
        var saved_len: usize = 0;
        for (f.first..f.first + f.count) |n| {
            const op = a.cfi_ops.at(@intCast(n)).*;
            const to = addressOf(a, op.at);
            if (to != addr) {
                const d = (to - addr) / code_align;
                if (d < 64) {
                    try a.int(0x40 | d, 1);
                } else if (d < 256) {
                    try a.int(2, 1);
                    try a.int(d, 1);
                } else if (d < 65536) {
                    try a.int(3, 1);
                    try a.int(d, 2);
                } else {
                    try a.int(4, 1);
                    try a.int(d, 4);
                }
                addr = to;
            }
            switch (op.kind) {
                .def_cfa => {
                    cfa = op.off;
                    if (cfa < 0) {
                        try a.int(0x12, 1);
                        try a.uleb(op.reg);
                        try a.sleb(try factored(a, cfa, data_align));
                    } else {
                        try a.int(0x0c, 1);
                        try a.uleb(op.reg);
                        try a.uleb(@intCast(cfa));
                    }
                },
                .def_cfa_register => {
                    try a.int(0x0d, 1);
                    try a.uleb(op.reg);
                },
                .def_cfa_offset, .adjust_cfa_offset => {
                    cfa = if (op.kind == .def_cfa_offset) op.off else cfa +% op.off;
                    if (cfa < 0) {
                        try a.int(0x13, 1);
                        try a.sleb(try factored(a, cfa, data_align));
                    } else {
                        try a.int(0x0e, 1);
                        try a.uleb(@intCast(cfa));
                    }
                },
                .offset, .rel_offset => {
                    const x = try factored(a, if (op.kind == .offset) op.off else op.off -% cfa, data_align);
                    if (x < 0) {
                        try a.int(0x11, 1);
                        try a.uleb(op.reg);
                        try a.sleb(x);
                    } else if (op.reg < 64) {
                        try a.int(0x80 | op.reg, 1);
                        try a.uleb(@intCast(x));
                    } else {
                        try a.int(5, 1);
                        try a.uleb(op.reg);
                        try a.uleb(@intCast(x));
                    }
                },
                .val_offset => {
                    const x = try factored(a, op.off, data_align);
                    try a.int(if (x < 0) 0x15 else 0x14, 1);
                    try a.uleb(op.reg);
                    if (x < 0) try a.sleb(x) else try a.uleb(@intCast(x));
                },
                .undefined, .same_value => {
                    try a.int(if (op.kind == .undefined) 7 else 8, 1);
                    try a.uleb(op.reg);
                },
                .register => {
                    try a.int(9, 1);
                    try a.uleb(op.reg);
                    try a.uleb(op.reg2);
                },
                .restore => if (op.reg < 64) try a.int(0xc0 | op.reg, 1) else {
                    try a.int(6, 1);
                    try a.uleb(op.reg);
                },
                .remember_state => {
                    try a.int(0x0a, 1);
                    if (saved_len == saved.len) return a.fail("too many .cfi_remember_state", .{});
                    saved[saved_len] = cfa;
                    saved_len += 1;
                },
                .restore_state => {
                    try a.int(0x0b, 1);
                    if (saved_len == 0) return a.fail(".cfi_restore_state without .cfi_remember_state", .{});
                    saved_len -= 1;
                    cfa = saved[saved_len];
                },
                .escape => try a.bytes(op.data),
                .negate_ra_state => try a.int(0x2d, 1),
            }
        }
        try a.alignTo(ptr, 0, 1, 0);
        try a.defineHere(stop);
    }
}
fn factored(a: *Asm, v: i64, by: i64) Error!i64 {
    if (@rem(v, by) != 0) return a.fail("{d} is no multiple of {d}", .{ v, -by });
    return @divTrunc(v, by);
}
fn samePersonality(a: *Asm, x: *const Frame, y: *const Frame) bool {
    if (x.personality == y.personality) return true;
    if (x.personality == none or y.personality == none) return false;
    const p = a.nodes.at(x.personality);
    const q = a.nodes.at(y.personality);
    return p.op == .sym and q.op == .sym and p.a == q.a and p.mod == q.mod;
}
fn encodedSize(a: *Asm, enc: u8) Error!u8 {
    return switch (enc & 0x0f) {
        0 => a.pointerSize(),
        2, 0x0a => 2,
        3, 0x0b => 4,
        4, 0x0c => 8,
        else => a.unsupported("the pointer encoding 0x{x} is not supported", .{enc}),
    };
}
fn pointer(a: *Asm, e: u32, enc: u8) Error!void {
    const size = try encodedSize(a, enc);
    switch (enc & 0x70) {
        0 => try a.data(e, size),
        0x10 => {
            try a.int(0, size);
            var x = e;
            const n = a.nodes.at(e).*;
            // Mach-O: through the table of the linker.
            if (a.macho() and enc & 0x80 != 0 and n.op == .sym and n.mod == .none)
                x = try a.node(.{ .op = .sym, .a = n.a, .mod = .gotpcrel });
            try a.fixup(switch (size) {
                2 => .p16,
                4 => .p32,
                else => .p64,
            }, size, x, 0, 0);
        },
        else => return a.unsupported("the pointer encoding 0x{x} is not supported", .{enc}),
    }
}

// -------------------------------------------------------------------- Windows

pub const SehOp = struct {
    /// x86-64: the operation of UNWIND_CODE. ARM64: `code` has the bytes.
    op: u8 = 0,
    info: u8 = 0,
    value: u32 = 0,
    at: u32 = none,
    code: [4]u8 = @splat(0),
    len: u8 = 0,
};
pub const SehFrame = struct {
    symbol: u32,
    start: u32,
    end: u32,
    /// The section the function is in.
    home: u32,
    prologue: u32 = none,
    first: u32,
    prologue_ops: u32 = 0,
    frame_reg: u8 = 0,
    frame_off: u8 = 0,
    handler: u32 = none,
    unwind: bool = false,
    except: bool = false,
    written: u32 = none,
    line: u32,
    /// ARM64: its own of `Asm.seh_epilogues`.
    epilogues_first: u32 = 0,
    epilogues_len: u32 = 0,
    in_epilogue: bool = false,
};
/// Where it begins, its operations, and the place of their codes.
pub const Epilogue = struct { at: u32, first: u32, count: u32 = 0, index: u32 = 0 };

fn amount(a: *Asm, l: *Lex, multiple: i64, max: i64) Error!u32 {
    _ = l.eat('#');
    const n = try a.absolute(l);
    if (n < 0 or n > max or @rem(n, multiple) != 0) return a.fail("{d} cannot be described here", .{n});
    return @intCast(n);
}

pub fn sehDirective(a: *Asm, w: []const u8, l: *Lex) Error!void {
    if (!a.coff() or (a.arch() != .x86_64 and a.arch() != .aarch64)) return a.unsupported("{s} is for 64-bit Windows", .{w});
    const d = w[5..];
    if (eql(u8, d, "proc")) {
        if (a.seh != none) return a.fail(".seh_proc inside of a .seh_proc", .{});
        a.seh = try a.seh_frames.add(&a.arena, .{
            .symbol = try a.symbol(try a.name(l)),
            .start = try a.here(),
            .end = try a.anonymous(),
            .home = a.chains.at(a.cur).section,
            .first = a.seh_ops.len,
            .line = a.line,
        });
        return end(a, w, l);
    }
    if (a.seh == none) return a.fail("{s} outside of .seh_proc and .seh_endproc", .{w});
    const f = a.seh_frames.at(a.seh);
    if (eql(u8, d, "endproc")) {
        if (a.chains.at(a.cur).section != f.home) return a.fail(".seh_endproc in another section than .seh_proc", .{});
        try a.defineHere(f.end);
        if (f.written == none) try writeInfo(a, f);
        try writePdata(a, f);
        a.seh = none;
        return end(a, w, l);
    }
    if (eql(u8, d, "endprologue")) {
        f.prologue = try a.here();
        f.prologue_ops = a.seh_ops.len - f.first;
        return end(a, w, l);
    }
    if (eql(u8, d, "endfunclet")) return end(a, w, l);
    if (eql(u8, d, "handler")) {
        f.handler = try a.expr(l);
        while (l.eat(',')) {
            if (!l.eat('@')) _ = l.eat('%');
            const x = l.word();
            if (eql(u8, x, "unwind")) f.unwind = true else if (eql(u8, x, "except")) f.except = true else return a.fail("unknown kind of handler '{s}'", .{x});
        }
        return end(a, w, l);
    }
    if (eql(u8, d, "handlerdata")) {
        try writeInfo(a, f);
        // What follows is the data of the handler: stay in .xdata.
        try a.enterSection(try xdata(a, f, ".xdata"), 0);
        return end(a, w, l);
    }
    if (a.arch() == .aarch64) {
        try armOp(a, f, d, w, l);
        return end(a, w, l);
    }
    if (eql(u8, d, "startepilogue") or eql(u8, d, "endepilogue") or eql(u8, d, "unwindversion") or eql(u8, d, "unwindv2start")) {
        // Version 1 of the tables finds epilogues by looking at the code.
        _ = l.rest();
        return;
    }
    if (f.prologue != none) return a.fail("{s} after .seh_endprologue", .{w});
    var op: SehOp = .{ .at = try a.here() };
    if (eql(u8, d, "pushreg")) {
        op.info = try gpr(a, l);
    } else if (eql(u8, d, "stackalloc")) {
        const n = try amount(a, l, 8, 0xffff_fff8);
        if (n == 0) return a.fail("no space at all", .{});
        op.value = n;
        op.op = if (n <= 128) 2 else 1;
        op.info = if (n <= 128) @intCast((n - 8) / 8) else @intFromBool(n > 0x7fff8);
    } else if (eql(u8, d, "setframe")) {
        f.frame_reg = try gpr(a, l);
        if (!l.eat(',')) return a.fail("{s} needs an offset", .{w});
        f.frame_off = @intCast(try amount(a, l, 16, 240) / 16);
        op.op = 3;
    } else if (eql(u8, d, "savereg")) {
        op.info = try gpr(a, l);
        if (!l.eat(',')) return a.fail("{s} needs an offset", .{w});
        op.value = try amount(a, l, 8, 0xffff_fff8);
        op.op = if (op.value > 0x7fff8) 5 else 4;
    } else if (eql(u8, d, "savexmm")) {
        _ = l.eat('%');
        const x = l.word();
        const n = if (x.len > 3 and std.ascii.eqlIgnoreCase(x[0..3], "xmm")) core.Asm.parseNumber(x[3..]) else core.Asm.parseNumber(x);
        if (n == null or n.? > 15) return a.fail("not a register: '{s}'", .{x});
        op.info = @intCast(n.?);
        if (!l.eat(',')) return a.fail("{s} needs an offset", .{w});
        op.value = try amount(a, l, 16, 0xffff_fff0);
        op.op = if (op.value > 0xffff0) 9 else 8;
    } else if (eql(u8, d, "pushframe")) {
        op.op = 10;
        if (l.eat('@')) {
            if (!l.eatWord("code")) return a.fail("{s} takes only @code", .{w});
            op.info = 1;
        }
    } else return a.unsupported("'{s}' is not supported", .{w});
    _ = try a.seh_ops.add(&a.arena, op);
    return end(a, w, l);
}
fn gpr(a: *Asm, l: *Lex) Error!u8 {
    const c = l.peek();
    if (c >= '0' and c <= '9') return @intCast(try amount(a, l, 1, 15));
    if (c == '%') l.i += 1;
    const w = l.word();
    return x86.generalNumber(w) orelse return a.fail("not a register: '{s}'", .{w});
}

/// `.xdata` or `.pdata` for this function: a COMDAT function has its own, which goes when it goes.
fn xdata(a: *Asm, f: *const SehFrame, name: []const u8) Error!u32 {
    const home = a.sections.at(f.home).out;
    if (home.selection == 0) return a.findSection(.{ .name = name, .flags = 0x4000_0040 }, 0);
    const i = try a.findSection(.{ .name = name, .flags = 0x4000_1040, .group = home.group, .selection = 5 }, 0);
    a.sections.at(i).link_symbol = try a.symbol(home.group);
    return i;
}

fn writeInfo(a: *Asm, f: *SehFrame) Error!void {
    if (f.written != none) return a.fail("a second .seh_handlerdata", .{});
    if (f.prologue == none) {
        // Without a prologue there may be no operations before it either.
        if (a.seh_ops.len != f.first and a.arch() == .x86_64) return a.fail(".seh_endprologue is missing", .{});
        f.prologue = f.start;
    }
    const old = .{ a.cur, a.previous };
    try a.enterSection(try xdata(a, f, ".xdata"), 0);
    try a.alignTo(4, 0, 1, 0);
    f.written = try a.here();
    if (a.arch() == .x86_64) try x64Info(a, f) else try armInfo(a, f);
    if (f.handler != none) {
        try a.int(0, 4);
        try a.fixup(.imgrel32, 4, f.handler, 0, 0);
    }
    a.cur = old[0];
    a.previous = old[1];
}

fn x64Info(a: *Asm, f: *SehFrame) Error!void {
    var slots: u32 = 0;
    for (f.first..f.first + f.prologue_ops) |i| slots += x64Slots(a.seh_ops.at(@intCast(i)));
    if (slots > 255) return a.fail("the prologue has too many operations", .{});
    var flags: u8 = 0;
    if (f.handler != none) {
        if (f.except or !f.unwind) flags |= 1;
        if (f.unwind) flags |= 2;
    }
    try a.int(1 | (flags << 3), 1);
    try a.data(try lines.difference(a, f.prologue, f.start), 1);
    try a.int(slots, 1);
    try a.int(f.frame_reg | (f.frame_off << 4), 1);
    var i = f.first + f.prologue_ops;
    while (i > f.first) {
        i -= 1;
        const op = a.seh_ops.at(i).*;
        try a.data(try lines.difference(a, op.at, f.start), 1);
        try a.int(op.op | (op.info << 4), 1);
        switch (op.op) {
            1 => if (op.info == 0) try a.int(op.value / 8, 2) else try a.int(op.value, 4),
            4 => try a.int(op.value / 8, 2),
            8 => try a.int(op.value / 16, 2),
            5, 9 => try a.int(op.value, 4),
            else => {},
        }
    }
    if (slots % 2 != 0) try a.int(0, 2);
}
fn x64Slots(op: *const SehOp) u32 {
    return switch (op.op) {
        1 => if (op.info == 0) 2 else 3,
        4, 8 => 2,
        5, 9 => 3,
        else => 1,
    };
}

fn writePdata(a: *Asm, f: *SehFrame) Error!void {
    const old = .{ a.cur, a.previous };
    try a.enterSection(try xdata(a, f, ".pdata"), 0);
    try a.alignTo(4, 0, 1, 0);
    const three = [3]u32{ f.start, f.end, f.written };
    for (three, 0..) |s, i| {
        // ARM64 has the length in the unwind information.
        if (i == 1 and a.arch() == .aarch64) continue;
        try a.int(0, 4);
        try a.fixup(.imgrel32, 4, try a.refer(s), 0, 0);
    }
    a.cur = old[0];
    a.previous = old[1];
}

/// ARM64: the operations as bytes.
fn armOp(a: *Asm, f: *SehFrame, d: []const u8, w: []const u8, l: *Lex) Error!void {
    if (eql(u8, d, "startepilogue")) {
        if (f.in_epilogue) return a.fail("{s} inside of an epilogue", .{w});
        // The header has 16 bits for their number.
        if (f.epilogues_len == 0xffff) return a.unsupported("a function with more than 65535 epilogues is not supported", .{});
        const at = try a.seh_epilogues.add(&a.arena, .{ .at = try a.here(), .first = a.seh_ops.len });
        if (f.epilogues_len == 0) f.epilogues_first = at;
        f.epilogues_len += 1;
        f.in_epilogue = true;
        return;
    }
    if (eql(u8, d, "endepilogue")) {
        if (!f.in_epilogue) return a.fail("{s} without .seh_startepilogue", .{w});
        const e = a.seh_epilogues.at(f.epilogues_first + f.epilogues_len - 1);
        e.count = a.seh_ops.len - e.first;
        f.in_epilogue = false;
        return;
    }
    if (f.prologue != none and !f.in_epilogue) return a.fail("{s} outside of the prologue and the epilogues", .{w});
    var op: SehOp = .{};
    // Name, first byte(s), the smallest register, bits for the register, the largest offset; pre: `[sp, -n]!`
    const Save = struct { []const u8, u16, u8, u32, bool, u8 };
    const saves = [_]Save{
        .{ "save_regp", 0xc800, 'x', 504, false, 6 },
        .{ "save_regp_x", 0xcc00, 'x', 512, true, 6 },
        .{ "save_reg", 0xd000, 'x', 504, false, 6 },
        .{ "save_reg_x", 0xd400, 'x', 256, true, 5 },
        .{ "save_lrpair", 0xd600, 'l', 504, false, 6 },
        .{ "save_fregp", 0xd800, 'd', 504, false, 6 },
        .{ "save_fregp_x", 0xda00, 'd', 512, true, 6 },
        .{ "save_freg", 0xdc00, 'd', 504, false, 6 },
        .{ "save_freg_x", 0xde00, 'd', 256, true, 5 },
    };
    const save = for (saves) |s| {
        if (eql(u8, s[0], d)) break s;
    } else null;
    if (save) |s| {
        const r = l.word();
        const n = if (r.len > 1 and std.ascii.toLower(r[0]) == (if (s[2] == 'd') @as(u8, 'd') else 'x')) core.Asm.parseNumber(r[1..]) else null;
        const base: u64 = if (s[2] == 'd') 8 else 19;
        const top: u64 = if (s[2] == 'd') 15 else 30;
        if (n == null or n.? < base or n.? > top) return a.fail("the register '{s}' cannot be described here", .{r});
        var x = n.? - base;
        if (s[2] == 'l') {
            if (x % 2 != 0 or x > 14) return a.fail("the register '{s}' cannot be described here", .{r});
            x /= 2;
        }
        if (!l.eat(',')) return a.fail("{s} needs an offset", .{w});
        var off = try amount(a, l, 8, s[3]);
        if (s[4]) {
            if (off == 0) return a.fail("0 cannot be described here", .{});
            off -= 8;
        }
        const v: u16 = s[1] | (@as(u16, @intCast(x)) << @intCast(s[5])) | @as(u16, @intCast(off / 8));
        op.code[0] = @intCast(v >> 8);
        op.code[1] = @truncate(v);
        op.len = 2;
    } else if (eql(u8, d, "stackalloc")) {
        const n = try amount(a, l, 16, 0xfff_fff0) / 16;
        if (n < 32) {
            op.code[0] = @intCast(n);
            op.len = 1;
        } else if (n < 2048) {
            op.code[0] = @intCast(0xc0 | (n >> 8));
            op.code[1] = @truncate(n);
            op.len = 2;
        } else {
            op.code = .{ 0xe0, @truncate(n >> 16), @truncate(n >> 8), @truncate(n) };
            op.len = 4;
        }
    } else if (eql(u8, d, "save_r19r20_x")) {
        op.code[0] = @intCast(0x20 | (try amount(a, l, 8, 248) / 8));
        op.len = 1;
    } else if (eql(u8, d, "save_fplr")) {
        op.code[0] = @intCast(0x40 | (try amount(a, l, 8, 504) / 8));
        op.len = 1;
    } else if (eql(u8, d, "save_fplr_x")) {
        const n = try amount(a, l, 8, 512);
        if (n == 0) return a.fail("0 cannot be described here", .{});
        op.code[0] = @intCast(0x80 | (n / 8 - 1));
        op.len = 1;
    } else if (eql(u8, d, "add_fp")) {
        op.code[0] = 0xe2;
        op.code[1] = @intCast(try amount(a, l, 8, 2040) / 8);
        op.len = 2;
    } else {
        const plain = [_]struct { []const u8, u8 }{
            .{ "set_fp", 0xe1 },     .{ "nop", 0xe3 },     .{ "save_next", 0xe6 },
            .{ "trap_frame", 0xe8 }, .{ "pushframe", 0xe9 }, .{ "context", 0xea },
            .{ "ec_context", 0xeb }, .{ "clear_unwound_to_call", 0xec }, .{ "pac_sign_lr", 0xfc },
        };
        op.code[0] = for (plain) |p| {
            if (eql(u8, p[0], d)) break p[1];
        } else return a.unsupported("'{s}' is not supported", .{w});
        op.len = 1;
    }
    _ = try a.seh_ops.add(&a.arena, op);
}

fn armInfo(a: *Asm, f: *SehFrame) Error!void {
    if (f.in_epilogue) return a.fail(".seh_endepilogue is missing", .{});
    // The prologue backwards, as unwinding undoes it; an epilogue forwards, for the same reason.
    var codes: [1024]u8 = undefined;
    var n: usize = 0;
    var i = f.first + f.prologue_ops;
    while (i > f.first) {
        i -= 1;
        try addCode(a, &codes, &n, i);
    }
    try addByte(a, &codes, &n, 0xe4);
    for (0..f.epilogues_len) |k| {
        const e = a.seh_epilogues.at(f.epilogues_first + @as(u32, @intCast(k)));
        const from = n;
        for (e.first..e.first + e.count) |x| try addCode(a, &codes, &n, @intCast(x));
        try addByte(a, &codes, &n, 0xe4);
        e.index = @intCast(from);
        // They are read from the first to the one for the end: what is there already does as well.
        if (std.mem.indexOf(u8, codes[0..from], codes[from..n])) |there| {
            e.index = @intCast(there);
            n = from;
        }
    }
    while (n % 4 != 0) try addByte(a, &codes, &n, 0xe3);
    const words: u32 = @intCast(n / 4);
    const has_handler: u32 = @intFromBool(f.handler != none);
    const long = words > 31 or f.epilogues_len > 31;
    var head = has_handler << 20;
    if (!long) head |= (f.epilogues_len << 22) | (words << 27);
    const length = try a.combine(.shr, try lines.difference(a, f.end, f.start), try a.constant(2));
    try a.data(try a.combine(.@"or", length, try a.constant(head)), 4);
    if (long) try a.int(f.epilogues_len | (words << 16), 4);
    for (0..f.epilogues_len) |k| {
        const e = a.seh_epilogues.at(f.epilogues_first + @as(u32, @intCast(k)));
        const at = try a.combine(.shr, try lines.difference(a, e.at, f.start), try a.constant(2));
        try a.data(try a.combine(.@"or", at, try a.constant(e.index << 22)), 4);
    }
    try a.bytes(codes[0..n]);
}
fn addByte(a: *Asm, codes: []u8, n: *usize, b: u8) Error!void {
    // 255 words is what the long header can say.
    if (n.* >= 1020) return a.unsupported("the unwind information of a function is too long", .{});
    codes[n.*] = b;
    n.* += 1;
}
fn addCode(a: *Asm, codes: []u8, n: *usize, i: u32) Error!void {
    const op = a.seh_ops.at(i);
    for (op.code[0..op.len]) |b| try addByte(a, codes, n, b);
}

/// What can only be said once the functions have a length.
pub fn checkSeh(a: *Asm) Error!void {
    if (a.arch() != .aarch64) return;
    for (0..a.seh_frames.len) |i| {
        const f = a.seh_frames.at(@intCast(i));
        a.line = f.line;
        if (addressOf(a, f.end) - addressOf(a, f.start) >= 1 << 20) return a.unsupported("unwind information for a function of 1 MB or more is not supported", .{});
    }
}
