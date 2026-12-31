//! AVX-512: instructions of x86 with an EVEX prefix. x86_evex_table.sig says which forms there are;
//! x86.sig reads the operands and asks here when there is no shorter form.

const std = @import("std");
const types = @import("types.sig");
const core = @import("core.sig");
const x86 = @import("x86.sig");
const table = @import("x86_evex_table.sig");

const Asm = core.Asm;
const Error = types.Error;
const Operand = x86.Operand;
const Row = table.Row;

fn find(name: []const u8) ?*const table.Name {
    var lo: usize = 0;
    var hi: usize = table.names.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, table.names[mid].name, name)) {
            .eq => return &table.names[mid],
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}
pub fn known(name: []const u8) bool {
    return find(name) != null;
}

/// Those that AVX-512 had before they got a shorter form: without {vex} they are EVEX, as with the
/// other assemblers, since not every processor has the shorter one.
pub fn first(name: []const u8) bool {
    for ([_][]const u8{ "vpdpbusd", "vpdpbusds", "vpdpwssd", "vpdpwssds", "vpmadd52luq", "vpmadd52huq", "vcvtneps2bf16" }) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// Bytes of a vector register of this kind when the instruction has the length `l`.
fn length(k: table.Kind, l: u8) u8 {
    return switch (k) {
        .v, .sv => l,
        .h, .sh => @max(16, l / 2),
        .q => @max(16, l / 4),
        .e => @max(16, l / 8),
        .x => 16,
        .y => 32,
        .none, .k, .r32, .r64, .imm8, .mem => 0,
    };
}
/// Bytes of the memory, which short displacements count in.
fn unit(t: table.Tuple, l: u8) u8 {
    return switch (t) {
        .none, .t1 => 1,
        .t2 => 2,
        .t4 => 4,
        .t8 => 8,
        .t16, .m128 => 16,
        .t32 => 32,
        .fvm, .fv2, .fv4, .fv8 => l,
        .hvm, .hv2, .hv4 => l / 2,
        .qvm, .qv2 => l / 4,
        .ovm => l / 8,
        .dup => if (l == 16) 8 else l,
    };
}
/// Bytes of the one element that {1toN} repeats; 0 when there is no such form.
fn element(t: table.Tuple) u8 {
    return switch (t) {
        .fv2, .hv2, .qv2 => 2,
        .fv4, .hv4 => 4,
        .fv8 => 8,
        else => 0,
    };
}

fn fits(row: *const Row, l: u8, k: table.Kind, role: u8, o: *const Operand, h: x86.Hint) bool {
    switch (o.v) {
        .reg => |r| return switch (k) {
            .k => r.class == .mask,
            .r32 => r.class == .gp and r.size == 4,
            .r64 => r.class == .gp and r.size == 8,
            .v, .h, .q, .e, .x, .y => (r.class == .xmm or r.class == .ymm or r.class == .zmm) and r.size == length(k, l),
            else => false,
        },
        .mem => |*m| {
            const indexed = k == .sv or k == .sh;
            if (role != 'm' or !(row.mem or indexed or k == .mem)) return false;
            const index: u8 = if (indexed) length(k, l) else 0;
            if (m.vector != index) return false;
            const size = unit(row.tuple, l);
            if (m.copies != 0) {
                const one = element(row.tuple);
                return one != 0 and m.copies == size / one and (m.size == 0 or m.size == one or h.length != 0);
            }
            // vcompress and vexpand have as much memory as the mask says: some say all of it.
            const packs = row.map == 2 and switch (row.op) {
                0x62, 0x63, 0x88, 0x89, 0x8a, 0x8b => true,
                else => false,
            };
            return m.size == 0 or m.size == size or (packs and m.size == l);
        },
        .imm => |i| {
            if (k != .imm8) return false;
            const v = i.val orelse return true;
            return v >= -128 and v <= 255;
        },
    }
}

/// The form of `name` for these operands; null when none fits.
pub fn encode(a: *Asm, name: []const u8, ops: []const Operand, h: x86.Hint) Error!?x86.Code {
    const n = find(name) orelse return null;
    if (ops.len == 0) return null;
    for (ops[1..]) |*o| if (o.mask != 0 or o.zero) return a.fail("a mask belongs to the operand that is written", .{});
    const round = ops[0].round;
    var size = h.size;
    var best: ?x86.Code = null;
    while (true) {
        var seen: u8 = 0;
        var several = false;
        for (table.rows[n.first..][0..n.count]) |*row| {
            if (row.count() != ops.len) continue;
            const en = @tagName(row.en);
            for ([_]u8{ 16, 32, 64, 16 }, 0..) |l, bit| {
                if ((row.lens & (@as(u8, 1) << @as(u3, @intCast(bit)))) == 0) continue;
                const scalar = bit == 3;
                if (h.length != 0 and (scalar or l != h.length)) continue;
                const ok = for (ops, 0..) |*o, i| {
                    if (!fits(row, l, row.ops[i], en[i], o, h)) break false;
                } else true;
                if (!ok) continue;
                const general: u8 = for (row.ops) |k| {
                    if (k == .r32) break 4;
                    if (k == .r64) break 8;
                } else 0;
                if (size != 0 and size != general) continue;
                if (a.code32 and general == 8) continue;
                switch (round) {
                    .none => {},
                    .sae => if (!row.sae) continue,
                    else => if (!row.round) continue,
                }
                if (round != .none) {
                    if (!scalar and l != 64) return a.fail("only registers of 512 bits have a rounding", .{});
                    for (ops) |*o| if (o.v == .mem) return a.fail("a rounding needs registers only", .{});
                }
                if ((ops[0].mask != 0 and !row.mask) or (ops[0].zero and !row.zero)) return a.fail("'{s}' has no such mask", .{name});
                if (row.needs and ops[0].mask == 0) return a.fail("'{s}' needs a mask", .{name});
                if (ops[0].zero and (ops[0].v == .mem or ops[0].mask == 0)) return a.fail("{{z}} needs a register and a mask", .{});
                for (ops) |*o| if (o.v == .mem and o.v.mem.size == 0 and o.v.mem.copies == 0) {
                    const s = unit(row.tuple, l);
                    if (seen != 0 and seen != s) several = true;
                    seen = s;
                };
                if (best == null) best = try write(a, row, if (scalar) 0 else l, ops);
            }
        }
        if (!several or size != 0) return best;
        size = x86.usualSize(a, name);
        if (size == 0) return a.fail("the size of the memory of '{s}' is not said", .{name});
        best = null;
    }
}

fn write(a: *Asm, row: *const Row, l: u8, ops: []const Operand) Error!x86.Code {
    var c: x86.Code = .{};
    const en = @tagName(row.en);
    var reg: u8 = row.ext;
    var second: u8 = 0;
    var rm: *const Operand = &ops[0];
    for (ops, 0..) |*o, i| switch (en[i]) {
        'm' => rm = o,
        'r' => reg = o.v.reg.num,
        'v' => second = o.v.reg.num,
        else => {},
    };
    // vp2intersect writes two masks, an even one and the next.
    if (row.map == 2 and row.pp == 3 and row.op == 0x68) reg &= 6;
    var b: u8 = 0;
    var x: u8 = 0;
    var top = second >> 4;
    var copies = false;
    switch (rm.v) {
        .reg => |r| {
            b = (r.num >> 3) & 1;
            x = r.num >> 4;
        },
        .mem => |*m| {
            if (m.base != x86.no_reg) b = m.base >> 3;
            if (m.index != x86.no_reg) x = (m.index >> 3) & 1;
            if (m.vector != 0) top = m.index >> 4;
            copies = m.copies != 0;
            if (m.seg != 0) c.put(m.seg, 1);
            if (m.addr != 0 and m.addr != @as(u8, if (a.code32) 4 else 8)) c.put(0x67, 1);
        },
        .imm => {},
    }
    const round = ops[0].round;
    // With a rounding, the length is not said: it can only be the full one.
    const ll: u8 = switch (round) {
        .none => if (l == 64) 2 else if (l == 32) 1 else 0,
        .nearest, .sae => 0,
        .down => 1,
        .up => 2,
        .zero => 3,
    };
    c.put(0x62, 1);
    c.put(((((reg >> 3) & 1) ^ 1) << 7) | ((x ^ 1) << 6) | ((b ^ 1) << 5) | (((reg >> 4) ^ 1) << 4) | row.map, 1);
    c.put((row.w << 7) | ((~second & 15) << 3) | 4 | row.pp, 1);
    c.put((@as(u8, @intFromBool(ops[0].zero)) << 7) | (ll << 5) | (@as(u8, @intFromBool(copies or round != .none)) << 4) | ((top ^ 1) << 3) | ops[0].mask, 1);
    c.put(row.op, 1);
    switch (rm.v) {
        .reg => |r| c.put(0xc0 | ((reg & 7) << 3) | (r.num & 7), 1),
        .mem => |*m| try x86.address(a, &c, m, reg & 7, .{ .unit = if (copies) element(row.tuple) else unit(row.tuple, if (l == 0) 16 else l) }),
        .imm => {},
    }
    for (ops) |*o| switch (o.v) {
        .imm => |i| {
            if (i.val) |v| c.put(@bitCast(v), 1) else {
                c.need(.x_abs8, i.expr);
                c.put(0, 1);
            }
        },
        else => {},
    };
    // A distance counts from the end of the instruction.
    for (c.fix[0..c.fixes]) |*f| if (f.kind.relative()) {
        f.adj = @as(i32, f.at) - c.n;
    };
    return c;
}
