//! The instructions of AVR as words, both ways: `encode` and `decode`. An instruction is one word
//! of 16 bits, or two where it has a whole address. After Microchip's "AVR Instruction Set Manual"
//! (DS40002198).

const std = @import("std");

/// Bits of the status register.
pub const flag = struct {
    pub const c = 0;
    pub const z = 1;
    pub const n = 2;
    pub const v = 3;
    pub const s = 4;
    pub const h = 5;
    pub const t = 6;
    pub const i = 7;
};
/// Registers with a second name.
pub const x = 26;
pub const y = 28;
pub const z = 30;
/// Places of the stack pointer and the status among those of `in` and `out`.
pub const io = struct {
    pub const rampz = 0x3b;
    pub const eind = 0x3c;
    pub const spl = 0x3d;
    pub const sph = 0x3e;
    pub const sreg = 0x3f;
};

pub const Op = enum(u8) {
    // d, r
    add,
    adc,
    sub,
    sbc,
    @"and",
    @"or",
    eor,
    mov,
    cp,
    cpc,
    cpse,
    mul,
    muls, // both from r16 on
    mulsu, // both from r16 to r23
    fmul,
    fmuls,
    fmulsu,
    movw, // both even
    // d from r16 on, k
    cpi,
    sbci,
    subi,
    ori,
    andi,
    ldi,
    // d
    com,
    neg,
    swap,
    inc,
    asr,
    lsr,
    ror,
    dec,
    push,
    pop,
    xch,
    las,
    lac,
    lat,
    // d is 24, 26, 28 or 30; k to 63
    adiw,
    sbiw,
    // memory: d, and the pair r; k is a distance
    ldd, // r: Y or Z
    std,
    ld_x,
    ld_inc, // r is one greater afterwards
    ld_dec, // r is one less before
    st_x,
    st_inc,
    st_dec,
    lds, // two words, k: the address
    sts,
    in, // k: the place
    out,
    lpm_r0,
    lpm,
    lpm_inc,
    elpm_r0,
    elpm,
    elpm_inc,
    spm,
    spm_inc,
    // k: the place, r: the bit
    cbi,
    sbi,
    sbic,
    sbis,
    // d, r: the bit
    bld,
    bst,
    sbrc,
    sbrs,
    // r: the bit of the status
    bset,
    bclr,
    // k: how many words from the next instruction
    brbs, // r: the bit
    brbc,
    rjmp,
    rcall,
    // two words, k: the word's number
    jmp,
    call,
    ijmp,
    eijmp,
    icall,
    eicall,
    ret,
    reti,
    sleep,
    @"break",
    wdr,
    nop,
    des, // k

    /// Two words.
    pub fn isLong(op: Op) bool {
        return switch (op) {
            .lds, .sts, .jmp, .call => true,
            else => false,
        };
    }
};

pub const M = struct {
    op: Op,
    d: u8 = 0,
    r: u8 = 0,
    k: i32 = 0,
};
pub const Words = struct {
    w: [2]u16 = @splat(0),
    n: u8 = 1,

    pub fn slice(a: *const Words) []const u16 {
        return a.w[0..a.n];
    }
};

pub fn fits(k: i64, bits: u6) bool {
    const lim = @as(i64, 1) << (bits - 1);
    return k >= -lim and k < lim;
}

fn two(o: u16, d: u8, r: u8) error{Range}!u16 {
    if (d > 31 or r > 31) return error.Range;
    return o | (@as(u16, r & 16) << 5) | (@as(u16, d) << 4) | (r & 15);
}
fn immediate(o: u16, d: u8, k: i32) error{Range}!u16 {
    if (d < 16 or d > 31 or k < -128 or k > 255) return error.Range;
    const b: u16 = @intCast(k & 0xff);
    return o | ((b & 0xf0) << 4) | (@as(u16, d - 16) << 4) | (b & 15);
}
fn one(o: u16, d: u8) error{Range}!u16 {
    if (d > 31) return error.Range;
    return o | (@as(u16, d) << 4);
}
fn high(o: u16, d: u8, r: u8, most: u8) error{Range}!u16 {
    if (d < 16 or r < 16 or d > most or r > most) return error.Range;
    return o | (@as(u16, d - 16) << 4) | (r - 16);
}
fn wordOp(o: u16, d: u8, k: i32) error{Range}!u16 {
    if (d < 24 or d > 30 or d & 1 != 0 or k < 0 or k > 63) return error.Range;
    const b: u16 = @intCast(k);
    return o | ((b & 0x30) << 2) | (@as(u16, (d - 24) / 2) << 4) | (b & 15);
}
fn near(o: u16, d: u8, r: u8, k: i32) error{Range}!u16 {
    if (d > 31 or (r != y and r != z) or k < 0 or k > 63) return error.Range;
    const q: u16 = @intCast(k);
    return o | ((q & 0x20) << 8) | ((q & 0x18) << 7) | (q & 7) | (@as(u16, d) << 4) | (if (r == y) @as(u16, 8) else 0);
}
/// The last four bits of a load or store: plain, one more afterwards, one less before.
fn step(r: u8, how: enum { plain, inc, dec }) error{Range}!u16 {
    return switch (how) {
        .plain => if (r == x) 0xc else error.Range,
        .inc => switch (r) {
            x => 0xd,
            y => 9,
            z => 1,
            else => error.Range,
        },
        .dec => switch (r) {
            x => 0xe,
            y => 0xa,
            z => 2,
            else => error.Range,
        },
    };
}
fn place(o: u16, d: u8, k: i32) error{Range}!u16 {
    if (d > 31 or k < 0 or k > 63) return error.Range;
    const a: u16 = @intCast(k);
    return o | ((a & 0x30) << 5) | (@as(u16, d) << 4) | (a & 15);
}
fn bitPlace(o: u16, k: i32, b: u8) error{Range}!u16 {
    if (k < 0 or k > 31 or b > 7) return error.Range;
    return o | (@as(u16, @intCast(k)) << 3) | b;
}
fn bitOf(o: u16, d: u8, b: u8) error{Range}!u16 {
    if (d > 31 or b > 7) return error.Range;
    return o | (@as(u16, d) << 4) | b;
}
fn branch(o: u16, b: u8, k: i32) error{Range}!u16 {
    if (b > 7 or !fits(k, 7)) return error.Range;
    return o | (@as(u16, @intCast(k & 0x7f)) << 3) | b;
}
fn far(o: u16, k: i32) error{Range}!u16 {
    if (!fits(k, 12)) return error.Range;
    return o | @as(u16, @intCast(k & 0xfff));
}

pub fn encode(m: M) error{Range}!Words {
    var a: Words = .{};
    a.w[0] = switch (m.op) {
        .cpc => try two(0x0400, m.d, m.r),
        .sbc => try two(0x0800, m.d, m.r),
        .add => try two(0x0c00, m.d, m.r),
        .cpse => try two(0x1000, m.d, m.r),
        .cp => try two(0x1400, m.d, m.r),
        .sub => try two(0x1800, m.d, m.r),
        .adc => try two(0x1c00, m.d, m.r),
        .@"and" => try two(0x2000, m.d, m.r),
        .eor => try two(0x2400, m.d, m.r),
        .@"or" => try two(0x2800, m.d, m.r),
        .mov => try two(0x2c00, m.d, m.r),
        .mul => try two(0x9c00, m.d, m.r),
        .muls => try high(0x0200, m.d, m.r, 31),
        .mulsu => try high(0x0300, m.d, m.r, 23),
        .fmul => try high(0x0308, m.d, m.r, 23),
        .fmuls => try high(0x0380, m.d, m.r, 23),
        .fmulsu => try high(0x0388, m.d, m.r, 23),
        .movw => w: {
            if (m.d > 30 or m.r > 30 or (m.d | m.r) & 1 != 0) return error.Range;
            break :w 0x0100 | (@as(u16, m.d / 2) << 4) | (m.r / 2);
        },
        .cpi => try immediate(0x3000, m.d, m.k),
        .sbci => try immediate(0x4000, m.d, m.k),
        .subi => try immediate(0x5000, m.d, m.k),
        .ori => try immediate(0x6000, m.d, m.k),
        .andi => try immediate(0x7000, m.d, m.k),
        .ldi => try immediate(0xe000, m.d, m.k),
        .com => try one(0x9400, m.d),
        .neg => try one(0x9401, m.d),
        .swap => try one(0x9402, m.d),
        .inc => try one(0x9403, m.d),
        .asr => try one(0x9405, m.d),
        .lsr => try one(0x9406, m.d),
        .ror => try one(0x9407, m.d),
        .dec => try one(0x940a, m.d),
        .push => try one(0x920f, m.d),
        .pop => try one(0x900f, m.d),
        .xch => try one(0x9204, m.d),
        .las => try one(0x9205, m.d),
        .lac => try one(0x9206, m.d),
        .lat => try one(0x9207, m.d),
        .adiw => try wordOp(0x9600, m.d, m.k),
        .sbiw => try wordOp(0x9700, m.d, m.k),
        .ldd => try near(0x8000, m.d, m.r, m.k),
        .std => try near(0x8200, m.d, m.r, m.k),
        .ld_x => try one(0x9000 | try step(m.r, .plain), m.d),
        .ld_inc => try one(0x9000 | try step(m.r, .inc), m.d),
        .ld_dec => try one(0x9000 | try step(m.r, .dec), m.d),
        .st_x => try one(0x9200 | try step(m.r, .plain), m.d),
        .st_inc => try one(0x9200 | try step(m.r, .inc), m.d),
        .st_dec => try one(0x9200 | try step(m.r, .dec), m.d),
        .lds, .sts => w: {
            if (m.k < 0 or m.k > 0xffff) return error.Range;
            a.w[1] = @intCast(m.k);
            a.n = 2;
            break :w try one(if (m.op == .lds) 0x9000 else 0x9200, m.d);
        },
        .in => try place(0xb000, m.d, m.k),
        .out => try place(0xb800, m.d, m.k),
        .lpm_r0 => 0x95c8,
        .lpm => try one(0x9004, m.d),
        .lpm_inc => try one(0x9005, m.d),
        .elpm_r0 => 0x95d8,
        .elpm => try one(0x9006, m.d),
        .elpm_inc => try one(0x9007, m.d),
        .spm => 0x95e8,
        .spm_inc => 0x95f8,
        .cbi => try bitPlace(0x9800, m.k, m.r),
        .sbic => try bitPlace(0x9900, m.k, m.r),
        .sbi => try bitPlace(0x9a00, m.k, m.r),
        .sbis => try bitPlace(0x9b00, m.k, m.r),
        .bld => try bitOf(0xf800, m.d, m.r),
        .bst => try bitOf(0xfa00, m.d, m.r),
        .sbrc => try bitOf(0xfc00, m.d, m.r),
        .sbrs => try bitOf(0xfe00, m.d, m.r),
        .bset => try bitOf(0x9408, m.r, 0),
        .bclr => try bitOf(0x9488, m.r, 0),
        .brbs => try branch(0xf000, m.r, m.k),
        .brbc => try branch(0xf400, m.r, m.k),
        .rjmp => try far(0xc000, m.k),
        .rcall => try far(0xd000, m.k),
        .jmp, .call => w: {
            if (m.k < 0 or m.k > 0x3f_ffff) return error.Range;
            const k: u32 = @intCast(m.k);
            a.w[1] = @truncate(k);
            a.n = 2;
            const up: u16 = @intCast(k >> 16);
            break :w (if (m.op == .jmp) @as(u16, 0x940c) else 0x940e) | ((up & 0x3e) << 3) | (up & 1);
        },
        .ijmp => 0x9409,
        .eijmp => 0x9419,
        .icall => 0x9509,
        .eicall => 0x9519,
        .ret => 0x9508,
        .reti => 0x9518,
        .sleep => 0x9588,
        .@"break" => 0x9598,
        .wdr => 0x95a8,
        .nop => 0,
        .des => w: {
            if (m.k < 0 or m.k > 15) return error.Range;
            break :w 0x940b | (@as(u16, @intCast(m.k)) << 4);
        },
    };
    if ((m.op == .bset or m.op == .bclr) and m.r > 7) return error.Range;
    return a;
}

fn signed(v: u16, bits: u5) i32 {
    const s: u5 = @intCast(32 - @as(u32, bits));
    return (@as(i32, @bitCast(@as(u32, v) << s))) >> s;
}

/// The instruction that begins with `w[0]`; null: there is none, or its second word is missing.
pub fn decode(w: []const u16) ?M {
    if (w.len == 0) return null;
    const a = w[0];
    const d: u8 = @intCast((a >> 4) & 31);
    const r: u8 = @intCast(((a >> 5) & 16) | (a & 15));
    const up: u8 = @intCast(16 + ((a >> 4) & 15));
    const k: i32 = ((a >> 4) & 0xf0) | (a & 15);
    switch (a >> 12) {
        0 => switch ((a >> 10) & 3) {
            0 => switch ((a >> 8) & 3) {
                0 => return if (a == 0) .{ .op = .nop } else null,
                1 => return .{ .op = .movw, .d = @intCast((a >> 3) & 30), .r = @intCast((a << 1) & 30) },
                2 => return .{ .op = .muls, .d = up, .r = @intCast(16 + (a & 15)) },
                else => return .{ .op = switch (a & 0x88) {
                    0 => .mulsu,
                    8 => .fmul,
                    0x80 => .fmuls,
                    else => .fmulsu,
                }, .d = @intCast(16 + ((a >> 4) & 7)), .r = @intCast(16 + (a & 7)) },
            },
            1 => return .{ .op = .cpc, .d = d, .r = r },
            2 => return .{ .op = .sbc, .d = d, .r = r },
            else => return .{ .op = .add, .d = d, .r = r },
        },
        1 => return .{ .op = switch ((a >> 10) & 3) {
            0 => .cpse,
            1 => .cp,
            2 => .sub,
            else => .adc,
        }, .d = d, .r = r },
        2 => return .{ .op = switch ((a >> 10) & 3) {
            0 => .@"and",
            1 => .eor,
            2 => .@"or",
            else => .mov,
        }, .d = d, .r = r },
        3 => return .{ .op = .cpi, .d = up, .k = k },
        4 => return .{ .op = .sbci, .d = up, .k = k },
        5 => return .{ .op = .subi, .d = up, .k = k },
        6 => return .{ .op = .ori, .d = up, .k = k },
        7 => return .{ .op = .andi, .d = up, .k = k },
        8, 10 => return .{
            .op = if (a & 0x200 != 0) .std else .ldd,
            .d = d,
            .r = if (a & 8 != 0) y else z,
            .k = ((a >> 8) & 0x20) | ((a >> 7) & 0x18) | (a & 7),
        },
        9 => return nine(w, d),
        11 => return .{ .op = if (a & 0x800 != 0) .out else .in, .d = d, .k = ((a >> 5) & 0x30) | (a & 15) },
        12 => return .{ .op = .rjmp, .k = signed(a & 0xfff, 12) },
        13 => return .{ .op = .rcall, .k = signed(a & 0xfff, 12) },
        14 => return .{ .op = .ldi, .d = up, .k = k },
        else => {
            const b: u8 = @intCast(a & 7);
            if (a & 0x800 == 0) return .{ .op = if (a & 0x400 != 0) .brbc else .brbs, .r = b, .k = signed((a >> 3) & 0x7f, 7) };
            if (a & 8 != 0) return null;
            return .{ .op = switch ((a >> 9) & 3) {
                0 => .bld,
                1 => .bst,
                2 => .sbrc,
                else => .sbrs,
            }, .d = d, .r = b };
        },
    }
}
fn nine(w: []const u16, d: u8) ?M {
    const a = w[0];
    const b: u8 = @intCast(a & 7);
    const at: i32 = (a >> 3) & 31;
    switch ((a >> 8) & 15) {
        0...3 => {
            const store = a & 0x200 != 0;
            const op: Op, const r: u8 = switch (a & 15) {
                0 => {
                    if (w.len < 2) return null;
                    return .{ .op = if (store) .sts else .lds, .d = d, .k = w[1] };
                },
                1 => .{ if (store) .st_inc else .ld_inc, z },
                2 => .{ if (store) .st_dec else .ld_dec, z },
                4 => return .{ .op = if (store) .xch else .lpm, .d = d },
                5 => return .{ .op = if (store) .las else .lpm_inc, .d = d },
                6 => return .{ .op = if (store) .lac else .elpm, .d = d },
                7 => return .{ .op = if (store) .lat else .elpm_inc, .d = d },
                9 => .{ if (store) .st_inc else .ld_inc, y },
                10 => .{ if (store) .st_dec else .ld_dec, y },
                12 => .{ if (store) .st_x else .ld_x, x },
                13 => .{ if (store) .st_inc else .ld_inc, x },
                14 => .{ if (store) .st_dec else .ld_dec, x },
                15 => return .{ .op = if (store) .push else .pop, .d = d },
                else => return null,
            };
            return .{ .op = op, .d = d, .r = r };
        },
        4, 5 => switch (a & 15) {
            0 => return .{ .op = .com, .d = d },
            1 => return .{ .op = .neg, .d = d },
            2 => return .{ .op = .swap, .d = d },
            3 => return .{ .op = .inc, .d = d },
            5 => return .{ .op = .asr, .d = d },
            6 => return .{ .op = .lsr, .d = d },
            7 => return .{ .op = .ror, .d = d },
            10 => return .{ .op = .dec, .d = d },
            8 => return switch (a) {
                0x9508 => .{ .op = .ret },
                0x9518 => .{ .op = .reti },
                0x9588 => .{ .op = .sleep },
                0x9598 => .{ .op = .@"break" },
                0x95a8 => .{ .op = .wdr },
                0x95c8 => .{ .op = .lpm_r0 },
                0x95d8 => .{ .op = .elpm_r0 },
                0x95e8 => .{ .op = .spm },
                0x95f8 => .{ .op = .spm_inc },
                0x9408...0x94f8 => .{ .op = if (a & 0x80 != 0) .bclr else .bset, .r = @intCast((a >> 4) & 7) },
                else => null,
            },
            9 => return switch (a) {
                0x9409 => .{ .op = .ijmp },
                0x9419 => .{ .op = .eijmp },
                0x9509 => .{ .op = .icall },
                0x9519 => .{ .op = .eicall },
                else => null,
            },
            11 => return if (a & 0x100 == 0) .{ .op = .des, .k = (a >> 4) & 15 } else null,
            12...15 => {
                if (w.len < 2) return null;
                const upper: i32 = ((a >> 3) & 0x3e) | (a & 1);
                return .{ .op = if (a & 2 != 0) .call else .jmp, .k = (upper << 16) | w[1] };
            },
            else => return null,
        },
        6, 7 => return .{
            .op = if (a & 0x100 != 0) .sbiw else .adiw,
            .d = @intCast(24 + 2 * ((a >> 4) & 3)),
            .k = ((a >> 2) & 0x30) | (a & 15),
        },
        8 => return .{ .op = .cbi, .k = at, .r = b },
        9 => return .{ .op = .sbic, .k = at, .r = b },
        10 => return .{ .op = .sbi, .k = at, .r = b },
        11 => return .{ .op = .sbis, .k = at, .r = b },
        else => return .{ .op = .mul, .d = d, .r = @intCast(((a >> 5) & 16) | (a & 15)) },
    }
}

test "AVR: every word that is an instruction comes back as itself" {
    var n: u32 = 0;
    for (0..0x10000) |k| {
        const w = [2]u16{ @intCast(k), 0x1234 };
        const m = decode(&w) orelse continue;
        const back = try encode(m);
        try std.testing.expectEqual(w[0], back.w[0]);
        if (back.n == 2) try std.testing.expectEqual(w[1], back.w[1]);
        try std.testing.expectEqual(m.op.isLong(), back.n == 2);
        n += 1;
    }
    // Nearly all of them are.
    try std.testing.expect(n > 60000);
}
test "AVR: known words" {
    const T = struct { m: M, w: []const u16 };
    for ([_]T{
        .{ .m = .{ .op = .add, .d = 1, .r = 2 }, .w = &.{0x0c12} },
        .{ .m = .{ .op = .eor, .d = 1, .r = 1 }, .w = &.{0x2411} },
        .{ .m = .{ .op = .ldi, .d = 24, .k = 0x5a }, .w = &.{0xe58a} },
        .{ .m = .{ .op = .movw, .d = 24, .r = 28 }, .w = &.{0x01ce} },
        .{ .m = .{ .op = .adiw, .d = 26, .k = 17 }, .w = &.{0x9651} },
        .{ .m = .{ .op = .ldd, .d = 24, .r = y, .k = 1 }, .w = &.{0x8189} },
        .{ .m = .{ .op = .std, .d = 25, .r = z, .k = 34 }, .w = &.{0xa392} },
        .{ .m = .{ .op = .in, .d = 28, .k = io.spl }, .w = &.{0xb7cd} },
        .{ .m = .{ .op = .out, .d = 0, .k = io.sreg }, .w = &.{0xbe0f} },
        .{ .m = .{ .op = .brbc, .r = flag.z, .k = -3 }, .w = &.{0xf7e9} },
        .{ .m = .{ .op = .rjmp, .k = -1 }, .w = &.{0xcfff} },
        .{ .m = .{ .op = .bset, .r = flag.i }, .w = &.{0x9478} },
        .{ .m = .{ .op = .bclr, .r = flag.i }, .w = &.{0x94f8} },
        .{ .m = .{ .op = .sts, .d = 24, .k = 0x0123 }, .w = &.{ 0x9380, 0x0123 } },
        .{ .m = .{ .op = .call, .k = 0x1_0002 }, .w = &.{ 0x940f, 0x0002 } },
        .{ .m = .{ .op = .ret }, .w = &.{0x9508} },
    }) |t| {
        const a = try encode(t.m);
        try std.testing.expectEqualSlices(u16, t.w, a.slice());
    }
    try std.testing.expectError(error.Range, encode(.{ .op = .ldi, .d = 15, .k = 1 }));
    try std.testing.expectError(error.Range, encode(.{ .op = .adiw, .d = 24, .k = 64 }));
    try std.testing.expectError(error.Range, encode(.{ .op = .brbs, .r = 1, .k = 64 }));
}
