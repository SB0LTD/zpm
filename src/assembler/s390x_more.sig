//! Instructions of z/Architecture from the table in s390x_table.sig: vectors, decimal and hexadecimal
//! floating point and the rest. The form of an instruction has one letter for each operand; what the
//! letters mean stands in tools/gen_s390x_table.py and in `run`.

const std = @import("std");
const core = @import("core.sig");
const s390x = @import("s390x.sig");
const table = @import("s390x_table.sig");
const types = @import("types.sig");

const Error = types.Error;
const Inst = s390x.Inst;
const eql = std.mem.eql;

pub fn find(w: []const u8) ?*const table.Row {
    var low: usize = 0;
    var high: usize = table.rows.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const r = &table.rows[middle];
        switch (std.mem.order(u8, r.name, w)) {
            .eq => return r,
            .lt => low = middle + 1,
            .gt => high = middle,
        }
    }
    return null;
}

/// %v17, or %f3 for the first 16; also the number alone.
fn vector(i: *Inst) Error!u64 {
    if (!i.l.eat('%')) {
        const v = try i.a.absolute(i.l);
        if (v < 0 or v > 31) return i.a.fail("there is no vector register {d}", .{v});
        return @intCast(v);
    }
    const w = i.l.word();
    return number(w) orelse return i.a.fail("not a vector register: '%{s}'", .{w});
}
/// The number of the vector register `w`.
pub fn number(w: []const u8) ?u32 {
    if (w.len < 2) return null;
    return switch (w[0]) {
        'v' => s390x.small(w[1..], 31),
        'f' => s390x.small(w[1..], 15),
        else => null,
    };
}
/// The number that DWARF has for %v16 to %v31.
pub fn dwarf(n: u32) u32 {
    const upper = [16]u8{ 68, 72, 69, 73, 70, 74, 71, 75, 76, 80, 77, 81, 78, 82, 79, 83 };
    return upper[n - 16];
}

/// A vector register at `at`; its fifth bit is the bit `high`.
fn place(n: u64, at: u6, high: u6) u64 {
    return ((n & 15) << at) | ((n >> 4) << high);
}

const Far = struct { e: u32, long: bool = false, back: u32 };

pub fn instruction(i: *Inst, r: *const table.Row) Error!void {
    return run(i, r.form, r.word);
}
/// The operands of `form` into `word`, which has 48 bits. How many of them count its upper two say.
pub fn run(i: *Inst, form: []const u8, word: u64) Error!void {
    const a = i.a;
    if (word >> 48 != 0) return a.fail("an instruction has 48 bits", .{});
    const len: u32 = switch (word >> 46) {
        0 => 2,
        3 => 6,
        else => 4,
    };
    var w = word;
    var far: [3]Far = undefined;
    var nfar: usize = 0;
    var label: ?Far = null;
    for (form) |c| {
        switch (c) {
            'a', 'b', 'c', 'd', 'e' => {
                try i.comma();
                const n = try vector(i);
                w |= switch (c) {
                    'a' => place(n, 36, 11),
                    'b' => place(n, 32, 10),
                    'c' => place(n, 28, 9),
                    'd' => place(n, 12, 8),
                    else => place(n, 32, 10) | place(n, 28, 9),
                };
            },
            'A', 'B', 'C', 'D', 'q', 'r', 'y' => {
                const n = try i.reg();
                w |= switch (c) {
                    'A' => n << 36,
                    'B' => n << 32,
                    'C' => n << 28,
                    'D' => n << 12,
                    'q' => n << 20,
                    'r' => n << 16,
                    else => (n << 16) | (n << 28),
                };
            },
            'E' => if (i.more()) {
                w |= try i.reg() << 28;
            },
            'm' => w |= try i.mask() << 12,
            'n' => w |= try i.mask() << 16,
            'o' => w |= try i.mask() << 20,
            'p' => w |= try i.mask() << 24,
            'G' => w |= try i.mask() << 28,
            'R' => w |= try i.mask() << 32,
            'Q' => w |= try i.mask() << 36,
            'F' => w |= try i.mask() << 8,
            'M' => w |= try i.maybe(15) << 12,
            'N' => w |= try i.maybe(15) << 16,
            'O' => w |= try i.maybe(15) << 20,
            'P' => w |= try i.maybe(15) << 24,
            'H' => w |= try i.maybe(15) << 28,
            'g' => w |= try i.number(0, 255) << 24,
            'i' => w |= try i.number(0, 255) << 16,
            'j' => w |= try i.number(0, 255) << 12,
            'f' => w |= try i.number(0, 255) << 32,
            'h' => w |= (try i.number(-128, 255) & 0xff) << 32,
            't' => w |= try i.number(-0x8000, 0xffff) & 0xffff,
            'K' => w |= try i.number(0, 255) << 8,
            'k' => w |= (try i.number(-128, 127) & 0xff) << 8,
            's' => w |= (try i.number(-0x8000, 0x7fff) & 0xffff) << 16,
            'u' => w |= try i.number(0, 0xffff) << 16,
            'w' => w |= try i.number(0, 0xffff) << 12,
            'l' => w |= try i.number(0, 0xfff) << 20,
            'z' => {
                w |= try i.number(0, 63) << 24;
                w |= (try i.number(0, 63) | 0x80) << 16;
                w |= try i.maybe(63) << 8;
            },
            'X', 'S', 'L', 'T', 'Z' => {
                const long = c == 'L' or c == 'T';
                const y = try i.address(c == 'X' or c == 'L' or c == 'Z', false);
                const d = try i.distance(y.e, long);
                w |= (y.b << 28) | (if (long) s390x.split(d) else d << 16);
                if (c == 'Z' and !y.two) return a.fail("a register for the length is missing", .{});
                w |= y.x << @as(u6, if (c == 'Z') 36 else 32);
                far[nfar] = .{ .e = y.e, .long = long, .back = len - 2 };
                nfar += 1;
            },
            'W' => {
                try i.comma();
                const e = try i.displacement();
                w |= try i.distance(e, false) << 16;
                if (!i.l.eat('(')) return a.fail("a vector register is missing in the address", .{});
                w |= place(try vector(i), 32, 10);
                if (i.l.eat(',')) w |= try i.bareReg() << 28;
                if (!i.l.eat(')')) return a.fail("missing ')'", .{});
                far[nfar] = .{ .e = e, .back = len - 2 };
                nfar += 1;
            },
            'Y' => {
                const y = try i.address(false, false);
                w |= (y.b << 12) | try i.distance(y.e, false);
                far[nfar] = .{ .e = y.e, .back = 2 };
                nfar += 1;
            },
            'U', 'V', 'I' => {
                const y = try i.address(false, true);
                const most: i64 = if (c == 'I') 16 else 256;
                // 0 is written as 1, which it is to the processor.
                const n = @max(y.len.?, 1) - 1;
                if (y.len.? < 0 or n >= most) return a.fail("a length of {d} is not possible", .{y.len.?});
                w |= @as(u64, @intCast(n)) << @as(u6, if (c == 'I') 36 else 32);
                const d = try i.distance(y.e, false);
                w |= if (c == 'V') (y.b << 12) | d else (y.b << 28) | (d << 16);
                far[nfar] = .{ .e = y.e, .back = if (c == 'V') 2 else len - 2 };
                nfar += 1;
            },
            'J', 'x' => {
                try i.comma();
                label = .{ .e = try a.expr(i.l), .back = if (c == 'J') 2 else 4 };
            },
            else => return a.fail("this instruction is not supported", .{}),
        }
    }
    try i.emit(w >> @intCast(48 - 8 * len), len);
    for (far[0..nfar]) |f| try i.far(f.e, f.long, f.back);
    // Counted from the beginning of the instruction.
    if (label) |f| try a.fixup(.z_pc16dbl, f.back, f.e, @intCast(len - f.back), 0);
}

/// The formats of `.insn` whose operands stand where those of an instruction of the table do.
pub fn format(name: []const u8) ?[]const u8 {
    const forms = [_][2][]const u8{
        .{ "ris", "AkRS" }, .{ "rrs", "ABmS" }, .{ "rse", "ABS" },  .{ "rxe", "AX" },     .{ "rxf", "DAX" },    .{ "ssf", "SYA" }, .{ "sse", "SY" },
        .{ "si", "Sh" },    .{ "siy", "Th" },   .{ "sil", "St" },   .{ "ss", "ZYB" },     .{ "rsi", "ABJ" },    .{ "rie", "ABx" },
        .{ "vri", "ablmn" }, .{ "vrr", "abcmno" }, .{ "vrs", "AbSm" }, .{ "vrv", "aWm" }, .{ "vrx", "aXm" }, .{ "vsi", "dSf" },
    };
    for (&forms) |*f| if (eql(u8, f[0], name)) return f[1];
    return null;
}

/// The part of the 48 bits `op` that is the number of an instruction of the format `name`: the operands
/// take the place of the other bits.
pub fn code(name: []const u8, op: u64) u64 {
    const upper = 0xff << 40;
    if (name[0] == 'v') return op & (upper | 0xff);
    for ([_][]const u8{ "ris", "rrs", "rse", "rxe", "rxf", "rie", "siy" }) |f| if (eql(u8, f, name)) return op & (upper | 0xff);
    for ([_][]const u8{ "sil", "sse" }) |f| if (eql(u8, f, name)) return op & (0xffff << 32);
    if (eql(u8, name, "ssf")) return op & (upper | (0xf << 32));
    return op & upper;
}

test "the table is sorted" {
    for (table.rows[1..], table.rows[0 .. table.rows.len - 1]) |*r, *before| try std.testing.expect(std.mem.lessThan(u8, before.name, r.name));
    for (&table.rows) |*r| try std.testing.expect(find(r.name).? == r);
}
