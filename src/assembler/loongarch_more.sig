//! Instructions of LoongArch from the table in loongarch_table.sig: vectors of 128 and 256 bits, and
//! what is rarer. What the letters of a form mean stands in tools/gen_loongarch_table.py and in `run`.

const std = @import("std");
const loongarch = @import("loongarch.sig");
const table = @import("loongarch_table.sig");
const types = @import("types.sig");

const Error = types.Error;
const Inst = loongarch.Inst;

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

/// The number of `vr7`, or of `xr7` when `wide`.
pub fn number(name: []const u8, wide: bool) ?u32 {
    if (name.len < 3 or name.len > 4 or name[0] != @as(u8, if (wide) 'x' else 'v') or name[1] != 'r') return null;
    if (name.len == 4 and name[2] == '0') return null;
    var n: u32 = 0;
    for (name[2..]) |c| {
        if (c < '0' or c > '9') return null;
        n = 10 * n + (c - '0');
    }
    return if (n < 32) n else null;
}
fn vector(i: *Inst, wide: bool) Error!u32 {
    try i.comma();
    const w = i.l.word();
    if (w.len != 0 and w[0] == '$') if (number(w[1..], wide)) |n| return n;
    return i.a.fail("not a register for vectors of {s} bits: '{s}'", .{ if (wide) "256" else "128", w });
}

/// `n` bits with a sign that stand for so many bytes times `1 << shift`.
fn distance(i: *Inst, n: u5, shift: u5) Error!u32 {
    const most = @as(i64, 1) << (n + shift - 1);
    const v = try i.number(-most, most - 1);
    if (v & ((@as(u32, 1) << shift) - 1) != 0) return i.a.fail("the distance must be a multiple of {d}", .{@as(u32, 1) << shift});
    return (v >> shift) & ((@as(u32, 1) << n) - 1);
}

pub fn instruction(i: *Inst, r: *const table.Row) Error!void {
    const wide = r.name[0] == 'x' or std.mem.startsWith(u8, r.name, "vext2xv");
    var w = r.word;
    var k: usize = 0;
    while (k < r.form.len) {
        const c = r.form[k];
        k += 1;
        var n: u5 = 0;
        while (k < r.form.len and r.form[k] >= '0' and r.form[k] <= '9') : (k += 1) n = 10 * n + @as(u5, @intCast(r.form[k] - '0'));
        const most = (@as(i64, 1) << n) - 1;
        switch (c) {
            'd' => w |= try vector(i, wide),
            'j' => w |= try vector(i, wide) << 5,
            'k' => w |= try vector(i, wide) << 10,
            'a' => w |= try vector(i, wide) << 15,
            'D' => w |= try i.g(),
            'J' => w |= try i.g() << 5,
            'K' => w |= try i.g() << 10,
            'p' => w |= try i.f(),
            'q' => w |= try i.f() << 5,
            'r' => w |= try i.f() << 10,
            'c' => w |= try i.reg(.flag),
            'u' => w |= try i.number(0, most) << 10,
            'e' => w |= try i.number(0, most),
            's' => w |= try distance(i, n, 0) << 10,
            'o' => w |= try distance(i, n, 12 - n) << 10,
            't' => w |= try distance(i, 8, n) << 10,
            'i' => w |= try i.number(0, most) << 18,
            'w' => w |= try distance(i, 13, 0) << 5,
            'y' => w |= try distance(i, 10, 0) << 5,
            // The last operand, which may be the lower part of an address.
            'l' => return i.low(w, try i.expr(), true),
            else => return i.a.fail("this instruction is not supported", .{}),
        }
    }
    return i.put(w);
}

test "the table is sorted" {
    for (table.rows[1..], table.rows[0 .. table.rows.len - 1]) |*r, *before| try std.testing.expect(std.mem.lessThan(u8, before.name, r.name));
    for (&table.rows) |*r| try std.testing.expect(find(r.name).? == r);
}
