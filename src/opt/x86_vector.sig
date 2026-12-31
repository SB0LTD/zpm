//! The machine instructions behind C's `<immintrin.h>` and what vectors in C and C++ become:
//! which there are (x86_rows.sig), and their bytes in the encodings SSE, VEX and EVEX.
//!
//! In the IR they are one operation, `.x86`, with up to three operands in registers; `Inst.aux`
//! is a `Which`, `Inst.imm` the immediate. It is pure: it may be moved, joined and removed.
//! What reads memory or wants fixed registers is not here; the front ends write those as text
//! (`text` turns bytes into some), see x86_lower.sig.
//!
//! Both generators, for x86-64 and for x86, call `write`, which also makes the copies that an
//! encoding with only two operands needs. Registers are 0-15 general and 16-31 vector.

const std = @import("std");
const ir = @import("ir.sig");
pub const rows = @import("x86_rows.sig").rows;

pub const Error = error{Unsupported};

/// The prefix that is part of the opcode; the numbers are VEX's.
pub const Prefix = enum(u2) { none, x66, xf3, xf2 };
/// Where the operands are. `reg`, `vvvv` and `rm` are the fields of the encodings; without
/// `vvvv` (SSE) its operand is the result's register.
pub const Form = enum(u8) {
    /// reg <- vvvv op rm
    rvm,
    /// reg <- op rm
    rm,
    /// rm <- op reg
    mr,
    /// vvvv <- rm op immediate; reg is a part of the opcode
    vmi,
    /// reg <- rm op vvvv
    rmv,
    /// reg <- reg, vvvv, rm: the first operand is also the result
    acc,
    /// The same without vvvv
    sha,
    /// reg <- c ? rm : vvvv by the top bit of each lane; SSE has c in xmm0
    blendv,
    /// The same place for the third operand, SSE only
    xmm0,
    /// general register <- a condition (`Which.cond`) of the flags of reg op rm
    flags,
    /// mask <- vvvv op rm; the mask ends in a general register
    tok,
    /// mask <- op rm
    tok1,
    /// reg <- op mask
    fromk,
    /// reg <- c ? rm : vvvv by a mask from a general register
    byk,
    /// rm <- the lanes of reg the mask c names, and behind them those of the first operand
    pack,
    /// reg <- lanes of rm where the mask c says so, else those of the first operand
    unpack,
};
pub const Row = struct {
    name: []const u8,
    pp: Prefix,
    /// 1: 0F, 2: 0F38, 3: 0F3A
    map: u8,
    op: u8,
    form: Form,
    kind: enum { any, sse, vex, evex } = .any,
    /// The W bit: always, with VEX only, with EVEX only.
    w: bool = false,
    vex_w: bool = false,
    evex_w: bool = false,
    imm: bool = false,
    /// What is in the reg field when no operand is.
    ext: u8 = 0,
    commutes: bool = false,
    /// The result is in a general register of this type.
    gp: ir.Ty = .void,
    /// Only in 64-bit mode.
    long: bool = false,
    /// There is no form with EVEX under this name.
    promoted: bool = true,
    /// rm is a general register of one byte, or of two.
    byte: bool = false,
    half: bool = false,
    /// Bytes of a lane that a bit of the mask is for; 4 also stands for 8.
    lane: u8 = 4,
};

/// `Inst.aux` of `.x86`.
pub const Which = packed struct(u32) {
    /// Index in `rows`.
    row: u12,
    /// Bytes of the vectors: 0: 16, 1: 32, 2: 64.
    len: u2 = 0,
    /// Use EVEX though VEX would do.
    evex: bool = false,
    /// 0: the rounding of MXCSR; 4 and up: no exceptions, and round to nearest, down, up, to zero.
    round: u3 = 0,
    /// `Form.flags`: 0 equal (Z), 1 below (C), 2 above (neither).
    cond: u2 = 0,
    _: u12 = 0,

    pub fn of(aux: u32) Which {
        return @bitCast(aux);
    }
    pub fn bits(w: Which) u32 {
        return @bitCast(w);
    }
    pub fn get(w: Which) ?*const Row {
        return if (w.row < rows.len) &rows[w.row] else null;
    }
};

/// The index of an instruction.
pub fn find(name: []const u8) ?u12 {
    var lo: usize = 0;
    var hi: usize = rows.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, rows[mid].name, name)) {
            .eq => return @intCast(mid),
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}

pub const Bytes = struct {
    b: [64]u8 = undefined,
    n: usize = 0,

    pub fn slice(o: *const Bytes) []const u8 {
        return o.b[0..o.n];
    }
    pub fn byte(o: *Bytes, x: u32) Error!void {
        if (o.n == o.b.len) return error.Unsupported;
        o.b[o.n] = @truncate(x);
        o.n += 1;
    }
    pub fn many(o: *Bytes, x: []const u8) Error!void {
        for (x) |c| try o.byte(c);
    }
};

/// The bytes as a line for the assembler.
pub fn text(b: []const u8, out: []u8) Error![]const u8 {
    if (out.len < 7 + 6 * b.len) return error.Unsupported;
    const digits = "0123456789abcdef";
    var n: usize = 0;
    for ("\t.byte ") |c| {
        out[n] = c;
        n += 1;
    }
    for (b, 0..) |x, i| {
        if (i != 0) {
            out[n] = ',';
            n += 1;
        }
        const four = [4]u8{ '0', 'x', digits[x >> 4], digits[x & 15] };
        for (four) |c| {
            out[n] = c;
            n += 1;
        }
    }
    out[n] = '\n';
    return out[0 .. n + 1];
}

/// An address without a distance: [base], or [base + index << scale]. No esp, ebp, r12, r13.
pub const Mem = struct { base: u8, index: ?u8 = null, scale: u2 = 0 };
pub const Rm = union(enum) { reg: u8, mem: Mem };
/// One instruction as its fields.
pub const Put = struct {
    how: enum { sse, vex, evex },
    pp: Prefix = .none,
    map: u8 = 1,
    op: u8,
    w: bool = false,
    len: u2 = 0,
    reg: u8 = 0,
    vvvv: u8 = 0,
    rm: Rm,
    imm: ?u8 = null,
    /// EVEX: the mask register, that lanes outside of it become 0, and the rounding (see `Which`).
    k: u8 = 0,
    zero: bool = false,
    round: u3 = 0,
    /// SSE: a prefix that asks for registers of 16 bits; one of eight bits is rm.
    half: bool = false,
    byte: bool = false,
};

fn bit(x: u8, n: u3) u32 {
    return (x >> n) & 1;
}
pub fn put(o: *Bytes, p: Put) Error!void {
    var x: u8 = 0;
    var b: u8 = 0;
    switch (p.rm) {
        .reg => |r| b = r,
        .mem => |m| {
            if ((m.base & 7) == 4 or (m.base & 7) == 5) return error.Unsupported;
            b = m.base;
            x = m.index orelse 0;
        },
    }
    const r3 = bit(p.reg, 3);
    const x3 = bit(x, 3);
    const b3 = bit(b, 3);
    const w: u32 = @intFromBool(p.w);
    const pp: u32 = @backingInt(p.pp);
    const v: u32 = ~@as(u32, p.vvvv) & 15;
    switch (p.how) {
        .sse => {
            if (p.len != 0) return error.Unsupported;
            if (p.half) try o.byte(0x66);
            switch (p.pp) {
                .none => {},
                .x66 => try o.byte(0x66),
                .xf3 => try o.byte(0xf3),
                .xf2 => try o.byte(0xf2),
            }
            const rex = (w << 3) | (r3 << 2) | (x3 << 1) | b3;
            if (rex != 0 or (p.byte and (b & 15) >= 4)) try o.byte(0x40 | rex);
            try o.byte(0x0f);
            if (p.map == 2) try o.byte(0x38);
            if (p.map == 3) try o.byte(0x3a);
        },
        .vex => {
            if (p.len > 1) return error.Unsupported;
            const tail = (v << 3) | (@as(u32, p.len) << 2) | pp;
            if (p.map == 1 and !p.w and x3 == 0 and b3 == 0) {
                try o.byte(0xc5);
                try o.byte(((r3 ^ 1) << 7) | tail);
            } else {
                try o.byte(0xc4);
                try o.byte(((r3 ^ 1) << 7) | ((x3 ^ 1) << 6) | ((b3 ^ 1) << 5) | p.map);
                try o.byte((w << 7) | tail);
            }
        },
        .evex => {
            const round: u32 = p.round;
            const ll: u32 = if (round != 0) round & 3 else p.len;
            try o.byte(0x62);
            // Registers above 15 are never used.
            try o.byte(((r3 ^ 1) << 7) | ((x3 ^ 1) << 6) | ((b3 ^ 1) << 5) | 0x10 | p.map);
            try o.byte((w << 7) | (v << 3) | 4 | pp);
            try o.byte((@as(u32, @intFromBool(p.zero)) << 7) | (ll << 5) | (@as(u32, @intFromBool(round != 0)) << 4) | 8 | p.k);
        },
    }
    try o.byte(p.op);
    const mid = (@as(u32, p.reg) & 7) << 3;
    switch (p.rm) {
        .reg => try o.byte(0xc0 | mid | (b & 7)),
        .mem => |m| if (m.index) |i| {
            // An index 4 means none only in general registers; vector ones have all numbers.
            try o.byte(mid | 4);
            try o.byte((@as(u32, m.scale) << 6) | ((@as(u32, i) & 7) << 3) | (m.base & 7));
        } else try o.byte(mid | (m.base & 7)),
    }
    if (p.imm) |i| try o.byte(i);
}

pub const Regs = struct { d: u8 = 0, a: u8 = 0, b: u8 = 0, c: u8 = 0 };
/// What the processor and the generator have.
pub const How = struct {
    /// VEX instead of SSE.
    vex: bool,
    /// 64-bit mode.
    long: bool,
    /// Two vector registers no value lives in.
    s1: u8 = 30,
    s2: u8 = 31,
};

fn move(o: *Bytes, how: How, len: u2, d: u8, a: u8) Error!void {
    if (d == a) return;
    if (d < 16) {
        // mov, of the whole register
        if (how.long) try o.byte(0x48 | (bit(a, 3) << 2) | bit(d, 3));
        try o.byte(0x89);
        return o.byte(0xc0 | ((@as(u32, a) & 7) << 3) | (d & 7));
    }
    try put(o, .{ .how = if (len == 2) .evex else if (how.vex) .vex else .sse, .op = 0x28, .len = len, .reg = d, .rm = .{ .reg = a } });
}
/// Between mask register 1 and a general one.
fn mask(o: *Bytes, how: How, lanes: u32, g: u8, to_mask: bool) Error!void {
    if (lanes > 32 and !how.long) return error.Unsupported;
    try put(o, .{
        .how = .vex,
        .pp = if (lanes <= 16) .none else .xf2,
        .op = if (to_mask) 0x92 else 0x93,
        .w = lanes > 32,
        .reg = if (to_mask) 1 else g,
        .rm = .{ .reg = if (to_mask) g else 1 },
    });
}
/// Whether the encoding names three registers.
fn three(row: *const Row, vex: bool) bool {
    return switch (row.kind) {
        .sse => false,
        .any => vex,
        .vex, .evex => true,
    };
}

/// Those of BMI and BMI2: they have VEX, but only general registers, and do not need AVX.
fn isGeneral(row: *const Row) bool {
    return row.gp != .void and (row.form == .rvm or row.form == .rmv);
}

/// The instruction `w` with its copies.
pub fn write(o: *Bytes, w: Which, imm: i64, r0: Regs, how: How) Error!void {
    const row = w.get() orelse return error.Unsupported;
    var r = r0;
    if (imm < -128 or imm > 255) return error.Unsupported;
    const i: ?u8 = if (row.imm) @truncate(@as(u64, @bitCast(imm))) else null;
    const evex = row.kind == .evex or w.evex or w.len == 2 or w.round != 0;
    if (evex and (!how.vex or !row.promoted)) return error.Unsupported;
    if (row.kind == .vex and !how.vex and !isGeneral(row)) return error.Unsupported;
    if (!how.long and (row.long or (row.byte and r.b >= 4))) return error.Unsupported;
    const triple = three(row, how.vex);
    if (w.len != 0 and !triple) return error.Unsupported;
    // The first eight comparisons are all that SSE has.
    if (!how.vex and row.map == 1 and row.op == 0xc2 and imm > 7) return error.Unsupported;
    var p: Put = .{
        .how = if (evex) .evex else if (triple) .vex else .sse,
        .pp = row.pp,
        .map = row.map,
        .op = row.op,
        .w = row.w or (if (evex) row.evex_w or row.vex_w else triple and row.vex_w),
        .len = w.len,
        .rm = .{ .reg = r.a },
        .imm = i,
        .round = w.round,
        .half = row.half,
        .byte = row.byte,
    };
    const lanes = (@as(u32, 16) << w.len) / row.lane;
    switch (row.form) {
        .rvm => {
            p.rm = .{ .reg = r.b };
            p.reg = r.d;
            if (triple) {
                p.vvvv = r.a;
                return put(o, p);
            }
            if (r.d == r.b and r.d != r.a) {
                if (!row.commutes) {
                    if (r.d < 16) return error.Unsupported;
                    try move(o, how, 0, how.s1, r.a);
                    p.reg = how.s1;
                    try put(o, p);
                    return move(o, how, 0, r.d, how.s1);
                }
                std.mem.swap(u8, &r.a, &r.b);
                p.rm = .{ .reg = r.b };
            }
            try move(o, how, 0, r.d, r.a);
            try put(o, p);
        },
        .rm => {
            // A copy that is none.
            if (row.map == 1 and row.op == 0x28 and row.pp == .none and r.d == r.a) return;
            p.reg = r.d;
            try put(o, p);
        },
        .mr => {
            p.reg = r.a;
            p.rm = .{ .reg = r.d };
            try put(o, p);
        },
        .vmi => {
            p.reg = row.ext;
            if (triple) p.vvvv = r.d else {
                try move(o, how, 0, r.d, r.a);
                p.rm = .{ .reg = r.d };
            }
            try put(o, p);
        },
        .rmv => {
            p.reg = r.d;
            p.vvvv = r.b;
            try put(o, p);
        },
        .acc, .sha => {
            const d = if (r.d != r.a and (r.d == r.b or (row.form == .acc and r.d == r.c))) how.s1 else r.d;
            try move(o, how, w.len, d, r.a);
            p.reg = d;
            if (row.form == .acc) {
                p.vvvv = r.b;
                p.rm = .{ .reg = r.c };
            } else p.rm = .{ .reg = r.b };
            try put(o, p);
            try move(o, how, w.len, r.d, d);
        },
        .blendv => {
            if (triple) {
                p.map = 3;
                p.op = switch (row.op) {
                    0x14 => 0x4a,
                    0x15 => 0x4b,
                    else => 0x4c,
                };
                p.reg = r.d;
                p.vvvv = r.a;
                p.rm = .{ .reg = r.b };
                p.imm = r.c << 4;
                return put(o, p);
            }
            try inXmm0(o, how, p, r);
        },
        .xmm0 => try inXmm0(o, how, p, r),
        .flags => {
            p.reg = r.a;
            p.rm = .{ .reg = r.b };
            try put(o, p);
            const cc: u8 = switch (w.cond) {
                0 => 4,
                1 => 2,
                else => 7,
            };
            if (!how.long and r.d >= 4) {
                // This register has no byte: 1, and 0 unless the condition holds.
                try o.byte(0xb8 | @as(u32, r.d));
                try o.many(&.{ 1, 0, 0, 0, 0x70 | cc, 5 });
                try o.byte(0xb8 | @as(u32, r.d));
                return o.many(&.{ 0, 0, 0, 0 });
            }
            try put(o, .{ .how = .sse, .op = 0x90 | cc, .rm = .{ .reg = r.d }, .byte = true });
            // movzx
            try put(o, .{ .how = .sse, .op = 0xb6, .reg = r.d, .rm = .{ .reg = r.d }, .byte = true });
        },
        .tok, .tok1 => {
            p.reg = 1;
            if (row.form == .tok) {
                p.vvvv = r.a;
                p.rm = .{ .reg = r.b };
            }
            try put(o, p);
            try mask(o, how, lanes, r.d, false);
        },
        .fromk => {
            try mask(o, how, lanes, r.a, true);
            p.reg = r.d;
            p.rm = .{ .reg = 1 };
            try put(o, p);
        },
        .byk => {
            try mask(o, how, lanes, r.c, true);
            p.k = 1;
            p.reg = r.d;
            p.vvvv = r.a;
            p.rm = .{ .reg = r.b };
            try put(o, p);
        },
        .pack, .unpack => {
            try mask(o, how, lanes, r.c, true);
            const d = if (r.d == r.b and r.d != r.a) how.s1 else r.d;
            try move(o, how, w.len, d, r.a);
            p.k = 1;
            p.reg = if (row.form == .pack) r.b else d;
            p.rm = .{ .reg = if (row.form == .pack) d else r.b };
            try put(o, p);
            try move(o, how, w.len, r.d, d);
        },
    }
}

/// The third operand has to be in xmm0, which some value may be in.
fn inXmm0(o: *Bytes, how: How, p0: Put, r: Regs) Error!void {
    var p = p0;
    try move(o, how, 0, how.s1, r.a);
    var b = r.b;
    if (r.c != 16) {
        try move(o, how, 0, how.s2, 16);
        try move(o, how, 0, 16, r.c);
        if (b == 16) b = how.s2;
    }
    p.reg = how.s1;
    p.rm = .{ .reg = b };
    try put(o, p);
    if (r.c != 16 and r.d != 16) try move(o, how, 0, 16, how.s2);
    try move(o, how, 0, r.d, how.s1);
}

/// For the register allocator: operand `k` is still read when the result has been written.
pub fn isLate(aux: u32, k: u32, vex: bool) bool {
    const row = Which.of(aux).get() orelse return true;
    return switch (row.form) {
        .rvm => k == 1 and !three(row, vex),
        .acc, .sha, .pack, .unpack => k >= 1,
        else => false,
    };
}
/// It saves a copy when the first operand's register is the result's.
pub fn isTied(aux: u32, vex: bool) bool {
    const row = Which.of(aux).get() orelse return false;
    return switch (row.form) {
        .rvm, .vmi => !three(row, vex),
        .acc, .sha, .pack, .unpack => true,
        .rm => row.map == 1 and row.op == 0x28 and row.pp == .none,
        else => false,
    };
}

const testing = std.testing;

test "the names are sorted, and each is found" {
    for (rows[0 .. rows.len - 1], rows[1..]) |*a, *b| try testing.expect(std.mem.order(u8, a.name, b.name) == .lt);
    for (&rows, 0..) |*r, i| try testing.expectEqual(@as(?u12, @intCast(i)), find(r.name));
    try testing.expectEqual(@as(?u12, null), find("padd"));
}

const Case = struct { name: []const u8, r: Regs, bytes: []const u8, vex: bool = false, len: u2 = 0, imm: i64 = 0, long: bool = true, cond: u2 = 0, round: u3 = 0 };
fn xmm(n: u8) u8 {
    return 16 + n;
}
fn check(c: Case) !void {
    var o: Bytes = .{};
    const row = find(c.name) orelse return error.NoSuchName;
    write(&o, .{ .row = row, .len = c.len, .cond = c.cond, .round = c.round }, c.imm, c.r, .{ .vex = c.vex, .long = c.long, .s1 = if (c.long) 30 else 22, .s2 = if (c.long) 31 else 23 }) catch |e| {
        std.debug.print("{s}: {t}\n", .{ c.name, e });
        return e;
    };
    testing.expectEqualSlices(u8, c.bytes, o.slice()) catch |e| {
        std.debug.print("in {s}\n", .{c.name});
        return e;
    };
}

test "bytes, SSE" {
    const r: Regs = .{ .d = xmm(1), .a = xmm(1), .b = xmm(2), .c = xmm(3) };
    const cases = [_]Case{
        .{ .name = "addps", .r = r, .bytes = "\x0f\x58\xca" },
        .{ .name = "addpd", .r = r, .bytes = "\x66\x0f\x58\xca" },
        .{ .name = "addss", .r = r, .bytes = "\xf3\x0f\x58\xca" },
        .{ .name = "mulsd", .r = r, .bytes = "\xf2\x0f\x59\xca" },
        .{ .name = "sqrtps", .r = .{ .d = xmm(1), .a = xmm(2) }, .bytes = "\x0f\x51\xca" },
        .{ .name = "cmpps", .r = r, .imm = 2, .bytes = "\x0f\xc2\xca\x02" },
        .{ .name = "shufps", .r = r, .imm = 0x1b, .bytes = "\x0f\xc6\xca\x1b" },
        .{ .name = "movmskps", .r = .{ .d = 0, .a = xmm(2) }, .bytes = "\x0f\x50\xc2" },
        .{ .name = "pmovmskb", .r = .{ .d = 8, .a = xmm(9) }, .bytes = "\x66\x45\x0f\xd7\xc1" },
        .{ .name = "paddb", .r = r, .bytes = "\x66\x0f\xfc\xca" },
        .{ .name = "paddb", .r = .{ .d = xmm(9), .a = xmm(9), .b = xmm(2) }, .bytes = "\x66\x44\x0f\xfc\xca" },
        .{ .name = "pshufd", .r = .{ .d = xmm(1), .a = xmm(2) }, .imm = 0xe4, .bytes = "\x66\x0f\x70\xca\xe4" },
        .{ .name = "pslldi", .r = .{ .d = xmm(1), .a = xmm(1) }, .imm = 5, .bytes = "\x66\x0f\x72\xf1\x05" },
        .{ .name = "psrawi", .r = .{ .d = xmm(1), .a = xmm(2) }, .imm = 3, .bytes = "\x0f\x28\xca\x66\x0f\x71\xe1\x03" },
        .{ .name = "psrldqi", .r = .{ .d = xmm(3), .a = xmm(3) }, .imm = 8, .bytes = "\x66\x0f\x73\xdb\x08" },
        .{ .name = "movdx", .r = .{ .d = xmm(1), .a = 2 }, .bytes = "\x66\x0f\x6e\xca" },
        .{ .name = "movqx", .r = .{ .d = xmm(1), .a = 10 }, .bytes = "\x66\x49\x0f\x6e\xca" },
        .{ .name = "movdr", .r = .{ .d = 2, .a = xmm(1) }, .bytes = "\x66\x0f\x7e\xca" },
        .{ .name = "movq", .r = .{ .d = xmm(1), .a = xmm(2) }, .bytes = "\xf3\x0f\x7e\xca" },
        .{ .name = "pinsrw", .r = .{ .d = xmm(1), .a = xmm(1), .b = 2 }, .imm = 3, .bytes = "\x66\x0f\xc4\xca\x03" },
        .{ .name = "pextrw", .r = .{ .d = 1, .a = xmm(2) }, .imm = 7, .bytes = "\x66\x0f\xc5\xca\x07" },
        .{ .name = "cvtsi2sd", .r = .{ .d = xmm(1), .a = xmm(1), .b = 2 }, .bytes = "\xf2\x0f\x2a\xca" },
        .{ .name = "cvttsd2siq", .r = .{ .d = 1, .a = xmm(2) }, .bytes = "\xf2\x48\x0f\x2c\xca" },
        .{ .name = "pshufb", .r = r, .bytes = "\x66\x0f\x38\x00\xca" },
        .{ .name = "palignr", .r = r, .imm = 4, .bytes = "\x66\x0f\x3a\x0f\xca\x04" },
        .{ .name = "pmovzxbw", .r = .{ .d = xmm(1), .a = xmm(2) }, .bytes = "\x66\x0f\x38\x30\xca" },
        .{ .name = "pextrb", .r = .{ .d = 2, .a = xmm(1) }, .imm = 5, .bytes = "\x66\x0f\x3a\x14\xca\x05" },
        .{ .name = "pinsrq", .r = .{ .d = xmm(1), .a = xmm(1), .b = 2 }, .imm = 1, .bytes = "\x66\x48\x0f\x3a\x22\xca\x01" },
        .{ .name = "aesenc", .r = r, .bytes = "\x66\x0f\x38\xdc\xca" },
        .{ .name = "aeskeygenassist", .r = .{ .d = xmm(1), .a = xmm(2) }, .imm = 1, .bytes = "\x66\x0f\x3a\xdf\xca\x01" },
        .{ .name = "pclmulqdq", .r = r, .imm = 0x11, .bytes = "\x66\x0f\x3a\x44\xca\x11" },
        .{ .name = "sha256msg1", .r = r, .bytes = "\x0f\x38\xcc\xca" },
        .{ .name = "sha1rnds4", .r = r, .imm = 2, .bytes = "\x0f\x3a\xcc\xca\x02" },
        .{ .name = "crc32b", .r = .{ .d = 0, .a = 0, .b = 6 }, .bytes = "\xf2\x40\x0f\x38\xf0\xc6" },
        .{ .name = "crc32w", .r = .{ .d = 0, .a = 0, .b = 1 }, .bytes = "\x66\xf2\x0f\x38\xf1\xc1" },
        .{ .name = "crc32l", .r = .{ .d = 0, .a = 0, .b = 1 }, .bytes = "\xf2\x0f\x38\xf1\xc1" },
        .{ .name = "crc32q", .r = .{ .d = 0, .a = 0, .b = 1 }, .bytes = "\xf2\x48\x0f\x38\xf1\xc1" },
        .{ .name = "tzcntl", .r = .{ .d = 0, .a = 1 }, .bytes = "\xf3\x0f\xbc\xc1" },
        // Copies: the operand first, the other way round, by way of a register.
        .{ .name = "paddb", .r = .{ .d = xmm(1), .a = xmm(3), .b = xmm(2) }, .bytes = "\x0f\x28\xcb\x66\x0f\xfc\xca" },
        .{ .name = "paddb", .r = .{ .d = xmm(2), .a = xmm(1), .b = xmm(2) }, .bytes = "\x66\x0f\xfc\xd1" },
        .{ .name = "psubb", .r = .{ .d = xmm(2), .a = xmm(1), .b = xmm(2) }, .bytes = "\x44\x0f\x28\xf1\x66\x44\x0f\xf8\xf2\x41\x0f\x28\xd6" },
        // Of the flags.
        .{ .name = "ptest", .r = .{ .d = 0, .a = xmm(1), .b = xmm(2) }, .bytes = "\x66\x0f\x38\x17\xca\x0f\x94\xc0\x0f\xb6\xc0" },
        .{ .name = "ptest", .r = .{ .d = 6, .a = xmm(1), .b = xmm(2) }, .cond = 1, .bytes = "\x66\x0f\x38\x17\xca\x40\x0f\x92\xc6\x40\x0f\xb6\xf6" },
        .{ .name = "ptest", .r = .{ .d = 6, .a = xmm(1), .b = xmm(2) }, .cond = 2, .long = false, .bytes = "\x66\x0f\x38\x17\xca\xbe\x01\x00\x00\x00\x77\x05\xbe\x00\x00\x00\x00" },
        // xmm0
        .{ .name = "pblendvb", .r = .{ .d = xmm(1), .a = xmm(1), .b = xmm(2), .c = xmm(0) }, .bytes = "\x44\x0f\x28\xf1\x66\x44\x0f\x38\x10\xf2\x41\x0f\x28\xce" },
        .{ .name = "sha256rnds2", .r = .{ .d = xmm(1), .a = xmm(1), .b = xmm(0), .c = xmm(3) }, .bytes = "\x44\x0f\x28\xf1" ++ "\x44\x0f\x28\xf8" ++ "\x0f\x28\xc3" ++ "\x45\x0f\x38\xcb\xf7" ++ "\x41\x0f\x28\xc7" ++ "\x41\x0f\x28\xce" },
    };
    for (cases) |c| try check(c);
}

test "bytes, VEX" {
    const r: Regs = .{ .d = xmm(1), .a = xmm(2), .b = xmm(3), .c = xmm(4) };
    const cases = [_]Case{
        .{ .name = "paddb", .r = r, .bytes = "\xc5\xe9\xfc\xcb" },
        .{ .name = "paddb", .r = r, .len = 1, .bytes = "\xc5\xed\xfc\xcb" },
        .{ .name = "paddb", .r = .{ .d = xmm(9), .a = xmm(2), .b = xmm(3) }, .bytes = "\xc5\x69\xfc\xcb" },
        .{ .name = "paddb", .r = .{ .d = xmm(1), .a = xmm(10), .b = xmm(11) }, .bytes = "\xc4\xc1\x29\xfc\xcb" },
        .{ .name = "addps", .r = r, .len = 1, .bytes = "\xc5\xec\x58\xcb" },
        .{ .name = "addsd", .r = r, .bytes = "\xc5\xeb\x58\xcb" },
        .{ .name = "pshufb", .r = r, .len = 1, .bytes = "\xc4\xe2\x6d\x00\xcb" },
        .{ .name = "fmaddps", .r = .{ .d = xmm(1), .a = xmm(1), .b = xmm(2), .c = xmm(3) }, .bytes = "\xc4\xe2\x69\xa8\xcb" },
        .{ .name = "fmaddpd", .r = .{ .d = xmm(1), .a = xmm(1), .b = xmm(2), .c = xmm(3) }, .len = 1, .bytes = "\xc4\xe2\xed\xa8\xcb" },
        .{ .name = "pslldi", .r = .{ .d = xmm(1), .a = xmm(2) }, .imm = 5, .bytes = "\xc5\xf1\x72\xf2\x05" },
        .{ .name = "extractf128", .r = .{ .d = xmm(1), .a = xmm(2) }, .len = 1, .imm = 1, .bytes = "\xc4\xe3\x7d\x19\xd1\x01" },
        .{ .name = "inserti128", .r = r, .len = 1, .imm = 1, .bytes = "\xc4\xe3\x6d\x38\xcb\x01" },
        .{ .name = "perm2i128", .r = r, .len = 1, .imm = 0x20, .bytes = "\xc4\xe3\x6d\x46\xcb\x20" },
        .{ .name = "permq", .r = .{ .d = xmm(1), .a = xmm(2) }, .len = 1, .imm = 0xd8, .bytes = "\xc4\xe3\xfd\x00\xca\xd8" },
        .{ .name = "psllvq", .r = r, .bytes = "\xc4\xe2\xe9\x47\xcb" },
        .{ .name = "pblendvb", .r = r, .bytes = "\xc4\xe3\x69\x4c\xcb\x40" },
        .{ .name = "blendvpd", .r = r, .len = 1, .bytes = "\xc4\xe3\x6d\x4b\xcb\x40" },
        .{ .name = "cvtph2ps", .r = .{ .d = xmm(1), .a = xmm(2) }, .len = 1, .bytes = "\xc4\xe2\x7d\x13\xca" },
        .{ .name = "cvtps2ph", .r = .{ .d = xmm(1), .a = xmm(2) }, .imm = 0, .bytes = "\xc4\xe3\x79\x1d\xd1\x00" },
        .{ .name = "movqx", .r = .{ .d = xmm(1), .a = 2 }, .bytes = "\xc4\xe1\xf9\x6e\xca" },
        .{ .name = "bextrl", .r = .{ .d = 0, .a = 1, .b = 2 }, .bytes = "\xc4\xe2\x68\xf7\xc1" },
        .{ .name = "bzhiq", .r = .{ .d = 0, .a = 1, .b = 2 }, .bytes = "\xc4\xe2\xe8\xf5\xc1" },
        .{ .name = "pdepl", .r = .{ .d = 0, .a = 1, .b = 2 }, .bytes = "\xc4\xe2\x73\xf5\xc2" },
        .{ .name = "pextq", .r = .{ .d = 0, .a = 1, .b = 2 }, .bytes = "\xc4\xe2\xf2\xf5\xc2" },
        .{ .name = "pbroadcastb", .r = .{ .d = xmm(1), .a = xmm(2) }, .len = 1, .bytes = "\xc4\xe2\x7d\x78\xca" },
        .{ .name = "dpbusd", .r = .{ .d = xmm(1), .a = xmm(1), .b = xmm(2), .c = xmm(3) }, .bytes = "\xc4\xe2\x69\x50\xcb" },
        .{ .name = "gf2p8affineqb", .r = r, .imm = 1, .bytes = "\xc4\xe3\xe9\xce\xcb\x01" },
        // SHA has no form with VEX.
        .{ .name = "sha256msg1", .r = .{ .d = xmm(1), .a = xmm(1), .b = xmm(2) }, .bytes = "\x0f\x38\xcc\xca" },
    };
    for (cases) |c0| {
        var c = c0;
        c.vex = true;
        try check(c);
    }
}

test "bytes, EVEX" {
    const r: Regs = .{ .d = xmm(1), .a = xmm(2), .b = xmm(3), .c = 0 };
    const cases = [_]Case{
        .{ .name = "paddd", .r = r, .len = 2, .bytes = "\x62\xf1\x6d\x48\xfe\xcb" },
        .{ .name = "paddq", .r = r, .len = 2, .bytes = "\x62\xf1\xed\x48\xd4\xcb" },
        .{ .name = "addps", .r = r, .len = 2, .bytes = "\x62\xf1\x6c\x48\x58\xcb" },
        .{ .name = "addps", .r = r, .len = 2, .round = 7, .bytes = "\x62\xf1\x6c\x78\x58\xcb" },
        .{ .name = "addpd", .r = r, .len = 2, .bytes = "\x62\xf1\xed\x48\x58\xcb" },
        .{ .name = "pternlogd", .r = .{ .d = xmm(1), .a = xmm(1), .b = xmm(2), .c = xmm(3) }, .imm = 0x96, .bytes = "\x62\xf3\x6d\x08\x25\xcb\x96" },
        // The mask is moved from k1, or to it.
        .{ .name = "pcmpd_k", .r = .{ .d = 0, .a = xmm(2), .b = xmm(3) }, .len = 2, .imm = 1, .bytes = "\x62\xf3\x6d\x48\x1f\xcb\x01\xc5\xf8\x93\xc1" },
        .{ .name = "pblendmd", .r = r, .len = 2, .bytes = "\xc5\xf8\x92\xc8\x62\xf2\x6d\x49\x64\xcb" },
        .{ .name = "pblendmb", .r = r, .len = 2, .bytes = "\xc4\xe1\xfb\x92\xc8\x62\xf2\x6d\x49\x66\xcb" },
    };
    for (cases) |c0| {
        var c = c0;
        c.vex = true;
        try check(c);
    }
}

test "what an encoding lacks is an error" {
    var o: Bytes = .{};
    const r: Regs = .{ .d = xmm(1), .a = xmm(1), .b = xmm(2), .c = xmm(3) };
    const sse: How = .{ .vex = false, .long = true };
    try testing.expectError(error.Unsupported, write(&o, .{ .row = find("paddb").?, .len = 1 }, 0, r, sse));
    try testing.expectError(error.Unsupported, write(&o, .{ .row = find("fmaddps").? }, 0, r, sse));
    try testing.expectError(error.Unsupported, write(&o, .{ .row = find("cmpps").? }, 13, r, sse));
    try testing.expectError(error.Unsupported, write(&o, .{ .row = find("haddps").?, .len = 2 }, 0, r, .{ .vex = true, .long = true }));
    try testing.expectError(error.Unsupported, write(&o, .{ .row = find("crc32q").? }, 0, .{ .b = 1 }, .{ .vex = false, .long = false }));
    try testing.expectError(error.Unsupported, write(&o, .{ .row = 4095 }, 0, r, sse));
}

test "general registers alone do not need AVX" {
    for ([_]bool{ false, true }) |avx| for ([_]bool{ false, true }) |long| {
        const how: How = .{ .vex = avx, .long = long };
        var o: Bytes = .{};
        // pdep eax, ecx, edx
        try write(&o, .{ .row = find("pdepl").? }, 0, .{ .d = 0, .a = 1, .b = 2 }, how);
        try testing.expectEqualSlices(u8, "\xc4\xe2\x73\xf5\xc2", o.slice());
        o = .{};
        // bextr eax, ecx, edx
        try write(&o, .{ .row = find("bextrl").? }, 0, .{ .d = 0, .a = 1, .b = 2 }, how);
        try testing.expectEqualSlices(u8, "\xc4\xe2\x68\xf7\xc1", o.slice());
    };
    var o: Bytes = .{};
    try testing.expectError(error.Unsupported, write(&o, .{ .row = find("vtestps").? }, 0, .{ .a = xmm(1), .b = xmm(2) }, .{ .vex = false, .long = true }));
}

test "an address, and the text" {
    var o: Bytes = .{};
    // vpgatherdd xmm0, [rax + xmm1 * 4], xmm2
    try put(&o, .{ .how = .vex, .pp = .x66, .map = 2, .op = 0x90, .reg = 0, .vvvv = 2, .rm = .{ .mem = .{ .base = 0, .index = 1, .scale = 2 } } });
    try testing.expectEqualSlices(u8, "\xc4\xe2\x69\x90\x04\x88", o.slice());
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("\t.byte 0xc4,0xe2,0x69,0x90,0x04,0x88\n", try text(o.slice(), &b));
    try testing.expectError(error.Unsupported, text(o.slice(), b[0..20]));
}
