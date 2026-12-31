//! One `asm` of C or Sig whose operands already have their places: puts them into the template,
//! and assembles the text. Which place an operand may have is the business of constraints.sig and
//! of the compiler.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const arm32 = @import("arm.sig");

const Error = types.Error;
const Diag = types.Diag;
const eql = std.mem.eql;

pub const OperandMem = struct {
    base: []const u8 = "",
    index: []const u8 = "",
    scale: u8 = 1,
    disp: i64 = 0,
    symbol: []const u8 = "",
    segment: []const u8 = "",
};
pub const OperandValue = union(enum) {
    /// The register's name in any width: "rax", "xmm3", "st(1)", "x5", "v7".
    reg: []const u8,
    mem: OperandMem,
    imm: i64,
    symbol: SymbolValue,
    /// Of an `asm goto`.
    label: []const u8,
};
pub const SymbolValue = struct { name: []const u8, addend: i64 = 0 };
pub const Operand = struct {
    /// For `%[name]`.
    name: []const u8 = "",
    value: Value,
    /// Bytes of the value: picks al, ax, eax or rax, and xmm or ymm. 0: the name as it is given.
    size: u8 = 0,

    pub const Value = OperandValue;
    pub const Mem = OperandMem;
};
/// gcc: `%0 %k1 %[x] %k[x] %% %= {att|intel}`. sig: `%[x] %[x:k] %%`, everything else as it is.
pub const Style = enum { gcc, sig };
pub const Options = struct {
    target: types.Target,
    style: Style = .gcc,
    /// x86: the intel half of `{att|intel}`, and operands in that syntax.
    intel: bool = false,
    /// Instead of `%=`: another number for each expansion.
    unique: u32 = 0,
};

/// The text of the template with its operands, in `out`.
pub fn expand(template: []const u8, operands: []const Operand, o: Options, out: []u8, diag: *Diag) Error![]const u8 {
    diag.* = .{};
    var x: Expander = .{ .o = o, .out = out, .diag = diag, .operands = operands };
    try x.run(template);
    return out[0..x.n];
}

/// Section 0 of the result is the code to put where the `asm` stands. Names that are not defined
/// in the text stay undefined symbols, `.L` labels too.
pub fn assembleInline(template: []const u8, operands: []const Operand, o: Options, mem: []align(16) u8, diag: *Diag) Error!types.Output {
    const text = try expand(template, operands, o, mem, diag);
    const rest = std.mem.alignForward(usize, text.len, 16);
    if (rest >= mem.len) return error.NoSpace;
    var a = try core.init(.{ .target = o.target, .intel = o.intel }, @alignCast(mem[rest..]), diag);
    a.loose = true;
    try a.run(text, true);
    return a.finish();
}

const Expander = struct {
    o: Options,
    out: []u8,
    n: usize = 0,
    diag: *Diag,
    operands: []const Operand,

    fn fail(x: *Expander, comptime fmt: []const u8, args: anytype) Error {
        x.diag.set(1, fmt, args);
        return error.Invalid;
    }
    fn put(x: *Expander, s: []const u8) Error!void {
        if (s.len > x.out.len - x.n) return error.NoSpace;
        @memcpy(x.out[x.n..][0..s.len], s);
        x.n += s.len;
    }
    fn print(x: *Expander, comptime fmt: []const u8, args: anytype) Error!void {
        const s = std.fmt.bufPrint(x.out[x.n..], fmt, args) catch return error.NoSpace;
        x.n += s.len;
    }

    fn run(x: *Expander, t: []const u8) Error!void {
        const gcc = x.o.style == .gcc;
        const x86 = x.o.target.arch.isX86();
        var i: usize = 0;
        // Inside of {att|intel}: which part this is.
        var part: ?u32 = null;
        while (i < t.len) {
            const c = t[i];
            const skip = if (part) |p| p != @intFromBool(x.o.intel) else false;
            if (gcc and x86) {
                if (c == '{' and part == null) {
                    part = 0;
                    i += 1;
                    continue;
                }
                if (part) |p| {
                    if (c == '|') {
                        part = p + 1;
                        i += 1;
                        continue;
                    }
                    if (c == '}') {
                        part = null;
                        i += 1;
                        continue;
                    }
                }
            }
            if (!gcc and std.mem.startsWith(u8, t[i..], "${:uid}")) {
                try x.print("{d}", .{x.o.unique});
                i += "${:uid}".len;
                continue;
            }
            if (c != '%') {
                if (!skip) try x.put(t[i..][0..1]);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= t.len) return x.fail("a lone '%' at the end of the assembly", .{});
            const d = t[i];
            if (d == '%') {
                if (!skip) try x.put("%");
                i += 1;
                continue;
            }
            if (gcc) switch (d) {
                '{', '|', '}' => {
                    if (!skip) try x.put(t[i..][0..1]);
                    i += 1;
                    continue;
                },
                '=' => {
                    if (!skip) try x.print("{d}", .{x.o.unique});
                    i += 1;
                    continue;
                },
                '*' => {
                    if (!skip and !x.o.intel) try x.put("*");
                    i += 1;
                    continue;
                },
                else => {},
            };
            var modifier: []const u8 = "";
            if (gcc and std.ascii.isAlphabetic(d)) {
                modifier = t[i..][0..1];
                i += 1;
            }
            if (i >= t.len) return x.fail("an operand is missing after '%'", .{});
            var which: usize = undefined;
            if (t[i] == '[') {
                const end = std.mem.indexOfScalarPos(u8, t, i, ']') orelse return x.fail("missing ']' after '%['", .{});
                var name = t[i + 1 .. end];
                if (!gcc) if (std.mem.indexOfScalar(u8, name, ':')) |p| {
                    modifier = name[p + 1 ..];
                    name = name[0..p];
                };
                which = for (x.operands, 0..) |*q, k| {
                    if (q.name.len > 0 and eql(u8, q.name, name)) break k;
                } else return x.fail("there is no operand '{s}'", .{name});
                i = end + 1;
            } else if (gcc and std.ascii.isDigit(t[i])) {
                which = 0;
                while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) {
                    which = which * 10 + (t[i] - '0');
                    if (which >= x.operands.len) return x.fail("there is no operand %{d}", .{which});
                }
            } else return x.fail("'%{c}' is no operand; a plain percent sign is '%%'", .{t[i]});
            if (skip) continue;
            const q = &x.operands[which];
            const m: u8 = if (modifier.len == 0) 0 else if (modifier.len == 1) modifier[0] else return x.fail("unknown modifier '{s}'", .{modifier});
            switch (x.o.target.arch) {
                .x86_64, .x86 => try x.x86Operand(q, m),
                .aarch64 => try x.armOperand(q, m),
                .riscv64, .riscv32 => try x.riscvOperand(q, m),
                .s390x => try x.zOperand(q, m),
                .mips, .mipsel, .mips64, .mips64el => try x.mipsOperand(q, m),
                .loongarch64 => try x.loongarchOperand(q, m),
                .arm, .thumb => try x.arm32Operand(q, m),
                .powerpc64, .powerpc64le, .powerpc, .powerpcle => try x.ppcOperand(q, m),
                .sparc64, .sparc => try x.sparcOperand(q, m),
                .avr => try x.avrOperand(q, m),
                .m68k => try x.m68kOperand(q, m),
                .bpfel, .bpfeb => try x.bpfOperand(q, m),
                .wasm32, .wasm64 => try x.wasmOperand(q, m),
            }
        }
        if (part != null) return x.fail("missing '}}' in the assembly", .{});
    }

    fn symbol(x: *Expander, name: []const u8, addend: i64) Error!void {
        try x.put(name);
        if (addend > 0) try x.print("+{d}", .{addend});
        if (addend < 0) try x.print("{d}", .{addend});
    }

    // ---------------------------------------------------------------- x86

    fn x86Operand(x: *Expander, q: *const Operand, m: u8) Error!void {
        const intel = x.o.intel;
        const percent: []const u8 = if (intel) "" else "%";
        const dollar: []const u8 = if (intel) "" else "$";
        switch (q.value) {
            .label => |name| switch (m) {
                0, 'l', 'c', 'P', 'p' => try x.put(name),
                else => return x.fail("a label has no modifier '{c}'", .{m}),
            },
            .imm => |v| switch (m) {
                0, 'b', 'w', 'k', 'q', 'h' => try x.print("{s}{d}", .{ dollar, v }),
                'c', 'P', 'p', 'a' => try x.print("{d}", .{v}),
                'n' => try x.print("{d}", .{0 -% v}),
                else => return x.fail("a number has no modifier '{c}'", .{m}),
            },
            .symbol => |s| switch (m) {
                0, 'b', 'w', 'k', 'q', 'h' => {
                    try x.put(if (intel) "offset " else "$");
                    try x.symbol(s.name, s.addend);
                },
                'c', 'P', 'p' => try x.symbol(s.name, s.addend),
                'a' => {
                    const long = x.o.target.arch == .x86_64;
                    if (intel) try x.put(if (long) "[rip+" else "[");
                    try x.symbol(s.name, s.addend);
                    if (intel) try x.put("]") else if (long) try x.put("(%rip)");
                },
                else => return x.fail("an address has no modifier '{c}'", .{m}),
            },
            .reg => |name| {
                const r = x86Reg(name) orelse return x.fail("'{s}' is not a register", .{name});
                var buf: [8]u8 = undefined;
                const size: u8 = if (q.size == 0) r.size else q.size;
                const pointer: u8 = if (x.o.target.arch == .x86_64) 8 else 4;
                const width: u8 = switch (m) {
                    0, 'A', 'V', 'P', 'c' => size,
                    'b' => 1,
                    'h' => 0,
                    'w' => 2,
                    'k' => 4,
                    'q' => pointer,
                    'a' => pointer,
                    'x' => 16,
                    't' => 32,
                    'g' => 64,
                    'z' => {
                        if (r.family != .general) return x.fail("the modifier 'z' needs a general register", .{});
                        return x.put(switch (size) {
                            1 => "b",
                            2 => "w",
                            4 => "l",
                            8 => "q",
                            else => return x.fail("no suffix for {d} bytes", .{size}),
                        });
                    },
                    else => return x.fail("unknown modifier '{c}'", .{m}),
                };
                const t = r.text(width, x.o.target.arch == .x86_64, &buf) orelse return x.fail("'{s}' has no part of this size", .{name});
                switch (m) {
                    'V' => try x.put(t),
                    'A' => try x.print("{s}{s}{s}", .{ if (intel) "" else "*", percent, t }),
                    'a' => if (intel) try x.print("[{s}]", .{t}) else try x.print("(%{s})", .{t}),
                    else => try x.print("{s}{s}", .{ percent, t }),
                }
            },
            .mem => |mem| {
                var disp = mem.disp;
                switch (m) {
                    0, 'b', 'w', 'k', 'q', 'h', 'x', 't', 'g', 'a', 'P' => {},
                    'H' => disp +%= 8,
                    'A' => if (!intel) try x.put("*"),
                    'z' => return x.put(switch (q.size) {
                        1 => "b",
                        2 => "w",
                        4 => "l",
                        8 => "q",
                        else => return x.fail("no suffix for {d} bytes", .{q.size}),
                    }),
                    else => return x.fail("unknown modifier '{c}'", .{m}),
                }
                if (mem.scale != 1 and mem.scale != 2 and mem.scale != 4 and mem.scale != 8) return x.fail("a register cannot be multiplied by {d}", .{mem.scale});
                if (intel) {
                    if (m != 'a') try x.put(switch (q.size) {
                        1 => "byte ptr ",
                        2 => "word ptr ",
                        4 => "dword ptr ",
                        8 => "qword ptr ",
                        16 => "xmmword ptr ",
                        32 => "ymmword ptr ",
                        64 => "zmmword ptr ",
                        else => "",
                    });
                    if (mem.segment.len > 0) try x.print("{s}:", .{mem.segment});
                    try x.put("[");
                    var some = false;
                    if (mem.base.len > 0) {
                        try x.put(mem.base);
                        some = true;
                    }
                    if (mem.index.len > 0) {
                        try x.print("{s}{s}*{d}", .{ if (some) "+" else "", mem.index, mem.scale });
                        some = true;
                    }
                    if (mem.symbol.len > 0) {
                        if (some) try x.put("+");
                        try x.put(mem.symbol);
                        some = true;
                    }
                    if (disp != 0 or !some) {
                        if (some and disp > 0) try x.put("+");
                        try x.print("{d}", .{disp});
                    }
                    return x.put("]");
                }
                if (mem.segment.len > 0) try x.print("%{s}:", .{mem.segment});
                if (mem.symbol.len > 0) try x.symbol(mem.symbol, disp) else if (disp != 0 or (mem.base.len == 0 and mem.index.len == 0)) try x.print("{d}", .{disp});
                if (mem.base.len == 0 and mem.index.len == 0) return;
                try x.put("(");
                if (mem.base.len > 0) try x.print("%{s}", .{mem.base});
                if (mem.index.len > 0) try x.print(",%{s},{d}", .{ mem.index, mem.scale });
                try x.put(")");
            },
        }
    }

    // ---------------------------------------------------------------- ARM64

    fn armOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| switch (m) {
                0, 'c', 'a' => try x.print("{d}", .{v}),
                'n' => try x.print("{d}", .{0 -% v}),
                // Zero may stand for the zero register.
                'w', 'x' => if (v == 0) try x.put(if (m == 'w') "wzr" else "xzr") else try x.print("{d}", .{v}),
                else => return x.fail("a number has no modifier '{c}'", .{m}),
            },
            .symbol => |s| switch (m) {
                0, 'c', 'a' => try x.symbol(s.name, s.addend),
                // The lower part of the address.
                'L' => {
                    const macho = x.o.target.format == .macho;
                    if (!macho) try x.put(":lo12:");
                    try x.put(s.name);
                    if (macho) try x.put("@PAGEOFF");
                    try x.symbol("", s.addend);
                },
                else => return x.fail("an address has no modifier '{c}'", .{m}),
            },
            .reg => |name| {
                if (name.len < 2) return x.fail("'{s}' is not a register", .{name});
                const special = eql(u8, name, "sp") or eql(u8, name, "wsp") or eql(u8, name, "xzr") or eql(u8, name, "wzr");
                const vec = !special and std.mem.indexOfScalar(u8, "vbhsdq", name[0]) != null;
                if (special) {
                    const stack = std.mem.endsWith(u8, name, "sp");
                    const small = m == 'w';
                    if (m == 'a') return x.print("[{s}]", .{name});
                    if (m != 0 and m != 'w' and m != 'x') return x.fail("'{s}' has no modifier '{c}'", .{ name, m });
                    return x.put(if (stack) (if (small) "wsp" else "sp") else (if (small) "wzr" else "xzr"));
                }
                const n = std.fmt.parseInt(u8, name[1..], 10) catch return x.fail("'{s}' is not a register", .{name});
                if (n > @as(u8, if (vec) 31 else 30) or (!vec and name[0] != 'x' and name[0] != 'w')) return x.fail("'{s}' is not a register", .{name});
                if (m == 'a') {
                    if (vec) return x.fail("'{s}' cannot hold an address", .{name});
                    return x.print("[x{d}]", .{n});
                }
                // The second of two registers.
                if (m == 'H') {
                    if (n > @as(u8, if (vec) 30 else 29)) return x.fail("no register follows '{s}'", .{name});
                    return x.print("{c}{d}", .{ @as(u8, if (vec) 'v' else 'x'), n + 1 });
                }
                // Without a modifier all of the register, whatever the size of the value.
                const letter: u8 = if (m == 0) (if (vec) 'v' else 'x') else m;
                const known: []const u8 = if (vec) "bhsdqz" else "wx";
                if (m != 0 and std.mem.indexOfScalar(u8, known, m) == null) return x.fail("'{s}' has no modifier '{c}'", .{ name, m });
                try x.print("{c}{d}", .{ letter, n });
            },
            .mem => |mem| {
                if (m != 0 and m != 'a') return x.fail("an address has no modifier '{c}'", .{m});
                if (mem.base.len == 0) return x.fail("an address needs a register", .{});
                if (mem.symbol.len > 0) return x.fail("an address with a symbol is not supported here", .{});
                try x.print("[{s}", .{mem.base});
                if (mem.index.len > 0) {
                    if (mem.disp != 0) return x.fail("an address cannot have an index and a distance", .{});
                    try x.print(", {s}", .{mem.index});
                    if (mem.scale > 1) try x.print(", lsl #{d}", .{std.math.log2_int(u8, mem.scale)});
                } else if (mem.disp != 0) try x.print(", #{d}", .{mem.disp});
                try x.put("]");
            },
        }
    }

    // ---------------------------------------------------------------- 32-bit ARM

    fn arm32Operand(x: *Expander, q: *const Operand, m: u8) Error!void {
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| switch (m) {
                0 => try x.print("#{d}", .{v}),
                'c' => try x.print("{d}", .{v}),
                'n' => try x.print("{d}", .{0 -% v}),
                'B' => try x.print("{d}", .{~v}),
                'L' => try x.print("{d}", .{v & 0xffff}),
                else => return x.fail("a number has no modifier '{c}'", .{m}),
            },
            .symbol => |s| switch (m) {
                0, 'c', 'a' => try x.symbol(s.name, s.addend),
                else => return x.fail("an address has no modifier '{c}'", .{m}),
            },
            .reg => |name| {
                const r = arm32.plain(name);
                const letter: u8 = if (name.len > 0) name[0] else 0;
                if (r != null and r.? < 16) switch (m) {
                    0, 'Q' => return x.put(name),
                    'a' => return x.print("[{s}]", .{name}),
                    // The second of two registers.
                    'R', 'H' => {
                        if (r.? > 11) return x.fail("no register follows '{s}'", .{name});
                        return x.print("r{d}", .{r.? + 1});
                    },
                    else => return x.fail("'{s}' has no modifier '{c}'", .{ name, m }),
                };
                if (letter == 'q') {
                    const n = std.fmt.parseInt(u8, name[1..], 10) catch return x.fail("'{s}' is not a register", .{name});
                    if (n > 15) return x.fail("'{s}' is not a register", .{name});
                    return switch (m) {
                        0, 'q' => x.put(name),
                        'e' => x.print("d{d}", .{@as(u32, n) * 2}),
                        'f' => x.print("d{d}", .{(@as(u32, n) * 2) + 1}),
                        else => x.fail("'{s}' has no modifier '{c}'", .{ name, m }),
                    };
                }
                const n = (r orelse return x.fail("'{s}' is not a register", .{name})) - 256;
                switch (m) {
                    // A float of 32 bits is in the first half of a double.
                    0 => if (letter == 'd' and q.size == 4) {
                        if (n > 15) return x.fail("'{s}' has no part of this size", .{name});
                        try x.print("s{d}", .{n * 2});
                    } else try x.put(name),
                    'P' => try x.print("d{d}", .{n}),
                    'q' => {
                        if (n & 1 != 0) return x.fail("'{s}' does not begin a register of 16 bytes", .{name});
                        try x.print("q{d}", .{n / 2});
                    },
                    else => return x.fail("'{s}' has no modifier '{c}'", .{ name, m }),
                }
            },
            .mem => |mem| {
                if (mem.base.len == 0) return x.fail("an address needs a register", .{});
                if (mem.symbol.len > 0) return x.fail("an address with a symbol is not supported here", .{});
                switch (m) {
                    0, 'a' => {},
                    'm' => {
                        if (mem.disp != 0 or mem.index.len > 0) return x.fail("this address is more than a register", .{});
                        return x.put(mem.base);
                    },
                    else => return x.fail("an address has no modifier '{c}'", .{m}),
                }
                try x.print("[{s}", .{mem.base});
                if (mem.index.len > 0) {
                    if (mem.disp != 0) return x.fail("an address cannot have an index and a distance", .{});
                    try x.print(", {s}", .{mem.index});
                    if (mem.scale > 1) try x.print(", lsl #{d}", .{std.math.log2_int(u8, mem.scale)});
                } else if (mem.disp != 0) try x.print(", #{d}", .{mem.disp});
                try x.put("]");
            },
        }
    }

    // ---------------------------------------------------------------- RISC-V

    fn riscvOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| switch (m) {
                0 => try x.print("{d}", .{v}),
                'z' => if (v == 0) try x.put("zero") else return x.fail("the modifier 'z' needs a register or 0", .{}),
                'i' => try x.put("i"),
                else => return x.fail("a number has no modifier '{c}'", .{m}),
            },
            .symbol => |s| try x.symbol(s.name, s.addend),
            .reg => |name| switch (m) {
                0, 'z' => try x.put(name),
                'i' => {},
                // The second of two registers.
                'N' => {
                    const n = @import("riscv.sig").dwarf(name) orelse return x.fail("'{s}' is not a register", .{name});
                    if (n & 31 == 31) return x.fail("no register follows '{s}'", .{name});
                    try x.print("{c}{d}", .{ @as(u8, if (n < 32) 'x' else if (n < 64) 'f' else 'v'), (n & 31) + 1 });
                },
                else => return x.fail("a register has no modifier '{c}'", .{m}),
            },
            .mem => |mem| {
                if (m != 0 or mem.index.len > 0 or mem.base.len == 0 or mem.symbol.len > 0) return x.fail("this address is not supported", .{});
                try x.print("{d}({s})", .{ mem.disp, mem.base });
            },
        }
    }

    // ----------------------------------------------------------------- MIPS

    fn mipsOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| switch (m) {
                0 => try x.print("{d}", .{v}),
                'z' => if (v == 0) try x.put("$0") else try x.print("{d}", .{v}),
                'x' => try x.print("{d}", .{v & 0xffff}),
                'd' => try x.print("{d}", .{v}),
                'm' => try x.print("{d}", .{v -% 1}),
                else => return x.fail("a number has no modifier '{c}'", .{m}),
            },
            .symbol => |s| try x.symbol(s.name, s.addend),
            .reg => |name| {
                const wide = x.o.target.arch.is64();
                const n = @import("mips.sig").register(name, wide) orelse return x.fail("'{s}' is not a register", .{name});
                switch (m) {
                    0, 'z' => try x.put(name),
                    // The register of MSA whose first half it is.
                    'w' => if (n < 32) return x.fail("the modifier 'w' needs a register for floats", .{}) else try x.print("$w{d}", .{n - 32}),
                    // The parts of a number in two registers.
                    'D' => try x.print("${d}", .{n + 1}),
                    'L' => try x.print("${d}", .{n + @intFromBool(x.o.target.arch.isBig())}),
                    'M' => try x.print("${d}", .{n + @intFromBool(!x.o.target.arch.isBig())}),
                    else => return x.fail("a register has no modifier '{c}'", .{m}),
                }
            },
            .mem => |mem| {
                if (mem.index.len > 0 or mem.base.len == 0 or mem.symbol.len > 0) return x.fail("this address is not supported", .{});
                const big = x.o.target.arch.isBig();
                const more: i64 = switch (m) {
                    0 => 0,
                    'D' => 4,
                    'L' => if (big) 4 else 0,
                    'M' => if (big) 0 else 4,
                    else => return x.fail("a place in memory has no modifier '{c}'", .{m}),
                };
                try x.print("{d}({s})", .{ mem.disp + more, mem.base });
            },
        }
    }

    // ----------------------------------------------------------------- SPARC

    fn sparcOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| switch (m) {
                // A register or 0.
                'r' => if (v == 0) try x.put("%g0") else return x.fail("the modifier 'r' needs a register or 0", .{}),
                0 => try x.print("{d}", .{v}),
                else => return x.fail("a number has no modifier '{c}'", .{m}),
            },
            .symbol => |s| try x.symbol(s.name, s.addend),
            .reg => |name| switch (m) {
                // H, L: the upper and the lower half of a number in two registers.
                0, 'r', 'H' => try x.print("%{s}", .{name}),
                'L', 'R' => {
                    const n = @import("sparc64.sig").general(name) orelse return x.fail("the modifier '{c}' needs a general register", .{m});
                    if (n & 1 != 0) return x.fail("'%{s}' is not the first of two registers", .{name});
                    try x.print("%{c}{d}", .{ "goli"[n / 8], (n & 7) + 1 });
                },
                else => return x.fail("a register has no modifier '{c}'", .{m}),
            },
            .mem => |mem| {
                if (mem.base.len == 0 or mem.symbol.len > 0 or (mem.index.len > 0 and mem.disp != 0)) return x.fail("this address is not supported", .{});
                if (m != 0) return x.fail("a place in memory has no modifier '{c}'", .{m});
                if (mem.index.len > 0) {
                    try x.print("[%{s}+%{s}]", .{ mem.base, mem.index });
                } else try x.print("[%{s}+{d}]", .{ mem.base, mem.disp });
            },
        }
    }

    // ----------------------------------------------------------------- s390x

    fn zOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| switch (m) {
                0 => try x.print("{d}", .{v}),
                'b' => try x.print("{d}", .{v & 0xff}),
                'x' => try x.print("{d}", .{v & 0xffff}),
                'h' => try x.print("{d}", .{@as(i16, @truncate(v))}),
                else => return x.fail("a number has no modifier '{c}'", .{m}),
            },
            .symbol => |s| try x.symbol(s.name, s.addend),
            .reg => |name| switch (m) {
                0 => try x.print("%{s}", .{name}),
                // The second one of a pair.
                'N' => {
                    const n = @import("s390x.sig").register(name) orelse return x.fail("the modifier 'N' needs a register", .{});
                    try x.print("%{c}{d}", .{ name[0], n + 1 });
                },
                // The register for vectors that a float is in.
                'v' => {
                    if (name.len < 2 or (name[0] != 'f' and name[0] != 'v')) return x.fail("the modifier 'v' needs a register for vectors", .{});
                    try x.print("%v{s}", .{name[1..]});
                },
                else => return x.fail("a register has no modifier '{c}'", .{m}),
            },
            .mem => |mem| {
                if (mem.base.len == 0 or mem.symbol.len > 0) return x.fail("this address is not supported", .{});
                switch (m) {
                    0 => if (mem.index.len > 0) try x.print("{d}(%{s},%{s})", .{ mem.disp, mem.index, mem.base }) else try x.print("{d}(%{s})", .{ mem.disp, mem.base }),
                    // The parts of an address, for an instruction with a length.
                    'O' => try x.print("{d}", .{mem.disp}),
                    // The second half of 16 bytes.
                    'N' => try x.print("{d}(%{s})", .{ mem.disp + 8, mem.base }),
                    'R' => try x.print("%{s}", .{mem.base}),
                    'S' => try x.print("{d}(%{s})", .{ mem.disp, mem.base }),
                    else => return x.fail("a place in memory has no modifier '{c}'", .{m}),
                }
            },
        }
    }

    // ---------------------------------------------------------------- LoongArch

    fn loongarchOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| switch (m) {
                0 => try x.print("{d}", .{v}),
                'z' => if (v == 0) try x.put("$zero") else return x.fail("the modifier 'z' needs a register or 0", .{}),
                'i' => try x.put("i"),
                else => return x.fail("a number has no modifier '{c}'", .{m}),
            },
            .symbol => |s| try x.symbol(s.name, s.addend),
            .reg => |name| switch (m) {
                0, 'z' => try x.put(name),
                'i' => {},
                // The register of LSX and of LASX whose first part it is.
                'w', 'u' => {
                    const n = @import("loongarch.sig").dwarf(name) orelse 0;
                    if (n < 32 or n > 63) return x.fail("the modifier '{c}' needs a register for floats", .{m});
                    try x.print("${c}r{d}", .{ @as(u8, if (m == 'w') 'v' else 'x'), n - 32 });
                },
                else => return x.fail("a register has no modifier '{c}'", .{m}),
            },
            .mem => |mem| {
                if (m != 0 or mem.index.len > 0 or mem.base.len == 0 or mem.symbol.len > 0) return x.fail("this address is not supported", .{});
                try x.print("{s}, {d}", .{ mem.base, mem.disp });
            },
        }
    }

    // ------------------------------------------------------------------ 68020

    /// c: a number or an address without `#`. R: the register after this one, or the place
    /// four bytes on.
    fn m68kOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| switch (m) {
                0 => try x.print("#{d}", .{v}),
                'c' => try x.print("{d}", .{v}),
                else => return x.fail("a number has no modifier '{c}'", .{m}),
            },
            .symbol => |s| switch (m) {
                0, 'c', 'a' => {
                    if (m == 0) try x.put("#");
                    try x.symbol(s.name, s.addend);
                },
                else => return x.fail("an address has no modifier '{c}'", .{m}),
            },
            .reg => |name| {
                const n = @import("m68k.sig").register(name) orelse return x.fail("'{s}' is not a register", .{name});
                switch (m) {
                    0 => try x.print("%{s}", .{name}),
                    'R' => {
                        if (n & 7 == 7) return x.fail("there is no register after '{s}'", .{name});
                        try x.print("%{s}{d}", .{ @as([]const u8, if (n < 8) "d" else if (n < 16) "a" else "fp"), (n & 7) + 1 });
                    },
                    // The address that is in it.
                    'a' => try x.print("(%{s})", .{name}),
                    else => return x.fail("a register has no modifier '{c}'", .{m}),
                }
            },
            .mem => |mem| {
                if (m != 0 and m != 'R') return x.fail("a place in memory has no modifier '{c}'", .{m});
                const disp = mem.disp + @as(i64, if (m == 'R') 4 else 0);
                try x.put("(");
                if (mem.symbol.len > 0) try x.symbol(mem.symbol, disp) else try x.print("{d}", .{disp});
                if (mem.base.len > 0) try x.print(",%{s}", .{mem.base});
                if (mem.index.len > 0) try x.print(",%{s}.l*{d}", .{ mem.index, mem.scale });
                try x.put(")");
            },
        }
    }

    // ------------------------------------------------------------------- AVR

    /// A register is the number of a local: `local.get %1`.
    fn wasmOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        if (m != 0) return x.fail("unknown modifier '{c}'", .{m});
        switch (q.value) {
            .label => return x.fail("a jump out of the assembly is not possible", .{}),
            .imm => |v| try x.print("{d}", .{v}),
            .symbol => |s| try x.symbol(s.name, s.addend),
            .reg => |name| try x.put(name),
            .mem => return x.fail("an operand in memory has no spelling", .{}),
        }
    }

    /// A, B, C, D and so on: a byte of the operand, the first one the lowest. a: as X, Y or Z.
    /// r: only the number.
    fn avrOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        const reg_ = @import("avr.sig").register;
        const at: ?u8 = if (m == 0) 0 else if (m >= 'A' and m <= 'H') m - 'A' else null;
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| if (m == 0) try x.print("{d}", .{v}) else return x.fail("a number has no modifier '{c}'", .{m}),
            .symbol => |s| switch (m) {
                0, 'x' => try x.symbol(s.name, s.addend),
                else => return x.fail("an address has no modifier '{c}'", .{m}),
            },
            .reg => |name| {
                const n = reg_(name) orelse @import("avr.sig").pointer(name) orelse return x.fail("'{s}' is not a register", .{name});
                if (at) |k| {
                    if (@as(u32, n) + k > 31) return x.fail("the register has no byte '{c}'", .{m});
                    return x.print("r{d}", .{n + k});
                }
                switch (m) {
                    'a' => try x.put(switch (n) {
                        26 => "X",
                        28 => "Y",
                        30 => "Z",
                        else => return x.fail("'{s}' is no pointer", .{name}),
                    }),
                    'r' => try x.print("{d}", .{n}),
                    else => return x.fail("a register has no modifier '{c}'", .{m}),
                }
            },
            .mem => |mem| {
                const k = at orelse return x.fail("a place in memory has no modifier '{c}'", .{m});
                if (mem.index.len > 0) return x.fail("this address is not supported", .{});
                if (mem.base.len == 0) return if (mem.symbol.len > 0) x.symbol(mem.symbol, mem.disp + k) else x.print("{d}", .{mem.disp + k});
                if (mem.symbol.len > 0) return x.fail("this address is not supported", .{});
                const n = reg_(mem.base) orelse @import("avr.sig").pointer(mem.base) orelse 0;
                const d = mem.disp + k;
                switch (n) {
                    26 => if (d == 0) try x.put("X") else return x.fail("X has no distance", .{}),
                    28, 30 => {
                        try x.put(if (n == 28) "Y" else "Z");
                        if (d != 0) try x.print("+{d}", .{d});
                    },
                    else => return x.fail("'{s}' is no pointer", .{mem.base}),
                }
            },
        }
    }

    // ------------------------------------------------------------------- BPF

    /// w: the lower half of a register. A place in memory is `(r1 + 8)`.
    fn bpfOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        const number = @import("bpf.sig").register;
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| if (m == 0) try x.print("{d}", .{v}) else return x.fail("a number has no modifier '{c}'", .{m}),
            .symbol => |s| if (m == 0) try x.symbol(s.name, s.addend) else return x.fail("an address has no modifier '{c}'", .{m}),
            .reg => |name| {
                const n = number(name) orelse return x.fail("'{s}' is not a register", .{name});
                switch (m) {
                    0 => try x.put(name),
                    'w' => try x.print("w{d}", .{n}),
                    else => return x.fail("a register has no modifier '{c}'", .{m}),
                }
            },
            .mem => |mem| {
                if (m != 0) return x.fail("a place in memory has no modifier '{c}'", .{m});
                if (mem.index.len > 0 or mem.symbol.len > 0 or number(mem.base) == null) return x.fail("this address is not supported", .{});
                try x.print("({s} {c} {d})", .{ mem.base, @as(u8, if (mem.disp < 0) '-' else '+'), @abs(mem.disp) });
            },
        }
    }

    // --------------------------------------------------------------- PowerPC

    fn ppcOperand(x: *Expander, q: *const Operand, m: u8) Error!void {
        switch (q.value) {
            .label => |name| try x.put(name),
            .imm => |v| switch (m) {
                0 => try x.print("{d}", .{v}),
                // `add%I2`: with a constant.
                'I' => try x.put("i"),
                'n' => try x.print("{d}", .{0 -% v}),
                else => return x.fail("a number has no modifier '{c}'", .{m}),
            },
            .symbol => |s| try x.symbol(s.name, s.addend),
            // A number alone, or `v5`: a register for vectors, which is one of the upper half of VSX's.
            .reg => |name| switch (m) {
                0 => try x.put(if (name.len > 1 and name[0] == 'v') name[1..] else name),
                'x' => {
                    const v = name.len > 1 and name[0] == 'v';
                    const n = @import("powerpc.sig").register(name) orelse (std.fmt.parseInt(u32, name[@intFromBool(v)..], 10) catch return x.fail("the modifier 'x' needs a register", .{}));
                    try x.print("{d}", .{(n & 31) + @as(u32, if (v) 32 else 0)});
                },
                'I' => {},
                // The second one of a pair.
                'L' => {
                    // A name, or a number alone.
                    const n = @import("powerpc.sig").register(name) orelse (std.fmt.parseInt(u32, name, 10) catch return x.fail("the modifier 'L' needs a register", .{}));
                    if (n >= 31) return x.fail("the modifier 'L' needs a register", .{});
                    try x.print("{d}", .{n + 1});
                },
                else => return x.fail("a register has no modifier '{c}'", .{m}),
            },
            .mem => |mem| {
                if (mem.base.len == 0 or mem.symbol.len > 0) return x.fail("this address is not supported", .{});
                switch (m) {
                    0 => if (mem.index.len > 0) return x.fail("an index needs an instruction of its own", .{}) else try x.print("{d}({s})", .{ mem.disp, mem.base }),
                    // The second word.
                    'L' => if (mem.index.len > 0) return x.fail("an index needs an instruction of its own", .{}) else try x.print("{d}({s})", .{ mem.disp + 4, mem.base }),
                    'y' => if (mem.index.len > 0) try x.print("{s},{s}", .{ mem.base, mem.index }) else if (mem.disp == 0) try x.print("0,{s}", .{mem.base}) else return x.fail("this address is not supported", .{}),
                    // `lwz%U1%X1`: with update, with an index.
                    'U' => {},
                    'X' => if (mem.index.len > 0) try x.put("x"),
                    else => return x.fail("a place in memory has no modifier '{c}'", .{m}),
                }
            },
        }
    }
};

pub const X86Reg = struct {
    family: enum { general, vector, other },
    num: u8 = 0,
    size: u8 = 0,
    name: []const u8 = "",

    /// `width` 0: bits 8 to 15.
    pub fn text(r: *const X86Reg, width: u8, long: bool, buf: *[8]u8) ?[]const u8 {
        switch (r.family) {
            .other => return r.name,
            .vector => {
                const c: u8 = if (width <= 16) 'x' else if (width <= 32) 'y' else 'z';
                return std.fmt.bufPrint(buf, "{c}mm{d}", .{ c, r.num }) catch null;
            },
            .general => {},
        }
        if (width == 8 and !long) return null;
        const w: u8 = if (width == 3) 4 else if (width > 4 and width < 8) 8 else width;
        if (r.num >= 8) {
            const suffix: []const u8 = switch (w) {
                1 => "b",
                2 => "w",
                4 => "d",
                8 => "",
                else => return null,
            };
            return std.fmt.bufPrint(buf, "r{d}{s}", .{ r.num, suffix }) catch null;
        }
        const base = legacy[r.num];
        switch (w) {
            0 => {
                if (r.num >= 4) return null;
                return std.fmt.bufPrint(buf, "{c}h", .{base[0]}) catch null;
            },
            1 => {
                if (r.num < 4) return std.fmt.bufPrint(buf, "{c}l", .{base[0]}) catch null;
                return if (long) std.fmt.bufPrint(buf, "{s}l", .{base}) catch null else null;
            },
            2 => return base,
            4 => return std.fmt.bufPrint(buf, "e{s}", .{base}) catch null,
            8 => return std.fmt.bufPrint(buf, "r{s}", .{base}) catch null,
            else => return null,
        }
    }
};
const legacy = [8][]const u8{ "ax", "cx", "dx", "bx", "sp", "bp", "si", "di" };

pub fn x86Reg(name: []const u8) ?X86Reg {
    if (name.len < 2) return null;
    if (name.len > 3 and eql(u8, name[1..3], "mm") and (name[0] == 'x' or name[0] == 'y' or name[0] == 'z')) {
        const n = std.fmt.parseInt(u8, name[3..], 10) catch return null;
        if (n > 31) return null;
        return .{ .family = .vector, .num = n, .size = if (name[0] == 'x') 16 else if (name[0] == 'y') 32 else 64 };
    }
    for (legacy, 0..) |x, i| {
        const n: u8 = @intCast(i);
        if (eql(u8, name, x)) return .{ .family = .general, .num = n, .size = 2 };
        if (name.len == 3 and eql(u8, name[1..], x) and (name[0] == 'r' or name[0] == 'e')) return .{ .family = .general, .num = n, .size = if (name[0] == 'r') 8 else 4 };
        if (n < 4 and name.len == 2 and name[0] == x[0] and name[1] == 'l') return .{ .family = .general, .num = n, .size = 1 };
        if (n >= 4 and name.len == 3 and eql(u8, name[0..2], x) and name[2] == 'l') return .{ .family = .general, .num = n, .size = 1 };
    }
    if (name[0] == 'r' and name[1] >= '0' and name[1] <= '9') {
        const last = name[name.len - 1];
        const size: u8 = switch (last) {
            'b' => 1,
            'w' => 2,
            'd' => 4,
            else => 8,
        };
        const n = std.fmt.parseInt(u8, name[1 .. name.len - @intFromBool(size != 8)], 10) catch return null;
        if (n < 8 or n > 31) return null;
        return .{ .family = .general, .num = n, .size = size };
    }
    const others = [_][]const u8{
        "ah", "bh", "ch", "dh", "st", "cs", "ds", "es", "fs", "gs", "ss", "rip", "eip",
    };
    for (others) |x| if (eql(u8, x, name)) return .{ .family = .other, .name = name };
    const starts = [_][]const u8{ "mm", "st(", "k", "cr", "dr", "db", "tr" };
    for (starts) |x| if (std.mem.startsWith(u8, name, x) and name.len > x.len and name[x.len] >= '0' and name[x.len] <= '9') return .{ .family = .other, .name = name };
    return null;
}

const testing = std.testing;
fn expectText(want: []const u8, template: []const u8, operands: []const Operand, o: Options) !void {
    var buf: [512]u8 = undefined;
    var diag: Diag = .{};
    const got = expand(template, operands, o, &buf, &diag) catch |err| {
        std.debug.print("{s}\n", .{diag.message()});
        return err;
    };
    try testing.expectEqualStrings(want, got);
}

test "operands of x86" {
    const elf: types.Target = .{ .arch = .x86_64, .format = .elf };
    const ops = [_]Operand{
        .{ .name = "a", .value = .{ .reg = "rax" }, .size = 4 },
        .{ .name = "m", .value = .{ .mem = .{ .base = "rbx", .disp = -8 } }, .size = 8 },
        .{ .value = .{ .imm = 5 } },
        .{ .value = .{ .symbol = .{ .name = "f", .addend = 4 } } },
        .{ .value = .{ .reg = "xmm3" }, .size = 16 },
        .{ .value = .{ .label = ".L7" } },
        .{ .value = .{ .reg = "r9" }, .size = 1 },
    };
    try expectText("movl $5, %eax", "movl %2, %0", &ops, .{ .target = elf });
    try expectText("mov %al, %ah; mov %ax, %rax", "mov %b0, %h0; mov %w0, %q0", &ops, .{ .target = elf });
    try expectText("movq -8(%rbx), %r9; add $f+4, (%rbx)", "movq %[m], %q6; add %3, %H1", &ops, .{ .target = elf });
    try expectText("call f+4; jmp .L7; vmovaps %ymm3, (%rax)", "call %P3; jmp %l5; vmovaps %t4, %a0", &ops, .{ .target = elf });
    try expectText("a 12 % {|}", "{a|b} %= %% %{%|%}", &ops, .{ .target = elf, .unique = 12 });
    try expectText("mov eax, qword ptr [rbx-8]", "{movq %1, %0|mov %0, %1}", &ops, .{ .target = elf, .intel = true });
    try expectText("mov %ax, {x|y} %", "mov %[a:w], {x|y} %%", &ops, .{ .target = elf, .style = .sig });
    var buf: [64]u8 = undefined;
    var diag: Diag = .{};
    try testing.expectError(error.Invalid, expand("%9", &ops, .{ .target = elf }, &buf, &diag));
    try testing.expectError(error.Invalid, expand("%[b]", &ops, .{ .target = elf }, &buf, &diag));
    try testing.expectError(error.NoSpace, expand("movl %0, %0", &ops, .{ .target = elf }, buf[0..4], &diag));
}

test "operands of ARM64" {
    const elf: types.Target = .{ .arch = .aarch64, .format = .elf };
    const ops = [_]Operand{
        .{ .value = .{ .reg = "x3" }, .size = 4 },
        .{ .value = .{ .reg = "v7" }, .size = 8 },
        .{ .value = .{ .mem = .{ .base = "x1", .disp = 16 } } },
        .{ .value = .{ .imm = 0 } },
    };
    try expectText("mov w3, x3", "mov %w0, %0", &ops, .{ .target = elf });
    try expectText("fmov d7, xzr; ldr q7, [x1, #16]; mov v7.16b, #0", "fmov %d1, %x3; ldr %q1, %2; mov %1.16b, #%3", &ops, .{ .target = elf });
}

test "values in two registers" {
    const Case = struct { types.Arch, []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ .aarch64, "x4", "ldp %0, %H0", "ldp x4, x5" },
        .{ .arm, "r4", "ldrd %Q0, %R0, %H0", "ldrd r4, r5, r5" },
        .{ .riscv32, "x10", "lw %0; lw %N0", "lw x10; lw x11" },
        .{ .mips, "$4", "%0 %D0 %L0 %M0", "$4 $5 $5 $4" },
        .{ .mipsel, "$4", "%0 %D0 %L0 %M0", "$4 $5 $4 $5" },
        .{ .powerpc, "4", "lwz %L0", "lwz 5" },
        .{ .powerpc64le, "v4", "vor %0; xxlor %x0", "vor 4; xxlor 36" },
        .{ .powerpc64le, "4", "fmr %0; xxlor %x0", "fmr 4; xxlor 4" },
        .{ .s390x, "r4", "mlgr %0,%N0", "mlgr %r4,%r5" },
        .{ .sparc, "o0", "%H0 %L0 %R0", "%o0 %o1 %o1" },
        .{ .m68k, "d2", "%0:%R0", "%d2:%d3" },
        // The same register for a float and for a vector.
        .{ .aarch64, "v4", "%z0.s %q0", "z4.s q4" },
        .{ .loongarch64, "$f4", "%0 %w0 %u0", "$f4 $vr4 $xr4" },
        .{ .mips64el, "$f4", "%0 %w0", "$f4 $w4" },
        .{ .s390x, "f4", "%0 %v0", "%f4 %v4" },
        .{ .s390x, "v20", "%0 %v0", "%v20 %v20" },
        .{ .x86_64, "zmm20", "%x0 %t0 %g0", "%xmm20 %ymm20 %zmm20" },
        .{ .x86_64, "k3", "%{%0%}", "{%k3}" },
    }) |c| try expectText(c[3], c[2], &.{.{ .value = .{ .reg = c[1] }, .size = 8 }}, .{ .target = .{ .arch = c[0], .format = .elf } });
}

test "assembled in place" {
    const elf: types.Target = .{ .arch = .x86_64, .format = .elf };
    var mem: [1 << 18]u8 align(16) = undefined;
    var diag: Diag = .{};
    const ops = [_]Operand{
        .{ .name = "r", .value = .{ .reg = "rcx" }, .size = 8 },
        .{ .name = "l", .value = .{ .label = ".Lout" } },
    };
    const out = try assembleInline("incq %[r]\njz %l[l]", &ops, .{ .target = elf }, &mem, &diag);
    try testing.expectEqualSlices(u8, &.{ 0x48, 0xff, 0xc1, 0x0f, 0x84, 0, 0, 0, 0 }, out.sections[0].bytes);
    try testing.expectEqual(@as(usize, 1), out.relocs.len);
    try testing.expectEqual(@as(i64, -4), out.relocs[0].addend);
    try testing.expectEqual(types.Place.undefined, out.symbols[out.relocs[0].target.symbol].place);
}
