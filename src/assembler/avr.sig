//! Instructions of AVR in the spelling of avr-gcc and LLVM. The words themselves come from
//! ../opt/avr_asm.sig.
//!
//! `.` as the target of a short jump is the next instruction, as `rjmp .+2` has it everywhere;
//! in other expressions it is this one.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const words = @import("opt").avr_asm;

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Mod = core.Mod;
const none = types.none;
const eql = std.mem.eql;

/// The operators that stand around an expression: name, plain, with a minus inside.
const operators = [_]struct { []const u8, Mod, Mod }{
    .{ "lo8", .b_lo8, .b_lo8n },          .{ "hi8", .b_hi8, .b_hi8n },
    .{ "hh8", .b_hh8, .b_hh8n },          .{ "hlo8", .b_hh8, .b_hh8n },
    .{ "hhi8", .b_hhi8, .b_hhi8n },       .{ "pm_lo8", .b_pm_lo8, .b_pm_lo8n },
    .{ "pm_hi8", .b_pm_hi8, .b_pm_hi8n }, .{ "pm_hh8", .b_pm_hh8, .b_pm_hh8n },
    .{ "pm", .b_pm, .none },              .{ "gs", .b_gs, .none },
};

/// `lo8(x)`, `hi8(-(x))`, `lo8(gs(x))`: null when `w` is no such operator. The lexer stands before
/// the parenthesis.
pub fn operator(a: *Asm, l: *Lex, w: []const u8) Error!?u32 {
    if (l.peek() != '(') return null;
    const o = for (&operators) |*o| {
        if (std.ascii.eqlIgnoreCase(o[0], w)) break o;
    } else return null;
    if (a.expr_depth >= 200) return a.fail("the expression is nested too deeply", .{});
    a.expr_depth += 1;
    defer a.expr_depth -= 1;
    l.i += 1;
    var mod = o[1];
    var e: u32 = none;
    const start = l.i;
    if (o[2] != .none and l.eat('-') and l.peek() == '(') {
        const x = try a.unary(l);
        if (a.constOf(x) == null and l.peek() == ')') {
            e = x;
            mod = o[2];
        }
    }
    if (e == none) {
        l.i = start;
        e = try a.expr(l);
    }
    if (!l.eat(')')) return a.fail("missing ')'", .{});
    // lo8(pm(x)), hi8(gs(x))
    const n = a.nodes.at(e).*;
    if (n.op == .wrap) {
        const m: Mod = switch (n.mod) {
            .b_pm => switch (mod) {
                .b_lo8 => .b_pm_lo8,
                .b_hi8 => .b_pm_hi8,
                .b_hh8 => .b_pm_hh8,
                .b_lo8n => .b_pm_lo8n,
                .b_hi8n => .b_pm_hi8n,
                .b_hh8n => .b_pm_hh8n,
                else => .none,
            },
            .b_gs => switch (mod) {
                .b_lo8 => .b_gs_lo8,
                .b_hi8 => .b_gs_hi8,
                else => .none,
            },
            else => .none,
        };
        if (m == .none) return a.fail("'{s}' cannot stand around this operator", .{w});
        return try a.node(.{ .op = .wrap, .a = n.a, .mod = m });
    }
    if (a.constOf(e)) |v| return try a.constant(piece(mod, v));
    return try a.node(.{ .op = .wrap, .a = e, .mod = mod });
}
/// What an operator makes of a number.
pub fn piece(mod: Mod, v: i64) i64 {
    const n = 0 -% v;
    return switch (mod) {
        .b_lo8 => v & 0xff,
        .b_hi8 => (v >> 8) & 0xff,
        .b_hh8 => (v >> 16) & 0xff,
        .b_hhi8 => (v >> 24) & 0xff,
        .b_lo8n => n & 0xff,
        .b_hi8n => (n >> 8) & 0xff,
        .b_hh8n => (n >> 16) & 0xff,
        .b_hhi8n => (n >> 24) & 0xff,
        .b_pm_lo8, .b_gs_lo8 => (v >> 1) & 0xff,
        .b_pm_hi8, .b_gs_hi8 => (v >> 9) & 0xff,
        .b_pm_hh8 => (v >> 17) & 0xff,
        .b_pm_lo8n => (n >> 1) & 0xff,
        .b_pm_hi8n => (n >> 9) & 0xff,
        .b_pm_hh8n => (n >> 17) & 0xff,
        .b_pm, .b_gs => v >> 1,
        else => v,
    };
}

/// r0 to r31, and the two that avr-gcc names.
pub fn register(w: []const u8) ?u8 {
    if (w.len >= 2 and w.len <= 3 and (w[0] == 'r' or w[0] == 'R')) {
        if (w.len == 3 and w[1] == '0') return null;
        const n = std.fmt.parseInt(u8, w[1..], 10) catch return null;
        return if (n < 32) n else null;
    }
    if (w.len == 2) {
        const base: u8 = switch (w[0]) {
            'x', 'X' => 26,
            'y', 'Y' => 28,
            'z', 'Z' => 30,
            else => return null,
        };
        return switch (w[1]) {
            'l', 'L' => base,
            'h', 'H' => base + 1,
            else => null,
        };
    }
    if (eql(u8, w, "__tmp_reg__")) return 0;
    if (eql(u8, w, "__zero_reg__")) return 1;
    return null;
}
/// X, Y or Z.
pub fn pointer(w: []const u8) ?u8 {
    if (w.len != 1) return null;
    return switch (w[0]) {
        'x', 'X' => words.x,
        'y', 'Y' => words.y,
        'z', 'Z' => words.z,
        else => null,
    };
}
/// The number DWARF has for it.
pub fn dwarf(w: []const u8) ?u32 {
    if (std.ascii.eqlIgnoreCase(w, "sp")) return 32;
    if (std.ascii.eqlIgnoreCase(w, "pc")) return 36;
    return if (register(w) orelse pointer(w)) |n| n else null;
}
const places = [_]struct { []const u8, u8 }{
    .{ "__SREG__", words.io.sreg },   .{ "__SP_H__", words.io.sph },   .{ "__SP_L__", words.io.spl },
    .{ "__RAMPZ__", words.io.rampz }, .{ "__EIND__", words.io.eind },
};

/// The shape of the operands.
const F = enum {
    two, // d,r
    same, // d, which stands for d,d
    high, // d,k
    one,
    pair, // movw
    word, // adiw
    fixed,
    io_in, // d,k
    io_out, // k,r
    io_bit, // k,b
    bit, // d,b
    status, // b
    branch_b, // b,label
    rel,
    abs,
    swap_z, // Z,d
    des,
};
const Entry = struct { []const u8, words.Op, F };
const table = [_]Entry{
    .{ "add", .add, .two },       .{ "adc", .adc, .two },         .{ "sub", .sub, .two },       .{ "sbc", .sbc, .two },
    .{ "and", .@"and", .two },    .{ "or", .@"or", .two },        .{ "eor", .eor, .two },       .{ "mov", .mov, .two },
    .{ "cp", .cp, .two },         .{ "cpc", .cpc, .two },         .{ "cpse", .cpse, .two },     .{ "mul", .mul, .two },
    .{ "muls", .muls, .two },     .{ "mulsu", .mulsu, .two },     .{ "fmul", .fmul, .two },     .{ "fmuls", .fmuls, .two },
    .{ "fmulsu", .fmulsu, .two }, .{ "lsl", .add, .same },        .{ "rol", .adc, .same },      .{ "tst", .@"and", .same },
    .{ "clr", .eor, .same },      .{ "cpi", .cpi, .high },        .{ "sbci", .sbci, .high },    .{ "subi", .subi, .high },
    .{ "ori", .ori, .high },      .{ "sbr", .ori, .high },        .{ "andi", .andi, .high },    .{ "ldi", .ldi, .high },
    .{ "com", .com, .one },       .{ "neg", .neg, .one },         .{ "swap", .swap, .one },     .{ "inc", .inc, .one },
    .{ "asr", .asr, .one },       .{ "lsr", .lsr, .one },         .{ "ror", .ror, .one },       .{ "dec", .dec, .one },
    .{ "push", .push, .one },     .{ "pop", .pop, .one },         .{ "movw", .movw, .pair },    .{ "adiw", .adiw, .word },
    .{ "sbiw", .sbiw, .word },    .{ "in", .in, .io_in },         .{ "out", .out, .io_out },    .{ "cbi", .cbi, .io_bit },
    .{ "sbi", .sbi, .io_bit },    .{ "sbic", .sbic, .io_bit },    .{ "sbis", .sbis, .io_bit },  .{ "bld", .bld, .bit },
    .{ "bst", .bst, .bit },       .{ "sbrc", .sbrc, .bit },       .{ "sbrs", .sbrs, .bit },     .{ "bset", .bset, .status },
    .{ "bclr", .bclr, .status },  .{ "brbs", .brbs, .branch_b },  .{ "brbc", .brbc, .branch_b }, .{ "rjmp", .rjmp, .rel },
    .{ "rcall", .rcall, .rel },   .{ "jmp", .jmp, .abs },         .{ "call", .call, .abs },     .{ "xch", .xch, .swap_z },
    .{ "las", .las, .swap_z },    .{ "lac", .lac, .swap_z },      .{ "lat", .lat, .swap_z },    .{ "des", .des, .des },
    .{ "ijmp", .ijmp, .fixed },   .{ "eijmp", .eijmp, .fixed },   .{ "icall", .icall, .fixed }, .{ "eicall", .eicall, .fixed },
    .{ "ret", .ret, .fixed },     .{ "reti", .reti, .fixed },     .{ "sleep", .sleep, .fixed }, .{ "break", .@"break", .fixed },
    .{ "wdr", .wdr, .fixed },     .{ "nop", .nop, .fixed },
};
/// The jumps that ask one bit of the status, with the bit and whether it must be set.
const jumps = [_]struct { []const u8, u8, bool }{
    .{ "brcs", 0, true },  .{ "brlo", 0, true },  .{ "breq", 1, true },  .{ "brmi", 2, true },
    .{ "brvs", 3, true },  .{ "brlt", 4, true },  .{ "brhs", 5, true },  .{ "brts", 6, true },
    .{ "brie", 7, true },  .{ "brcc", 0, false }, .{ "brsh", 0, false }, .{ "brne", 1, false },
    .{ "brpl", 2, false }, .{ "brvc", 3, false }, .{ "brge", 4, false }, .{ "brhc", 5, false },
    .{ "brtc", 6, false }, .{ "brid", 7, false },
};
/// sec, clc: the letter of the bit.
const status_bits = "cznvshti";

const Inst = struct {
    a: *Asm,
    l: *Lex,

    fn comma(i: *Inst) Error!void {
        if (!i.l.eat(',')) return i.a.fail("an operand is missing", .{});
    }
    fn reg(i: *Inst) Error!u8 {
        const save = i.l.i;
        const w = i.l.word();
        if (register(w)) |n| return n;
        i.l.i = save;
        // A number, or a name for one.
        const v = try i.a.absolute(i.l);
        if (v < 0 or v > 31) return i.a.fail("there is no register {d}", .{v});
        return @intCast(v);
    }
    /// r24, r25:r24, Z
    fn pairOf(i: *Inst) Error!u8 {
        const save = i.l.i;
        if (pointer(i.l.word())) |n| return n;
        i.l.i = save;
        const n = try i.reg();
        if (!i.l.eat(':')) return n;
        const low = try i.reg();
        if (n != low + 1) return i.a.fail("r{d}:r{d} is no pair", .{ n, low });
        return low;
    }
    fn small(i: *Inst, most: i64) Error!i32 {
        const v = try i.a.absolute(i.l);
        if (v < 0 or v > most) return i.a.fail("{d} is not between 0 and {d}", .{ v, most });
        return @intCast(v);
    }
    fn put(i: *Inst, m: words.M) Error!void {
        const w = words.encode(m) catch return i.a.fail("'{s}' cannot have these operands", .{@tagName(m.op)});
        for (w.slice()) |x| try i.a.int(x, 2);
    }
    /// An expression that the instruction takes now or after the addresses are known.
    fn with(i: *Inst, m0: words.M, kind: Fix, least: i64, most: i64) Error!void {
        const e = try i.a.expr(i.l);
        return i.value(m0, kind, least, most, e);
    }
    fn value(i: *Inst, m0: words.M, kind: Fix, least: i64, most: i64, e: u32) Error!void {
        var m = m0;
        const v = try i.a.eval(e);
        if (v.isConst()) {
            if (v.off < least or v.off > most) return i.a.fail("{d} is not between {d} and {d}", .{ v.off, least, most });
            m.k = @intCast(v.off);
            return i.put(m);
        }
        try i.put(m);
        // The last word is the one with the number: the only one, or the address.
        try i.a.fixup(kind, 2, e, 0, 0);
    }
    /// The place of `in` and `out`.
    fn place(i: *Inst, m: words.M, most: u8) Error!void {
        const save = i.l.i;
        const w = i.l.word();
        for (&places) |*p| if (eql(u8, p[0], w) and i.a.lookup(w) == null) {
            var n = m;
            n.k = p[1];
            return i.put(n);
        };
        i.l.i = save;
        return i.with(m, if (most == 31) .b_port5 else .b_port6, 0, most);
    }
    fn target(i: *Inst, m: words.M, kind: Fix) Error!void {
        const next = i.l.peek() == '.' and !core.isIdent(i.l.at(1));
        const e = try i.a.expr(i.l);
        const v = try i.a.eval(e);
        // A number is the distance from the next instruction.
        if (v.isConst()) {
            if (v.off & 1 != 0) return i.a.fail("the distance {d} is not even", .{v.off});
            var n = m;
            n.k = std.math.cast(i32, v.off >> 1) orelse return i.a.fail("the target is too far away", .{});
            return i.put(n);
        }
        try i.put(m);
        try i.a.fixup(kind, 2, e, if (next) 2 else 0, 0);
    }
    /// X, X+, -X, Y+5: the instruction for a load of `d`, or a store.
    fn memory(i: *Inst, store: bool) Error!words.M {
        const l = i.l;
        const less = l.eat('-');
        const w = l.word();
        const p = pointer(w) orelse return i.a.fail("'{s}' is not X, Y or Z", .{w});
        if (less) return .{ .op = if (store) .st_dec else .ld_dec, .r = p };
        if (l.peek() == '+') {
            const c = blk: {
                const save = l.i;
                l.i += 1;
                const c = l.peek();
                if (c != 0 and c != ',') l.i = save;
                break :blk c;
            };
            if (c == 0 or c == ',') return .{ .op = if (store) .st_inc else .ld_inc, .r = p };
        }
        if (p == words.x) return .{ .op = if (store) .st_x else .ld_x, .r = p };
        return .{ .op = if (store) .std else .ldd, .r = p };
    }
};

pub fn instruction(a: *Asm, name: []const u8, l: *Lex) Error!void {
    var buf: [8]u8 = undefined;
    if (name.len > buf.len) return a.unsupported("unknown instruction '{s}'", .{name});
    _ = std.ascii.lowerString(buf[0..name.len], name);
    const w = buf[0..name.len];
    var i: Inst = .{ .a = a, .l = l };
    for (&table) |*t| if (eql(u8, t[0], w)) return one(&i, t[1], t[2]);
    for (&jumps) |*j| if (eql(u8, j[0], w)) return i.target(.{ .op = if (j[2]) .brbs else .brbc, .r = j[1] }, .b_7);
    if (w.len == 3 and (w[0] == 's' or w[0] == 'c') and w[1] == (if (w[0] == 's') @as(u8, 'e') else 'l')) {
        if (std.mem.indexOfScalar(u8, status_bits, w[2])) |b| return i.put(.{ .op = if (w[0] == 's') .bset else .bclr, .r = @intCast(b) });
    }
    if (eql(u8, w, "ser")) return i.put(.{ .op = .ldi, .d = try i.reg(), .k = 255 });
    if (eql(u8, w, "cbr")) {
        const d = try i.reg();
        try i.comma();
        return i.put(.{ .op = .andi, .d = d, .k = 255 - try i.small(255) });
    }
    const load = eql(u8, w, "ld") or eql(u8, w, "ldd");
    if (load or eql(u8, w, "st") or eql(u8, w, "std")) {
        var d: u8 = 0;
        if (load) {
            d = try i.reg();
            try i.comma();
        }
        var m = try i.memory(!load);
        // Y+q: the distance may be a symbol's.
        var e: u32 = none;
        if (l.peek() == '+') {
            if (m.op != .ldd and m.op != .std) return a.fail("X has no distance", .{});
            l.i += 1;
            e = try a.expr(l);
        }
        if (!load) {
            try i.comma();
            d = try i.reg();
        }
        m.d = d;
        if ((m.op == .ld_inc or m.op == .ld_dec or m.op == .st_inc or m.op == .st_dec) and (d == m.r or d == m.r + 1))
            return a.fail("the result is undefined: r{d} is a part of the address", .{d});
        return if (e == none) i.put(m) else i.value(m, .b_6, 0, 63, e);
    }
    if (eql(u8, w, "lds")) {
        const d = try i.reg();
        try i.comma();
        return i.with(.{ .op = .lds, .d = d }, .b_16, 0, 0xffff);
    }
    if (eql(u8, w, "sts")) {
        const e = try a.expr(l);
        try i.comma();
        return i.value(.{ .op = .sts, .d = try i.reg() }, .b_16, 0, 0xffff, e);
    }
    const far = eql(u8, w, "elpm");
    if (far or eql(u8, w, "lpm")) {
        if (l.done()) return i.put(.{ .op = if (far) .elpm_r0 else .lpm_r0 });
        const d = try i.reg();
        try i.comma();
        if ((pointer(l.word()) orelse 0) != words.z) return a.fail("only Z can be the address", .{});
        const inc = l.eat('+');
        if (inc and d >= words.z) return a.fail("the result is undefined: r{d} is a part of the address", .{d});
        return i.put(.{ .op = if (far) (if (inc) .elpm_inc else .elpm) else if (inc) .lpm_inc else .lpm, .d = d });
    }
    if (eql(u8, w, "spm")) {
        if (l.done()) return i.put(.{ .op = .spm });
        if ((pointer(l.word()) orelse 0) != words.z or !l.eat('+')) return a.fail("only Z+ can be the address", .{});
        return i.put(.{ .op = .spm_inc });
    }
    return a.unsupported("unknown instruction '{s}'", .{name});
}

fn one(i: *Inst, op: words.Op, f: F) Error!void {
    switch (f) {
        .fixed => return i.put(.{ .op = op }),
        .two => {
            const d = try i.reg();
            try i.comma();
            return i.put(.{ .op = op, .d = d, .r = try i.reg() });
        },
        .same => {
            const d = try i.reg();
            return i.put(.{ .op = op, .d = d, .r = d });
        },
        .one => return i.put(.{ .op = op, .d = try i.reg() }),
        .high => {
            const d = try i.reg();
            try i.comma();
            return i.with(.{ .op = op, .d = d }, .b_ldi, -128, 255);
        },
        .pair => {
            const d = try i.pairOf();
            try i.comma();
            return i.put(.{ .op = op, .d = d, .r = try i.pairOf() });
        },
        .word => {
            const d = try i.pairOf();
            try i.comma();
            return i.with(.{ .op = op, .d = d }, .b_adiw, 0, 63);
        },
        .io_in => {
            const d = try i.reg();
            try i.comma();
            return i.place(.{ .op = op, .d = d }, 63);
        },
        .io_out => {
            // The place comes first, but the word needs the register too.
            const l = i.l;
            const start = l.i;
            var depth: u32 = 0;
            while (l.i < l.s.len and (l.s[l.i] != ',' or depth > 0)) : (l.i += 1) switch (l.s[l.i]) {
                '(' => depth += 1,
                ')' => depth -|= 1,
                else => {},
            };
            const end = l.i;
            try i.comma();
            const d = try i.reg();
            var first: Lex = .{ .s = l.s[0..end], .i = start };
            var j: Inst = .{ .a = i.a, .l = &first };
            try j.place(.{ .op = op, .d = d }, 63);
            if (!first.done()) return i.a.fail("unexpected '{s}'", .{first.rest()});
        },
        .io_bit => {
            const l = i.l;
            const e = try i.a.expr(l);
            try i.comma();
            const b = try i.small(7);
            return i.value(.{ .op = op, .r = @intCast(b) }, .b_port5, 0, 31, e);
        },
        .bit => {
            const d = try i.reg();
            try i.comma();
            return i.put(.{ .op = op, .d = d, .r = @intCast(try i.small(7)) });
        },
        .status => return i.put(.{ .op = op, .r = @intCast(try i.small(7)) }),
        .branch_b => {
            const b = try i.small(7);
            try i.comma();
            return i.target(.{ .op = op, .r = @intCast(b) }, .b_7);
        },
        .rel => return i.target(.{ .op = op }, .b_13),
        .abs => {
            const e = try i.a.expr(i.l);
            const v = try i.a.eval(e);
            if (v.isConst()) {
                if (v.off & 1 != 0 or v.off < 0 or v.off > 0x7f_ffff) return i.a.fail("{d} is no address of an instruction", .{v.off});
                return i.put(.{ .op = op, .k = @intCast(v.off >> 1) });
            }
            try i.put(.{ .op = op });
            return i.a.fixup(.b_call, 4, e, 0, 0);
        },
        .swap_z => {
            if ((pointer(i.l.word()) orelse 0) != words.z) return i.a.fail("only Z can be the address", .{});
            try i.comma();
            return i.put(.{ .op = op, .d = try i.reg() });
        },
        .des => return i.put(.{ .op = op, .k = try i.small(15) }),
    }
}

pub const Relocation = core.Asm.Relocation;
pub fn relocation(a: *Asm, kind: Fix, mod: Mod) Error!Relocation {
    const k: ?u32 = switch (kind) {
        .b_7 => if (mod == .none) 2 else null,
        .b_13 => if (mod == .none) 3 else null,
        .b_16 => if (mod == .none) 4 else null,
        .b_call => if (mod == .none) 18 else null,
        .b_6 => if (mod == .none) 20 else null,
        .b_adiw => if (mod == .none) 21 else null,
        .b_port6 => if (mod == .none) 34 else null,
        .b_port5 => if (mod == .none) 35 else null,
        .b_ldi => switch (mod) {
            .none => 19,
            .b_lo8 => 6,
            .b_hi8 => 7,
            .b_hh8 => 8,
            .b_lo8n => 9,
            .b_hi8n => 10,
            .b_hh8n => 11,
            .b_pm_lo8 => 12,
            .b_pm_hi8 => 13,
            .b_pm_hh8 => 14,
            .b_pm_lo8n => 15,
            .b_pm_hi8n => 16,
            .b_pm_hh8n => 17,
            .b_hhi8 => 22,
            .b_hhi8n => 23,
            .b_gs_lo8 => 24,
            .b_gs_hi8 => 25,
            else => null,
        },
        else => null,
    };
    return .{ .kind = k orelse return a.unsupported("there is no relocation for this value here", .{}) };
}
pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    const k: ?u32 = switch (kind) {
        .d8 => switch (mod) {
            .none => 26,
            .b_lo8 => 27,
            .b_hi8 => 28,
            .b_hh8 => 29,
            else => null,
        },
        .d16 => switch (mod) {
            .none => 4,
            .b_pm, .b_gs => 5,
            else => null,
        },
        .d32 => if (mod == .none) 1 else null,
        .p32 => if (mod == .none) 36 else null,
        else => null,
    };
    return k orelse a.unsupported("there is no relocation for this value", .{});
}

/// A number that turned out to be known; operators have been applied to it already.
pub fn patch(a: *Asm, f: *const Fixup, b: []u8, x: i64, _: Mod) Error!void {
    const w = std.mem.readInt(u16, b[0..2], .little);
    const u: u16 = @truncate(@as(u64, @bitCast(x)));
    const n: u16 = switch (f.kind) {
        .b_7, .b_13 => n: {
            const d = x - 2;
            if (d & 1 != 0) return a.fail("the target of this jump is not even", .{});
            const k = d >> 1;
            const bits: u6 = if (f.kind == .b_7) 7 else 12;
            if (!words.fits(k, bits)) return a.fail("the target of this jump is too far away", .{});
            const v: u16 = @truncate(@as(u64, @bitCast(k)));
            break :n if (f.kind == .b_7) w | ((v & 0x7f) << 3) else w | (v & 0xfff);
        },
        .b_16 => {
            if (x < -0x8000 or x > 0xffff) return a.fail("{d} does not fit in 16 bits", .{x});
            std.mem.writeInt(u16, b[0..2], u, .little);
            return;
        },
        .b_call => {
            if (x & 1 != 0 or x < 0 or x > 0x7f_ffff) return a.fail("{d} is no address of an instruction", .{x});
            const k: u32 = @intCast(x >> 1);
            const up: u16 = @intCast(k >> 16);
            std.mem.writeInt(u16, b[2..4], @truncate(k), .little);
            std.mem.writeInt(u16, b[0..2], w | ((up & 0x3e) << 3) | (up & 1), .little);
            return;
        },
        .b_6 => n: {
            if (x < 0 or x > 63) return a.fail("{d} is not between 0 and 63", .{x});
            break :n w | ((u & 0x20) << 8) | ((u & 0x18) << 7) | (u & 7);
        },
        .b_adiw => n: {
            if (x < 0 or x > 63) return a.fail("{d} is not between 0 and 63", .{x});
            break :n w | ((u & 0x30) << 2) | (u & 15);
        },
        .b_port6 => n: {
            if (x < 0 or x > 63) return a.fail("{d} is not between 0 and 63", .{x});
            break :n w | ((u & 0x30) << 5) | (u & 15);
        },
        .b_port5 => n: {
            if (x < 0 or x > 31) return a.fail("{d} is not between 0 and 31", .{x});
            break :n w | (u << 3);
        },
        .b_ldi => n: {
            if (x < -128 or x > 255) return a.fail("{d} does not fit in 8 bits", .{x});
            break :n w | ((u & 0xf0) << 4) | (u & 15);
        },
        else => return a.fail("the value cannot be put here", .{}),
    };
    std.mem.writeInt(u16, b[0..2], n, .little);
}

/// `.arch`: the family is a part of the file's flags.
pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    if (!eql(u8, w, ".arch")) return false;
    const n = l.word();
    a.flags = family(n) orelse return a.unsupported("unknown family '{s}'; it is one of avr2 to avr6 and avrxmega2 to avrxmega7", .{n});
    return true;
}
pub fn family(n: []const u8) ?u32 {
    const all = [_]struct { []const u8, u32 }{
        .{ "avr1", 1 },         .{ "avr2", 2 },         .{ "avr25", 25 },       .{ "avr3", 3 },
        .{ "avr31", 31 },       .{ "avr35", 35 },       .{ "avr4", 4 },         .{ "avr5", 5 },
        .{ "avr51", 51 },       .{ "avr6", 6 },         .{ "avrxmega2", 102 },  .{ "avrxmega3", 103 },
        .{ "avrxmega4", 104 },  .{ "avrxmega5", 105 },  .{ "avrxmega6", 106 },  .{ "avrxmega7", 107 },
    };
    for (&all) |*x| if (std.ascii.eqlIgnoreCase(x[0], n)) return x[1];
    return null;
}

test "operators on numbers" {
    try std.testing.expectEqual(@as(i64, 0x34), piece(.b_lo8, 0x1234));
    try std.testing.expectEqual(@as(i64, 0xed), piece(.b_hi8n, 0x1234));
    try std.testing.expectEqual(@as(i64, 0x09), piece(.b_pm_hi8, 0x1234));
    try std.testing.expectEqual(@as(?u8, 31), register("ZH"));
    try std.testing.expectEqual(@as(?u8, null), register("r32"));
    try std.testing.expectEqual(@as(?u8, null), register("r07"));
}
