//! The optimizer has a table of vector instructions of its own (src/opt/arm64_vector.sig), derived
//! apart from the one here. Every instruction of it, written as assembly, has to give the same word.

const std = @import("std");
const testing = std.testing;
const types = @import("types.sig");
const entry = @import("assembler.sig");
const table = @import("opt").arm64.vector;
const Shape = table.Shape;

const Text = struct {
    b: [128]u8 = undefined,
    n: usize = 0,
    operands: usize = 0,

    fn add(t: *Text, comptime fmt: []const u8, args: anytype) !void {
        t.n += (try std.fmt.bufPrint(t.b[t.n..], fmt, args)).len;
    }
    fn next(t: *Text) !void {
        try t.add("{s}", .{if (t.operands == 0) " " else ", "});
        t.operands += 1;
    }
    /// A register with elements as in `s`.
    fn reg(t: *Text, n: u32, s: Shape) !void {
        try t.next();
        const name = Shape.texts[@backingInt(s)];
        if (s.isScalar() or s == .w or s == .x) try t.add("{s}{d}", .{ name, n }) else try t.add("v{d}.{s}", .{ n, name });
    }
    fn lane(t: *Text, n: u32, s: Shape, k: u32) !void {
        try t.next();
        try t.add("v{d}.{s}[{d}]", .{ n, Shape.texts[@backingInt(element(s))], k });
    }
    fn number(t: *Text, k: u32) !void {
        try t.next();
        try t.add("#{d}", .{k});
    }
};
fn element(s: Shape) Shape {
    return switch (s.log()) {
        0 => .b,
        1 => .h,
        2 => .s,
        else => .d,
    };
}
/// Elements twice as large, all 16 bytes of them.
fn long(s: Shape) Shape {
    if (s.isScalar()) return switch (s) {
        .b => .h,
        .h => .s,
        else => .d,
    };
    return switch (s.log()) {
        0 => .h8,
        1 => .s4,
        else => .d2,
    };
}
fn ends(x: []const u8, y: []const u8) bool {
    return std.mem.endsWith(u8, x, y);
}
fn starts(x: []const u8, y: []const u8) bool {
    return std.mem.startsWith(u8, x, y);
}

/// The registers are 4 for the result, 5, 6 and 7 for the operands that are not it.
fn spell(t: *Text, i: i64, n: u32) !void {
    const row = table.rowOf(i);
    const s = table.shapeOf(i);
    const x = table.describe(i);
    const float = row.name[0] == 'f';
    var name = row.name;
    if (starts(name, "pair_")) {
        name = name[5..];
    } else if (ends(name, "_e") or ends(name, "_n") or ends(name, "_h") or ends(name, "_s")) {
        name = name[0 .. name.len - 2];
    } else if (starts(name, "cvt_") or std.mem.eql(u8, name, "fmov_to")) {
        name = if (name[0] == 'c') "fcvt" else "fmov";
    } else if (row.form == .float_type) {
        name = name[0..std.mem.findScalarLast(u8, name, '_').?];
    } else if (std.mem.eql(u8, name, "dupr")) {
        name = "dup";
    } else if (std.mem.eql(u8, name, "insr")) name = "ins";
    // Against zero.
    const zero = ends(name, "z") and std.mem.find(u8, name, "cm") != null;
    if (zero) name = name[0 .. name.len - 1];
    try t.add("{s}{s}", .{ name, switch (row.sig) {
        .long1, .long2, .long_into2, .wide, .narrow1, .narrow2 => if (s.isQ()) "2" else "",
        else => "",
    } });
    if (row.sig == .pair) try t.add("p", .{});
    // What the last operands of one form have in place of the shape.
    const narrow: Shape = if (std.mem.find(u8, name, "dot") != null and name[0] != 'b') (if (s.isQ()) .b16 else .b8) else if (ends(name, "mmla") and name[0] != 'b') .b16 else if (row.form == .ext) (if (s.isQ()) .b16 else .b8) else if (starts(name, "bf")) (if (s.isQ()) .h8 else .h4) else s;
    switch (row.sig) {
        .one, .s1 => {
            const eq = std.mem.eql;
            try t.reg(4, if (eq(u8, row.name, "cvt_hs")) .s else s);
            try t.reg(5, if (eq(u8, row.name, "cvt_sh") or eq(u8, row.name, "bfcvt")) .s else s);
        },
        .three => for (4..8) |r| try t.reg(@intCast(r), s),
        .two, .into1, .into2 => {
            try t.reg(4, if (row.form == .ext) (if (s.isQ()) .b16 else .b8) else s);
            try t.reg(5, narrow);
            if (row.sig != .into1) {
                if (row.form == .lane) {
                    if (narrow != s) {
                        try t.next();
                        try t.add("v6.4b[{d}]", .{n});
                    } else try t.lane(6, s, n);
                } else if (starts(name, "fmlal") or starts(name, "fmlsl")) {
                    // Halves, as many as there are results.
                    const h: []const u8 = if (s.isQ()) "4h" else "2h";
                    t.n -= "v5.4s".len;
                    try t.add("v5.{s}, v6.{s}", .{ h, h });
                } else try t.reg(6, narrow);
            }
        },
        .long1, .long2, .long_into2 => {
            if (starts(name, "pmull") and s.log() == 3) {
                try t.next();
                try t.add("v4.1q", .{});
            } else try t.reg(4, long(s));
            try t.reg(5, s);
            if (row.sig != .long1) {
                if (row.form == .lane) try t.lane(6, s, n) else try t.reg(6, s);
            } else if (std.mem.eql(u8, name, "shll")) try t.number(s.bits());
        },
        .wide => {
            try t.reg(4, long(s));
            try t.reg(5, long(s));
            try t.reg(6, s);
        },
        .narrow1, .narrow2 => {
            try t.reg(4, s);
            try t.reg(5, long(s));
            if (row.sig == .narrow2) try t.reg(6, long(s));
        },
        .across, .across_long, .pair => {
            try t.reg(4, if (row.sig == .across_long) long(element(s)) else element(s));
            try t.reg(5, s);
        },
        .from_gp => {
            try t.reg(4, s);
            try t.reg(5, if (s.log() == 3) .x else .w);
        },
        .to_gp => {
            try t.reg(4, if (s.log() == 3) .x else .w);
            if (s.isScalar()) try t.reg(5, s) else try t.lane(5, s, n);
        },
        .from_w, .from_x => {
            try t.reg(4, s);
            try t.reg(5, if (row.sig == .from_x) .x else .w);
        },
        .to_w, .to_x => {
            try t.reg(4, if (row.sig == .to_x) .x else .w);
            try t.reg(5, s);
        },
        .into_gp => {
            try t.lane(4, s, n);
            try t.reg(5, if (s.log() == 3) .x else .w);
        },
        .of_any => {
            try t.reg(4, s);
            try t.lane(5, s, n);
        },
        .into_any => {
            try t.lane(4, s, n & 15);
            try t.lane(5, s, n >> 4);
        },
        .table, .table_into => {
            try t.reg(4, s);
            try t.add(", {{v5.16b}}", .{});
            try t.reg(6, s);
        },
        .q1, .q_into1 => {
            try t.reg(4, s);
            try t.reg(5, s);
        },
        .q2, .q3, .q_into2 => {
            // The two hashes are named by whole registers.
            const both = starts(name, "sha256h") or starts(name, "sha512h");
            for ([_]u32{ 4, 5 }) |r| if (both) {
                try t.next();
                try t.add("q{d}", .{r});
            } else try t.reg(r, if (r == 4) s else narrow);
            if (row.form == .two_bits) try t.lane(6, s, n) else try t.reg(6, narrow);
            if (row.sig == .q3) try t.reg(7, s);
        },
        .qsq => {
            try t.add(" q4, s5", .{});
            t.operands = 2;
            try t.reg(6, s);
        },
        .crc => {
            try t.add(" w4, w5", .{});
            t.operands = 2;
            try t.reg(6, s);
        },
        .halves => return error.SkipZigTest,
    }
    if (zero) try t.add("{s}", .{if (float) ", #0.0" else ", #0"});
    switch (x.imm) {
        .left, .right, .six, .whole32, .whole64 => try t.number(n),
        .elements => try t.number(n * s.bits() / 8),
        .rotate4, .rotate2 => try t.number(n * 90),
        else => {},
    }
}

/// `saddlp` and its like: results twice as large, half as many.
fn pairsLong(t: *Text, i: i64) !void {
    const s = table.shapeOf(i);
    try t.add("{s}", .{table.rowOf(i).name});
    try t.reg(4, switch (s) {
        .b8 => .h4,
        .b16 => .h8,
        .h4 => .s2,
        .h8 => .s4,
        .s2 => .d1,
        else => .d2,
    });
    try t.reg(5, s);
}

var mem: [2 << 20]u8 align(16) = undefined;

test "the optimizer's vector instructions have the words of the assembler's" {
    var count: usize = 0;
    var wrong: usize = 0;
    for (0..table.table.len) |r| for (0..Shape.texts.len) |k| {
        const i = table.index(r, @fromBackingInt(@as(u5, @intCast(k))));
        if (!table.known(i) or i == table.join_halves) continue;
        const x = table.describe(i);
        const lanes = (if (table.shapeOf(i).isQ()) @as(u32, 128) else 64) / x.bits;
        const numbers: [2]u32 = switch (x.imm) {
            .none => .{ 0, 0 },
            .left => .{ 0, x.bits - 1 },
            .right => .{ 1, x.bits },
            .whole32 => .{ 1, 32 },
            .whole64 => .{ 1, 64 },
            .lane => .{ 0, 128 / x.bits - 1 },
            .lanes => .{ 16 * (128 / x.bits - 1), lanes - 1 },
            .elements => .{ 0, lanes - 1 },
            .rotate4 => .{ 0, 3 },
            .rotate2 => .{ 1, 3 },
            .six => .{ 0, 63 },
            .two_bits => .{ 0, 3 },
        };
        for (numbers) |n| {
            var t: Text = .{};
            const name = table.table[r].name;
            if (ends(name, "addlp") or ends(name, "adalp")) try pairsLong(&t, i) else try spell(&t, i, n);
            const source = t.b[0..t.n];
            const want = try table.encode(i, 4, if (x.tied) 4 else 5, if (x.tied) 5 else 6, if (x.tied) 6 else 7, n);
            var diag: types.Diag = .{};
            const out = entry.assemble(source, .{ .target = .{ .arch = .aarch64, .format = .elf } }, &mem, &diag) catch |err| {
                std.debug.print("{s}: {t} {s}\n", .{ source, err, diag.message() });
                wrong += 1;
                continue;
            };
            const got = std.mem.readInt(u32, out.sections[0].bytes[0..4], .little);
            if (got != want) {
                std.debug.print("{s}: the table has {x}, the assembler {x}\n", .{ source, want, got });
                wrong += 1;
            }
            count += 1;
        }
    };
    try testing.expectEqual(@as(usize, 0), wrong);
    try testing.expect(count > 1000);
}
