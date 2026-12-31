//! What the functions of `arm_neon.h` do on 32-bit ARM: machine_test.sig's cases with the recipes that
//! this processor needs, and its results. Every case runs as written, after the passes, and as machine
//! code in both instruction sets. Then every instruction of the table by itself.

const std = @import("std");
const opt = @import("opt.sig");
const testing = @import("testing.sig");
const testing32 = @import("testing32.sig");
const machine_test = @import("machine_test.sig");
const ir = opt.ir;
const V = ir.V;
const P = opt.arm32.vector;
const Operand = machine_test.Operand;
const Case = struct { name: []const u8, recipe: []const u8, args: []const Operand, want: []const machine_test.Want };

/// Where the results go.
const at = 128;

const Ctx = struct {
    f: *ir.Func,
    b: ir.B,
    pub fn add(c: Ctx, i: ir.Inst) ir.Error!V {
        return c.f.append(c.b, i);
    }
};

fn start(s: *ir.Scratch) !ir.Func {
    s.* = .{ .mem = &memory_ };
    var f: ir.Func = try .init(s, .{ .insts = 4000, .blocks = 8, .extra = 400, .slots = 64 });
    f.ptr = .i32;
    return f;
}
fn build(f: *ir.Func, recipe: []const u8, operands: []const Operand) !usize {
    const b = try f.newBlock();
    const c: Ctx = .{ .f = f, .b = b };
    const memory = try c.add(.{ .op = .param, .ty = .i32, .aux = testing.params32[0].loc });
    var args: [10]opt.machine.Arg = undefined;
    for (operands, args[0..operands.len]) |x, *a| a.* = switch (x) {
        .s => |v| .{ .v = try c.add(.{ .op = .iconst, .ty = .f32, .imm = v }) },
        .d => |v| .{ .v = try c.add(.{ .op = .iconst, .ty = .f64, .imm = @bitCast(v) }) },
        .q => |v| .{ .v = try c.add(.{
            .op = .machine,
            .ty = .v16i8,
            .a = try c.add(.{ .op = .iconst, .ty = .f64, .imm = @bitCast(@as(u64, @truncate(v))) }),
            .b = try c.add(.{ .op = .iconst, .ty = .f64, .imm = @bitCast(@as(u64, @truncate(v >> 64))) }),
            .imm = P.join_halves,
        }) },
        .w => |v| .{ .v = try c.add(.{ .op = .iconst, .ty = .i32, .imm = @as(i32, @bitCast(v)) }) },
        .x => |v| .{ .v = try c.add(.{ .op = .iconst, .ty = .i64, .imm = @bitCast(v) }) },
        .n => |v| .{ .v = try c.add(.{ .op = .iconst, .ty = .i32, .imm = v }), .imm = v },
        .p => |v| .{ .v = try c.add(.{ .op = .add, .ty = .i32, .a = memory, .b = try c.add(.{ .op = .iconst, .ty = .i32, .imm = v }) }) },
    };
    var e: opt.machine.For(P) = .{ .f = f, .args = args[0..operands.len] };
    var out: [opt.machine.max_results]V = undefined;
    const n = try e.build(c, recipe, &out);
    for (out[0..n], 0..) |v, k| _ = try c.add(.{ .op = .store, .ty = f.typeOf(v), .a = memory, .c = v, .imm = at + 16 * @as(i64, @intCast(k)) });
    const zero = try c.add(.{ .op = .iconst, .ty = .i64, .imm = 0 });
    const r = try f.newExtra(3);
    f.extra[r..][0..3].* = .{ 1, zero, ir.Loc.gp(0) };
    _ = try c.add(.{ .op = .ret, .aux = r });
    return n;
}

var memory_: [32 << 20]u8 align(16) = undefined;

const input: testing.Inputs = blk: {
    var in: testing.Inputs = @splat(0);
    in[0] = @bitCast(testing.base);
    break :blk in;
};

fn run(recipe: []const u8, args: []const Operand, wants: []const machine_test.Want) !void {
    for ([_]bool{ false, true }) |thumb| {
        var s: ir.Scratch = undefined;
        var f = try start(&s);
        const n = try build(&f, recipe, args);
        try opt.cfg.analyze(&f, &s);
        const want = try testing.interpret(&f, &s, input, 1000, true);
        try std.testing.expectEqual(@as(u64, 0), want.ret);
        for (wants, 0..) |w, k| switch (w) {
            .bits => |y| {
                try std.testing.expectEqual(wants.len, n);
                const got = std.mem.readInt(u128, want.mem[at + 16 * k ..][0..16], .little);
                const all = @as(u128, std.math.maxInt(u128)) >> @intCast(128 - y[0]);
                try std.testing.expectEqual(y[1], got & all);
            },
            .mem => |y| {
                var bytes: [64]u8 = undefined;
                try std.testing.expectEqualSlices(u8, try std.fmt.hexToBytes(&bytes, y[1]), want.mem[y[0]..][0 .. y[1].len / 2]);
                // And not a byte more.
                for (want.mem, 0..) |m, i| if (i < y[0] or i >= y[0] + y[1].len / 2) try std.testing.expectEqual(@as(u8, @truncate(i *% 37 +% 11)), m);
            },
        };
        try opt.optimize(&f, &s, .{ .bytes = 16, .mul32 = true, .small = true, .masks = true, .double = false, .divide = false });
        try std.testing.expectEqual(want, try testing.interpret(&f, &s, input, 1000, true));
        try testing32.checkNeon(&f, &s, thumb, input, want);
    }
}

test "recipes: what the functions of arm_neon.h do on 32-bit ARM" {
    for (cases) |x| run(x.recipe, x.args, x.want) catch |e| {
        std.debug.print("{s}: {s}\n", .{ x.name, x.recipe });
        return e;
    };
}

test "recipes: every instruction of 32-bit ARM, as machine code" {
    var ran: u32 = 0;
    var i = P.first;
    while (i < P.first + P.table.len * 32) : (i += 1) {
        if (!P.known(i)) continue;
        const x = P.describe(i);
        var args: [3]Operand = undefined;
        var buf: [48]u8 = undefined;
        var n: usize = 0;
        for (x.args) |k| {
            const y: u128 = 0x3f12_8001_41ff_7f03_c0a5_0002_40e0_0001 +% 0x0003_0101_0011_0203_0001_0301_0005_0107 * @as(u128, n);
            args[n] = switch (k) {
                .none => continue,
                .s => .{ .s = @truncate(y) },
                .d, .v => .{ .d = @truncate(y) },
                .q => .{ .q = y },
                .w => .{ .w = @truncate(y) },
                .x => .{ .x = @truncate(y) },
            };
            n += 1;
        }
        // The first number that the instruction has room for.
        const text = for ([_][]const u8{ "", " #0", " #1", " #90", " #0 #0" }) |number| {
            const t = try std.fmt.bufPrint(&buf, "{s}.{s}{s}{s}", .{ P.rowOf(i).name, P.Shape.texts[@intCast(i & 31)], ([_][]const u8{ "", " 0", " 0 1", " 0 1 2" })[n], number });
            var s: ir.Scratch = undefined;
            var f = try start(&s);
            _ = build(&f, t, args[0..n]) catch |e| if (e == error.Unsupported) continue else return e;
            break t;
        } else {
            std.debug.print("{s}\n", .{P.rowOf(i).name});
            return error.TestUnexpectedResult;
        };
        run(text, args[0..n], &.{}) catch |e| {
            std.debug.print("{s}\n", .{text});
            return e;
        };
        ran += 1;
    }
    try std.testing.expect(ran > 400);
}

test "recipes: what 32-bit ARM does not have is refused" {
    for ([_]struct { []const u8, []const Operand }{
        .{ "mul.2d 0 1", &.{ .{ .q = 1 }, .{ .q = 2 } } },
        .{ "fadd.2d 0 1", &.{ .{ .q = 1 }, .{ .q = 2 } } },
        .{ "fdiv.4s 0 1", &.{ .{ .q = 1 }, .{ .q = 2 } } },
        .{ "addp.4s 0 1", &.{ .{ .q = 1 }, .{ .q = 2 } } },
        .{ "add.4s 0 1", &.{ .{ .q = 1 }, .{ .d = 2 } } },
        .{ "sshr.4s 0 #0", &.{.{ .q = 1 }} },
        .{ "umov.16b 0 1", &.{ .{ .q = 1 }, .{ .n = 16 } } },
        .{ "umov.8b 0 1", &.{ .{ .d = 1 }, .{ .w = 1 } } },
        .{ "add.4s a0 1", &.{ .{ .q = 1 }, .{ .q = 2 } } },
    }) |x| {
        var s: ir.Scratch = undefined;
        var f = try start(&s);
        std.testing.expectError(error.Unsupported, build(&f, x[0], x[1])) catch |e| {
            std.debug.print("{s}\n", .{x[0]});
            return e;
        };
    }
}

const cases = [_]Case{
    .{ .name = "vrecpe_f32", .recipe = "frecpe.2s 0", .args = &.{.{ .d = 0x400000003f800000 }}, .want = &.{.{ .bits = .{ 64, 0x3eff80003f7f8000 } }} },
    .{ .name = "vrecpe_f32", .recipe = "frecpe.2s 0", .args = &.{.{ .d = 0xff80000080000000 }}, .want = &.{.{ .bits = .{ 64, 0x80000000ff800000 } }} },
    .{ .name = "vrsqrte_f32", .recipe = "frsqrte.2s 0", .args = &.{.{ .d = 0x408000003f800000 }}, .want = &.{.{ .bits = .{ 64, 0x3eff80003f7f8000 } }} },
    .{ .name = "vrsqrte_f32", .recipe = "frsqrte.2s 0", .args = &.{.{ .d = 0xbf80000000000000 }}, .want = &.{.{ .bits = .{ 64, 0x7fc000007f800000 } }} },
    .{ .name = "vrecpe_u32", .recipe = "urecpe.2s 0", .args = &.{.{ .d = 0x8000000000000001 }}, .want = &.{.{ .bits = .{ 64, 0xff800000ffffffff } }} },
    .{ .name = "vrsqrte_u32", .recipe = "ursqrte.2s 0", .args = &.{.{ .d = 0x400000003fffffff }}, .want = &.{.{ .bits = .{ 64, 0xff800000ffffffff } }} },
    .{ .name = "vqaddq_s8", .recipe = "sqadd.16b 0 1", .args = &.{ .{ .q = 0x1220b0c937ff2d37f11007f7f7f0c01 }, .{ .q = 0x80e0ff3e014cec507f9e005f7f0192 } }, .want = &.{ .{ .bits = .{ 128, 0x1a2eb0bd17f3ebf7f7f9e7f7f7f0d93 } } } },
    .{ .name = "vqaddq_s8", .recipe = "sqadd.16b 0 1", .args = &.{ .{ .q = 0x8072feff00f11194ff50cac3f680ff80 }, .{ .q = 0x13be2fc4780e28014ea01ff009c8058 } }, .want = &.{ .{ .bits = .{ 128, 0x817fe0fb4780f380133acbc2f68080d8 } } } },
    .{ .name = "vqadd_u16", .recipe = "uqadd.4h 0 1", .args = &.{ .{ .d = 0x8000ffff7fff0001 }, .{ .d = 0xa7ab7ffff3fe9c1c } }, .want = &.{ .{ .bits = .{ 64, 0xffffffffffff9c1d } } } },
    .{ .name = "vqadd_u16", .recipe = "uqadd.4h 0 1", .args = &.{ .{ .d = 0x8f2cdfe0def80dd2 }, .{ .d = 0x10fef7b456623 } }, .want = &.{ .{ .bits = .{ 64, 0x8f2defcfffff73f5 } } } },
    .{ .name = "vqaddq_s64", .recipe = "sqadd.2d 0 1", .args = &.{ .{ .q = 0xf49c81a358ca0570dc1951c2442f9 }, .{ .q = 0x68739fa9d1de2a019f9919c895fd7b3 } }, .want = &.{ .{ .bits = .{ 128, 0x69683c2b7536f4071075331a5841aac } } } },
    .{ .name = "vqaddq_s64", .recipe = "sqadd.2d 0 1", .args = &.{ .{ .q = 0xa268aa872607679d0000000000000001 }, .{ .q = 0x1f7296ab7961fd92ffffffffffffffff } }, .want = &.{ .{ .bits = .{ 128, 0xc1db41329f69652f0000000000000000 } } } },
    .{ .name = "vqsubq_u8", .recipe = "uqsub.16b 0 1", .args = &.{ .{ .q = 0xc701e8ffdd4c06b0873401bd004f7780 }, .{ .q = 0x7f560114f4b9727f7800bb7fcdd101a2 } }, .want = &.{ .{ .bits = .{ 128, 0x4800e7eb000000310f34003e00007600 } } } },
    .{ .name = "vqsubq_u8", .recipe = "uqsub.16b 0 1", .args = &.{ .{ .q = 0x9cce7f01b9be80a22d33c81e15587a9c }, .{ .q = 0xe7a95a0f805301013601ef00058ceffa } }, .want = &.{ .{ .bits = .{ 128, 0x252500396b7fa10032001e10000000 } } } },
    .{ .name = "vqsub_s32", .recipe = "sqsub.2s 0 1", .args = &.{ .{ .d = 0x806c10b5d3bf6d01 }, .{ .d = 0x4c9d78d00000001 } }, .want = &.{ .{ .bits = .{ 64, 0x80000000d3bf6d00 } } } },
    .{ .name = "vqsub_s32", .recipe = "sqsub.2s 0 1", .args = &.{ .{ .d = 0xc6c91b92 }, .{ .d = 0x80000000265974a7 } }, .want = &.{ .{ .bits = .{ 64, 0x7fffffffa06fa6eb } } } },
    .{ .name = "vqsubq_u64", .recipe = "uqsub.2d 0 1", .args = &.{ .{ .q = 0x7fffffffffffffff8e752fdf1ece615d }, .{ .q = 0x8f6f915fe21b37cac8c614b27b8444d1 } }, .want = &.{ .{ .bits = .{ 128, 0x0 } } } },
    .{ .name = "vqsubq_u64", .recipe = "uqsub.2d 0 1", .args = &.{ .{ .q = 0x1 }, .{ .q = 0x1038f0b5e998d0ee072235c28fcd7f40 } }, .want = &.{ .{ .bits = .{ 128, 0x0 } } } },
    .{ .name = "vaddq_s8", .recipe = "add.16b 0 1", .args = &.{ .{ .q = 0xe5ff6d126423337fede03f7a7fb19b9c }, .{ .q = 0x8404800417016780d52965bff740a9f0 } }, .want = &.{ .{ .bits = .{ 128, 0x6903ed167b249affc209a43976f1448c } } } },
    .{ .name = "vaddq_s8", .recipe = "add.16b 0 1", .args = &.{ .{ .q = 0x1201ffb37f67d1d90101ff00c91c83 }, .{ .q = 0xffac4a87ff00f83d0b446a5600117fcd } }, .want = &.{ .{ .bits = .{ 128, 0xffbe4b86b27f5f0ee4456b5500da9b50 } } } },
    .{ .name = "vsub_s64", .recipe = "sub.d 0 1", .args = &.{ .{ .d = 0x401d68fbfe977c56 }, .{ .d = 0x0 } }, .want = &.{ .{ .bits = .{ 64, 0x401d68fbfe977c56 } } } },
    .{ .name = "vsub_s64", .recipe = "sub.d 0 1", .args = &.{ .{ .d = 0xfa6197748d118e37 }, .{ .d = 0x8000000000000000 } }, .want = &.{ .{ .bits = .{ 64, 0x7a6197748d118e37 } } } },
    .{ .name = "vmulq_u16", .recipe = "mul.8h 0 1", .args = &.{ .{ .q = 0xb4eb0001fb814eca64a18bc080008000 }, .{ .q = 0xaba880000001e13e0000d64458f923c4 } }, .want = &.{ .{ .bits = .{ 128, 0xb3388000fb819eec00009f0080000000 } } } },
    .{ .name = "vmulq_u16", .recipe = "mul.8h 0 1", .args = &.{ .{ .q = 0xffff52d3f8fdffff80000001ffff9949 }, .{ .q = 0x7fff000000003373ffff80000001 } }, .want = &.{ .{ .bits = .{ 128, 0x2d2d000000008000ffff80009949 } } } },
    .{ .name = "vadd_p8", .recipe = "eor.8b 0 1", .args = &.{ .{ .d = 0x7f7e5398b7277f01 }, .{ .d = 0x4d5c023b3a0b70b } }, .want = &.{ .{ .bits = .{ 64, 0x7bab93bb0487c80a } } } },
    .{ .name = "vadd_p8", .recipe = "eor.8b 0 1", .args = &.{ .{ .d = 0xa080f50115b1b695 }, .{ .d = 0x40bea8e5bf807d7f } }, .want = &.{ .{ .bits = .{ 64, 0xe03e5de4aa31cbea } } } },
    .{ .name = "vrhaddq_u8", .recipe = "urhadd.16b 0 1", .args = &.{ .{ .q = 0x807f80b1f80022ff01329dff618001d8 }, .{ .q = 0xe03b007fff7f7fee01fef70004008c1e } }, .want = &.{ .{ .bits = .{ 128, 0xb05d4098fc4051f70198ca803340477b } } } },
    .{ .name = "vrhaddq_u8", .recipe = "urhadd.16b 0 1", .args = &.{ .{ .q = 0xc15cde6440e6321effff6001678006 }, .{ .q = 0xe9ffc0690c34f066cf6dff50ff264900 } }, .want = &.{ .{ .bits = .{ 128, 0x75e08ea4383aeb4c77b6ff5880476503 } } } },
    .{ .name = "vhsub_s16", .recipe = "shsub.4h 0 1", .args = &.{ .{ .d = 0xffffffff80002097 }, .{ .d = 0x11ea77fff3d19 } }, .want = &.{ .{ .bits = .{ 64, 0xfffff0ac8000f1bf } } } },
    .{ .name = "vhsub_s16", .recipe = "shsub.4h 0 1", .args = &.{ .{ .d = 0xff1873f67f407fff }, .{ .d = 0x100016d6b } }, .want = &.{ .{ .bits = .{ 64, 0xff8c39fa3f9f094a } } } },
    .{ .name = "vhadd_s32", .recipe = "shadd.2s 0 1", .args = &.{ .{ .d = 0x7fffffffffffffff }, .{ .d = 0x69ac0f0300000000 } }, .want = &.{ .{ .bits = .{ 64, 0x74d60781ffffffff } } } },
    .{ .name = "vhadd_s32", .recipe = "shadd.2s 0 1", .args = &.{ .{ .d = 0x607a4732beef67fb }, .{ .d = 0x9304106e00000000 } }, .want = &.{ .{ .bits = .{ 64, 0xf9bf2bd0df77b3fd } } } },
    .{ .name = "vqdmulhq_s16", .recipe = "sqdmulh.8h 0 1", .args = &.{ .{ .q = 0xf435a552000117b4dce4877b2039 }, .{ .q = 0x1c879f8e47fff000bf7e1e54c8000 } }, .want = &.{ .{ .bits = .{ 128, 0x51d050900000002023a1924dfc7 } } } },
    .{ .name = "vqdmulhq_s16", .recipe = "sqdmulh.8h 0 1", .args = &.{ .{ .q = 0x4dc40000000100007513d8b4b8c30000 }, .{ .q = 0x7fff7fffffff9538ffff1cb48000a060 } }, .want = &.{ .{ .bits = .{ 128, 0x4dc30000ffff0000fffff730473d0000 } } } },
    .{ .name = "vqrdmulh_s32", .recipe = "sqrdmulh.2s 0 1", .args = &.{ .{ .d = 0xffffffff80000000 }, .{ .d = 0x7fffffffe23f03cc } }, .want = &.{ .{ .bits = .{ 64, 0xffffffff1dc0fc34 } } } },
    .{ .name = "vqrdmulh_s32", .recipe = "sqrdmulh.2s 0 1", .args = &.{ .{ .d = 0x8000000000000001 }, .{ .d = 0x14eb19fca } }, .want = &.{ .{ .bits = .{ 64, 0xffffffff00000001 } } } },
    .{ .name = "vqrdmlahq_s16", .recipe = "sqrdmlah.8h 0 1 2", .args = &.{ .{ .q = 0xffff65778000b2213a0e800014c2aca9 }, .{ .q = 0x2ff37fffffff000131a54fcc8000813f }, .{ .q = 0x8000b5b92454000080007fffaa507c2c } }, .want = &.{ .{ .bits = .{ 128, 0xd00c1b318000b2210869cfcb6a728000 } } } },
    .{ .name = "vqrdmlahq_s16", .recipe = "sqrdmlah.8h 0 1 2", .args = &.{ .{ .q = 0xfc278000082a7fff54490000bb93b647 }, .{ .q = 0x1677d26fc4cb0001e29affff00000001 }, .{ .q = 0xcda70000800080008000316a7fff8000 } }, .want = &.{ .{ .bits = .{ 128, 0xf3518000435f7ffe71af0000bb93b646 } } } },
    .{ .name = "vqrdmlsh_s32", .recipe = "sqrdmlsh.2s 0 1 2", .args = &.{ .{ .d = 0x41cbcc3a }, .{ .d = 0x55c0a74d56cd42d2 }, .{ .d = 0xffffffff9df24d5e } }, .want = &.{ .{ .bits = .{ 64, 0x17fffffff } } } },
    .{ .name = "vqrdmlsh_s32", .recipe = "sqrdmlsh.2s 0 1 2", .args = &.{ .{ .d = 0x7fffffff4c22cab7 }, .{ .d = 0x10b99ac9a24c8407 }, .{ .d = 0x8000000000000001 } }, .want = &.{ .{ .bits = .{ 64, 0x7fffffff4c22cab8 } } } },
    .{ .name = "vabdq_u8", .recipe = "uabd.16b 0 1", .args = &.{ .{ .q = 0xe2297fa63f6414c8ff01c5ff807ee962 }, .{ .q = 0x12f32ff7f4b1fc6bfe4802cb5800000 } }, .want = &.{ .{ .bits = .{ 128, 0xe1064d5940190b0240e345d33502e962 } } } },
    .{ .name = "vabdq_u8", .recipe = "uabd.16b 0 1", .args = &.{ .{ .q = 0x727feed3013b0a80d100fd007ffe007f }, .{ .q = 0x2780688c00ffffd101ff00ff597ff2c6 } }, .want = &.{ .{ .bits = .{ 128, 0x4b01864701c4f551d0fffdff267ff247 } } } },
    .{ .name = "vabaq_s16", .recipe = "saba.8h 0 1 2", .args = &.{ .{ .q = 0xdd3f6a017fff0000aaf568e765d41755 }, .{ .q = 0x75fd7fffd2032814000067ac327bcd5e }, .{ .q = 0xeced00012558bcbc7fff80007fff2146 } }, .want = &.{ .{ .bits = .{ 128, 0x664fe9ffd3546b582af45093b3586b3d } } } },
    .{ .name = "vabaq_s16", .recipe = "saba.8h 0 1 2", .args = &.{ .{ .q = 0x634d7fff7b940b220001ce01ce088000 }, .{ .q = 0x280f800090bfd4459d5e0001e4217fff }, .{ .q = 0x4e64d9587fffffffac187fff00011f80 } }, .want = &.{ .{ .bits = .{ 128, 0x89a2d9576ad436dc0ebb4dffe9e8e07f } } } },
    .{ .name = "vmlsq_s32", .recipe = "mls.4s 0 1 2", .args = &.{ .{ .q = 0x7037e0345e1134236cfd49404ee6f4ff }, .{ .q = 0xc7ac6f377262b8a97d4ffa0f00000000 }, .{ .q = 0x80000000112ed1df80000000d627d2b8 } }, .want = &.{ .{ .bits = .{ 128, 0xf037e034b9f25fececfd49404ee6f4ff } } } },
    .{ .name = "vmlsq_s32", .recipe = "mls.4s 0 1 2", .args = &.{ .{ .q = 0x150dbf6a0a68253a8299ed6ecd625a7f }, .{ .q = 0xa71a56c67fffffff82f0779d50505652 }, .{ .q = 0x1c0df645bb69e1f00000000022dd113c } }, .want = &.{ .{ .bits = .{ 128, 0xab84180cc5d2072a8299ed6e3c08ad47 } } } },
    .{ .name = "vmull_s16", .recipe = "smull.4h 0 1", .args = &.{ .{ .d = 0x10c5b89800018000 }, .{ .d = 0x80007fff28a49c46 } }, .want = &.{ .{ .bits = .{ 128, 0xf79d8000dc4c4768000028a431dd0000 } } } },
    .{ .name = "vmull_s16", .recipe = "smull.4h 0 1", .args = &.{ .{ .d = 0x3cc6ffff7ae87fff }, .{ .d = 0xe539ffff80000000 } }, .want = &.{ .{ .bits = .{ 128, 0xf9a4a61600000001c28c000000000000 } } } },
    .{ .name = "vmlal_u32", .recipe = "umlal.2s 0 1 2", .args = &.{ .{ .q = 0x7fffffffffffffffe90ba8875e36d760 }, .{ .d = 0xd9f3dd45 }, .{ .d = 0xc5e5064107ffe38e } }, .want = &.{ .{ .bits = .{ 128, 0x7fffffffffffffffefdb2f39cb6ac2a6 } } } },
    .{ .name = "vmlal_u32", .recipe = "umlal.2s 0 1 2", .args = &.{ .{ .q = 0x90ebc2c389b28a188000000000000000 }, .{ .d = 0x4980052500000000 }, .{ .d = 0x49d04ce500000000 } }, .want = &.{ .{ .bits = .{ 128, 0xa61d125305ce20318000000000000000 } } } },
    .{ .name = "vqdmlal_s16", .recipe = "sqdmlal.4h 0 1 2", .args = &.{ .{ .q = 0xd34979b37dd1e6c7fffffffffa556835 }, .{ .d = 0x28ad42b5f50b8000 }, .{ .d = 0xc44d1c233b450001 } }, .want = &.{ .{ .bits = .{ 128, 0xc050d9c57ffffffffaed29edfa546835 } } } },
    .{ .name = "vqdmlal_s16", .recipe = "sqdmlal.4h 0 1 2", .args = &.{ .{ .q = 0x6504784500000000a0c02a357fffffff }, .{ .d = 0x7fff4d9a0000bec6 }, .{ .d = 0x7fff8000a178611a } }, .want = &.{ .{ .bits = .{ 128, 0x7fffffffb2660000a0c02a354e84cc37 } } } },
    .{ .name = "vabdl_s8", .recipe = "sabdl.8b 0 1", .args = &.{ .{ .d = 0x418052a9deff08c0 }, .{ .d = 0x17fb9017f440120 } }, .want = &.{ .{ .bits = .{ 128, 0x4000ff0099005800a1004500070060 } } } },
    .{ .name = "vabdl_s8", .recipe = "sabdl.8b 0 1", .args = &.{ .{ .d = 0x32ffcb01000001 }, .{ .d = 0x17f00a138ca0380 } }, .want = &.{ .{ .bits = .{ 128, 0x1004d0001002a0037003600030081 } } } },
    .{ .name = "vaddhn_s16", .recipe = "addhn.8b 0 1", .args = &.{ .{ .q = 0x50210000adfa7fffd893bfc5b37fe872 }, .{ .q = 0xa93e68ca05088000280db6913e0d0000 } }, .want = &.{ .{ .bits = .{ 64, 0xf968b3ff0076f1e8 } } } },
    .{ .name = "vaddhn_s16", .recipe = "addhn.8b 0 1", .args = &.{ .{ .q = 0x19e00001000109c3e87f638253fb2edd }, .{ .q = 0x647afd82f2ae57c5d438041fb7a074ef } }, .want = &.{ .{ .bits = .{ 64, 0x7efdf261bc670ba3 } } } },
    .{ .name = "vrsubhn_u32", .recipe = "rsubhn.4h 0 1", .args = &.{ .{ .q = 0x800000000e7e89947fffffffeec4e799 }, .{ .q = 0x43e15c55acc534668000000003682cec } }, .want = &.{ .{ .bits = .{ 64, 0x3c1f61b90000eb5d } } } },
    .{ .name = "vrsubhn_u32", .recipe = "rsubhn.4h 0 1", .args = &.{ .{ .q = 0x80000000f8b44bc2f09f5791ffffffff }, .{ .q = 0x7fffffffa261621f000000002a1edb8c } }, .want = &.{ .{ .bits = .{ 64, 0x5653f09fd5e1 } } } },
    .{ .name = "vqmovun_s16", .recipe = "sqxtun.8b 0", .args = &.{ .{ .q = 0xc8b67fff0e9bffff5cc815de6db15200 } }, .want = &.{ .{ .bits = .{ 64, 0xffff00ffffffff } } } },
    .{ .name = "vqmovun_s16", .recipe = "sqxtun.8b 0", .args = &.{ .{ .q = 0x80000001941740010000a845a21687d8 } }, .want = &.{ .{ .bits = .{ 64, 0x100ff00000000 } } } },
    .{ .name = "vqmovn_u64", .recipe = "uqxtn.2s 0", .args = &.{ .{ .q = 0x7fffffffffffffff7f8870a93f1efd5b } }, .want = &.{ .{ .bits = .{ 64, 0xffffffffffffffff } } } },
    .{ .name = "vqmovn_u64", .recipe = "uqxtn.2s 0", .args = &.{ .{ .q = 0xb2258e5777cc40da290d2ec301b0fb6a } }, .want = &.{ .{ .bits = .{ 64, 0xffffffffffffffff } } } },
    .{ .name = "vmovn_u16", .recipe = "xtn.8b 0", .args = &.{ .{ .q = 0xee760000074dffffad0a6b378000aa51 } }, .want = &.{ .{ .bits = .{ 64, 0x76004dff0a370051 } } } },
    .{ .name = "vmovn_u16", .recipe = "xtn.8b 0", .args = &.{ .{ .q = 0x7fffffff56ae800008adc1d682b8cf00 } }, .want = &.{ .{ .bits = .{ 64, 0xffffae00add6b800 } } } },
    .{ .name = "vqrshrun_n_s16", .recipe = "sqrshrun.8b 0 1", .args = &.{ .{ .q = 0x3666e056b24725a59c9a7fffa8738000 }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 64, 0xff0000ff00ff0000 } } } },
    .{ .name = "vqrshrun_n_s16", .recipe = "sqrshrun.8b 0 1", .args = &.{ .{ .q = 0xffffd296036fea016bec00012c848000 }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 64, 0x6e00ff00ff00 } } } },
    .{ .name = "vqshrn_n_s64", .recipe = "sqshrn.2s 0 1", .args = &.{ .{ .q = 0xe551550e3657c7bb }, .{ .n = 32 } }, .want = &.{ .{ .bits = .{ 64, 0xe551550e } } } },
    .{ .name = "vqshrn_n_s64", .recipe = "sqshrn.2s 0 1", .args = &.{ .{ .q = 0xf7629cb0fc94fa42af0af748026348f7 }, .{ .n = 32 } }, .want = &.{ .{ .bits = .{ 64, 0xf7629cb0af0af748 } } } },
    .{ .name = "vshll_n_s8", .recipe = "sshll.8b 0 1", .args = &.{ .{ .d = 0xdbbf00be3e462137 }, .{ .n = 7 } }, .want = &.{ .{ .bits = .{ 128, 0xed80df800000df001f00230010801b80 } } } },
    .{ .name = "vshll_n_s8", .recipe = "sshll.8b 0 1", .args = &.{ .{ .d = 0xff7f0200e3757f00 }, .{ .n = 7 } }, .want = &.{ .{ .bits = .{ 128, 0xff803f8001000000f1803a803f800000 } } } },
    .{ .name = "vshrn_n_u16", .recipe = "shrn.8b 0 1", .args = &.{ .{ .q = 0xa5171de025187844933050f780007fff }, .{ .n = 8 } }, .want = &.{ .{ .bits = .{ 64, 0xa51d25789350807f } } } },
    .{ .name = "vshrn_n_u16", .recipe = "shrn.8b 0 1", .args = &.{ .{ .q = 0x3f77fff7fffffff7ffff1e6c7318000 }, .{ .n = 8 } }, .want = &.{ .{ .bits = .{ 64, 0x37f7fff7ff1c780 } } } },
    .{ .name = "vceqq_s16", .recipe = "cmeq.8h 0 1", .args = &.{ .{ .q = 0x524f48863bfe9a0e8000e35c95ac99e4 }, .{ .q = 0x88d8e9eb7fff25a1de01000100008000 } }, .want = &.{ .{ .bits = .{ 128, 0x0 } } } },
    .{ .name = "vceqq_s16", .recipe = "cmeq.8h 0 1", .args = &.{ .{ .q = 0x75b00000ed0e771f0000000161b97fff }, .{ .q = 0x306c7fff7fffe59d8000c5ac8941 } }, .want = &.{ .{ .bits = .{ 128, 0x0 } } } },
    .{ .name = "vcltq_u32", .recipe = "cmhi.4s 1 0", .args = &.{ .{ .q = 0x2625748ac7966470907e897cffffffff }, .{ .q = 0x27f9c55d76a399f81b2a913480000000 } }, .want = &.{ .{ .bits = .{ 128, 0xffffffff000000000000000000000000 } } } },
    .{ .name = "vcltq_u32", .recipe = "cmhi.4s 1 0", .args = &.{ .{ .q = 0x7fffffff1815f07d7fffffff00000000 }, .{ .q = 0x97d6b91bf24dcbf1ffffffff9132f7ad } }, .want = &.{ .{ .bits = .{ 128, 0xffffffffffffffffffffffffffffffff } } } },
    .{ .name = "vcge_s8", .recipe = "cmge.8b 0 1", .args = &.{ .{ .d = 0xe5f2b47f070100f6 }, .{ .d = 0x282eab007f00ec7f } }, .want = &.{ .{ .bits = .{ 64, 0xffff00ffff00 } } } },
    .{ .name = "vcge_s8", .recipe = "cmge.8b 0 1", .args = &.{ .{ .d = 0xa57f00e70fff383c }, .{ .d = 0xff78c296ad00017b } }, .want = &.{ .{ .bits = .{ 64, 0xffffffff00ff00 } } } },
    .{ .name = "vtstq_u8", .recipe = "cmtst.16b 0 1", .args = &.{ .{ .q = 0x1ff00802625800054a0015600d7ed80 }, .{ .q = 0x18100fa0e6a1801fdf8ffd5017f8000 } }, .want = &.{ .{ .bits = .{ 128, 0xffff00ffffff0000ffffffff00ffff00 } } } },
    .{ .name = "vtstq_u8", .recipe = "cmtst.16b 0 1", .args = &.{ .{ .q = 0x3331b50146bb007fb6852346e9ff86ca }, .{ .q = 0x3e1ef77fdbff5d7fff7a80805584b87f } }, .want = &.{ .{ .bits = .{ 128, 0xffffffffffff00ffff000000ffffffff } } } },
    .{ .name = "vbslq_u32", .recipe = "bsl.16b 0 1 2", .args = &.{ .{ .q = 0xd8fe52f85214c96acdebbef6d7d0912a }, .{ .q = 0x800000005a79b902f53660b9532b51fc }, .{ .q = 0x8138e966ffffffff87e2663602f53c3b } }, .want = &.{ .{ .bits = .{ 128, 0x8100a906fffbbf97c72260b053253d39 } } } },
    .{ .name = "vbslq_u32", .recipe = "bsl.16b 0 1 2", .args = &.{ .{ .q = 0xbf895d7efdaf3ff8000000039b8f4a7 }, .{ .q = 0x7fffffff7fffffff0a4eecb2e2664428 }, .{ .q = 0x402615f60928ca2c7fffffff } }, .want = &.{ .{ .bits = .{ 128, 0xbf895d76ffef7ff0928ca2c66674f78 } } } },
    .{ .name = "vbicq_s16", .recipe = "bic.16b 0 1", .args = &.{ .{ .q = 0x25fe7fff44b6ebca7fff00010000f36b }, .{ .q = 0xa67db1e0d6f9bd8b000193ccffff82fa } }, .want = &.{ .{ .bits = .{ 128, 0x1824e1f000642407ffe000100007101 } } } },
    .{ .name = "vbicq_s16", .recipe = "bic.16b 0 1", .args = &.{ .{ .q = 0x95ef7fff000107ed780e4dbf75fc8c6f }, .{ .q = 0x59160000000000017dcc52eedca3ec97 } }, .want = &.{ .{ .bits = .{ 128, 0x84e97fff000107ec00020d11215c0068 } } } },
    .{ .name = "vorn_u8", .recipe = "orn.8b 0 1", .args = &.{ .{ .d = 0x7facab0185bcd50f }, .{ .d = 0x1a20a1c8febe18d2 } }, .want = &.{ .{ .bits = .{ 64, 0xffffff3785fdf72f } } } },
    .{ .name = "vorn_u8", .recipe = "orn.8b 0 1", .args = &.{ .{ .d = 0x49809b476afe7f7f }, .{ .d = 0xcd2f61d90162864a } }, .want = &.{ .{ .bits = .{ 64, 0x7bd09f67feff7fff } } } },
    .{ .name = "vmvnq_u32", .recipe = "not.16b 0", .args = &.{ .{ .q = 0x7fffffffffffffff3b603d927fffffff } }, .want = &.{ .{ .bits = .{ 128, 0x8000000000000000c49fc26d80000000 } } } },
    .{ .name = "vmvnq_u32", .recipe = "not.16b 0", .args = &.{ .{ .q = 0xf4b6c7c180000000f57181a7 } }, .want = &.{ .{ .bits = .{ 128, 0xffffffff0b49383e7fffffff0a8e7e58 } } } },
    .{ .name = "vcntq_u8", .recipe = "cnt.16b 0", .args = &.{ .{ .q = 0x7080e1ed66808602ff5b6e846f897f80 } }, .want = &.{ .{ .bits = .{ 128, 0x3010406040103010805050206030701 } } } },
    .{ .name = "vcntq_u8", .recipe = "cnt.16b 0", .args = &.{ .{ .q = 0x9a0f017f866b82d2ff01d35d2bbf57e6 } }, .want = &.{ .{ .bits = .{ 128, 0x4040107030502040801050504070505 } } } },
    .{ .name = "vclsq_s16", .recipe = "cls.8h 0", .args = &.{ .{ .q = 0x2b5e00017fffa66cce7d77af7fff0000 } }, .want = &.{ .{ .bits = .{ 128, 0x1000e00000000000100000000000f } } } },
    .{ .name = "vclsq_s16", .recipe = "cls.8h 0", .args = &.{ .{ .q = 0xf5a980000dff7fff5951f29c0000 } }, .want = &.{ .{ .bits = .{ 128, 0xf000300000003000000000003000f } } } },
    .{ .name = "vclz_u32", .recipe = "clz.2s 0", .args = &.{ .{ .d = 0x13fd40dd8 } }, .want = &.{ .{ .bits = .{ 64, 0x1f00000002 } } } },
    .{ .name = "vclz_u32", .recipe = "clz.2s 0", .args = &.{ .{ .d = 0xdacea33c } }, .want = &.{ .{ .bits = .{ 64, 0x2000000000 } } } },
    .{ .name = "vqabsq_s8", .recipe = "sqabs.16b 0", .args = &.{ .{ .q = 0x557f5cff2f01017c6638ac3efaf56bd0 } }, .want = &.{ .{ .bits = .{ 128, 0x557f5c012f01017c6638543e060b6b30 } } } },
    .{ .name = "vqabsq_s8", .recipe = "sqabs.16b 0", .args = &.{ .{ .q = 0x603728cb80c9ff01010080ff63596c10 } }, .want = &.{ .{ .bits = .{ 128, 0x603728357f37010101007f0163596c10 } } } },
    .{ .name = "vabsq_s32", .recipe = "abs.4s 0", .args = &.{ .{ .q = 0xace09f753a2e90198000000094ab8cba } }, .want = &.{ .{ .bits = .{ 128, 0x531f608b3a2e9019800000006b547346 } } } },
    .{ .name = "vabsq_s32", .recipe = "abs.4s 0", .args = &.{ .{ .q = 0x67766a7f5e34f81d70ba90f0ffffffff } }, .want = &.{ .{ .bits = .{ 128, 0x67766a7f5e34f81d70ba90f000000001 } } } },
    .{ .name = "vqneg_s16", .recipe = "sqneg.4h 0", .args = &.{ .{ .d = 0x4539176a00003669 } }, .want = &.{ .{ .bits = .{ 64, 0xbac7e8960000c997 } } } },
    .{ .name = "vqneg_s16", .recipe = "sqneg.4h 0", .args = &.{ .{ .d = 0x80002523a853c3ca } }, .want = &.{ .{ .bits = .{ 64, 0x7fffdadd57ad3c36 } } } },
    .{ .name = "vrev64q_u8", .recipe = "rev64.16b 0", .args = &.{ .{ .q = 0xa9ffffdce1768066011600c2ff0001b1 } }, .want = &.{ .{ .bits = .{ 128, 0x668076e1dcffffa9b10100ffc2001601 } } } },
    .{ .name = "vrev64q_u8", .recipe = "rev64.16b 0", .args = &.{ .{ .q = 0xb73a018d80c10167b67fffa08076a8e5 } }, .want = &.{ .{ .bits = .{ 128, 0x6701c1808d013ab7e5a87680a0ff7fb6 } } } },
    .{ .name = "vrev32_s16", .recipe = "rev32.4h 0", .args = &.{ .{ .d = 0xffffef88af30ecfa } }, .want = &.{ .{ .bits = .{ 64, 0xef88ffffecfaaf30 } } } },
    .{ .name = "vrev32_s16", .recipe = "rev32.4h 0", .args = &.{ .{ .d = 0xf9609b7de007 } }, .want = &.{ .{ .bits = .{ 64, 0xf9600000e0079b7d } } } },
    .{ .name = "vrev16q_u8", .recipe = "rev16.16b 0", .args = &.{ .{ .q = 0x20d86dad73d6bd57800038bfbe16ffff } }, .want = &.{ .{ .bits = .{ 128, 0xd820ad6dd67357bd0080bf3816beffff } } } },
    .{ .name = "vrev16q_u8", .recipe = "rev16.16b 0", .args = &.{ .{ .q = 0x3d2422ff71013c80ff692b3f017f7f30 } }, .want = &.{ .{ .bits = .{ 128, 0x243dff220171803c69ff3f2b7f01307f } } } },
    .{ .name = "vpmax_u8", .recipe = "umaxp.8b 0 1", .args = &.{ .{ .d = 0xff5b017fd41aed7f }, .{ .d = 0x9a2880f1800040ff } }, .want = &.{ .{ .bits = .{ 64, 0x9af180ffff7fd4ed } } } },
    .{ .name = "vpmax_u8", .recipe = "umaxp.8b 0 1", .args = &.{ .{ .d = 0x7fff7a0066800114 }, .{ .d = 0x2a2daa106b0024c9 } }, .want = &.{ .{ .bits = .{ 64, 0x2daa6bc9ff7a8014 } } } },
    .{ .name = "vpaddlq_u8", .recipe = "uaddlp.16b 0", .args = &.{ .{ .q = 0x3a4030ff1c011d8087f15f2572380787 } }, .want = &.{ .{ .bits = .{ 128, 0x7a012f001d009d0178008400aa008e } } } },
    .{ .name = "vpaddlq_u8", .recipe = "uaddlp.16b 0", .args = &.{ .{ .q = 0x1790f76475b8a0c181ddcc80917fb239 } }, .want = &.{ .{ .bits = .{ 128, 0xa7015b012d0161015e014c011000eb } } } },
    .{ .name = "vpadal_s16", .recipe = "sadalp.4h 0 1", .args = &.{ .{ .d = 0x17fffffff }, .{ .d = 0x175af7fff0000 } }, .want = &.{ .{ .bits = .{ 64, 0x75b180007ffe } } } },
    .{ .name = "vpadal_s16", .recipe = "sadalp.4h 0 1", .args = &.{ .{ .d = 0x1e37d169a }, .{ .d = 0xbc6fffff5acbeae1 } }, .want = &.{ .{ .bits = .{ 64, 0xffffbc6fe37d5c46 } } } },
    .{ .name = "vshlq_s16", .recipe = "sshl.8h 0 1", .args = &.{ .{ .q = 0x3654ffffe01cffff00017fff0000f690 }, .{ .q = 0xfff0ffff000f0010fffdfff0000f000f } }, .want = &.{ .{ .bits = .{ 128, 0xffff000000000000000000000000 } } } },
    .{ .name = "vshlq_s16", .recipe = "sshl.8h 0 1", .args = &.{ .{ .q = 0x503d906b06968000664980007fffcbd7 }, .{ .q = 0xfffffff0fff1ffff000f0010fff0 } }, .want = &.{ .{ .bits = .{ 128, 0x503dc8350000ffff332400000000ffff } } } },
    .{ .name = "vshlq_s16", .recipe = "sshl.8h 0 1", .args = &.{ .{ .q = 0x80007fff9331a848ddaa89e55c9a0000 }, .{ .q = 0x3000f00010003fffd00030001fff0 } }, .want = &.{ .{ .bits = .{ 128, 0x800026624240fbb54f28b9340000 } } } },
    .{ .name = "vrshlq_u8", .recipe = "urshl.16b 0 1", .args = &.{ .{ .q = 0x87ebde267f017f1f00fa3a26c6190046 }, .{ .q = 0x8f9f8f9f80700fd080700fdfd0007f8 } }, .want = &.{ .{ .bits = .{ 128, 0x2010000807f0400003a0519190000 } } } },
    .{ .name = "vrshlq_u8", .recipe = "urshl.16b 0 1", .args = &.{ .{ .q = 0xd2f4de7a7f7f4c80ff80ffdcf1e87f59 }, .{ .q = 0xfdf80700f800fd07ff00fdf807f90101 } }, .want = &.{ .{ .bits = .{ 128, 0x1a01007a007f0a00808020018002feb2 } } } },
    .{ .name = "vrshlq_u8", .recipe = "urshl.16b 0 1", .args = &.{ .{ .q = 0x3b01b03300e1aaff6501ffff00ce4c01 }, .{ .q = 0x300fff80803fffdf9f9f907f8f8f908 } }, .want = &.{ .{ .bits = .{ 128, 0xd8015800000855200100028000010100 } } } },
    .{ .name = "vqshlq_s32", .recipe = "sqshl.4s 0 1", .args = &.{ .{ .q = 0xeb2f59d7d6ee47a81cc3d47f7fffffff }, .{ .q = 0x1fffffffe1 } }, .want = &.{ .{ .bits = .{ 128, 0xeb2f59d7d6ee47a87fffffff00000000 } } } },
    .{ .name = "vqshlq_s32", .recipe = "sqshl.4s 0 1", .args = &.{ .{ .q = 0x324a53720000000003e49d2645e18c86 }, .{ .q = 0x300000020ffffffe000000003 } }, .want = &.{ .{ .bits = .{ 128, 0x7fffffff00000000000000007fffffff } } } },
    .{ .name = "vqshlq_s32", .recipe = "sqshl.4s 0 1", .args = &.{ .{ .q = 0xffffffff8b419721000000004467bd54 }, .{ .q = 0x20000000200000000100000020 } }, .want = &.{ .{ .bits = .{ 128, 0x8000000080000000000000007fffffff } } } },
    .{ .name = "vqrshl_u16", .recipe = "uqrshl.4h 0 1", .args = &.{ .{ .d = 0xcdc262aa26b78000 }, .{ .d = 0x30000fff0ffff } }, .want = &.{ .{ .bits = .{ 64, 0xffff62aa00004000 } } } },
    .{ .name = "vqrshl_u16", .recipe = "uqrshl.4h 0 1", .args = &.{ .{ .d = 0xa9d63da2bae14131 }, .{ .d = 0xfff0fff0fff1fff1 } }, .want = &.{ .{ .bits = .{ 64, 0x1000000010001 } } } },
    .{ .name = "vqrshl_u16", .recipe = "uqrshl.4h 0 1", .args = &.{ .{ .d = 0x93e450cc80008efb }, .{ .d = 0x3fffdfffdfff0 } }, .want = &.{ .{ .bits = .{ 64, 0xffff0a1a10000001 } } } },
    .{ .name = "vrshl_s64", .recipe = "srshl.d 0 1", .args = &.{ .{ .d = 0x7fffffffffffffff }, .{ .d = 0x40 } }, .want = &.{ .{ .bits = .{ 64, 0x0 } } } },
    .{ .name = "vrshl_s64", .recipe = "srshl.d 0 1", .args = &.{ .{ .d = 0x8000000000000000 }, .{ .d = 0x3f } }, .want = &.{ .{ .bits = .{ 64, 0x0 } } } },
    .{ .name = "vrshl_s64", .recipe = "srshl.d 0 1", .args = &.{ .{ .d = 0xf9d6a74964bdfac1 }, .{ .d = 0x3 } }, .want = &.{ .{ .bits = .{ 64, 0xceb53a4b25efd608 } } } },
    .{ .name = "vqshluq_n_s8", .recipe = "sqshlu.16b 0 1", .args = &.{ .{ .q = 0xd1ff0080acd0347fff7a598043ec7fff }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 128, 0xffff00ffff00ff00ff00 } } } },
    .{ .name = "vqshluq_n_s8", .recipe = "sqshlu.16b 0 1", .args = &.{ .{ .q = 0x40579f8501262c80b1ff164dcd5dff68 }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 128, 0xffff000008ffff000000b0ff00ff00ff } } } },
    .{ .name = "vsliq_n_u16", .recipe = "sli.8h 0 1 2", .args = &.{ .{ .q = 0x7e4e1761ffffffff7fff0001ffff0001 }, .{ .q = 0xcf926e53ffff5dffb7a75f22ffff33a1 }, .{ .n = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xf24eca61ffffbffff4ffe441ffff7421 } } } },
    .{ .name = "vsliq_n_u16", .recipe = "sli.8h 0 1 2", .args = &.{ .{ .q = 0x869b80000000aa647fff7fff94250001 }, .{ .q = 0x70992d1d6a36b37176691b99c1cdef8d }, .{ .n = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x133ba3a046c06e24cd3f733f39a5f1a1 } } } },
    .{ .name = "vsri_n_s32", .recipe = "sri.2s 0 1 2", .args = &.{ .{ .d = 0xd31d977d22a1ca2e }, .{ .d = 0x66d4578800000001 }, .{ .n = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xd336a2bc20000000 } } } },
    .{ .name = "vsri_n_s32", .recipe = "sri.2s 0 1 2", .args = &.{ .{ .d = 0x8dc91c12ecffd209 }, .{ .d = 0x1e3d0f5d80000000 }, .{ .n = 5 } }, .want = &.{ .{ .bits = .{ 64, 0x88f1e87aec000000 } } } },
    .{ .name = "vrsraq_n_s64", .recipe = "srsra.2d 0 1 2", .args = &.{ .{ .q = 0x1a096f2103f6082d0000000000000000 }, .{ .q = 0x8000000000000000c0d908d1d9209a91 }, .{ .n = 10 } }, .want = &.{ .{ .bits = .{ 128, 0x19e96f2103f6082dfff0364234764827 } } } },
    .{ .name = "vrsraq_n_s64", .recipe = "srsra.2d 0 1 2", .args = &.{ .{ .q = 0xdced67f27b9838960000000000000001 }, .{ .q = 0xff83208723e5727d8000000000000000 }, .{ .n = 10 } }, .want = &.{ .{ .bits = .{ 128, 0xdced48ba9d6131f3ffe0000000000001 } } } },
    .{ .name = "vshr_n_u64", .recipe = "ushr.d 0 1", .args = &.{ .{ .d = 0xdf36fb4f0cd30d4a }, .{ .n = 64 } }, .want = &.{ .{ .bits = .{ 64, 0x0 } } } },
    .{ .name = "vshr_n_u64", .recipe = "ushr.d 0 1", .args = &.{ .{ .d = 0x559709ae520b88c1 }, .{ .n = 64 } }, .want = &.{ .{ .bits = .{ 64, 0x0 } } } },
    .{ .name = "vrshrq_n_u8", .recipe = "urshr.16b 0 1", .args = &.{ .{ .q = 0xff95a8ff004edb80ffae82ff80ff7f00 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0x804b548000276e408057418040804000 } } } },
    .{ .name = "vrshrq_n_u8", .recipe = "urshr.16b 0 1", .args = &.{ .{ .q = 0x7f7f001f80017167970180097f7fba7f }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0x40400010400139344c01400540405d40 } } } },
    .{ .name = "vextq_u8", .recipe = "ext.16b 0 1 2", .args = &.{ .{ .q = 0x1800aec2771ff6a0077012801bfac2a }, .{ .q = 0x351f09ad0180b13901080136534f7fcc }, .{ .n = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x36534f7fcc01800aec2771ff6a007701 } } } },
    .{ .name = "vextq_u8", .recipe = "ext.16b 0 1 2", .args = &.{ .{ .q = 0x1007f4c3ac3ff338aff80e980ff12f0 }, .{ .q = 0xbb5fd621697f09981c18b9ffff3fff0c }, .{ .n = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xffff3fff0c01007f4c3ac3ff338aff80 } } } },
    .{ .name = "vext_s16", .recipe = "ext.4h 0 1 2", .args = &.{ .{ .d = 0xffff8000170c0001 }, .{ .d = 0x80007fff80000001 }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 64, 0x7fff80000001ffff } } } },
    .{ .name = "vext_s16", .recipe = "ext.4h 0 1 2", .args = &.{ .{ .d = 0x7fff000181bc7fff }, .{ .d = 0x8075ba010001 }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 64, 0x8075ba0100017fff } } } },
    .{ .name = "vextq_u64", .recipe = "ext.2d 0 1 2", .args = &.{ .{ .q = 0xb38f84adca822a600000000000000000 }, .{ .q = 0x1be637673b05f9e08 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0xbe637673b05f9e08b38f84adca822a60 } } } },
    .{ .name = "vextq_u64", .recipe = "ext.2d 0 1 2", .args = &.{ .{ .q = 0x64ad2d606c8b72c8ffffffffffffffff }, .{ .q = 0x1596640e1ee99d8e4abdbea71c0f8af2 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0x4abdbea71c0f8af264ad2d606c8b72c8 } } } },
    .{ .name = "vextq_u32", .recipe = "ext.4s 0 1 2", .args = &.{ .{ .q = 0xfe84f5383505d577fffffff37b630f3 }, .{ .q = 0xb11c5b1500000001fba2bae912b39dfc }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0xfba2bae912b39dfc0fe84f5383505d57 } } } },
    .{ .name = "vextq_u32", .recipe = "ext.4s 0 1 2", .args = &.{ .{ .q = 0x800000002ecc39e980000000ffffffff }, .{ .q = 0x26b74d947fffffff000000010840d47c }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0x10840d47c800000002ecc39e9 } } } },
    .{ .name = "vcombine_u16", .recipe = "join.2d 0 1", .args = &.{ .{ .d = 0xafa00001c52a }, .{ .d = 0xc77d09a8caa5 } }, .want = &.{ .{ .bits = .{ 128, 0xc77d09a8caa50000afa00001c52a } } } },
    .{ .name = "vcombine_u16", .recipe = "join.2d 0 1", .args = &.{ .{ .d = 0xa6a4c95f0000a2ea }, .{ .d = 0x7f08ac37cda75965 } }, .want = &.{ .{ .bits = .{ 128, 0x7f08ac37cda75965a6a4c95f0000a2ea } } } },
    .{ .name = "vget_high_s32", .recipe = "dup.d 0 #1", .args = &.{ .{ .q = 0x97233fb4c9dad916beb5dfc8ffffffff } }, .want = &.{ .{ .bits = .{ 64, 0x97233fb4c9dad916 } } } },
    .{ .name = "vget_high_s32", .recipe = "dup.d 0 #1", .args = &.{ .{ .q = 0x7fffffff83509e13c8d06d5780000000 } }, .want = &.{ .{ .bits = .{ 64, 0x7fffffff83509e13 } } } },
    .{ .name = "vget_low_u8", .recipe = "dup.d 0 #0", .args = &.{ .{ .q = 0xff1680f1a0c80caf933c7f3bc0c911f2 } }, .want = &.{ .{ .bits = .{ 64, 0x933c7f3bc0c911f2 } } } },
    .{ .name = "vget_low_u8", .recipe = "dup.d 0 #0", .args = &.{ .{ .q = 0x1e89712f0008d815554c6be004ffcae7 } }, .want = &.{ .{ .bits = .{ 64, 0x554c6be004ffcae7 } } } },
    .{ .name = "vgetq_lane_s8", .recipe = "smov.16b 0 1", .args = &.{ .{ .q = 0xf97ee8cf805cff7f80e42283bc19bc }, .{ .n = 13 } }, .want = &.{ .{ .bits = .{ 8, 0x7e } } } },
    .{ .name = "vgetq_lane_s8", .recipe = "smov.16b 0 1", .args = &.{ .{ .q = 0xa67f7f01fbbfff9301e401ff75ba7f72 }, .{ .n = 13 } }, .want = &.{ .{ .bits = .{ 8, 0x7f } } } },
    .{ .name = "vgetq_lane_u16", .recipe = "umov.8h 0 1", .args = &.{ .{ .q = 0x336658e50c5e7fff52feb0dbf97e8000 }, .{ .n = 7 } }, .want = &.{ .{ .bits = .{ 16, 0x3366 } } } },
    .{ .name = "vgetq_lane_u16", .recipe = "umov.8h 0 1", .args = &.{ .{ .q = 0x45b8f64dc6eeffffe8572bb1ffffe09c }, .{ .n = 7 } }, .want = &.{ .{ .bits = .{ 16, 0x45b8 } } } },
    .{ .name = "vsetq_lane_u8", .recipe = "insr.16b 1 0 2", .args = &.{ .{ .w = 0xea }, .{ .q = 0x641ea201ffb6697f7fe2437f7f0000cf }, .{ .n = 9 } }, .want = &.{ .{ .bits = .{ 128, 0x641ea201ffb6ea7f7fe2437f7f0000cf } } } },
    .{ .name = "vsetq_lane_u8", .recipe = "insr.16b 1 0 2", .args = &.{ .{ .w = 0xca }, .{ .q = 0xd6adff673cda110001e66988b6597f57 }, .{ .n = 9 } }, .want = &.{ .{ .bits = .{ 128, 0xd6adff673cdaca0001e66988b6597f57 } } } },
    .{ .name = "vdupq_n_s16", .recipe = "dupr.8h 0", .args = &.{ .{ .w = 0x1 } }, .want = &.{ .{ .bits = .{ 128, 0x10001000100010001000100010001 } } } },
    .{ .name = "vdupq_n_s16", .recipe = "dupr.8h 0", .args = &.{ .{ .w = 0xc10d } }, .want = &.{ .{ .bits = .{ 128, 0xc10dc10dc10dc10dc10dc10dc10dc10d } } } },
    .{ .name = "vcreate_u32", .recipe = "-> 0", .args = &.{ .{ .x = 0x0 } }, .want = &.{ .{ .bits = .{ 64, 0x0 } } } },
    .{ .name = "vcreate_u32", .recipe = "-> 0", .args = &.{ .{ .x = 0x89198b6e618c717 } }, .want = &.{ .{ .bits = .{ 64, 0x89198b6e618c717 } } } },
    .{ .name = "vsetq_lane_f32", .recipe = "umov.2s 0 #0;insr.4s 1 a 2", .args = &.{ .{ .s = 0xd22bb1c5 }, .{ .q = 0x9cc321d7e021af0f219b7cdb618591cc }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0x9cc321d7d22bb1c5219b7cdb618591cc } } } },
    .{ .name = "vsetq_lane_f32", .recipe = "umov.2s 0 #0;insr.4s 1 a 2", .args = &.{ .{ .s = 0xb6470178 }, .{ .q = 0x4f2b2413000000018252584c7fffffff }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0x4f2b2413b64701788252584c7fffffff } } } },
    .{ .name = "vmulq_lane_s16", .recipe = "dup.8h 1 2;mul.8h 0 a", .args = &.{ .{ .q = 0x80dc23858000ffff127a0000cd577fff }, .{ .d = 0x77b30a23987d8000 }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0x36140d2f8000f5dd4aae000078e575dd } } } },
    .{ .name = "vmulq_lane_s16", .recipe = "dup.8h 1 2;mul.8h 0 a", .args = &.{ .{ .q = 0x107ce7fffd20a37c587dbffff0001 }, .{ .d = 0x95bdffffffff7fff }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0xfffff83280012df6c83b78250001ffff } } } },
    .{ .name = "vmull_lane_s32", .recipe = "dup.2s 1 2;smull.2s 0 a", .args = &.{ .{ .d = 0xffffffff7fffffff }, .{ .d = 0xfdd0ded490bc8566 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0x22f212cfee86f6a022f212c } } } },
    .{ .name = "vmull_lane_s32", .recipe = "dup.2s 1 2;smull.2s 0 a", .args = &.{ .{ .d = 0x11af25591 }, .{ .d = 0xcdf2b4aa6bc7e3e7 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0xffffffffcdf2b4aafabb450d4928c64a } } } },
    .{ .name = "vqdmulhq_n_s16", .recipe = "dupr.8h 1;sqdmulh.8h 0 a", .args = &.{ .{ .q = 0x873e0001cb74152e78a45d270000c5d0 }, .{ .w = 0x8208 } }, .want = &.{ .{ .bits = .{ 128, 0x76d7ffff33b6eb288946a45300003943 } } } },
    .{ .name = "vqdmulhq_n_s16", .recipe = "dupr.8h 1;sqdmulh.8h 0 a", .args = &.{ .{ .q = 0xd7642934bb7f84dcf200316e00005a93 }, .{ .w = 0x2368 } }, .want = &.{ .{ .bits = .{ 128, 0xf4c40b65ed0dddf0fc200dac0000190d } } } },
    .{ .name = "vdotq_s32", .recipe = "sdot.4s 0 1 2", .args = &.{ .{ .q = 0x76361e037fffffffdbc7d31988c035d3 }, .{ .q = 0x7880fdac2b0d9170af9570011aff01a3 }, .{ .q = 0x7a0169a30b0166090100d27f01b3991e } }, .want = &.{ .{ .bits = .{ 128, 0x763673fc7fffd99bdbc7bf2788c02aed } } } },
    .{ .name = "vdotq_s32", .recipe = "sdot.4s 0 1 2", .args = &.{ .{ .q = 0x7fffffff2fdb22f3e1e0762a1a93ae45 }, .{ .q = 0x757f068f809d0089987fd200e1e37f7f }, .{ .q = 0x85c40000c49325fffffbd9165a00fb01 } }, .want = &.{ .{ .bits = .{ 128, 0x7fffaa042fdb6b91e1e07b191a93a163 } } } },
    .{ .name = "vusdot_s32", .recipe = "usdot.2s 0 1 2", .args = &.{ .{ .d = 0x7fffffffabb44eb8 }, .{ .d = 0x62d601ff7f0001 }, .{ .d = 0x2a40ffb85a01ff39 } }, .want = &.{ .{ .bits = .{ 64, 0x80001761abb4a916 } } } },
    .{ .name = "vusdot_s32", .recipe = "usdot.2s 0 1 2", .args = &.{ .{ .d = 0xe8c3e6ae1c89743d }, .{ .d = 0x783d80e239ee49 }, .{ .d = 0x2c7c177f1d803c80 } }, .want = &.{ .{ .bits = .{ 64, 0xe8c465c91c89849f } } } },
    .{ .name = "vmmlaq_u32", .recipe = "ummla.4s 0 1 2", .args = &.{ .{ .q = 0x781b5a4bffffffff1e4998716d0317a2 }, .{ .q = 0x198021757700ff7f860fdbff907b12ff }, .{ .q = 0x1a65e00f263a6aa01bda483a02e80ff } }, .want = &.{ .{ .bits = .{ 128, 0x781d23b00001f7fc1e4b5fce6d05a91f } } } },
    .{ .name = "vmmlaq_u32", .recipe = "ummla.4s 0 1 2", .args = &.{ .{ .q = 0x80000000d99f8b2914fbc00e80000000 }, .{ .q = 0x1ff808037367dda807b0300f0ffd6 }, .{ .q = 0xa94080012ae22201800042b679ff00c5 } }, .want = &.{ .{ .bits = .{ 128, 0x8000cd77d9a0fb6114fda40f80022296 } } } },
    .{ .name = "vmull_p8", .recipe = "pmull.8b 0 1", .args = &.{ .{ .d = 0x11200d10db64401 }, .{ .d = 0x5e967f1db4ce806b } }, .want = &.{ .{ .bits = .{ 128, 0x5e084c0000080d07c470842200006b } } } },
    .{ .name = "vmull_p8", .recipe = "pmull.8b 0 1", .args = &.{ .{ .d = 0xadf401f42eff6ff6 }, .{ .d = 0x2ef4ad71cc369fb3 } }, .want = &.{ .{ .bits = .{ 128, 0x1326551000ad2c341d48121233056bba } } } },
    .{ .name = "vmulq_p8", .recipe = "pmul.16b 0 1", .args = &.{ .{ .q = 0x7fa5807fffa3207e5c5ee66635163b53 }, .{ .q = 0xd900ffd9327fa27fc41d29ad80805b55 } }, .want = &.{ .{ .bits = .{ 128, 0x37008037eee1402a7036160e8000e5ef } } } },
    .{ .name = "vmulq_p8", .recipe = "pmul.16b 0 1", .args = &.{ .{ .q = 0x805112260000010101150007b99832c4 }, .{ .q = 0x3010cdffb780c08f7f80ffff7fff0055 } }, .want = &.{ .{ .bits = .{ 128, 0x104ae20000c08f7f8000fd17880094 } } } },
    .{ .name = "vzipq_u8", .recipe = "dup.d 0 #0;dup.d 1 #0;zip.8b a b;dup.d 0 #1;dup.d 1 #1;zip.8b d e;-> c f", .args = &.{ .{ .q = 0xb7ff0042fe3431b0363801b985ff807f }, .{ .q = 0x7b9f1b4fb7de7f32010100500e854fb3 } }, .want = &.{ .{ .bits = .{ 128, 0x1360138000150b90e8585ff4f80b37f } }, .{ .bits = .{ 128, 0x7bb79fff1b004f42b7fede347f3132b0 } } } },
    .{ .name = "vuzp_u16", .recipe = "join.2d 0 1;xtn.4h a;shrn.4h a #16;-> b c", .args = &.{ .{ .d = 0xc533f024ffff7fff }, .{ .d = 0x1add508eed7588f4 } }, .want = &.{ .{ .bits = .{ 64, 0x508e88f4f0247fff } }, .{ .bits = .{ 64, 0x1added75c533ffff } } } },
    .{ .name = "vtrnq_u32", .recipe = "sli.2d 0 1 #32;sri.2d 1 0 #32;-> a b", .args = &.{ .{ .q = 0x800000007fffffff4751ba45167e07fd }, .{ .q = 0x6ff666b5a9185c360000000008fdeee7 } }, .want = &.{ .{ .bits = .{ 128, 0xa9185c367fffffff08fdeee7167e07fd } }, .{ .bits = .{ 128, 0x6ff666b580000000000000004751ba45 } } } },
    .{ .name = "vtbl1_u8", .recipe = "tbl1.8b 0 1", .args = &.{ .{ .d = 0x7f5000abffbc1825 }, .{ .d = 0xc06020302060d09 } }, .want = &.{ .{ .bits = .{ 64, 0x50bcffbc500000 } } } },
    .{ .name = "vtbl1_u8", .recipe = "tbl1.8b 0 1", .args = &.{ .{ .d = 0x64fff4801d7500b5 }, .{ .d = 0x7030b020c0b030b } }, .want = &.{ .{ .bits = .{ 64, 0x641d007500001d00 } } } },
    .{ .name = "vtbx1_u8", .recipe = "tbx1.8b 0 1 2", .args = &.{ .{ .d = 0xa8ff52f9fd7f017f }, .{ .d = 0x44ffffe6410201d2 }, .{ .d = 0x406060509050405 } }, .want = &.{ .{ .bits = .{ 64, 0xe6fffffffdffe6ff } } } },
    .{ .name = "vtbx1_u8", .recipe = "tbx1.8b 0 1 2", .args = &.{ .{ .d = 0xd001cdd1c1c58001 }, .{ .d = 0xe02c58ab7f4e617f }, .{ .d = 0xa080a0d0b0d020c } }, .want = &.{ .{ .bits = .{ 64, 0xd001cdd1c1c54e01 } } } },
    .{ .name = "vtbl2_u8", .recipe = "join.2d 0 1;tbl2.8b a 2", .args = &.{ .{ .d = 0x806c00f7ff018232 }, .{ .d = 0x4cf3eb82ba0a9277 }, .{ .d = 0x1404150015141105 } }, .want = &.{ .{ .bits = .{ 64, 0xf7003200000000 } } } },
    .{ .name = "vtbl2_u8", .recipe = "join.2d 0 1;tbl2.8b a 2", .args = &.{ .{ .d = 0xce00496701ad53da }, .{ .d = 0x90801da3ca597f7e }, .{ .d = 0x11140b020c0b0008 } }, .want = &.{ .{ .bits = .{ 64, 0xcaada3cada7e } } } },
    .{ .name = "vtbx2_u8", .recipe = "join.2d 1 2;tbx2.8b 0 a 3", .args = &.{ .{ .d = 0x800101018080ff }, .{ .d = 0xc0a162803101f98d }, .{ .d = 0xac01010100010901 }, .{ .d = 0x80d0c0a0d030b06 } }, .want = &.{ .{ .bits = .{ 64, 0x1010101013100a1 } } } },
    .{ .name = "vtbx2_u8", .recipe = "join.2d 1 2;tbx2.8b 0 a 3", .args = &.{ .{ .d = 0xae72bccb01e6fe7b }, .{ .d = 0x7fdc82ffe103cac8 }, .{ .d = 0x306ad883ec00807f }, .{ .d = 0x13120f0a0d150c12 } }, .want = &.{ .{ .bits = .{ 64, 0xae723000d8e6837b } } } },
    .{ .name = "vtbl3_u8", .recipe = "k.d 0;join.2d 0 1;tbl2.8b b 3;k.d 1010101010101010;sub.8b 3 d;join.2d 2 a;tbx2.8b c f e", .args = &.{ .{ .d = 0x180806e3a82bf00 }, .{ .d = 0x27d880ff55490019 }, .{ .d = 0x7f728031ae00fd00 }, .{ .d = 0xd0f0204040f1c1a } }, .want = &.{ .{ .bits = .{ 64, 0x8027826e6e270000 } } } },
    .{ .name = "vtbl3_u8", .recipe = "k.d 0;join.2d 0 1;tbl2.8b b 3;k.d 1010101010101010;sub.8b 3 d;join.2d 2 a;tbx2.8b c f e", .args = &.{ .{ .d = 0x1b901ff00b89400 }, .{ .d = 0x4201dd7f0080d35d }, .{ .d = 0xddbf51ffff00171d }, .{ .d = 0x11121a19140e121d } }, .want = &.{ .{ .bits = .{ 64, 0x17000000ff010000 } } } },
    .{ .name = "vtbx3_u8", .recipe = "k.d 0;join.2d 1 2;tbl2.8b b 4;k.d 1010101010101010;sub.8b 4 d;join.2d 3 a;tbx2.8b c f e;k.d 1818181818181818;cmhi.8b h 4;bsl.8b i g 0", .args = &.{ .{ .d = 0xaa007f9e96ffff7f }, .{ .d = 0x808b82b48480460b }, .{ .d = 0xd3bb164edc017b08 }, .{ .d = 0xab9b085745ffad80 }, .{ .d = 0xf0a0a071919091b } }, .want = &.{ .{ .bits = .{ 64, 0xd301018096ff7b7f } } } },
    .{ .name = "vtbx3_u8", .recipe = "k.d 0;join.2d 1 2;tbl2.8b b 4;k.d 1010101010101010;sub.8b 4 d;join.2d 3 a;tbx2.8b c f e;k.d 1818181818181818;cmhi.8b h 4;bsl.8b i g 0", .args = &.{ .{ .d = 0x16bf5d901805e01 }, .{ .d = 0x1c5f266d01015a2e }, .{ .d = 0x1c2bc616441fe70 }, .{ .d = 0xe17f014b7f349f }, .{ .d = 0x1002131b14100a12 } }, .want = &.{ .{ .bits = .{ 64, 0x9f014bd9019f417f } } } },
    .{ .name = "vtbl4_u8", .recipe = "join.2d 0 1;tbl2.8b a 4;k.d 1010101010101010;sub.8b 4 c;join.2d 2 3;tbx2.8b b e d", .args = &.{ .{ .d = 0x64b652616f714c1e }, .{ .d = 0x7f5cc327dfa6008e }, .{ .d = 0xb5e9ea7f6a1fe501 }, .{ .d = 0x100805d04811b1a }, .{ .d = 0x120804210c230505 } }, .want = &.{ .{ .bits = .{ 64, 0x1f8e610027005252 } } } },
    .{ .name = "vtbl4_u8", .recipe = "join.2d 0 1;tbl2.8b a 4;k.d 1010101010101010;sub.8b 4 c;join.2d 2 3;tbx2.8b b e d", .args = &.{ .{ .d = 0x92190080f900966a }, .{ .d = 0x82ff53487f80dc96 }, .{ .d = 0x7f8369ff80513a7f }, .{ .d = 0x2cff7fa5227f77fd }, .{ .d = 0x13060b1d190c1017 } }, .want = &.{ .{ .bits = .{ 64, 0x80197f7f77487f7f } } } },
    .{ .name = "vtbx4_u8", .recipe = "join.2d 1 2;tbx2.8b 0 a 5;k.d 1010101010101010;sub.8b 5 c;join.2d 3 4;tbx2.8b b e d", .args = &.{ .{ .d = 0xf9b23264f50b7f1a }, .{ .d = 0xd67fc724306667 }, .{ .d = 0x7fd7fb4f7544fff0 }, .{ .d = 0xffcf3924007a7f2b }, .{ .d = 0x3d0100a1033800ff }, .{ .d = 0x520251a1d062501 } }, .want = &.{ .{ .bits = .{ 64, 0x7fb2323800d67f66 } } } },
    .{ .name = "vtbx4_u8", .recipe = "join.2d 1 2;tbx2.8b 0 a 5;k.d 1010101010101010;sub.8b 5 c;join.2d 3 4;tbx2.8b b e d", .args = &.{ .{ .d = 0x25b27f9700fd00ff }, .{ .d = 0x3199a99200807627 }, .{ .d = 0x7686efff095f0c91 }, .{ .d = 0x550120ad3f2c0091 }, .{ .d = 0x8000000e2c0b72ff }, .{ .d = 0x2503080e1a05201a } }, .want = &.{ .{ .bits = .{ 64, 0x250091860ba9000b } } } },
    .{ .name = "vld1q_u8", .recipe = "ldr.q 0 #0", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xefcaa5805b3611ecc7a27d58330ee9c4 } } } },
    .{ .name = "vld1_s16", .recipe = "ldr.w 0 #0;ldr.w 0 #4;pair.1d a b", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xc7a27d58330ee9c4 } } } },
    .{ .name = "vld2q_u8", .recipe = "ldr.q 0 #0;ldr.q 0 #16;xtn.8b a;xtn.8b b;shrn.8b a #8;shrn.8b b #8;join.2d c d;join.2d e f;-> g h", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x1ad0863cf2a85e14ca8036eca2580ec4 } }, .{ .bits = .{ 128, 0x3ff5ab6117cd8339efa55b11c77d33e9 } } } },
    .{ .name = "vld2_u32", .recipe = "ldr.d 0 #0;ldr.d 0 #8;sli.d a b #32;sri.d b a #32;-> c d", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0x5b3611ec330ee9c4 } }, .{ .bits = .{ 64, 0xefcaa580c7a27d58 } } } },
    .{ .name = "vld3q_u8", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;k.d ffff0f0c09060300;k.d ffffffffffffffff;tbl2.8b a d;tbl2.8b a e;k.d 502ffffffffffff;k.d ffffffffff0e0b08;tbx2.8b f b h;tbx2.8b g b i;k.d d0a070401ffffff;tbx2.8b j c e;tbx2.8b k c l;k.d ffffff0d0a070401;tbl2.8b a o;k.d 60300ffffffffff;k.d ffffffffff0f0c09;tbx2.8b p b q;tbx2.8b g b r;k.d e0b080502ffffff;tbx2.8b s c e;tbx2.8b t c u;k.d ffffff0e0b080502;tbl2.8b a x;k.d 70401ffffffffff;k.d ffffffffffff0d0a;tbx2.8b y b z;tbx2.8b g b a0;k.d f0c09060300ffff;tbx2.8b b0 c e;tbx2.8b c0 c d0;join.2d m n;join.2d v w;join.2d e0 f0;-> g0 h0 i0", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x45d667f8891aab3ccd5eef8011a233c4 } }, .{ .bits = .{ 128, 0x6afb8c1dae3fd061f28314a536c758e9 } }, .{ .bits = .{ 128, 0x8f20b142d364f58617a839ca5bec7d0e } } } },
    .{ .name = "vld3_u8", .recipe = "ldr.q 0 #0;ldr.w 0 #16;ldr.w 0 #20;pair.1d b c;k.d ffff0f0c09060300;tbl2.8b a e;k.d 502ffffffffffff;join.2d d d;tbx2.8b f h g;k.d ffffff0d0a070401;tbl2.8b a j;k.d 60300ffffffffff;tbx2.8b k h l;k.d ffffff0e0b080502;tbl2.8b a n;k.d 70401ffffffffff;tbx2.8b o h p;-> i m q", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xcd5eef8011a233c4 } }, .{ .bits = .{ 64, 0xf28314a536c758e9 } }, .{ .bits = .{ 64, 0x17a839ca5bec7d0e } } } },
    .{ .name = "vld3q_s16", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;k.d ffff0d0c07060100;k.d ffffffffffffffff;tbl2.8b a d;tbl2.8b a e;k.d 302ffffffffffff;k.d ffffffff0f0e0908;tbx2.8b f b h;tbx2.8b g b i;k.d b0a0504ffffffff;tbx2.8b j c e;tbx2.8b k c l;k.d ffff0f0e09080302;tbl2.8b a o;k.d 504ffffffffffff;k.d ffffffffffff0b0a;tbx2.8b p b q;tbx2.8b g b r;k.d d0c07060100ffff;tbx2.8b s c e;tbx2.8b t c u;k.d ffffffff0b0a0504;tbl2.8b a x;k.d 7060100ffffffff;k.d ffffffffffff0d0c;tbx2.8b y b z;tbx2.8b g b a0;k.d f0e09080302ffff;tbx2.8b b0 c e;tbx2.8b c0 c d0;join.2d m n;join.2d v w;join.2d e0 f0;-> g0 h0 i0", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xfbd61df83f1a613c835ea580c7a2e9c4 } }, .{ .bits = .{ 128, 0x452067428964ab86cda8efca11ec330e } }, .{ .bits = .{ 128, 0x8f6ab18cd3aef5d017f239145b367d58 } } } },
    .{ .name = "vld3_u16", .recipe = "ldr.q 0 #0;ldr.w 0 #16;ldr.w 0 #20;pair.1d b c;k.d ffff0d0c07060100;tbl2.8b a e;k.d 302ffffffffffff;join.2d d d;tbx2.8b f h g;k.d ffff0f0e09080302;tbl2.8b a j;k.d 504ffffffffffff;tbx2.8b k h l;k.d ffffffff0b0a0504;tbl2.8b a n;k.d 7060100ffffffff;tbx2.8b o h p;-> i m q", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0x835ea580c7a2e9c4 } }, .{ .bits = .{ 64, 0xcda8efca11ec330e } }, .{ .bits = .{ 64, 0x17f239145b367d58 } } } },
    .{ .name = "vld3q_f32", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;k.d f0e0d0c03020100;k.d ffffffffffffffff;tbl2.8b a d;tbl2.8b a e;k.d ffffffff0b0a0908;tbx2.8b f b e;tbx2.8b g b h;k.d 7060504ffffffff;tbx2.8b i c e;tbx2.8b j c k;k.d ffffffff07060504;tbl2.8b a n;k.d 3020100ffffffff;k.d ffffffff0f0e0d0c;tbx2.8b o b p;tbx2.8b g b q;k.d b0a0908ffffffff;tbx2.8b r c e;tbx2.8b s c t;tbl2.8b a h;tbx2.8b w b k;tbx2.8b g b e;tbx2.8b x c e;tbx2.8b y c d;join.2d l m;join.2d u v;join.2d z a0;-> b0 c0 d0", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x67421df8ab86613cefcaa580330ee9c4 } }, .{ .bits = .{ 128, 0xfbd6b18c3f1af5d0835e3914c7a27d58 } }, .{ .bits = .{ 128, 0x8f6a4520d3ae896417f2cda85b3611ec } } } },
    .{ .name = "vld3_f32", .recipe = "ldr.q 0 #0;ldr.d 0 #16;k.d f0e0d0c03020100;tbl2.8b a c;k.d ffffffffffffffff;join.2d b b;tbx2.8b d f e;k.d ffffffff07060504;tbl2.8b a h;k.d 3020100ffffffff;tbx2.8b i f j;k.d ffffffff0b0a0908;tbl2.8b a l;k.d 7060504ffffffff;tbx2.8b m f n;-> g k o", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xefcaa580330ee9c4 } }, .{ .bits = .{ 64, 0x835e3914c7a27d58 } }, .{ .bits = .{ 64, 0x17f2cda85b3611ec } } } },
    .{ .name = "vld3_u64", .recipe = "ldr.d 0 #0;ldr.d 0 #8;ldr.d 0 #16;-> a b c", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xc7a27d58330ee9c4 } }, .{ .bits = .{ 64, 0xefcaa5805b3611ec } }, .{ .bits = .{ 64, 0x17f2cda8835e3914 } } } },
    .{ .name = "vld4q_u8", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;ldr.q 0 #48;xtn.8b a;xtn.8b b;xtn.8b c;xtn.8b d;shrn.8b a #8;shrn.8b b #8;shrn.8b c #8;shrn.8b d #8;join.2d e f;xtn.8b m;join.2d g h;xtn.8b o;join.2d i j;xtn.8b q;join.2d k l;xtn.8b s;shrn.8b m #8;shrn.8b o #8;shrn.8b q #8;shrn.8b s #8;join.2d n p;join.2d r t;join.2d u v;join.2d w x;-> y z a0 b0", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x70dc48b4208cf864d03ca81480ec58c4 } }, .{ .bits = .{ 128, 0x95016dd945b11d89f561cd39a5117de9 } }, .{ .bits = .{ 128, 0xba2692fe6ad642ae1a86f25eca36a20e } }, .{ .bits = .{ 128, 0xdf4bb7238ffb67d33fab1783ef5bc733 } } } },
    .{ .name = "vld4_u16", .recipe = "ldr.w 0 #0;ldr.w 0 #4;pair.1d a b;ldr.w 0 #8;ldr.w 0 #12;pair.1d d e;ldr.w 0 #16;ldr.w 0 #20;pair.1d g h;ldr.w 0 #24;ldr.w 0 #28;pair.1d j k;join.2d c f;xtn.4h m;join.2d i l;xtn.4h o;shrn.4h m #16;shrn.4h o #16;join.2d n p;xtn.4h s;join.2d q r;xtn.4h u;shrn.4h s #16;shrn.4h u #16;-> t v w x", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0x613c391411ece9c4 } }, .{ .bits = .{ 64, 0xab86835e5b36330e } }, .{ .bits = .{ 64, 0xf5d0cda8a5807d58 } }, .{ .bits = .{ 64, 0x3f1a17f2efcac7a2 } } } },
    .{ .name = "vld4q_u32", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;ldr.q 0 #48;xtn.2s a;xtn.2s b;xtn.2s c;xtn.2s d;shrn.2s a #32;shrn.2s b #32;shrn.2s c #32;shrn.2s d #32;join.2d e f;xtn.2s m;join.2d g h;xtn.2s o;join.2d i j;xtn.2s q;join.2d k l;xtn.2s s;shrn.2s m #32;shrn.2s o #32;shrn.2s q #32;shrn.2s s #32;join.2d n p;join.2d r t;join.2d u v;join.2d w x;-> y z a0 b0", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x23fed9b4d3ae8964835e3914330ee9c4 } }, .{ .bits = .{ 128, 0xb7926d4867421df817f2cda8c7a27d58 } }, .{ .bits = .{ 128, 0x4b2601dcfbd6b18cab86613c5b3611ec } }, .{ .bits = .{ 128, 0xdfba95708f6a45203f1af5d0efcaa580 } } } },
    .{ .name = "vld2q_dup_u16", .recipe = "ldr.h 0 #0;ldr.h 0 #2;dupr.8h a;dupr.8h b;-> c d", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xe9c4e9c4e9c4e9c4e9c4e9c4e9c4e9c4 } }, .{ .bits = .{ 128, 0x330e330e330e330e330e330e330e330e } } } },
    .{ .name = "vld3_dup_u8", .recipe = "ldr.b 0 #0;ldr.b 0 #1;ldr.b 0 #2;dupr.8b a;dupr.8b b;dupr.8b c;-> d e f", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xc4c4c4c4c4c4c4c4 } }, .{ .bits = .{ 64, 0xe9e9e9e9e9e9e9e9 } }, .{ .bits = .{ 64, 0xe0e0e0e0e0e0e0e } } } },
    .{ .name = "vld4q_dup_u32", .recipe = "ldr.s 0 #0;ldr.s 0 #4;ldr.s 0 #8;ldr.s 0 #12;dup.4s a #0;dup.4s b #0;dup.4s c #0;dup.4s d #0;-> e f g h", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x330ee9c4330ee9c4330ee9c4330ee9c4 } }, .{ .bits = .{ 128, 0xc7a27d58c7a27d58c7a27d58c7a27d58 } }, .{ .bits = .{ 128, 0x5b3611ec5b3611ec5b3611ec5b3611ec } }, .{ .bits = .{ 128, 0xefcaa580efcaa580efcaa580efcaa580 } } } },
    .{ .name = "vld1_dup_s64", .recipe = "ldr.d 0 #0", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xc7a27d58330ee9c4 } } } },
    .{ .name = "vld1q_u16_x3", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;-> a b c", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xefcaa5805b3611ecc7a27d58330ee9c4 } }, .{ .bits = .{ 128, 0x3f1af5d0ab86613c17f2cda8835e3914 } }, .{ .bits = .{ 128, 0x8f6a4520fbd6b18c67421df8d3ae8964 } } } },
    .{ .name = "vld1_u8_x4", .recipe = "ldr.w 0 #0;ldr.w 0 #4;pair.1d a b;ldr.w 0 #8;ldr.w 0 #12;pair.1d d e;ldr.w 0 #16;ldr.w 0 #20;pair.1d g h;ldr.w 0 #24;ldr.w 0 #28;pair.1d j k;-> c f i l", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xc7a27d58330ee9c4 } }, .{ .bits = .{ 64, 0xefcaa5805b3611ec } }, .{ .bits = .{ 64, 0x17f2cda8835e3914 } }, .{ .bits = .{ 64, 0x3f1af5d0ab86613c } } } },
    .{ .name = "vst1q_u8", .recipe = "str.q 1 0 #0", .args = &.{ .{ .p = 3 }, .{ .q = 0x57cf457876cdce62a0ee4c0b8ac01a69 } }, .want = &.{ .{ .mem = .{ 3, "691ac08a0b4ceea062cecd767845cf57" } } } },
    .{ .name = "vst1_f32", .recipe = "str.d 1 0 #0", .args = &.{ .{ .p = 3 }, .{ .d = 0xd0a48c984d185ec4 } }, .want = &.{ .{ .mem = .{ 3, "c45e184d988ca4d0" } } } },
    .{ .name = "vst2q_u8", .recipe = "dup.d 1 #0;dup.d 2 #0;zip.8b a b;dup.d 1 #1;dup.d 2 #1;zip.8b d e;str.q c 0 #0;str.q f 0 #16", .args = &.{ .{ .p = 3 }, .{ .q = 0xbaf9306c94ad58db34142d7d3006d48b }, .{ .q = 0x7cec8604209b0bbad8b48715abf410f2 } }, .want = &.{ .{ .mem = .{ 3, "8bf2d41006f430ab7d152d8714b434d8dbba580bad9b94206c043086f9ecba7c" } } } },
    .{ .name = "vst2_u32", .recipe = "sli.d 1 2 #32;sri.d 2 1 #32;str.d a 0 #0;str.d b 0 #8", .args = &.{ .{ .p = 3 }, .{ .d = 0xf0efdc5670440740 }, .{ .d = 0xa920f8a09852d3e4 } }, .want = &.{ .{ .mem = .{ 3, "40074470e4d3529856dceff0a0f820a9" } } } },
    .{ .name = "vst3q_u8", .recipe = "k.d ff02ffff01ffff00;k.d 5ffff04ffff03ff;tbl2.8b 1 a;tbl2.8b 1 b;k.d 2ffff01ffff00ff;k.d ffff04ffff03ffff;tbx2.8b c 2 e;tbx2.8b d 2 f;k.d ffff01ffff00ffff;k.d ff04ffff03ffff02;tbx2.8b g 3 i;tbx2.8b h 3 j;k.d ffff07ffff06ffff;k.d ff0affff09ffff08;tbl2.8b 1 m;tbl2.8b 1 n;k.d ff07ffff06ffff05;k.d affff09ffff08ff;tbx2.8b o 2 q;tbx2.8b p 2 r;k.d 7ffff06ffff05ff;k.d ffff09ffff08ffff;tbx2.8b s 3 u;tbx2.8b t 3 v;k.d dffff0cffff0bff;k.d ffff0fffff0effff;tbl2.8b 1 y;tbl2.8b 1 z;k.d ffff0cffff0bffff;k.d ff0fffff0effff0d;tbx2.8b a0 2 c0;tbx2.8b b0 2 d0;k.d ff0cffff0bffff0a;k.d fffff0effff0dff;tbx2.8b e0 3 g0;tbx2.8b f0 3 h0;join.2d k l;str.q k0 0 #0;join.2d w x;str.q l0 0 #16;join.2d i0 j0;str.q m0 0 #32", .args = &.{ .{ .p = 3 }, .{ .q = 0x35fe7622450a874590ec6907ea4640d0 }, .{ .q = 0x5c697c214595acaaa2e507253e35dcbd }, .{ .q = 0xd9d795f47f1afcff810eb26b6f00e5f2 } }, .want = &.{ .{ .mem = .{ 3, "d0bdf240dce5463500ea3e6f07256b6907b2ece50e90a28145aaff87acfc0a951a45457f2221f4767c95fe69d7355cd9" } } } },
    .{ .name = "vst3_u8", .recipe = "k.d a02ff0901ff0800;k.d 5ff0c04ff0b03ff;join.2d 1 2;tbl2.8b c a;tbl2.8b c b;k.d ffff01ffff00ffff;k.d ff04ffff03ffff02;join.2d 3 3;tbx2.8b d h f;tbx2.8b e h g;k.d ff0f07ff0e06ff0d;tbl2.8b c k;k.d 7ffff06ffff05ff;tbx2.8b l h m;join.2d i j;str.q o 0 #0;umov.2s n #0;str.w p 0 #16;umov.2s n #1;str.w q 0 #20", .args = &.{ .{ .p = 3 }, .{ .d = 0xc57e22b2670adfbb }, .{ .d = 0xe0cd6783c7252c7d }, .{ .d = 0x1544476beee08021 } }, .want = &.{ .{ .mem = .{ 3, "bb7d21df2c800a25e067c7eeb2836b2267477ecd44c5e015" } } } },
    .{ .name = "vst3q_s16", .recipe = "k.d 302ffffffff0100;k.d ffff0504ffffffff;tbl2.8b 1 a;tbl2.8b 1 b;k.d ffffffff0100ffff;k.d 504ffffffff0302;tbx2.8b c 2 e;tbx2.8b d 2 f;k.d ffff0100ffffffff;k.d ffffffff0302ffff;tbx2.8b g 3 i;tbx2.8b h 3 j;k.d ffffffff0706ffff;k.d b0affffffff0908;tbl2.8b 1 m;tbl2.8b 1 n;k.d ffff0706ffffffff;k.d ffffffff0908ffff;tbx2.8b o 2 q;tbx2.8b p 2 r;k.d 706ffffffff0504;k.d ffff0908ffffffff;tbx2.8b s 3 u;tbx2.8b t 3 v;k.d ffff0d0cffffffff;k.d ffffffff0f0effff;tbl2.8b 1 y;tbl2.8b 1 z;k.d d0cffffffff0b0a;k.d ffff0f0effffffff;tbx2.8b a0 2 c0;tbx2.8b b0 2 d0;k.d ffffffff0b0affff;k.d f0effffffff0d0c;tbx2.8b e0 3 g0;tbx2.8b f0 3 h0;join.2d k l;str.q k0 0 #0;join.2d w x;str.q l0 0 #16;join.2d i0 j0;str.q m0 0 #32", .args = &.{ .{ .p = 3 }, .{ .q = 0x191391e25d2ba5c1ed6b75b31d813d3c }, .{ .q = 0x848cfd292ee1833a88ed82efd9d4e3d9 }, .{ .q = 0x3a7f502c3b385418179f043f23323717 } }, .want = &.{ .{ .mem = .{ 3, "3c3dd9e31737811dd4d93223b375ef823f046beded889f17c1a53a8318542b5de12e383be29129fd2c5013198c847f3a" } } } },
    .{ .name = "vst3_u16", .recipe = "k.d 302ffff09080100;k.d d0c0504ffff0b0a;join.2d 1 2;tbl2.8b c a;tbl2.8b c b;k.d ffff0100ffffffff;k.d ffffffff0302ffff;join.2d 3 3;tbx2.8b d h f;tbx2.8b e h g;k.d ffff0f0e0706ffff;tbl2.8b c k;k.d 706ffffffff0504;tbx2.8b l h m;join.2d i j;str.q o 0 #0;umov.2s n #0;str.w p 0 #16;umov.2s n #1;str.w q 0 #20", .args = &.{ .{ .p = 3 }, .{ .d = 0x2e686b0c0c0d1fbc }, .{ .d = 0x7a40ebbb17b308dd }, .{ .d = 0xa804e0f9de977bfe } }, .want = &.{ .{ .mem = .{ 3, "bc1fdd08fe7b0d0cb31797de0c6bbbebf9e0682e407a04a8" } } } },
    .{ .name = "vst3q_f32", .recipe = "k.d ffffffff03020100;k.d 7060504ffffffff;tbl2.8b 1 a;tbl2.8b 1 b;k.d 3020100ffffffff;k.d ffffffffffffffff;tbx2.8b c 2 e;tbx2.8b d 2 f;tbx2.8b g 3 f;tbx2.8b h 3 a;k.d ffffffff0b0a0908;tbl2.8b 1 f;tbl2.8b 1 k;k.d ffffffff07060504;k.d b0a0908ffffffff;tbx2.8b l 2 n;tbx2.8b m 2 o;tbx2.8b p 3 b;tbx2.8b q 3 f;k.d f0e0d0cffffffff;tbl2.8b 1 t;k.d ffffffff0f0e0d0c;tbx2.8b u 2 f;tbx2.8b l 2 v;tbx2.8b w 3 k;tbx2.8b x 3 t;join.2d i j;str.q a0 0 #0;join.2d r s;str.q b0 0 #16;join.2d y z;str.q c0 0 #32", .args = &.{ .{ .p = 3 }, .{ .q = 0x3600981dbad7606be02bfd45b28f4ab5 }, .{ .q = 0xc02538874d3715cd68706234c2309bae }, .{ .q = 0x24ab54de34c055a1a20ca987baa6f869 } }, .want = &.{ .{ .mem = .{ 3, "b54a8fb2ae9b30c269f8a6ba45fd2be03462706887a90ca26b60d7bacd15374da155c0341d980036873825c0de54ab24" } } } },
    .{ .name = "vst3_f32", .recipe = "k.d b0a090803020100;k.d 7060504ffffffff;join.2d 1 2;tbl2.8b c a;tbl2.8b c b;k.d ffffffffffffffff;k.d ffffffff03020100;join.2d 3 3;tbx2.8b d h f;tbx2.8b e h g;k.d ffffffff0f0e0d0c;tbl2.8b c k;tbx2.8b l h b;join.2d i j;str.q n 0 #0;str.d m 0 #16", .args = &.{ .{ .p = 3 }, .{ .d = 0xae6bfa708e0a3b73 }, .{ .d = 0x76b90f289867ccf9 }, .{ .d = 0x78616c83c68b167b } }, .want = &.{ .{ .mem = .{ 3, "733b0a8ef9cc67987b168bc670fa6bae280fb976836c6178" } } } },
    .{ .name = "vst3_u64", .recipe = "str.d 1 0 #0;str.d 2 0 #8;str.d 3 0 #16", .args = &.{ .{ .p = 3 }, .{ .d = 0x70de31bd35cd74cd }, .{ .d = 0x1e07e0641b4bf663 }, .{ .d = 0xbf68c55bb9453c48 } }, .want = &.{ .{ .mem = .{ 3, "cd74cd35bd31de7063f64b1b64e0071e483c45b95bc568bf" } } } },
    .{ .name = "vst4q_u8", .recipe = "dup.d 1 #0;dup.d 3 #0;zip.8b a b;dup.d 1 #1;dup.d 3 #1;zip.8b d e;dup.d 2 #0;dup.d 4 #0;zip.8b g h;dup.d 2 #1;dup.d 4 #1;zip.8b j k;dup.d c #0;dup.d i #0;zip.8b m n;dup.d c #1;dup.d i #1;zip.8b p q;dup.d f #0;dup.d l #0;zip.8b s t;dup.d f #1;dup.d l #1;zip.8b v w;str.q o 0 #0;str.q r 0 #16;str.q u 0 #32;str.q x 0 #48", .args = &.{ .{ .p = 3 }, .{ .q = 0x44a70ca5afeb258f9484f1c785a555be }, .{ .q = 0x3d6e116ba06d54210d926bc1937e0196 }, .{ .q = 0x520470179bf84c5f426d2564845c848f }, .{ .q = 0xddf2603903d095d1e972c727e651db8 } }, .want = &.{ .{ .mem = .{ 3, "be968fb85501841da57e5c658593847ec7c16472f16b252c84926d97940d421e8f215f5d25544c09eb6df83dafa09b90a56b17030c117026a76e04df443d520d" } } } },
    .{ .name = "vst4_u16", .recipe = "zip.4h 1 3;dup.d a #0;dup.d a #1;zip.4h 2 4;dup.d d #0;dup.d d #1;zip.4h b e;dup.d g #0;dup.d g #1;zip.4h c f;dup.d j #0;dup.d j #1;umov.2s h #0;str.w m 0 #0;umov.2s h #1;str.w n 0 #4;umov.2s i #0;str.w o 0 #8;umov.2s i #1;str.w p 0 #12;umov.2s k #0;str.w q 0 #16;umov.2s k #1;str.w r 0 #20;umov.2s l #0;str.w s 0 #24;umov.2s l #1;str.w t 0 #28", .args = &.{ .{ .p = 3 }, .{ .d = 0xdec44931b5b2f062 }, .{ .d = 0xe8e852e6ac6f7718 }, .{ .d = 0x3c35e485e8960eef }, .{ .d = 0x72c43db6ab52d622 } }, .want = &.{ .{ .mem = .{ 3, "62f01877ef0e22d6b2b56fac96e852ab3149e65285e4b63dc4dee8e8353cc472" } } } },
    .{ .name = "vst4q_u32", .recipe = "dup.d 1 #0;dup.d 3 #0;sli.d a b #32;sri.d b a #32;dup.d 1 #1;dup.d 3 #1;sli.d e f #32;sri.d f e #32;dup.d 2 #0;dup.d 4 #0;sli.d i j #32;sri.d j i #32;dup.d 2 #1;dup.d 4 #1;sli.d m n #32;sri.d n m #32;sli.d c k #32;sri.d k c #32;sli.d d l #32;sri.d l d #32;sli.d g o #32;sri.d o g #32;sli.d h p #32;sri.d p h #32;join.2d q r;str.q y 0 #0;join.2d s t;str.q z 0 #16;join.2d u v;str.q a0 0 #32;join.2d w x;str.q b0 0 #48", .args = &.{ .{ .p = 3 }, .{ .q = 0xdff735afb2bc41f9d356eb27413c06af }, .{ .q = 0x71bfa823783b5d72e737bb11cbf634fd }, .{ .q = 0x2fab25f03bc893781de0f26763303981 }, .{ .q = 0xca239679dd10741bced3463fcc5b0ae2 } }, .want = &.{ .{ .mem = .{ 3, "af063c41fd34f6cb81393063e20a5bcc27eb56d311bb37e767f2e01d3f46d3cef941bcb2725d3b787893c83b1b7410ddaf35f7df23a8bf71f025ab2f799623ca" } } } },
    .{ .name = "vst1q_lane_u8", .recipe = "umov.16b 1 2;str.b a 0 #0", .args = &.{ .{ .p = 3 }, .{ .q = 0x219dc3eeefe4c97994aa71cfb91137bb }, .{ .n = 15 } }, .want = &.{ .{ .mem = .{ 3, "21" } } } },
    .{ .name = "vst2_lane_u16", .recipe = "umov.4h 1 3;umov.4h 2 3;str.h a 0 #0;str.h b 0 #2", .args = &.{ .{ .p = 3 }, .{ .d = 0x20296acb2281984 }, .{ .d = 0x80dc3fe468af6bc2 }, .{ .n = 3 } }, .want = &.{ .{ .mem = .{ 3, "0202dc80" } } } },
    .{ .name = "vst3q_lane_f32", .recipe = "dup.s 1 4;dup.s 2 4;dup.s 3 4;str.s a 0 #0;str.s b 0 #4;str.s c 0 #8", .args = &.{ .{ .p = 3 }, .{ .q = 0xffdf09bcbaf2d339b7d5cb6dedbd766e }, .{ .q = 0x708421903a9b82cd9668f6b71f2a700e }, .{ .q = 0xe4b42d0a92ab4d7137a5152e57b5bd2a }, .{ .n = 3 } }, .want = &.{ .{ .mem = .{ 3, "bc09dfff902184700a2db4e4" } } } },
    .{ .name = "vst1q_u16_x3", .recipe = "str.q 1 0 #0;str.q 2 0 #16;str.q 3 0 #32", .args = &.{ .{ .p = 3 }, .{ .q = 0xefa86911401b1c5c04d89b26df3f53d4 }, .{ .q = 0x72ab08aed7cf57b3800fa35e2cd99f8f }, .{ .q = 0x892a4e5cdd192bcf348d8f7b52711fcc } }, .want = &.{ .{ .mem = .{ 3, "d4533fdf269bd8045c1c1b401169a8ef8f9fd92c5ea30f80b357cfd7ae08ab72cc1f71527b8f8d34cf2b19dd5c4e2a89" } } } },
    .{ .name = "vld1q_lane_u8", .recipe = "ldr.b 0 #0;insr.16b 1 a 2", .args = &.{ .{ .p = 9 }, .{ .q = 0x4b27b9c87246af95e9414483fae6269e }, .{ .n = 11 } }, .want = &.{ .{ .bits = .{ 128, 0x4b27b9c85846af95e9414483fae6269e } } } },
    .{ .name = "vld2_lane_u16", .recipe = "ldr.h 0 #0;ldr.h 0 #2;insr.4h 1 a 3;insr.4h 2 b 3;-> c d", .args = &.{ .{ .p = 9 }, .{ .d = 0x3673704ab3814312 }, .{ .d = 0x96622a589bafe87c }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 64, 0x7d58704ab3814312 } }, .{ .bits = .{ 64, 0xc7a22a589bafe87c } } } },
    .{ .name = "vld3q_lane_f32", .recipe = "ldr.s 0 #0;ldr.s 0 #4;ldr.s 0 #8;umov.2s a #0;insr.4s 1 d 4;umov.2s b #0;insr.4s 2 f 4;umov.2s c #0;insr.4s 3 h 4;-> e g i", .args = &.{ .{ .p = 9 }, .{ .q = 0xe05c815421b6c9c371aedce4313ee949 }, .{ .q = 0x2c65d8d6550e09c6b9a5081b36b4da4a }, .{ .q = 0x4e11e389c2786400d191bba565253775 }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0xe05c8154c7a27d5871aedce4313ee949 } }, .{ .bits = .{ 128, 0x2c65d8d65b3611ecb9a5081b36b4da4a } }, .{ .bits = .{ 128, 0x4e11e389efcaa580d191bba565253775 } } } },
    .{ .name = "vaddq_f32", .recipe = "fadd.4s 0 1", .args = &.{ .{ .q = 0x501502f9c0600000400000003f800000 }, .{ .q = 0x3f80000040600000c00000003f000000 } }, .want = &.{ .{ .bits = .{ 128, 0x501502f900000000000000003fc00000 } } } },
    .{ .name = "vfmaq_f32", .recipe = "fmla.4s 0 1 2", .args = &.{ .{ .q = 0x3f8000003f8000003f8000003f800000 }, .{ .q = 0x40a00000408000004040000040000000 }, .{ .q = 0xbf8000003f0000003f0000003f000000 } }, .want = &.{ .{ .bits = .{ 128, 0xc0800000404000004020000040000000 } } } },
    .{ .name = "vcvtnq_s32_f32", .recipe = "fcvtns.4s 0", .args = &.{ .{ .q = 0x60ad78ec40600000bfc0000040200000 } }, .want = &.{ .{ .bits = .{ 128, 0x7fffffff00000004fffffffe00000002 } } } },
    .{ .name = "vcvtaq_s32_f32", .recipe = "fcvtas.4s 0", .args = &.{ .{ .q = 0xe0ad78ecc0200000bfc0000040200000 } }, .want = &.{ .{ .bits = .{ 128, 0x80000000fffffffdfffffffe00000003 } } } },
    .{ .name = "vcvtq_u32_f32", .recipe = "fcvtzu.4s 0", .args = &.{ .{ .q = 0x60ad78ec4079999abf800000 } }, .want = &.{ .{ .bits = .{ 128, 0xffffffff0000000300000000 } } } },
    .{ .name = "vcvtq_n_f32_s32", .recipe = "scvtf_n.4s 0 1", .args = &.{ .{ .q = 0x1fffffffc00000008 }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0x3e800000bf80000040000000 } } } },
    .{ .name = "vcvt_n_u32_f32", .recipe = "fcvtzu_n.2s 0 1", .args = &.{ .{ .d = 0x3e8000003fc00000 }, .{ .n = 4 } }, .want = &.{ .{ .bits = .{ 64, 0x400000018 } } } },
    .{ .name = "vrndnq_f32", .recipe = "frintn.4s 0", .args = &.{ .{ .q = 0x40e00000c02000003fc000003f000000 } }, .want = &.{ .{ .bits = .{ 128, 0x40e00000c00000004000000000000000 } } } },
    .{ .name = "vrndmq_f32", .recipe = "frintm.4s 0", .args = &.{ .{ .q = 0xbf00000040400000bf99999a3fd9999a } }, .want = &.{ .{ .bits = .{ 128, 0xbf80000040400000c00000003f800000 } } } },
    .{ .name = "vmulq_lane_f32", .recipe = "dup.4s 1 2;fmul.4s 0 a", .args = &.{ .{ .q = 0x4080000040400000400000003f800000 }, .{ .d = 0x3f00000041200000 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0x400000003fc000003f8000003f000000 } } } },
    .{ .name = "vcmlaq_f32", .recipe = "fcmla.4s 0 1 2 #0", .args = &.{ .{ .q = 0x0 }, .{ .q = 0x3f8000003f8000004040000040000000 }, .{ .q = 0x400000003f80000040e0000040a00000 } }, .want = &.{ .{ .bits = .{ 128, 0x400000003f8000004160000041200000 } } } },
    .{ .name = "vcmlaq_rot90_f32", .recipe = "fcmla.4s 0 1 2 #90", .args = &.{ .{ .q = 0x0 }, .{ .q = 0x3f8000003f8000004040000040000000 }, .{ .q = 0x400000003f80000040e0000040a00000 } }, .want = &.{ .{ .bits = .{ 128, 0x3f800000c000000041700000c1a80000 } } } },
    .{ .name = "vcaddq_rot90_f32", .recipe = "fcadd.4s 0 1 #90", .args = &.{ .{ .q = 0x4080000040400000400000003f800000 }, .{ .q = 0x4220000041f0000041a0000041200000 } }, .want = &.{ .{ .bits = .{ 128, 0x42080000c214000041400000c1980000 } } } },
    .{ .name = "vcadd_rot270_f32", .recipe = "fcadd.2s 0 1 #270", .args = &.{ .{ .d = 0x400000003f800000 }, .{ .d = 0x41a0000041200000 } }, .want = &.{ .{ .bits = .{ 64, 0xc100000041a80000 } } } },
    .{ .name = "vcgtq_f32", .recipe = "fcmgt.4s 0 1", .args = &.{ .{ .q = 0x4080000040400000400000003f800000 }, .{ .q = 0xc0800000404000003f80000040000000 } }, .want = &.{ .{ .bits = .{ 128, 0xffffffff00000000ffffffff00000000 } } } },
    .{ .name = "vcaleq_f32", .recipe = "facge.4s 1 0", .args = &.{ .{ .q = 0x4080000040400000c00000003f800000 }, .{ .q = 0xc0a00000c04000003f800000c0000000 } }, .want = &.{ .{ .bits = .{ 128, 0xffffffffffffffff00000000ffffffff } } } },
    .{ .name = "vrecpsq_f32", .recipe = "frecps.4s 0 1", .args = &.{ .{ .q = 0x3f000000400000003f800000 }, .{ .q = 0x40e000003f8000003f0000003f800000 } }, .want = &.{ .{ .bits = .{ 128, 0x400000003fc000003f8000003f800000 } } } },
    .{ .name = "vabdq_f32", .recipe = "fabd.4s 0 1", .args = &.{ .{ .q = 0xc080000040400000400000003f800000 }, .{ .q = 0x40800000404000003f80000040000000 } }, .want = &.{ .{ .bits = .{ 128, 0x41000000000000003f8000003f800000 } } } },
    .{ .name = "AES, FIPS 197 appendix B, one round", .recipe = "aese.16b 0 1;aesmc.16b a;eor.16b b 2", .args = &.{ .{ .q = 0x340737e0a29831318d305a88a8f64332 }, .{ .q = 0x3c4fcf098815f7aba6d2ae2816157e2b }, .{ .q = 0x5766c2a3939a323b12c548817fefaa0 } }, .want = &.{ .{ .bits = .{ 128, 0x49506a0243ea5b6b2b359f68f27f9ca4 } } } },
    .{ .name = "AES, there and back", .recipe = "k.d 0;join.2d a a;aese.16b 0 b;aesd.16b c b", .args = &.{ .{ .q = 0xffeeddccbbaa99887766554433221100 } }, .want = &.{ .{ .bits = .{ 128, 0xffeeddccbbaa99887766554433221100 } } } },
    .{ .name = "MixColumns, there and back", .recipe = "aesmc.16b 0;aesimc.16b a", .args = &.{ .{ .q = 0xffeeddccbbaa99887766554433221100 } }, .want = &.{ .{ .bits = .{ 128, 0xffeeddccbbaa99887766554433221100 } } } },
    .{ .name = "SHA-256, four rounds of \"abc\"", .recipe = "sha256h.4s 0 1 2", .args = &.{ .{ .q = 0xa54ff53a3c6ef372bb67ae856a09e667 }, .{ .q = 0x5be0cd191f83d9ab9b05688c510e527f }, .{ .q = 0xe9b5dba5b5c0fbcf71374491a3ec9318 } }, .want = &.{ .{ .bits = .{ 128, 0x5d6aebcd5a6ad9adc8c347a7d550f666 } } } },
    .{ .name = "SHA-256, their other half", .recipe = "sha256h2.4s 1 0 2", .args = &.{ .{ .q = 0xa54ff53a3c6ef372bb67ae856a09e667 }, .{ .q = 0x5be0cd191f83d9ab9b05688c510e527f }, .{ .q = 0xe9b5dba5b5c0fbcf71374491a3ec9318 } }, .want = &.{ .{ .bits = .{ 128, 0xfa2a462278ce7989f92939eb24e00850 } } } },
    .{ .name = "SHA-256, the next four words", .recipe = "sha256su0.4s 0 1;sha256su1.4s a 2 3", .args = &.{ .{ .q = 0x0 }, .{ .q = 0x0 }, .{ .q = 0x18000000000000000000000000 }, .{ .q = 0x600003c67da86405000f000061626380 } }, .want = &.{ .{ .bits = .{ 128, 0xe2e2c38e12dcbfdb0183fc003e9d7b78 } } } },
    .{ .name = "SHA-1, rounds 0 to 3 of \"abc\"", .recipe = "dupr.4s 1;sha1c.4s 0 a 2", .args = &.{ .{ .q = 0x1032547698badcfeefcdab8967452301 }, .{ .w = 0xc3d2e1f0 }, .{ .q = 0x5a8279995a8279995a827999bbe4dd19 } }, .want = &.{ .{ .bits = .{ 128, 0xc045bf0c626414dba1390f08cdd8e11b } } } },
    .{ .name = "SHA-1, the fifth number after them", .recipe = "dupr.4s 0;sha1h.4s a;umov.4s b #0", .args = &.{ .{ .w = 0x67452301 } }, .want = &.{ .{ .bits = .{ 32, 0x59d148c0 } } } },
    .{ .name = "SHA-1, rounds 20 to 23 of \"abc\"", .recipe = "dupr.4s 1;sha1p.4s 0 a 2", .args = &.{ .{ .q = 0xd3a4960820aa99cadc64901dfd9e1d7d }, .{ .w = 0xc82f758b }, .{ .q = 0x6ed9ebd179ed07a46ed9ec016ed9eba1 } }, .want = &.{ .{ .bits = .{ 128, 0x868dec320ce88eff21283486d541f12d } } } },
    .{ .name = "SHA-1, the fifth number after them", .recipe = "dupr.4s 0;sha1h.4s a;umov.4s b #0", .args = &.{ .{ .w = 0xfd9e1d7d } }, .want = &.{ .{ .bits = .{ 32, 0x7f67875f } } } },
    .{ .name = "SHA-1, rounds 40 to 43 of \"abc\"", .recipe = "dupr.4s 1;sha1m.4s 0 a 2", .args = &.{ .{ .q = 0x3d447f6f718e5cf4c98640532de1cba }, .{ .w = 0xf72eec32 }, .{ .q = 0x18a9c1c1ca170d558f1bcbdc61fcf5a0 } }, .want = &.{ .{ .bits = .{ 128, 0xff21f7b725c283577f193dc5ee1b1aaf } } } },
    .{ .name = "SHA-1, the fifth number after them", .recipe = "dupr.4s 0;sha1h.4s a;umov.4s b #0", .args = &.{ .{ .w = 0x32de1cba } }, .want = &.{ .{ .bits = .{ 32, 0x8cb7872e } } } },
    .{ .name = "SHA-1, the next four words", .recipe = "sha1su0.4s 0 1 2;sha1su1.4s a 3", .args = &.{ .{ .q = 0x0 }, .{ .q = 0x0 }, .{ .q = 0x18000000000000000000000000 }, .{ .q = 0x85898e010000003000000000c2c4c700 } }, .want = &.{ .{ .bits = .{ 128, 0x300b131c030000006000000000 } } } },
};
