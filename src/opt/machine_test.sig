//! What the functions of `arm_neon.h` do, on ARM64: their recipes (machine.sig) with operands and
//! the results the Arm manual asks for, computed apart from the simulation in arm64_vector_sim.sig.
//! Every case runs three ways: as written, after the passes, and as machine code in the simulated
//! processor. AES, SHA and CRC-32 have the numbers of their standards ("abc", FIPS 197, "123456789").

const std = @import("std");
const opt = @import("opt.sig");
const testing = @import("testing.sig");
const ir = opt.ir;
const V = ir.V;
const P = opt.arm64.vector;

pub const Operand = union(enum) {
    /// 4, 8 and 16 bytes in vector registers.
    s: u32,
    d: u64,
    q: u128,
    /// General registers.
    w: u32,
    x: u64,
    /// A constant.
    n: i64,
    /// An address: so many bytes behind the start of the memory, whose byte `i` is `i * 37 + 11`.
    p: i64,
};
pub const Want = union(enum) {
    /// The lowest bits of a result.
    bits: struct { u32, u128 },
    /// Bytes in memory, in hexadecimal digits.
    mem: struct { u32, []const u8 },
};
const Case = struct { name: []const u8, recipe: []const u8, args: []const Operand, want: []const Want };

/// Where the results go.
const at = 128;

const Ctx = struct {
    f: *ir.Func,
    b: ir.B,
    pub fn add(c: Ctx, i: ir.Inst) ir.Error!V {
        return c.f.append(c.b, i);
    }
};

fn build(f: *ir.Func, recipe: []const u8, operands: []const Operand) !usize {
    const b = try f.newBlock();
    const c: Ctx = .{ .f = f, .b = b };
    const memory = try c.add(.{ .op = .param, .ty = .i64, .aux = testing.params[0].loc });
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
        .p => |v| .{ .v = try c.add(.{ .op = .add, .ty = .i64, .a = memory, .imm = v }) },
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

var memory_: [16 << 20]u8 align(16) = undefined;

fn run(x: Case) !void {
    var s: ir.Scratch = .{ .mem = &memory_ };
    var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 8, .extra = 200, .slots = 8 });
    const n = try build(&f, x.recipe, x.args);
    try opt.cfg.analyze(&f, &s);
    var in: testing.Inputs = @splat(0);
    in[0] = @bitCast(testing.base);
    const want = try testing.interpret(&f, &s, in, 1000, true);
    try std.testing.expectEqual(@as(u64, 0), want.ret);
    for (x.want, 0..) |w, k| switch (w) {
        .bits => |y| {
            try std.testing.expectEqual(x.want.len, n);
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
    try opt.optimize(&f, &s, .{ .bytes = 16, .mul32 = true, .masks = true, .cmp64 = true });
    try std.testing.expectEqual(want, try testing.interpret(&f, &s, in, 1000, true));
    var stats: testing.Stats = .{};
    var prng: std.Random.DefaultPrng = .init(x.recipe.len);
    try testing.checkArm(&f, &s, &.{in}, &.{want}, &stats, null, prng.random());
    try std.testing.expectEqual(@as(u32, 1), stats.ran);
}

test "recipes: what the functions of arm_neon.h do" {
    for (cases) |x| run(x) catch |e| {
        std.debug.print("{s}: {s}\n", .{ x.name, x.recipe });
        return e;
    };
}

test "recipes: vectors stay in registers from one function to the next" {
    var s: ir.Scratch = .{ .mem = &memory_ };
    var f: ir.Func = try .init(&s, .{ .insts = 200, .blocks = 8, .extra = 100, .slots = 8 });
    // vaddvq_s16(vmlaq_s16(vld1q_s16(p), vld1q_s16(p + 8), vrev64q_s16(vld1q_s16(p))))
    _ = try build(&f, "ldr.q 0 #0;ldr.q 0 #16;rev64.8h a;mla.8h a b c;addv.8h d", &.{.{ .p = 0 }});
    try opt.optimize(&f, &s, .{ .bytes = 16, .mul32 = true, .masks = true, .cmp64 = true });
    var loads: u32 = 0;
    var stores: u32 = 0;
    var v = f.blocks[f.rpo[0]].first;
    while (v != ir.none) : (v = f.insts[v].next) switch (f.insts[v].op) {
        .load => loads += 1,
        .store => stores += 1,
        else => {},
    };
    try std.testing.expectEqual(@as(u32, 2), loads);
    try std.testing.expectEqual(@as(u32, 1), stores);
    try std.testing.expectEqual(@as(u32, 0), f.ns);
}

test "recipes: what is no recipe is refused" {
    for ([_]struct { []const u8, []const Operand }{
        .{ "add.3s 0 1", &.{ .{ .q = 1 }, .{ .q = 2 } } },
        .{ "nothing.4s 0 1", &.{ .{ .q = 1 }, .{ .q = 2 } } },
        .{ "add.4s 0", &.{.{ .q = 1 }} },
        .{ "add.4s 0 1", &.{.{ .q = 1 }} },
        .{ "add.4s 0 a", &.{.{ .q = 1 }} },
        .{ "add.4s 0 1 2", &.{ .{ .q = 1 }, .{ .q = 2 }, .{ .q = 3 } } },
        // Eight bytes where sixteen belong.
        .{ "add.4s 0 1", &.{ .{ .q = 1 }, .{ .d = 2 } } },
        // Numbers an instruction has no room for, and one that is no constant.
        .{ "sshr.4s 0 1", &.{ .{ .q = 1 }, .{ .n = 0 } } },
        .{ "sshr.4s 0 1", &.{ .{ .q = 1 }, .{ .n = 33 } } },
        .{ "shl.4s 0 1", &.{ .{ .q = 1 }, .{ .n = 32 } } },
        .{ "umov.16b 0 1", &.{ .{ .q = 1 }, .{ .n = 16 } } },
        .{ "umov.8b 0 1", &.{ .{ .d = 1 }, .{ .n = 8 } } },
        .{ "ext.8b 0 0 1", &.{ .{ .d = 1 }, .{ .n = 8 } } },
        .{ "shl.4s 0 1", &.{ .{ .q = 1 }, .{ .w = 3 } } },
    }) |x| {
        var s: ir.Scratch = .{ .mem = &memory_ };
        var f: ir.Func = try .init(&s, .{ .insts = 200, .blocks = 8, .extra = 100, .slots = 8 });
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
    .{ .name = "vrecpxs_f32", .recipe = "frecpx.s 0", .args = &.{.{ .s = 0x40000000 }}, .want = &.{.{ .bits = .{ 32, 0x3f800000 } }} },
    .{ .name = "vrecped_f64", .recipe = "frecpe.d 0", .args = &.{.{ .d = 0x4000000000000000 }}, .want = &.{.{ .bits = .{ 64, 0x3fdff00000000000 } }} },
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
    .{ .name = "vmull_high_u8", .recipe = "umull.16b 0 1", .args = &.{ .{ .q = 0x7ff52d005cff5f647fe594735c0c1dca }, .{ .q = 0x79ff9669ff4d000080e56a7f3800e57f } }, .want = &.{ .{ .bits = .{ 128, 0x3c07f40b1a5e00005ba44cb300000000 } } } },
    .{ .name = "vmull_high_u8", .recipe = "umull.16b 0 1", .args = &.{ .{ .q = 0x17f003f8471988f0effc801733e00 }, .{ .q = 0x7314be60b7b900ff9ca4a401327f1a } }, .want = &.{ .{ .bits = .{ 128, 0x7309ec000017a05e5c51a90000 } } } },
    .{ .name = "vaddw_high_s8", .recipe = "saddw.16b 0 1", .args = &.{ .{ .q = 0x7fff0001f8cdc9d7ade24417ffff0000 }, .{ .q = 0x13644e01db8778d7b1da0180fff1d7ff } }, .want = &.{ .{ .bits = .{ 128, 0x80120065f91bc9d8adbd439e0077ffd7 } } } },
    .{ .name = "vaddw_high_s8", .recipe = "saddw.16b 0 1", .args = &.{ .{ .q = 0xbc9d00000000b36358487fff00002bea }, .{ .q = 0xcffffffa5007aa100000180aad1337f } }, .want = &.{ .{ .bits = .{ 128, 0xbca9ffffffffb36257ed7fff007a2b8b } } } },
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
    .{ .name = "vraddhn_high_s64", .recipe = "raddhn.4s 0 1 2", .args = &.{ .{ .d = 0x5a66d71ad08c33c8 }, .{ .q = 0x77d5759d69cd2483d198e3b8d4a8b1a7 }, .{ .q = 0xd5704724c7a4084b8c5b45dfc28803f8 } }, .want = &.{ .{ .bits = .{ 128, 0x4d45bcc25df429995a66d71ad08c33c8 } } } },
    .{ .name = "vraddhn_high_s64", .recipe = "raddhn.4s 0 1 2", .args = &.{ .{ .d = 0x4475ee53c89994cc }, .{ .q = 0x2f96781fadc70e9440e898f2affcd247 }, .{ .q = 0x3eb62c1c5ba46881b8c730cdce311752 } }, .want = &.{ .{ .bits = .{ 128, 0x6e4ca43cf9afc9c04475ee53c89994cc } } } },
    .{ .name = "vqmovun_s16", .recipe = "sqxtun.8b 0", .args = &.{ .{ .q = 0xc8b67fff0e9bffff5cc815de6db15200 } }, .want = &.{ .{ .bits = .{ 64, 0xffff00ffffffff } } } },
    .{ .name = "vqmovun_s16", .recipe = "sqxtun.8b 0", .args = &.{ .{ .q = 0x80000001941740010000a845a21687d8 } }, .want = &.{ .{ .bits = .{ 64, 0x100ff00000000 } } } },
    .{ .name = "vqmovn_high_s32", .recipe = "sqxtn.8h 0 1", .args = &.{ .{ .d = 0xb0222afc80000001 }, .{ .q = 0x80000000d6bbcb677fffffffc8020ffd } }, .want = &.{ .{ .bits = .{ 128, 0x800080007fff8000b0222afc80000001 } } } },
    .{ .name = "vqmovn_high_s32", .recipe = "sqxtn.8h 0 1", .args = &.{ .{ .d = 0x43b51df2800087e2 }, .{ .q = 0x24f8c3857bffb6a480000000d3b9cd98 } }, .want = &.{ .{ .bits = .{ 128, 0x7fff7fff8000800043b51df2800087e2 } } } },
    .{ .name = "vqmovn_u64", .recipe = "uqxtn.2s 0", .args = &.{ .{ .q = 0x7fffffffffffffff7f8870a93f1efd5b } }, .want = &.{ .{ .bits = .{ 64, 0xffffffffffffffff } } } },
    .{ .name = "vqmovn_u64", .recipe = "uqxtn.2s 0", .args = &.{ .{ .q = 0xb2258e5777cc40da290d2ec301b0fb6a } }, .want = &.{ .{ .bits = .{ 64, 0xffffffffffffffff } } } },
    .{ .name = "vmovn_u16", .recipe = "xtn.8b 0", .args = &.{ .{ .q = 0xee760000074dffffad0a6b378000aa51 } }, .want = &.{ .{ .bits = .{ 64, 0x76004dff0a370051 } } } },
    .{ .name = "vmovn_u16", .recipe = "xtn.8b 0", .args = &.{ .{ .q = 0x7fffffff56ae800008adc1d682b8cf00 } }, .want = &.{ .{ .bits = .{ 64, 0xffffae00add6b800 } } } },
    .{ .name = "vqmovnh_s16", .recipe = "sqxtn.b 0", .args = &.{ .{ .w = 0xe98e } }, .want = &.{ .{ .bits = .{ 8, 0x80 } } } },
    .{ .name = "vqmovnh_s16", .recipe = "sqxtn.b 0", .args = &.{ .{ .w = 0x8000 } }, .want = &.{ .{ .bits = .{ 8, 0x80 } } } },
    .{ .name = "vmovl_high_s16", .recipe = "sshll.8h 0 #0", .args = &.{ .{ .q = 0x1e30a7915845ffff675affffd3a4ffff } }, .want = &.{ .{ .bits = .{ 128, 0x1e30ffffa79100005845ffffffff } } } },
    .{ .name = "vmovl_high_s16", .recipe = "sshll.8h 0 #0", .args = &.{ .{ .q = 0x66028b9f8de60000a28320a8ffff } }, .want = &.{ .{ .bits = .{ 128, 0x6602ffff8b9fffff8de6 } } } },
    .{ .name = "vqrshrun_n_s16", .recipe = "sqrshrun.8b 0 1", .args = &.{ .{ .q = 0x3666e056b24725a59c9a7fffa8738000 }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 64, 0xff0000ff00ff0000 } } } },
    .{ .name = "vqrshrun_n_s16", .recipe = "sqrshrun.8b 0 1", .args = &.{ .{ .q = 0xffffd296036fea016bec00012c848000 }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 64, 0x6e00ff00ff00 } } } },
    .{ .name = "vrshrn_high_n_u32", .recipe = "rshrn.8h 0 1 2", .args = &.{ .{ .d = 0x7fff51872f4d420c }, .{ .q = 0xc61642610a14c5797f6d8839ef115a1b }, .{ .n = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xb213a62c6c428ad17fff51872f4d420c } } } },
    .{ .name = "vrshrn_high_n_u32", .recipe = "rshrn.8h 0 1 2", .args = &.{ .{ .d = 0x9807039e67979348 }, .{ .q = 0x153a8e3069942abd27c17a26f00e60f8 }, .{ .n = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xd472a1560bd173089807039e67979348 } } } },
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
    .{ .name = "vcleq_s64", .recipe = "cmge.2d 1 0", .args = &.{ .{ .q = 0x3d0b8c4370fe98a07b3756985ffee55e }, .{ .q = 0xb79c2b6377c82d55ad79fddcea0f7718 } }, .want = &.{ .{ .bits = .{ 128, 0x0 } } } },
    .{ .name = "vcleq_s64", .recipe = "cmge.2d 1 0", .args = &.{ .{ .q = 0x109381efacc816356 }, .{ .q = 0xbfc43ff7e38256937fffffffffffffff } }, .want = &.{ .{ .bits = .{ 128, 0xffffffffffffffff } } } },
    .{ .name = "vtstq_u8", .recipe = "cmtst.16b 0 1", .args = &.{ .{ .q = 0x1ff00802625800054a0015600d7ed80 }, .{ .q = 0x18100fa0e6a1801fdf8ffd5017f8000 } }, .want = &.{ .{ .bits = .{ 128, 0xffff00ffffff0000ffffffff00ffff00 } } } },
    .{ .name = "vtstq_u8", .recipe = "cmtst.16b 0 1", .args = &.{ .{ .q = 0x3331b50146bb007fb6852346e9ff86ca }, .{ .q = 0x3e1ef77fdbff5d7fff7a80805584b87f } }, .want = &.{ .{ .bits = .{ 128, 0xffffffffffff00ffff000000ffffffff } } } },
    .{ .name = "vcltzq_s8", .recipe = "cmltz.16b 0", .args = &.{ .{ .q = 0xbd00f4ff2a390189067e00e561c7dd } }, .want = &.{ .{ .bits = .{ 128, 0xff00ffff000000ff000000ff00ffff } } } },
    .{ .name = "vcltzq_s8", .recipe = "cmltz.16b 0", .args = &.{ .{ .q = 0x986300657fdc8a801c80800b008085a3 } }, .want = &.{ .{ .bits = .{ 128, 0xff00000000ffffff00ffff0000ffffff } } } },
    .{ .name = "vclezd_s64", .recipe = "cmlez.d 0", .args = &.{ .{ .x = 0x944e14c868ebb8e } }, .want = &.{ .{ .bits = .{ 64, 0x0 } } } },
    .{ .name = "vclezd_s64", .recipe = "cmlez.d 0", .args = &.{ .{ .x = 0xd4da084f0f88227 } }, .want = &.{ .{ .bits = .{ 64, 0x0 } } } },
    .{ .name = "vceqz_p64", .recipe = "cmeqz.d 0", .args = &.{ .{ .d = 0x6694b89e56ab1e51 } }, .want = &.{ .{ .bits = .{ 64, 0x0 } } } },
    .{ .name = "vceqz_p64", .recipe = "cmeqz.d 0", .args = &.{ .{ .d = 0xffffffffffffffff } }, .want = &.{ .{ .bits = .{ 64, 0x0 } } } },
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
    .{ .name = "vrbit_u8", .recipe = "rbit.8b 0", .args = &.{ .{ .d = 0xab19ff7fc9b1a27f } }, .want = &.{ .{ .bits = .{ 64, 0xd598fffe938d45fe } } } },
    .{ .name = "vrbit_u8", .recipe = "rbit.8b 0", .args = &.{ .{ .d = 0x7f25692488df8d01 } }, .want = &.{ .{ .bits = .{ 64, 0xfea4962411fbb180 } } } },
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
    .{ .name = "vpaddq_s16", .recipe = "addp.8h 0 1", .args = &.{ .{ .q = 0x8000ffffd4c7d6e89943ad51c2b10000 }, .{ .q = 0x7fff5ceb80001cecffff4dcc0000 } }, .want = &.{ .{ .bits = .{ 128, 0x7fffdceb1ceb4dcc7fffabaf4694c2b1 } } } },
    .{ .name = "vpaddq_s16", .recipe = "addp.8h 0 1", .args = &.{ .{ .q = 0xffff7fff7d048000904b54eb157ffad5 }, .{ .q = 0xffffd6ee06790001a72fa7117fffa4fe } }, .want = &.{ .{ .bits = .{ 128, 0xd6ed067a4e4024fd7ffefd04e5361054 } } } },
    .{ .name = "vpmax_u8", .recipe = "umaxp.8b 0 1", .args = &.{ .{ .d = 0xff5b017fd41aed7f }, .{ .d = 0x9a2880f1800040ff } }, .want = &.{ .{ .bits = .{ 64, 0x9af180ffff7fd4ed } } } },
    .{ .name = "vpmax_u8", .recipe = "umaxp.8b 0 1", .args = &.{ .{ .d = 0x7fff7a0066800114 }, .{ .d = 0x2a2daa106b0024c9 } }, .want = &.{ .{ .bits = .{ 64, 0x2daa6bc9ff7a8014 } } } },
    .{ .name = "vpminq_s32", .recipe = "sminp.4s 0 1", .args = &.{ .{ .q = 0x9148ac6e90393d580112d3e1 }, .{ .q = 0xf9704198a02f6772f8a6d7cf844bb0be } }, .want = &.{ .{ .bits = .{ 128, 0xa02f6772844bb0be9148ac6e90393d58 } } } },
    .{ .name = "vpminq_s32", .recipe = "sminp.4s 0 1", .args = &.{ .{ .q = 0x9bf12a80b90759c5cfa767259bec5c98 }, .{ .q = 0x4c9fb3c7a8103833f3eb5ef590a55d66 } }, .want = &.{ .{ .bits = .{ 128, 0xa810383390a55d669bf12a809bec5c98 } } } },
    .{ .name = "vpaddlq_u8", .recipe = "uaddlp.16b 0", .args = &.{ .{ .q = 0x3a4030ff1c011d8087f15f2572380787 } }, .want = &.{ .{ .bits = .{ 128, 0x7a012f001d009d0178008400aa008e } } } },
    .{ .name = "vpaddlq_u8", .recipe = "uaddlp.16b 0", .args = &.{ .{ .q = 0x1790f76475b8a0c181ddcc80917fb239 } }, .want = &.{ .{ .bits = .{ 128, 0xa7015b012d0161015e014c011000eb } } } },
    .{ .name = "vpadal_s16", .recipe = "sadalp.4h 0 1", .args = &.{ .{ .d = 0x17fffffff }, .{ .d = 0x175af7fff0000 } }, .want = &.{ .{ .bits = .{ 64, 0x75b180007ffe } } } },
    .{ .name = "vpadal_s16", .recipe = "sadalp.4h 0 1", .args = &.{ .{ .d = 0x1e37d169a }, .{ .d = 0xbc6fffff5acbeae1 } }, .want = &.{ .{ .bits = .{ 64, 0xffffbc6fe37d5c46 } } } },
    .{ .name = "vaddvq_u8", .recipe = "addv.16b 0", .args = &.{ .{ .q = 0x7fff00ca940501017f7f5a0b5bbc01d3 } }, .want = &.{ .{ .bits = .{ 8, 0x31 } } } },
    .{ .name = "vaddvq_u8", .recipe = "addv.16b 0", .args = &.{ .{ .q = 0x7f64b1797f13cc7b0106f2c2899661df } }, .want = &.{ .{ .bits = .{ 8, 0x0 } } } },
    .{ .name = "vaddv_s32", .recipe = "addp.2s 0 0;umov.2s a #0", .args = &.{ .{ .d = 0x15c6611ff } }, .want = &.{ .{ .bits = .{ 32, 0x5c661200 } } } },
    .{ .name = "vaddv_s32", .recipe = "addp.2s 0 0;umov.2s a #0", .args = &.{ .{ .d = 0xb2d0a2f00000001 } }, .want = &.{ .{ .bits = .{ 32, 0xb2d0a30 } } } },
    .{ .name = "vaddlvq_s16", .recipe = "saddlv.8h 0", .args = &.{ .{ .q = 0x9bd180003a037fff5079634c54d4ffff } }, .want = &.{ .{ .bits = .{ 32, 0xde6b } } } },
    .{ .name = "vaddlvq_s16", .recipe = "saddlv.8h 0", .args = &.{ .{ .q = 0xe7130000f4fb92d2ffffffff24c60001 } }, .want = &.{ .{ .bits = .{ 32, 0xffff93a5 } } } },
    .{ .name = "vaddlv_u32", .recipe = "uaddlp.2s 0", .args = &.{ .{ .d = 0x80000000df547919 } }, .want = &.{ .{ .bits = .{ 64, 0x15f547919 } } } },
    .{ .name = "vaddlv_u32", .recipe = "uaddlp.2s 0", .args = &.{ .{ .d = 0xffffffffa276ac02 } }, .want = &.{ .{ .bits = .{ 64, 0x1a276ac01 } } } },
    .{ .name = "vmaxvq_s8", .recipe = "smaxv.16b 0", .args = &.{ .{ .q = 0xab002601e47be2ff558c3e82ff00f03c } }, .want = &.{ .{ .bits = .{ 8, 0x7b } } } },
    .{ .name = "vmaxvq_s8", .recipe = "smaxv.16b 0", .args = &.{ .{ .q = 0x5111b8c6777f959512ef7fff2401c572 } }, .want = &.{ .{ .bits = .{ 8, 0x7f } } } },
    .{ .name = "vminv_u32", .recipe = "uminp.2s 0 0;umov.2s a #0", .args = &.{ .{ .d = 0x8be66eec469f8c83 } }, .want = &.{ .{ .bits = .{ 32, 0x469f8c83 } } } },
    .{ .name = "vminv_u32", .recipe = "uminp.2s 0 0;umov.2s a #0", .args = &.{ .{ .d = 0x3ca593db00000001 } }, .want = &.{ .{ .bits = .{ 32, 0x1 } } } },
    .{ .name = "vaddvq_s64", .recipe = "pair_add.2d 0", .args = &.{ .{ .q = 0xe49118ed3349fd140c35b29937e37148 } }, .want = &.{ .{ .bits = .{ 64, 0xf0c6cb866b2d6e5c } } } },
    .{ .name = "vaddvq_s64", .recipe = "pair_add.2d 0", .args = &.{ .{ .q = 0x3de2633d325ba5eb807d93dddd33cf9d } }, .want = &.{ .{ .bits = .{ 64, 0xbe5ff71b0f8f7588 } } } },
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
    .{ .name = "vget_low_u8", .recipe = "low 0", .args = &.{ .{ .q = 0xff1680f1a0c80caf933c7f3bc0c911f2 } }, .want = &.{ .{ .bits = .{ 64, 0x933c7f3bc0c911f2 } } } },
    .{ .name = "vget_low_u8", .recipe = "low 0", .args = &.{ .{ .q = 0x1e89712f0008d815554c6be004ffcae7 } }, .want = &.{ .{ .bits = .{ 64, 0x554c6be004ffcae7 } } } },
    .{ .name = "vdupq_laneq_u16", .recipe = "dup.8h 0 1", .args = &.{ .{ .q = 0x4efee4d6d0db39650001ffffe5820000 }, .{ .n = 6 } }, .want = &.{ .{ .bits = .{ 128, 0xe4d6e4d6e4d6e4d6e4d6e4d6e4d6e4d6 } } } },
    .{ .name = "vdupq_laneq_u16", .recipe = "dup.8h 0 1", .args = &.{ .{ .q = 0xcf34000100017ffff7df307fca6ef4ae }, .{ .n = 6 } }, .want = &.{ .{ .bits = .{ 128, 0x10001000100010001000100010001 } } } },
    .{ .name = "vgetq_lane_s8", .recipe = "smov.16b 0 1", .args = &.{ .{ .q = 0xf97ee8cf805cff7f80e42283bc19bc }, .{ .n = 13 } }, .want = &.{ .{ .bits = .{ 8, 0x7e } } } },
    .{ .name = "vgetq_lane_s8", .recipe = "smov.16b 0 1", .args = &.{ .{ .q = 0xa67f7f01fbbfff9301e401ff75ba7f72 }, .{ .n = 13 } }, .want = &.{ .{ .bits = .{ 8, 0x7f } } } },
    .{ .name = "vgetq_lane_u16", .recipe = "umov.8h 0 1", .args = &.{ .{ .q = 0x336658e50c5e7fff52feb0dbf97e8000 }, .{ .n = 7 } }, .want = &.{ .{ .bits = .{ 16, 0x3366 } } } },
    .{ .name = "vgetq_lane_u16", .recipe = "umov.8h 0 1", .args = &.{ .{ .q = 0x45b8f64dc6eeffffe8572bb1ffffe09c }, .{ .n = 7 } }, .want = &.{ .{ .bits = .{ 16, 0x45b8 } } } },
    .{ .name = "vcopyq_laneq_u32", .recipe = "ins.4s 0 2 1 3", .args = &.{ .{ .q = 0xffffffff67300d22ffffffff80000000 }, .{ .n = 3 }, .{ .q = 0x7fffffff1ccabc6ef6ae5b5b51d30208 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0xf6ae5b5b67300d22ffffffff80000000 } } } },
    .{ .name = "vcopyq_laneq_u32", .recipe = "ins.4s 0 2 1 3", .args = &.{ .{ .q = 0xffffffff5093dfef28ebc172d64cb2ca }, .{ .n = 3 }, .{ .q = 0x80000000c0ac79dcd91d096578604927 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0xd91d09655093dfef28ebc172d64cb2ca } } } },
    .{ .name = "vsetq_lane_u8", .recipe = "insr.16b 1 0 2", .args = &.{ .{ .w = 0xea }, .{ .q = 0x641ea201ffb6697f7fe2437f7f0000cf }, .{ .n = 9 } }, .want = &.{ .{ .bits = .{ 128, 0x641ea201ffb6ea7f7fe2437f7f0000cf } } } },
    .{ .name = "vsetq_lane_u8", .recipe = "insr.16b 1 0 2", .args = &.{ .{ .w = 0xca }, .{ .q = 0xd6adff673cda110001e66988b6597f57 }, .{ .n = 9 } }, .want = &.{ .{ .bits = .{ 128, 0xd6adff673cdaca0001e66988b6597f57 } } } },
    .{ .name = "vdupq_n_s16", .recipe = "dupr.8h 0", .args = &.{ .{ .w = 0x1 } }, .want = &.{ .{ .bits = .{ 128, 0x10001000100010001000100010001 } } } },
    .{ .name = "vdupq_n_s16", .recipe = "dupr.8h 0", .args = &.{ .{ .w = 0xc10d } }, .want = &.{ .{ .bits = .{ 128, 0xc10dc10dc10dc10dc10dc10dc10dc10d } } } },
    .{ .name = "vcreate_u32", .recipe = "low 0", .args = &.{ .{ .x = 0x0 } }, .want = &.{ .{ .bits = .{ 64, 0x0 } } } },
    .{ .name = "vcreate_u32", .recipe = "low 0", .args = &.{ .{ .x = 0x89198b6e618c717 } }, .want = &.{ .{ .bits = .{ 64, 0x89198b6e618c717 } } } },
    .{ .name = "vsetq_lane_f32", .recipe = "ins.4s 1 0 2 #0", .args = &.{ .{ .s = 0xd22bb1c5 }, .{ .q = 0x9cc321d7e021af0f219b7cdb618591cc }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0x9cc321d7d22bb1c5219b7cdb618591cc } } } },
    .{ .name = "vsetq_lane_f32", .recipe = "ins.4s 1 0 2 #0", .args = &.{ .{ .s = 0xb6470178 }, .{ .q = 0x4f2b2413000000018252584c7fffffff }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0x4f2b2413b64701788252584c7fffffff } } } },
    .{ .name = "vmulq_lane_s16", .recipe = "dup.8h 1 2;mul.8h 0 a", .args = &.{ .{ .q = 0x80dc23858000ffff127a0000cd577fff }, .{ .d = 0x77b30a23987d8000 }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0x36140d2f8000f5dd4aae000078e575dd } } } },
    .{ .name = "vmulq_lane_s16", .recipe = "dup.8h 1 2;mul.8h 0 a", .args = &.{ .{ .q = 0x107ce7fffd20a37c587dbffff0001 }, .{ .d = 0x95bdffffffff7fff }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0xfffff83280012df6c83b78250001ffff } } } },
    .{ .name = "vmlaq_laneq_u32", .recipe = "mla_e.4s 0 1 2 3", .args = &.{ .{ .q = 0xfee5bf02aaad976896b89f5a80000000 }, .{ .q = 0x800000004072fb73545535d0ffffffff }, .{ .q = 0x5778539d9e20443daec358e96e6b8fe6 }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 128, 0x7ee5bf026ba015efd8ed0fea2887ac63 } } } },
    .{ .name = "vmlaq_laneq_u32", .recipe = "mla_e.4s 0 1 2 3", .args = &.{ .{ .q = 0x842649fe13923cd548573fd41ca44b00 }, .{ .q = 0xffffffffffffffffbe39942900000001 }, .{ .q = 0x6afc7742100f09277ffffffff2c4201d }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 128, 0x1929d2bca895c593e96a816687a0c242 } } } },
    .{ .name = "vmull_lane_s32", .recipe = "smull_e.2s 0 1 2", .args = &.{ .{ .d = 0xffffffff7fffffff }, .{ .d = 0xfdd0ded490bc8566 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0x22f212cfee86f6a022f212c } } } },
    .{ .name = "vmull_lane_s32", .recipe = "smull_e.2s 0 1 2", .args = &.{ .{ .d = 0x11af25591 }, .{ .d = 0xcdf2b4aa6bc7e3e7 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0xffffffffcdf2b4aafabb450d4928c64a } } } },
    .{ .name = "vqdmulhq_n_s16", .recipe = "dupr.8h 1;sqdmulh.8h 0 a", .args = &.{ .{ .q = 0x873e0001cb74152e78a45d270000c5d0 }, .{ .w = 0x8208 } }, .want = &.{ .{ .bits = .{ 128, 0x76d7ffff33b6eb288946a45300003943 } } } },
    .{ .name = "vqdmulhq_n_s16", .recipe = "dupr.8h 1;sqdmulh.8h 0 a", .args = &.{ .{ .q = 0xd7642934bb7f84dcf200316e00005a93 }, .{ .w = 0x2368 } }, .want = &.{ .{ .bits = .{ 128, 0xf4c40b65ed0dddf0fc200dac0000190d } } } },
    .{ .name = "vqdmlslh_s16", .recipe = "sqdmlsl.h 0 1 2", .args = &.{ .{ .w = 0x1 }, .{ .w = 0x8801 }, .{ .w = 0x255 } }, .want = &.{ .{ .bits = .{ 32, 0x22fab57 } } } },
    .{ .name = "vqdmlslh_s16", .recipe = "sqdmlsl.h 0 1 2", .args = &.{ .{ .w = 0xf92227f0 }, .{ .w = 0x76b5 }, .{ .w = 0x3436 } }, .want = &.{ .{ .bits = .{ 32, 0xc8b68b94 } } } },
    .{ .name = "vdotq_s32", .recipe = "sdot.4s 0 1 2", .args = &.{ .{ .q = 0x76361e037fffffffdbc7d31988c035d3 }, .{ .q = 0x7880fdac2b0d9170af9570011aff01a3 }, .{ .q = 0x7a0169a30b0166090100d27f01b3991e } }, .want = &.{ .{ .bits = .{ 128, 0x763673fc7fffd99bdbc7bf2788c02aed } } } },
    .{ .name = "vdotq_s32", .recipe = "sdot.4s 0 1 2", .args = &.{ .{ .q = 0x7fffffff2fdb22f3e1e0762a1a93ae45 }, .{ .q = 0x757f068f809d0089987fd200e1e37f7f }, .{ .q = 0x85c40000c49325fffffbd9165a00fb01 } }, .want = &.{ .{ .bits = .{ 128, 0x7fffaa042fdb6b91e1e07b191a93a163 } } } },
    .{ .name = "vsudotq_laneq_s32", .recipe = "dup.4s 2 3;usdot.4s 0 a 1", .args = &.{ .{ .q = 0xbb91704635f8abc89c6bd7e2fbd5bef2 }, .{ .q = 0xc0d679a7010007ffb4ff0e6e2200d614 }, .{ .q = 0x7f7f808956500088ffc600eb7f050346 }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0xbb911e5e35f8ab969c6bf87afbd5d4fe } } } },
    .{ .name = "vsudotq_laneq_s32", .recipe = "dup.4s 2 3;usdot.4s 0 a 1", .args = &.{ .{ .q = 0xa5d5d2c8f7a9c17284d1f47580000000 }, .{ .q = 0x809924a49e01003f48b09d2d1effe2ff }, .{ .q = 0x101017500b08000734682807fff8900 }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0xa5d59df8f7a9c22284d18bf57ffff050 } } } },
    .{ .name = "vusdot_s32", .recipe = "usdot.2s 0 1 2", .args = &.{ .{ .d = 0x7fffffffabb44eb8 }, .{ .d = 0x62d601ff7f0001 }, .{ .d = 0x2a40ffb85a01ff39 } }, .want = &.{ .{ .bits = .{ 64, 0x80001761abb4a916 } } } },
    .{ .name = "vusdot_s32", .recipe = "usdot.2s 0 1 2", .args = &.{ .{ .d = 0xe8c3e6ae1c89743d }, .{ .d = 0x783d80e239ee49 }, .{ .d = 0x2c7c177f1d803c80 } }, .want = &.{ .{ .bits = .{ 64, 0xe8c465c91c89849f } } } },
    .{ .name = "vmmlaq_u32", .recipe = "ummla.4s 0 1 2", .args = &.{ .{ .q = 0x781b5a4bffffffff1e4998716d0317a2 }, .{ .q = 0x198021757700ff7f860fdbff907b12ff }, .{ .q = 0x1a65e00f263a6aa01bda483a02e80ff } }, .want = &.{ .{ .bits = .{ 128, 0x781d23b00001f7fc1e4b5fce6d05a91f } } } },
    .{ .name = "vmmlaq_u32", .recipe = "ummla.4s 0 1 2", .args = &.{ .{ .q = 0x80000000d99f8b2914fbc00e80000000 }, .{ .q = 0x1ff808037367dda807b0300f0ffd6 }, .{ .q = 0xa94080012ae22201800042b679ff00c5 } }, .want = &.{ .{ .bits = .{ 128, 0x8000cd77d9a0fb6114fda40f80022296 } } } },
    .{ .name = "vmull_p8", .recipe = "pmull.8b 0 1", .args = &.{ .{ .d = 0x11200d10db64401 }, .{ .d = 0x5e967f1db4ce806b } }, .want = &.{ .{ .bits = .{ 128, 0x5e084c0000080d07c470842200006b } } } },
    .{ .name = "vmull_p8", .recipe = "pmull.8b 0 1", .args = &.{ .{ .d = 0xadf401f42eff6ff6 }, .{ .d = 0x2ef4ad71cc369fb3 } }, .want = &.{ .{ .bits = .{ 128, 0x1326551000ad2c341d48121233056bba } } } },
    .{ .name = "vmulq_p8", .recipe = "pmul.16b 0 1", .args = &.{ .{ .q = 0x7fa5807fffa3207e5c5ee66635163b53 }, .{ .q = 0xd900ffd9327fa27fc41d29ad80805b55 } }, .want = &.{ .{ .bits = .{ 128, 0x37008037eee1402a7036160e8000e5ef } } } },
    .{ .name = "vmulq_p8", .recipe = "pmul.16b 0 1", .args = &.{ .{ .q = 0x805112260000010101150007b99832c4 }, .{ .q = 0x3010cdffb780c08f7f80ffff7fff0055 } }, .want = &.{ .{ .bits = .{ 128, 0x104ae20000c08f7f8000fd17880094 } } } },
    .{ .name = "vmull_high_p64", .recipe = "pmull.2d 0 1", .args = &.{ .{ .q = 0xcdd3b89873c0f3c1b52fed01cb3d0c02 }, .{ .q = 0x3b32c319d08cc312ca90a86077eb6bc9 } }, .want = &.{ .{ .bits = .{ 128, 0x124b0dbd6802612cc5f65cbbbe065892 } } } },
    .{ .name = "vmull_p64", .recipe = "pmull.1d 0 1", .args = &.{ .{ .x = 0xb52fed01cb3d0c02 }, .{ .x = 0xca90a86077eb6bc9 } }, .want = &.{ .{ .bits = .{ 128, 0x734ea1da63fb4f629609615b9532bb92 } } } },
    .{ .name = "vmull_high_p64", .recipe = "pmull.2d 0 1", .args = &.{ .{ .q = 0xa9d82d46d329acef17e3fb929f58c461 }, .{ .q = 0x23619de46f7b116590a5ac7178cdda2d } }, .want = &.{ .{ .bits = .{ 128, 0x14fed05117aa1ade839ecdbaac2aa673 } } } },
    .{ .name = "vmull_p64", .recipe = "pmull.1d 0 1", .args = &.{ .{ .x = 0x17e3fb929f58c461 }, .{ .x = 0x90a5ac7178cdda2d } }, .want = &.{ .{ .bits = .{ 128, 0xa868e75b1820dde3313f01afd0d60cd } } } },
    .{ .name = "vzipq_u8", .recipe = "zip1.16b 0 1;zip2.16b 0 1;-> a b", .args = &.{ .{ .q = 0xb7ff0042fe3431b0363801b985ff807f }, .{ .q = 0x7b9f1b4fb7de7f32010100500e854fb3 } }, .want = &.{ .{ .bits = .{ 128, 0x1360138000150b90e8585ff4f80b37f } }, .{ .bits = .{ 128, 0x7bb79fff1b004f42b7fede347f3132b0 } } } },
    .{ .name = "vuzp_u16", .recipe = "uzp1.4h 0 1;uzp2.4h 0 1;-> a b", .args = &.{ .{ .d = 0xc533f024ffff7fff }, .{ .d = 0x1add508eed7588f4 } }, .want = &.{ .{ .bits = .{ 64, 0x508e88f4f0247fff } }, .{ .bits = .{ 64, 0x1added75c533ffff } } } },
    .{ .name = "vtrnq_u32", .recipe = "trn1.4s 0 1;trn2.4s 0 1;-> a b", .args = &.{ .{ .q = 0x800000007fffffff4751ba45167e07fd }, .{ .q = 0x6ff666b5a9185c360000000008fdeee7 } }, .want = &.{ .{ .bits = .{ 128, 0xa9185c367fffffff08fdeee7167e07fd } }, .{ .bits = .{ 128, 0x6ff666b580000000000000004751ba45 } } } },
    .{ .name = "vtbl1_u8", .recipe = "k.d 0;join.2d 0 a;tbl.8b b 1", .args = &.{ .{ .d = 0x7f5000abffbc1825 }, .{ .d = 0xc06020302060d09 } }, .want = &.{ .{ .bits = .{ 64, 0x50bcffbc500000 } } } },
    .{ .name = "vtbl1_u8", .recipe = "k.d 0;join.2d 0 a;tbl.8b b 1", .args = &.{ .{ .d = 0x64fff4801d7500b5 }, .{ .d = 0x7030b020c0b030b } }, .want = &.{ .{ .bits = .{ 64, 0x641d007500001d00 } } } },
    .{ .name = "vtbx1_u8", .recipe = "k.d 0;join.2d 1 a;tbl.8b b 2;k.d 0808080808080808;cmhi.8b d 2;bsl.8b e c 0", .args = &.{ .{ .d = 0xa8ff52f9fd7f017f }, .{ .d = 0x44ffffe6410201d2 }, .{ .d = 0x406060509050405 } }, .want = &.{ .{ .bits = .{ 64, 0xe6fffffffdffe6ff } } } },
    .{ .name = "vtbx1_u8", .recipe = "k.d 0;join.2d 1 a;tbl.8b b 2;k.d 0808080808080808;cmhi.8b d 2;bsl.8b e c 0", .args = &.{ .{ .d = 0xd001cdd1c1c58001 }, .{ .d = 0xe02c58ab7f4e617f }, .{ .d = 0xa080a0d0b0d020c } }, .want = &.{ .{ .bits = .{ 64, 0xd001cdd1c1c54e01 } } } },
    .{ .name = "vqtbl1q_u8", .recipe = "tbl.16b 0 1", .args = &.{ .{ .q = 0x60cda3327f0006000001bade80f28ccb }, .{ .q = 0x10121303120b1709170b0a0f12141409 } }, .want = &.{ .{ .bits = .{ 128, 0x80007f0006007f006000000006 } } } },
    .{ .name = "vqtbl1q_u8", .recipe = "tbl.16b 0 1", .args = &.{ .{ .q = 0x387f19c9ff00b79108a7b2edff3ae180 }, .{ .q = 0x517100a090a060d0216140c050d170b } }, .want = &.{ .{ .bits = .{ 128, 0xb2000000b700a7193a0000c9b21900ff } } } },
    .{ .name = "vqtbx1_u8", .recipe = "tbx.8b 0 1 2", .args = &.{ .{ .d = 0x1c7f2ee6ff9aabc0 }, .{ .q = 0xe7000d833bff6c8001ee37e6d900005c }, .{ .d = 0x1007081107170516 } }, .want = &.{ .{ .bits = .{ 64, 0x1c0180e6019a37c0 } } } },
    .{ .name = "vqtbx1_u8", .recipe = "tbx.8b 0 1 2", .args = &.{ .{ .d = 0xd80b580b8f9e73b }, .{ .q = 0x2f1f0172016f803a017fa351ade51600 }, .{ .d = 0x80f0f12180e0f0d } }, .want = &.{ .{ .bits = .{ 64, 0x3a2f2f80b81f2f01 } } } },
    .{ .name = "vtbl2_u8", .recipe = "join.2d 0 1;tbl.8b a 2", .args = &.{ .{ .d = 0x806c00f7ff018232 }, .{ .d = 0x4cf3eb82ba0a9277 }, .{ .d = 0x1404150015141105 } }, .want = &.{ .{ .bits = .{ 64, 0xf7003200000000 } } } },
    .{ .name = "vtbl2_u8", .recipe = "join.2d 0 1;tbl.8b a 2", .args = &.{ .{ .d = 0xce00496701ad53da }, .{ .d = 0x90801da3ca597f7e }, .{ .d = 0x11140b020c0b0008 } }, .want = &.{ .{ .bits = .{ 64, 0xcaada3cada7e } } } },
    .{ .name = "vtbx2_u8", .recipe = "join.2d 1 2;tbx.8b 0 a 3", .args = &.{ .{ .d = 0x800101018080ff }, .{ .d = 0xc0a162803101f98d }, .{ .d = 0xac01010100010901 }, .{ .d = 0x80d0c0a0d030b06 } }, .want = &.{ .{ .bits = .{ 64, 0x1010101013100a1 } } } },
    .{ .name = "vtbx2_u8", .recipe = "join.2d 1 2;tbx.8b 0 a 3", .args = &.{ .{ .d = 0xae72bccb01e6fe7b }, .{ .d = 0x7fdc82ffe103cac8 }, .{ .d = 0x306ad883ec00807f }, .{ .d = 0x13120f0a0d150c12 } }, .want = &.{ .{ .bits = .{ 64, 0xae723000d8e6837b } } } },
    .{ .name = "vqtbl2q_u8", .recipe = "tbl.16b 0 2;k.q 1010101010101010 1010101010101010;sub.16b 2 b;tbx.16b a 1 c", .args = &.{ .{ .q = 0x7fe81526d415db7d7f7f7fb001c90180 }, .{ .q = 0x9286f1344700b809a614b980e01a7fee }, .{ .q = 0x18281608222603120902071e19141d11 } }, .want = &.{ .{ .bits = .{ 128, 0x900147d0000011adbc97f86b880f17f } } } },
    .{ .name = "vqtbl2q_u8", .recipe = "tbl.16b 0 2;k.q 1010101010101010 1010101010101010;sub.16b 2 b;tbx.16b a 1 c", .args = &.{ .{ .q = 0xffc939014201c2017fffb77f00060842 }, .{ .q = 0xe6018d7fec878080ae7819f788007f38 }, .{ .q = 0x181706150a15251f23061724111f1e1e } }, .want = &.{ .{ .bits = .{ 128, 0x80aeff19011900e600ffae007fe60101 } } } },
    .{ .name = "vqtbx2_u8", .recipe = "tbx.8b 0 1 3;k.d 1010101010101010;sub.8b 3 b;tbx.8b a 2 c", .args = &.{ .{ .d = 0x740051507ff77ffb }, .{ .q = 0xffabc07f00009601015caa8bed5cf090 }, .{ .q = 0x67ac7f0001fc0388e7837fff80007ffd }, .{ .d = 0x92011071b260401 } }, .want = &.{ .{ .bits = .{ 64, 0x96007f0101f78bf0 } } } },
    .{ .name = "vqtbx2_u8", .recipe = "tbx.8b 0 1 3;k.d 1010101010101010;sub.8b 3 b;tbx.8b a 2 c", .args = &.{ .{ .d = 0x5e5bff629f00f4de }, .{ .q = 0xa559600ff000100c069187f1f7f0101 }, .{ .q = 0xedb4eeffafef126c56ffff2e008000 }, .{ .d = 0x2201203280a071f } }, .want = &.{ .{ .bits = .{ 64, 0x7f5b001f9f00c000 } } } },
    .{ .name = "vtbl3_u8", .recipe = "join.2d 0 1;k.d 0;join.2d 2 b;tbl.8b a 3;k.d 1010101010101010;sub.8b 3 e;tbx.8b d c f", .args = &.{ .{ .d = 0x180806e3a82bf00 }, .{ .d = 0x27d880ff55490019 }, .{ .d = 0x7f728031ae00fd00 }, .{ .d = 0xd0f0204040f1c1a } }, .want = &.{ .{ .bits = .{ 64, 0x8027826e6e270000 } } } },
    .{ .name = "vtbl3_u8", .recipe = "join.2d 0 1;k.d 0;join.2d 2 b;tbl.8b a 3;k.d 1010101010101010;sub.8b 3 e;tbx.8b d c f", .args = &.{ .{ .d = 0x1b901ff00b89400 }, .{ .d = 0x4201dd7f0080d35d }, .{ .d = 0xddbf51ffff00171d }, .{ .d = 0x11121a19140e121d } }, .want = &.{ .{ .bits = .{ 64, 0x17000000ff010000 } } } },
    .{ .name = "vtbx3_u8", .recipe = "join.2d 1 2;k.d 0;join.2d 3 b;tbl.8b a 4;k.d 1010101010101010;sub.8b 4 e;tbx.8b d c f;k.d 1818181818181818;cmhi.8b h 4;bsl.8b i g 0", .args = &.{ .{ .d = 0xaa007f9e96ffff7f }, .{ .d = 0x808b82b48480460b }, .{ .d = 0xd3bb164edc017b08 }, .{ .d = 0xab9b085745ffad80 }, .{ .d = 0xf0a0a071919091b } }, .want = &.{ .{ .bits = .{ 64, 0xd301018096ff7b7f } } } },
    .{ .name = "vtbx3_u8", .recipe = "join.2d 1 2;k.d 0;join.2d 3 b;tbl.8b a 4;k.d 1010101010101010;sub.8b 4 e;tbx.8b d c f;k.d 1818181818181818;cmhi.8b h 4;bsl.8b i g 0", .args = &.{ .{ .d = 0x16bf5d901805e01 }, .{ .d = 0x1c5f266d01015a2e }, .{ .d = 0x1c2bc616441fe70 }, .{ .d = 0xe17f014b7f349f }, .{ .d = 0x1002131b14100a12 } }, .want = &.{ .{ .bits = .{ 64, 0x9f014bd9019f417f } } } },
    .{ .name = "vqtbl3q_u8", .recipe = "tbl.16b 0 3;k.q 1010101010101010 1010101010101010;sub.16b 3 b;tbx.16b a 1 c;sub.16b c b;tbx.16b d 2 e", .args = &.{ .{ .q = 0xc79980fcb6448c007f6c3dffe6eaff3c }, .{ .q = 0x7e19fbff746e2f00b180e070c2006378 }, .{ .q = 0x100ff800023885d5e9e488f558035ff }, .{ .q = 0x2e3417350a1d2d320b0e1019171c222a } }, .want = &.{ .{ .bits = .{ 128, 0xb10044fbff00b699782fb1ff8023 } } } },
    .{ .name = "vqtbl3q_u8", .recipe = "tbl.16b 0 3;k.q 1010101010101010 1010101010101010;sub.16b 3 b;tbx.16b a 1 c;sub.16b c b;tbx.16b d 2 e", .args = &.{ .{ .q = 0x1ff1c807f50a87f7fb111327facff80 }, .{ .q = 0x707f7f11447f7f00d28cff91be38f09d }, .{ .q = 0xbb00f87001e74cff1e05002156ffdc80 }, .{ .q = 0x1d222c1809383726271e232a05130e12 } }, .want = &.{ .{ .bits = .{ 128, 0x7fff7000a80000051e7f56e711beff38 } } } },
    .{ .name = "vqtbx3_u8", .recipe = "tbx.8b 0 1 4;k.d 1010101010101010;sub.8b 4 b;tbx.8b a 2 c;sub.8b c b;tbx.8b d 3 e", .args = &.{ .{ .d = 0x5e8039ff7f3832ce }, .{ .q = 0x43cf3f01812f0167e9ff66e0c40659 }, .{ .q = 0x1006fac77ad0001e5992341df80d760 }, .{ .q = 0xff7f98ff8091e301197f89297f268026 }, .{ .d = 0x2c0a2904331e0617 } }, .want = &.{ .{ .bits = .{ 64, 0xff81e3667f00e9e5 } } } },
    .{ .name = "vqtbx3_u8", .recipe = "tbx.8b 0 1 4;k.d 1010101010101010;sub.8b 4 b;tbx.8b a 2 c;sub.8b c b;tbx.8b d 3 e", .args = &.{ .{ .d = 0x1000032de0fbbff }, .{ .q = 0x70ce0039ee80fffe7d001d0169c939ff }, .{ .q = 0x1d780036effddfe9301a9d28046d495 }, .{ .q = 0xff4c00297fff4900568580ffa824ba6f }, .{ .d = 0x1a2f202819270b2d } }, .want = &.{ .{ .bits = .{ 64, 0xffff6f00dd56ee00 } } } },
    .{ .name = "vtbl4_u8", .recipe = "join.2d 0 1;join.2d 2 3;tbl.8b a 4;k.d 1010101010101010;sub.8b 4 d;tbx.8b c b e", .args = &.{ .{ .d = 0x64b652616f714c1e }, .{ .d = 0x7f5cc327dfa6008e }, .{ .d = 0xb5e9ea7f6a1fe501 }, .{ .d = 0x100805d04811b1a }, .{ .d = 0x120804210c230505 } }, .want = &.{ .{ .bits = .{ 64, 0x1f8e610027005252 } } } },
    .{ .name = "vtbl4_u8", .recipe = "join.2d 0 1;join.2d 2 3;tbl.8b a 4;k.d 1010101010101010;sub.8b 4 d;tbx.8b c b e", .args = &.{ .{ .d = 0x92190080f900966a }, .{ .d = 0x82ff53487f80dc96 }, .{ .d = 0x7f8369ff80513a7f }, .{ .d = 0x2cff7fa5227f77fd }, .{ .d = 0x13060b1d190c1017 } }, .want = &.{ .{ .bits = .{ 64, 0x80197f7f77487f7f } } } },
    .{ .name = "vtbx4_u8", .recipe = "join.2d 1 2;join.2d 3 4;tbx.8b 0 a 5;k.d 1010101010101010;sub.8b 5 d;tbx.8b c b e", .args = &.{ .{ .d = 0xf9b23264f50b7f1a }, .{ .d = 0xd67fc724306667 }, .{ .d = 0x7fd7fb4f7544fff0 }, .{ .d = 0xffcf3924007a7f2b }, .{ .d = 0x3d0100a1033800ff }, .{ .d = 0x520251a1d062501 } }, .want = &.{ .{ .bits = .{ 64, 0x7fb2323800d67f66 } } } },
    .{ .name = "vtbx4_u8", .recipe = "join.2d 1 2;join.2d 3 4;tbx.8b 0 a 5;k.d 1010101010101010;sub.8b 5 d;tbx.8b c b e", .args = &.{ .{ .d = 0x25b27f9700fd00ff }, .{ .d = 0x3199a99200807627 }, .{ .d = 0x7686efff095f0c91 }, .{ .d = 0x550120ad3f2c0091 }, .{ .d = 0x8000000e2c0b72ff }, .{ .d = 0x2503080e1a05201a } }, .want = &.{ .{ .bits = .{ 64, 0x250091860ba9000b } } } },
    .{ .name = "vqtbl4q_u8", .recipe = "tbl.16b 0 4;k.q 1010101010101010 1010101010101010;sub.16b 4 b;tbx.16b a 1 c;sub.16b c b;tbx.16b d 2 e;sub.16b e b;tbx.16b f 3 g", .args = &.{ .{ .q = 0x688050955fb2db000038ff00810e8056 }, .{ .q = 0x1a7fe5d3abaa7fc2c47f996e007d8610 }, .{ .q = 0x3e0003ff884d9f948d6efee39101547f }, .{ .q = 0xefcb04497f80f37f007fc57fd63c01 }, .{ .q = 0x12403a0f054526113013092a29084632 } }, .want = &.{ .{ .bits = .{ 128, 0x7d007f68ff006e860100db4d9f0000d6 } } } },
    .{ .name = "vqtbl4q_u8", .recipe = "tbl.16b 0 4;k.q 1010101010101010 1010101010101010;sub.16b 4 b;tbx.16b a 1 c;sub.16b c b;tbx.16b d 2 e;sub.16b e b;tbx.16b f 3 g", .args = &.{ .{ .q = 0xff72d964502153cea201d30d3a2737d6 }, .{ .q = 0x8001002eff71d0adff4eff1f053eff2e }, .{ .q = 0x7f8071364a4ae0b380b67fff1d680d01 }, .{ .q = 0xff7f27ecb900e4d57b3001007edc00f0 }, .{ .q = 0x1b2f3f4423033402402016113d243b39 } }, .want = &.{ .{ .bits = .{ 128, 0xff7fff001d3a002700014eff27ffb9e4 } } } },
    .{ .name = "vqtbx4_u8", .recipe = "tbx.8b 0 1 5;k.d 1010101010101010;sub.8b 5 b;tbx.8b a 2 c;sub.8b c b;tbx.8b d 3 e;sub.8b e b;tbx.8b f 4 g", .args = &.{ .{ .d = 0xaf930101bbb26905 }, .{ .q = 0xd0348072ff40fd7fa159ef72000063a2 }, .{ .q = 0x80801fa7244d7f61010013894c3c00ff }, .{ .q = 0x80ff620088ff30c3a701e6742801fc47 }, .{ .q = 0x357f7fc5b10793fcebd07aff017fb86e }, .{ .d = 0x21003c291b3c043e } }, .want = &.{ .{ .bits = .{ 64, 0xfca2c53024c5727f } } } },
    .{ .name = "vqtbx4_u8", .recipe = "tbx.8b 0 1 5;k.d 1010101010101010;sub.8b 5 b;tbx.8b a 2 c;sub.8b c b;tbx.8b d 3 e;sub.8b e b;tbx.8b f 4 g", .args = &.{ .{ .d = 0xfffcba80349f7101 }, .{ .q = 0x4301010057b2c3f0a47f007f492c01ff }, .{ .q = 0x808f9f57d27f7f7f6d1ea301f400a506 }, .{ .q = 0x1ff0a0bfb010e7f7e7f7f080119ff01 }, .{ .q = 0xbf751e7f3380ff8080787f202600e3 }, .{ .d = 0xa2e2847180d132b } }, .want = &.{ .{ .bits = .{ 64, 0xb2ff7f807f01f4fb } } } },
    .{ .name = "vld1q_u8", .recipe = "ldr.q 0 #0", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xefcaa5805b3611ecc7a27d58330ee9c4 } } } },
    .{ .name = "vld1_s16", .recipe = "ldr.d 0 #0", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xc7a27d58330ee9c4 } } } },
    .{ .name = "vld2q_u8", .recipe = "ldr.q 0 #0;ldr.q 0 #16;uzp1.16b a b;uzp2.16b a b;-> c d", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x1ad0863cf2a85e14ca8036eca2580ec4 } }, .{ .bits = .{ 128, 0x3ff5ab6117cd8339efa55b11c77d33e9 } } } },
    .{ .name = "vld2_u32", .recipe = "ldr.d 0 #0;ldr.d 0 #8;uzp1.2s a b;uzp2.2s a b;-> c d", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0x5b3611ec330ee9c4 } }, .{ .bits = .{ 64, 0xefcaa580c7a27d58 } } } },
    .{ .name = "vld3q_u8", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;k.q ffff0f0c09060300 ffffffffffffffff;tbl.16b a d;k.q 502ffffffffffff ffffffffff0e0b08;tbx.16b e b f;k.q ffffffffffffffff d0a070401ffffff;tbx.16b g c h;k.q ffffff0d0a070401 ffffffffffffffff;tbl.16b a j;k.q 60300ffffffffff ffffffffff0f0c09;tbx.16b k b l;k.q ffffffffffffffff e0b080502ffffff;tbx.16b m c n;k.q ffffff0e0b080502 ffffffffffffffff;tbl.16b a p;k.q 70401ffffffffff ffffffffffff0d0a;tbx.16b q b r;k.q ffffffffffffffff f0c09060300ffff;tbx.16b s c t;-> i o u", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x45d667f8891aab3ccd5eef8011a233c4 } }, .{ .bits = .{ 128, 0x6afb8c1dae3fd061f28314a536c758e9 } }, .{ .bits = .{ 128, 0x8f20b142d364f58617a839ca5bec7d0e } } } },
    .{ .name = "vld3_u8", .recipe = "ldr.q 0 #0;ldr.d 0 #16;full b;k.d ffff0f0c09060300;tbl.8b a d;k.d 502ffffffffffff;tbx.8b e c f;k.d ffffff0d0a070401;tbl.8b a h;k.d 60300ffffffffff;tbx.8b i c j;k.d ffffff0e0b080502;tbl.8b a l;k.d 70401ffffffffff;tbx.8b m c n;-> g k o", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xcd5eef8011a233c4 } }, .{ .bits = .{ 64, 0xf28314a536c758e9 } }, .{ .bits = .{ 64, 0x17a839ca5bec7d0e } } } },
    .{ .name = "vld3q_s16", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;k.q ffff0d0c07060100 ffffffffffffffff;tbl.16b a d;k.q 302ffffffffffff ffffffff0f0e0908;tbx.16b e b f;k.q ffffffffffffffff b0a0504ffffffff;tbx.16b g c h;k.q ffff0f0e09080302 ffffffffffffffff;tbl.16b a j;k.q 504ffffffffffff ffffffffffff0b0a;tbx.16b k b l;k.q ffffffffffffffff d0c07060100ffff;tbx.16b m c n;k.q ffffffff0b0a0504 ffffffffffffffff;tbl.16b a p;k.q 7060100ffffffff ffffffffffff0d0c;tbx.16b q b r;k.q ffffffffffffffff f0e09080302ffff;tbx.16b s c t;-> i o u", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xfbd61df83f1a613c835ea580c7a2e9c4 } }, .{ .bits = .{ 128, 0x452067428964ab86cda8efca11ec330e } }, .{ .bits = .{ 128, 0x8f6ab18cd3aef5d017f239145b367d58 } } } },
    .{ .name = "vld3_u16", .recipe = "ldr.q 0 #0;ldr.d 0 #16;full b;k.d ffff0d0c07060100;tbl.8b a d;k.d 302ffffffffffff;tbx.8b e c f;k.d ffff0f0e09080302;tbl.8b a h;k.d 504ffffffffffff;tbx.8b i c j;k.d ffffffff0b0a0504;tbl.8b a l;k.d 7060100ffffffff;tbx.8b m c n;-> g k o", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0x835ea580c7a2e9c4 } }, .{ .bits = .{ 64, 0xcda8efca11ec330e } }, .{ .bits = .{ 64, 0x17f239145b367d58 } } } },
    .{ .name = "vld3q_f32", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;k.q f0e0d0c03020100 ffffffffffffffff;tbl.16b a d;k.q ffffffffffffffff ffffffff0b0a0908;tbx.16b e b f;k.q ffffffffffffffff 7060504ffffffff;tbx.16b g c h;k.q ffffffff07060504 ffffffffffffffff;tbl.16b a j;k.q 3020100ffffffff ffffffff0f0e0d0c;tbx.16b k b l;k.q ffffffffffffffff b0a0908ffffffff;tbx.16b m c n;k.q ffffffff0b0a0908 ffffffffffffffff;tbl.16b a p;k.q 7060504ffffffff ffffffffffffffff;tbx.16b q b r;k.q ffffffffffffffff f0e0d0c03020100;tbx.16b s c t;-> i o u", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x67421df8ab86613cefcaa580330ee9c4 } }, .{ .bits = .{ 128, 0xfbd6b18c3f1af5d0835e3914c7a27d58 } }, .{ .bits = .{ 128, 0x8f6a4520d3ae896417f2cda85b3611ec } } } },
    .{ .name = "vld3_f32", .recipe = "ldr.q 0 #0;ldr.d 0 #16;full b;k.d f0e0d0c03020100;tbl.8b a d;k.d ffffffffffffffff;tbx.8b e c f;k.d ffffffff07060504;tbl.8b a h;k.d 3020100ffffffff;tbx.8b i c j;k.d ffffffff0b0a0908;tbl.8b a l;k.d 7060504ffffffff;tbx.8b m c n;-> g k o", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xefcaa580330ee9c4 } }, .{ .bits = .{ 64, 0x835e3914c7a27d58 } }, .{ .bits = .{ 64, 0x17f2cda85b3611ec } } } },
    .{ .name = "vld3q_u64", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;ins.2d a b #1 #1;ext.2d a c #1;ins.2d c b #0 #0;-> d e f", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x3f1af5d0ab86613cc7a27d58330ee9c4 } }, .{ .bits = .{ 128, 0x67421df8d3ae8964efcaa5805b3611ec } }, .{ .bits = .{ 128, 0x8f6a4520fbd6b18c17f2cda8835e3914 } } } },
    .{ .name = "vld3_u64", .recipe = "ldr.d 0 #0;ldr.d 0 #8;ldr.d 0 #16;-> a b c", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xc7a27d58330ee9c4 } }, .{ .bits = .{ 64, 0xefcaa5805b3611ec } }, .{ .bits = .{ 64, 0x17f2cda8835e3914 } } } },
    .{ .name = "vld4q_u8", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;ldr.q 0 #48;uzp1.16b a b;uzp1.16b c d;uzp2.16b a b;uzp2.16b c d;uzp1.16b e f;uzp1.16b g h;uzp2.16b e f;uzp2.16b g h;-> i j k l", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x70dc48b4208cf864d03ca81480ec58c4 } }, .{ .bits = .{ 128, 0x95016dd945b11d89f561cd39a5117de9 } }, .{ .bits = .{ 128, 0xba2692fe6ad642ae1a86f25eca36a20e } }, .{ .bits = .{ 128, 0xdf4bb7238ffb67d33fab1783ef5bc733 } } } },
    .{ .name = "vld4_u16", .recipe = "ldr.d 0 #0;ldr.d 0 #8;ldr.d 0 #16;ldr.d 0 #24;uzp1.4h a b;uzp1.4h c d;uzp2.4h a b;uzp2.4h c d;uzp1.4h e f;uzp1.4h g h;uzp2.4h e f;uzp2.4h g h;-> i j k l", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0x613c391411ece9c4 } }, .{ .bits = .{ 64, 0xab86835e5b36330e } }, .{ .bits = .{ 64, 0xf5d0cda8a5807d58 } }, .{ .bits = .{ 64, 0x3f1a17f2efcac7a2 } } } },
    .{ .name = "vld4q_u32", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;ldr.q 0 #48;uzp1.4s a b;uzp1.4s c d;uzp2.4s a b;uzp2.4s c d;uzp1.4s e f;uzp1.4s g h;uzp2.4s e f;uzp2.4s g h;-> i j k l", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x23fed9b4d3ae8964835e3914330ee9c4 } }, .{ .bits = .{ 128, 0xb7926d4867421df817f2cda8c7a27d58 } }, .{ .bits = .{ 128, 0x4b2601dcfbd6b18cab86613c5b3611ec } }, .{ .bits = .{ 128, 0xdfba95708f6a45203f1af5d0efcaa580 } } } },
    .{ .name = "vld4q_f64", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;ldr.q 0 #48;uzp1.2d a b;uzp1.2d c d;uzp2.2d a b;uzp2.2d c d;uzp1.2d e f;uzp1.2d g h;uzp2.2d e f;uzp2.2d g h;-> i j k l", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x67421df8d3ae8964c7a27d58330ee9c4 } }, .{ .bits = .{ 128, 0x8f6a4520fbd6b18cefcaa5805b3611ec } }, .{ .bits = .{ 128, 0xb7926d4823fed9b417f2cda8835e3914 } }, .{ .bits = .{ 128, 0xdfba95704b2601dc3f1af5d0ab86613c } } } },
    .{ .name = "vld2q_dup_u16", .recipe = "ldr.h 0 #0;ldr.h 0 #2;dupr.8h a;dupr.8h b;-> c d", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xe9c4e9c4e9c4e9c4e9c4e9c4e9c4e9c4 } }, .{ .bits = .{ 128, 0x330e330e330e330e330e330e330e330e } } } },
    .{ .name = "vld3_dup_u8", .recipe = "ldr.b 0 #0;ldr.b 0 #1;ldr.b 0 #2;dupr.8b a;dupr.8b b;dupr.8b c;-> d e f", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xc4c4c4c4c4c4c4c4 } }, .{ .bits = .{ 64, 0xe9e9e9e9e9e9e9e9 } }, .{ .bits = .{ 64, 0xe0e0e0e0e0e0e0e } } } },
    .{ .name = "vld4q_dup_u32", .recipe = "ldr.s 0 #0;ldr.s 0 #4;ldr.s 0 #8;ldr.s 0 #12;dup.4s a #0;dup.4s b #0;dup.4s c #0;dup.4s d #0;-> e f g h", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0x330ee9c4330ee9c4330ee9c4330ee9c4 } }, .{ .bits = .{ 128, 0xc7a27d58c7a27d58c7a27d58c7a27d58 } }, .{ .bits = .{ 128, 0x5b3611ec5b3611ec5b3611ec5b3611ec } }, .{ .bits = .{ 128, 0xefcaa580efcaa580efcaa580efcaa580 } } } },
    .{ .name = "vld1_dup_s64", .recipe = "ldr.d 0 #0", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xc7a27d58330ee9c4 } } } },
    .{ .name = "vld1q_u16_x3", .recipe = "ldr.q 0 #0;ldr.q 0 #16;ldr.q 0 #32;-> a b c", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 128, 0xefcaa5805b3611ecc7a27d58330ee9c4 } }, .{ .bits = .{ 128, 0x3f1af5d0ab86613c17f2cda8835e3914 } }, .{ .bits = .{ 128, 0x8f6a4520fbd6b18c67421df8d3ae8964 } } } },
    .{ .name = "vld1_u8_x4", .recipe = "ldr.d 0 #0;ldr.d 0 #8;ldr.d 0 #16;ldr.d 0 #24;-> a b c d", .args = &.{ .{ .p = 5 } }, .want = &.{ .{ .bits = .{ 64, 0xc7a27d58330ee9c4 } }, .{ .bits = .{ 64, 0xefcaa5805b3611ec } }, .{ .bits = .{ 64, 0x17f2cda8835e3914 } }, .{ .bits = .{ 64, 0x3f1af5d0ab86613c } } } },
    .{ .name = "vst1q_u8", .recipe = "str.q 1 0 #0", .args = &.{ .{ .p = 3 }, .{ .q = 0x57cf457876cdce62a0ee4c0b8ac01a69 } }, .want = &.{ .{ .mem = .{ 3, "691ac08a0b4ceea062cecd767845cf57" } } } },
    .{ .name = "vst1_f32", .recipe = "str.d 1 0 #0", .args = &.{ .{ .p = 3 }, .{ .d = 0xd0a48c984d185ec4 } }, .want = &.{ .{ .mem = .{ 3, "c45e184d988ca4d0" } } } },
    .{ .name = "vst2q_u8", .recipe = "zip1.16b 1 2;zip2.16b 1 2;str.q a 0 #0;str.q b 0 #16", .args = &.{ .{ .p = 3 }, .{ .q = 0xbaf9306c94ad58db34142d7d3006d48b }, .{ .q = 0x7cec8604209b0bbad8b48715abf410f2 } }, .want = &.{ .{ .mem = .{ 3, "8bf2d41006f430ab7d152d8714b434d8dbba580bad9b94206c043086f9ecba7c" } } } },
    .{ .name = "vst2_u32", .recipe = "zip1.2s 1 2;zip2.2s 1 2;str.d a 0 #0;str.d b 0 #8", .args = &.{ .{ .p = 3 }, .{ .d = 0xf0efdc5670440740 }, .{ .d = 0xa920f8a09852d3e4 } }, .want = &.{ .{ .mem = .{ 3, "40074470e4d3529856dceff0a0f820a9" } } } },
    .{ .name = "vst3q_u8", .recipe = "k.q ff02ffff01ffff00 5ffff04ffff03ff;tbl.16b 1 a;k.q 2ffff01ffff00ff ffff04ffff03ffff;tbx.16b b 2 c;k.q ffff01ffff00ffff ff04ffff03ffff02;tbx.16b d 3 e;k.q ffff07ffff06ffff ff0affff09ffff08;tbl.16b 1 g;k.q ff07ffff06ffff05 affff09ffff08ff;tbx.16b h 2 i;k.q 7ffff06ffff05ff ffff09ffff08ffff;tbx.16b j 3 k;k.q dffff0cffff0bff ffff0fffff0effff;tbl.16b 1 m;k.q ffff0cffff0bffff ff0fffff0effff0d;tbx.16b n 2 o;k.q ff0cffff0bffff0a fffff0effff0dff;tbx.16b p 3 q;str.q f 0 #0;str.q l 0 #16;str.q r 0 #32", .args = &.{ .{ .p = 3 }, .{ .q = 0x35fe7622450a874590ec6907ea4640d0 }, .{ .q = 0x5c697c214595acaaa2e507253e35dcbd }, .{ .q = 0xd9d795f47f1afcff810eb26b6f00e5f2 } }, .want = &.{ .{ .mem = .{ 3, "d0bdf240dce5463500ea3e6f07256b6907b2ece50e90a28145aaff87acfc0a951a45457f2221f4767c95fe69d7355cd9" } } } },
    .{ .name = "vst3_u8", .recipe = "join.2d 1 2;full 3;k.q a02ff0901ff0800 5ff0c04ff0b03ff;tbl.16b a c;k.q ffff01ffff00ffff ff04ffff03ffff02;tbx.16b d b e;k.d ff0f07ff0e06ff0d;tbl.8b a g;k.d 7ffff06ffff05ff;tbx.8b h b i;str.q f 0 #0;str.d j 0 #16", .args = &.{ .{ .p = 3 }, .{ .d = 0xc57e22b2670adfbb }, .{ .d = 0xe0cd6783c7252c7d }, .{ .d = 0x1544476beee08021 } }, .want = &.{ .{ .mem = .{ 3, "bb7d21df2c800a25e067c7eeb2836b2267477ecd44c5e015" } } } },
    .{ .name = "vst3q_s16", .recipe = "k.q 302ffffffff0100 ffff0504ffffffff;tbl.16b 1 a;k.q ffffffff0100ffff 504ffffffff0302;tbx.16b b 2 c;k.q ffff0100ffffffff ffffffff0302ffff;tbx.16b d 3 e;k.q ffffffff0706ffff b0affffffff0908;tbl.16b 1 g;k.q ffff0706ffffffff ffffffff0908ffff;tbx.16b h 2 i;k.q 706ffffffff0504 ffff0908ffffffff;tbx.16b j 3 k;k.q ffff0d0cffffffff ffffffff0f0effff;tbl.16b 1 m;k.q d0cffffffff0b0a ffff0f0effffffff;tbx.16b n 2 o;k.q ffffffff0b0affff f0effffffff0d0c;tbx.16b p 3 q;str.q f 0 #0;str.q l 0 #16;str.q r 0 #32", .args = &.{ .{ .p = 3 }, .{ .q = 0x191391e25d2ba5c1ed6b75b31d813d3c }, .{ .q = 0x848cfd292ee1833a88ed82efd9d4e3d9 }, .{ .q = 0x3a7f502c3b385418179f043f23323717 } }, .want = &.{ .{ .mem = .{ 3, "3c3dd9e31737811dd4d93223b375ef823f046beded889f17c1a53a8318542b5de12e383be29129fd2c5013198c847f3a" } } } },
    .{ .name = "vst3_u16", .recipe = "join.2d 1 2;full 3;k.q 302ffff09080100 d0c0504ffff0b0a;tbl.16b a c;k.q ffff0100ffffffff ffffffff0302ffff;tbx.16b d b e;k.d ffff0f0e0706ffff;tbl.8b a g;k.d 706ffffffff0504;tbx.8b h b i;str.q f 0 #0;str.d j 0 #16", .args = &.{ .{ .p = 3 }, .{ .d = 0x2e686b0c0c0d1fbc }, .{ .d = 0x7a40ebbb17b308dd }, .{ .d = 0xa804e0f9de977bfe } }, .want = &.{ .{ .mem = .{ 3, "bc1fdd08fe7b0d0cb31797de0c6bbbebf9e0682e407a04a8" } } } },
    .{ .name = "vst3q_f32", .recipe = "k.q ffffffff03020100 7060504ffffffff;tbl.16b 1 a;k.q 3020100ffffffff ffffffffffffffff;tbx.16b b 2 c;k.q ffffffffffffffff ffffffff03020100;tbx.16b d 3 e;k.q ffffffffffffffff ffffffff0b0a0908;tbl.16b 1 g;k.q ffffffff07060504 b0a0908ffffffff;tbx.16b h 2 i;k.q 7060504ffffffff ffffffffffffffff;tbx.16b j 3 k;k.q f0e0d0cffffffff ffffffffffffffff;tbl.16b 1 m;k.q ffffffffffffffff ffffffff0f0e0d0c;tbx.16b n 2 o;k.q ffffffff0b0a0908 f0e0d0cffffffff;tbx.16b p 3 q;str.q f 0 #0;str.q l 0 #16;str.q r 0 #32", .args = &.{ .{ .p = 3 }, .{ .q = 0x3600981dbad7606be02bfd45b28f4ab5 }, .{ .q = 0xc02538874d3715cd68706234c2309bae }, .{ .q = 0x24ab54de34c055a1a20ca987baa6f869 } }, .want = &.{ .{ .mem = .{ 3, "b54a8fb2ae9b30c269f8a6ba45fd2be03462706887a90ca26b60d7bacd15374da155c0341d980036873825c0de54ab24" } } } },
    .{ .name = "vst3_f32", .recipe = "join.2d 1 2;full 3;k.q b0a090803020100 7060504ffffffff;tbl.16b a c;k.q ffffffffffffffff ffffffff03020100;tbx.16b d b e;k.d ffffffff0f0e0d0c;tbl.8b a g;k.d 7060504ffffffff;tbx.8b h b i;str.q f 0 #0;str.d j 0 #16", .args = &.{ .{ .p = 3 }, .{ .d = 0xae6bfa708e0a3b73 }, .{ .d = 0x76b90f289867ccf9 }, .{ .d = 0x78616c83c68b167b } }, .want = &.{ .{ .mem = .{ 3, "733b0a8ef9cc67987b168bc670fa6bae280fb976836c6178" } } } },
    .{ .name = "vst3q_u64", .recipe = "zip1.2d 1 2;ins.2d 3 1 #1 #1;zip2.2d 2 3;str.q a 0 #0;str.q b 0 #16;str.q c 0 #32", .args = &.{ .{ .p = 3 }, .{ .q = 0x8e3a96f85815ec6b0add253c2af26d26 }, .{ .q = 0x5589c87dcdf74e61357f5af7d3036212 }, .{ .q = 0xbb56d8591e49e63ee79a032ffa59716b } }, .want = &.{ .{ .mem = .{ 3, "266df22a3c25dd0a126203d3f75a7f356b7159fa2f039ae76bec1558f8963a8e614ef7cd7dc889553ee6491e59d856bb" } } } },
    .{ .name = "vst3_u64", .recipe = "str.d 1 0 #0;str.d 2 0 #8;str.d 3 0 #16", .args = &.{ .{ .p = 3 }, .{ .d = 0x70de31bd35cd74cd }, .{ .d = 0x1e07e0641b4bf663 }, .{ .d = 0xbf68c55bb9453c48 } }, .want = &.{ .{ .mem = .{ 3, "cd74cd35bd31de7063f64b1b64e0071e483c45b95bc568bf" } } } },
    .{ .name = "vst4q_u8", .recipe = "zip1.16b 1 3;zip2.16b 1 3;zip1.16b 2 4;zip2.16b 2 4;zip1.16b a c;zip2.16b a c;zip1.16b b d;zip2.16b b d;str.q e 0 #0;str.q f 0 #16;str.q g 0 #32;str.q h 0 #48", .args = &.{ .{ .p = 3 }, .{ .q = 0x44a70ca5afeb258f9484f1c785a555be }, .{ .q = 0x3d6e116ba06d54210d926bc1937e0196 }, .{ .q = 0x520470179bf84c5f426d2564845c848f }, .{ .q = 0xddf2603903d095d1e972c727e651db8 } }, .want = &.{ .{ .mem = .{ 3, "be968fb85501841da57e5c658593847ec7c16472f16b252c84926d97940d421e8f215f5d25544c09eb6df83dafa09b90a56b17030c117026a76e04df443d520d" } } } },
    .{ .name = "vst4_u16", .recipe = "zip1.4h 1 3;zip2.4h 1 3;zip1.4h 2 4;zip2.4h 2 4;zip1.4h a c;zip2.4h a c;zip1.4h b d;zip2.4h b d;str.d e 0 #0;str.d f 0 #8;str.d g 0 #16;str.d h 0 #24", .args = &.{ .{ .p = 3 }, .{ .d = 0xdec44931b5b2f062 }, .{ .d = 0xe8e852e6ac6f7718 }, .{ .d = 0x3c35e485e8960eef }, .{ .d = 0x72c43db6ab52d622 } }, .want = &.{ .{ .mem = .{ 3, "62f01877ef0e22d6b2b56fac96e852ab3149e65285e4b63dc4dee8e8353cc472" } } } },
    .{ .name = "vst4q_u32", .recipe = "zip1.4s 1 3;zip2.4s 1 3;zip1.4s 2 4;zip2.4s 2 4;zip1.4s a c;zip2.4s a c;zip1.4s b d;zip2.4s b d;str.q e 0 #0;str.q f 0 #16;str.q g 0 #32;str.q h 0 #48", .args = &.{ .{ .p = 3 }, .{ .q = 0xdff735afb2bc41f9d356eb27413c06af }, .{ .q = 0x71bfa823783b5d72e737bb11cbf634fd }, .{ .q = 0x2fab25f03bc893781de0f26763303981 }, .{ .q = 0xca239679dd10741bced3463fcc5b0ae2 } }, .want = &.{ .{ .mem = .{ 3, "af063c41fd34f6cb81393063e20a5bcc27eb56d311bb37e767f2e01d3f46d3cef941bcb2725d3b787893c83b1b7410ddaf35f7df23a8bf71f025ab2f799623ca" } } } },
    .{ .name = "vst4q_f64", .recipe = "zip1.2d 1 3;zip2.2d 1 3;zip1.2d 2 4;zip2.2d 2 4;zip1.2d a c;zip2.2d a c;zip1.2d b d;zip2.2d b d;str.q e 0 #0;str.q f 0 #16;str.q g 0 #32;str.q h 0 #48", .args = &.{ .{ .p = 3 }, .{ .q = 0x597a42df1d4743055d8ca183dba3c311 }, .{ .q = 0xb4900e7cfc362b1dd1441b1597ff9409 }, .{ .q = 0xea3a07d375902838c914f43cb7158a2d }, .{ .q = 0x6cb44fed0f7d36eaf7d663dd252622a5 } }, .want = &.{ .{ .mem = .{ 3, "11c3a3db83a18c5d0994ff97151b44d12d8a15b73cf414c9a5222625dd63d6f70543471ddf427a591d2b36fc7c0e90b438289075d3073aeaea367d0fed4fb46c" } } } },
    .{ .name = "vst1q_lane_u8", .recipe = "umov.16b 1 2;str.b a 0 #0", .args = &.{ .{ .p = 3 }, .{ .q = 0x219dc3eeefe4c97994aa71cfb91137bb }, .{ .n = 15 } }, .want = &.{ .{ .mem = .{ 3, "21" } } } },
    .{ .name = "vst2_lane_u16", .recipe = "umov.4h 1 3;umov.4h 2 3;str.h a 0 #0;str.h b 0 #2", .args = &.{ .{ .p = 3 }, .{ .d = 0x20296acb2281984 }, .{ .d = 0x80dc3fe468af6bc2 }, .{ .n = 3 } }, .want = &.{ .{ .mem = .{ 3, "0202dc80" } } } },
    .{ .name = "vst3q_lane_f32", .recipe = "dup.s 1 4;dup.s 2 4;dup.s 3 4;str.s a 0 #0;str.s b 0 #4;str.s c 0 #8", .args = &.{ .{ .p = 3 }, .{ .q = 0xffdf09bcbaf2d339b7d5cb6dedbd766e }, .{ .q = 0x708421903a9b82cd9668f6b71f2a700e }, .{ .q = 0xe4b42d0a92ab4d7137a5152e57b5bd2a }, .{ .n = 3 } }, .want = &.{ .{ .mem = .{ 3, "bc09dfff902184700a2db4e4" } } } },
    .{ .name = "vst4q_lane_u64", .recipe = "dup.d 1 5;dup.d 2 5;dup.d 3 5;dup.d 4 5;str.d a 0 #0;str.d b 0 #8;str.d c 0 #16;str.d d 0 #24", .args = &.{ .{ .p = 3 }, .{ .q = 0x9ca828a770898eb1171d32f45322452c }, .{ .q = 0xba605e5c2e893bebd856d5ead039735e }, .{ .q = 0xf782827d54a51876849595ceb859de6b }, .{ .q = 0x10b6108ff3a86283ba05bda6f1cea7e6 }, .{ .n = 1 } }, .want = &.{ .{ .mem = .{ 3, "b18e8970a728a89ceb3b892e5c5e60ba7618a5547d8282f78362a8f38f10b610" } } } },
    .{ .name = "vst1q_u16_x3", .recipe = "str.q 1 0 #0;str.q 2 0 #16;str.q 3 0 #32", .args = &.{ .{ .p = 3 }, .{ .q = 0xefa86911401b1c5c04d89b26df3f53d4 }, .{ .q = 0x72ab08aed7cf57b3800fa35e2cd99f8f }, .{ .q = 0x892a4e5cdd192bcf348d8f7b52711fcc } }, .want = &.{ .{ .mem = .{ 3, "d4533fdf269bd8045c1c1b401169a8ef8f9fd92c5ea30f80b357cfd7ae08ab72cc1f71527b8f8d34cf2b19dd5c4e2a89" } } } },
    .{ .name = "vld1q_lane_u8", .recipe = "ldr.b 0 #0;insr.16b 1 a 2", .args = &.{ .{ .p = 9 }, .{ .q = 0x4b27b9c87246af95e9414483fae6269e }, .{ .n = 11 } }, .want = &.{ .{ .bits = .{ 128, 0x4b27b9c85846af95e9414483fae6269e } } } },
    .{ .name = "vld2_lane_u16", .recipe = "ldr.h 0 #0;ldr.h 0 #2;insr.4h 1 a 3;insr.4h 2 b 3;-> c d", .args = &.{ .{ .p = 9 }, .{ .d = 0x3673704ab3814312 }, .{ .d = 0x96622a589bafe87c }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 64, 0x7d58704ab3814312 } }, .{ .bits = .{ 64, 0xc7a22a589bafe87c } } } },
    .{ .name = "vld3q_lane_f32", .recipe = "ldr.s 0 #0;ldr.s 0 #4;ldr.s 0 #8;ins.4s 1 a 4 #0;ins.4s 2 b 4 #0;ins.4s 3 c 4 #0;-> d e f", .args = &.{ .{ .p = 9 }, .{ .q = 0xe05c815421b6c9c371aedce4313ee949 }, .{ .q = 0x2c65d8d6550e09c6b9a5081b36b4da4a }, .{ .q = 0x4e11e389c2786400d191bba565253775 }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0xe05c8154c7a27d5871aedce4313ee949 } }, .{ .bits = .{ 128, 0x2c65d8d65b3611ecb9a5081b36b4da4a } }, .{ .bits = .{ 128, 0x4e11e389efcaa580d191bba565253775 } } } },
    .{ .name = "vld4q_lane_u64", .recipe = "ldr.d 0 #0;ldr.d 0 #8;ldr.d 0 #16;ldr.d 0 #24;ins.2d 1 a 5 #0;ins.2d 2 b 5 #0;ins.2d 3 c 5 #0;ins.2d 4 d 5 #0;-> e f g h", .args = &.{ .{ .p = 9 }, .{ .q = 0xfb12fe52799f6f1eda55a01e675f1092 }, .{ .q = 0x5d77c394c63312bd279eea35657c961a }, .{ .q = 0xd38ae5896cece9d20c654356e737076e }, .{ .q = 0x2d2264da402a75c8a50629e7ebd8b732 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0x5b3611ecc7a27d58da55a01e675f1092 } }, .{ .bits = .{ 128, 0x835e3914efcaa580279eea35657c961a } }, .{ .bits = .{ 128, 0xab86613c17f2cda80c654356e737076e } }, .{ .bits = .{ 128, 0xd3ae89643f1af5d0a50629e7ebd8b732 } } } },
    .{ .name = "vaddq_f32", .recipe = "fadd.4s 0 1", .args = &.{ .{ .q = 0x501502f9c0600000400000003f800000 }, .{ .q = 0x3f80000040600000c00000003f000000 } }, .want = &.{ .{ .bits = .{ 128, 0x501502f900000000000000003fc00000 } } } },
    .{ .name = "vfmaq_f32", .recipe = "fmla.4s 0 1 2", .args = &.{ .{ .q = 0x3f8000003f8000003f8000003f800000 }, .{ .q = 0x40a00000408000004040000040000000 }, .{ .q = 0xbf8000003f0000003f0000003f000000 } }, .want = &.{ .{ .bits = .{ 128, 0xc0800000404000004020000040000000 } } } },
    .{ .name = "vfms_f64", .recipe = "fmsub_s.d 1 2 0", .args = &.{ .{ .d = 0x4024000000000000 }, .{ .d = 0x4008000000000000 }, .{ .d = 0x4000000000000000 } }, .want = &.{ .{ .bits = .{ 64, 0x4010000000000000 } } } },
    .{ .name = "vmlsq_f64", .recipe = "fmul.2d 1 2;fsub.2d 0 a", .args = &.{ .{ .q = 0x3ff00000000000004024000000000000 }, .{ .q = 0x40000000000000004008000000000000 }, .{ .q = 0x40100000000000004000000000000000 } }, .want = &.{ .{ .bits = .{ 128, 0xc01c0000000000004010000000000000 } } } },
    .{ .name = "vfma_f64", .recipe = "fmadd_s.d 1 2 0", .args = &.{ .{ .d = 0x4024000000000000 }, .{ .d = 0x4008000000000000 }, .{ .d = 0x4000000000000000 } }, .want = &.{ .{ .bits = .{ 64, 0x4030000000000000 } } } },
    .{ .name = "vcvtnq_s32_f32", .recipe = "fcvtns.4s 0", .args = &.{ .{ .q = 0x60ad78ec40600000bfc0000040200000 } }, .want = &.{ .{ .bits = .{ 128, 0x7fffffff00000004fffffffe00000002 } } } },
    .{ .name = "vcvtaq_s32_f32", .recipe = "fcvtas.4s 0", .args = &.{ .{ .q = 0xe0ad78ecc0200000bfc0000040200000 } }, .want = &.{ .{ .bits = .{ 128, 0x80000000fffffffdfffffffe00000003 } } } },
    .{ .name = "vcvtq_u32_f32", .recipe = "fcvtzu.4s 0", .args = &.{ .{ .q = 0x60ad78ec4079999abf800000 } }, .want = &.{ .{ .bits = .{ 128, 0xffffffff0000000300000000 } } } },
    .{ .name = "vcvtmd_s64_f64", .recipe = "fcvtms.d 0", .args = &.{ .{ .x = 0xbff8000000000000 } }, .want = &.{ .{ .bits = .{ 64, 0xfffffffffffffffe } } } },
    .{ .name = "vcvtq_n_f32_s32", .recipe = "scvtf_n.4s 0 1", .args = &.{ .{ .q = 0x1fffffffc00000008 }, .{ .n = 2 } }, .want = &.{ .{ .bits = .{ 128, 0x3e800000bf80000040000000 } } } },
    .{ .name = "vcvt_n_u32_f32", .recipe = "fcvtzu_n.2s 0 1", .args = &.{ .{ .d = 0x3e8000003fc00000 }, .{ .n = 4 } }, .want = &.{ .{ .bits = .{ 64, 0x400000018 } } } },
    .{ .name = "vcvtd_n_s64_f64", .recipe = "fcvtzs_n.d 0 1", .args = &.{ .{ .x = 0xbff8000000000000 }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 64, 0xfffffffffffffff4 } } } },
    .{ .name = "vrndnq_f32", .recipe = "frintn.4s 0", .args = &.{ .{ .q = 0x40e00000c02000003fc000003f000000 } }, .want = &.{ .{ .bits = .{ 128, 0x40e00000c00000004000000000000000 } } } },
    .{ .name = "vrndaq_f64", .recipe = "frinta.2d 0", .args = &.{ .{ .q = 0xc0040000000000004004000000000000 } }, .want = &.{ .{ .bits = .{ 128, 0xc0080000000000004008000000000000 } } } },
    .{ .name = "vrndmq_f32", .recipe = "frintm.4s 0", .args = &.{ .{ .q = 0xbf00000040400000bf99999a3fd9999a } }, .want = &.{ .{ .bits = .{ 128, 0xbf80000040400000c00000003f800000 } } } },
    .{ .name = "vpaddq_f32", .recipe = "faddp.4s 0 1", .args = &.{ .{ .q = 0x4080000040400000400000003f800000 }, .{ .q = 0x4100000040e0000040c0000040a00000 } }, .want = &.{ .{ .bits = .{ 128, 0x417000004130000040e0000040400000 } } } },
    .{ .name = "vaddvq_f32", .recipe = "faddp.4s 0 0;low a;pair_fadd.2s b", .args = &.{ .{ .q = 0x4080000040400000400000003f800000 } }, .want = &.{ .{ .bits = .{ 32, 0x41200000 } } } },
    .{ .name = "vmaxvq_f32", .recipe = "fmaxv.4s 0", .args = &.{ .{ .q = 0x4080000040400000411000003f800000 } }, .want = &.{ .{ .bits = .{ 32, 0x41100000 } } } },
    .{ .name = "vsqrtq_f64", .recipe = "fsqrt.2d 0", .args = &.{ .{ .q = 0x40020000000000004022000000000000 } }, .want = &.{ .{ .bits = .{ 128, 0x3ff80000000000004008000000000000 } } } },
    .{ .name = "vdivq_f32", .recipe = "fdiv.4s 0 1", .args = &.{ .{ .q = 0x4080000040400000411000003f800000 }, .{ .q = 0x41000000bf8000004040000040000000 } }, .want = &.{ .{ .bits = .{ 128, 0x3f000000c0400000404000003f000000 } } } },
    .{ .name = "vcvt_f64_f32", .recipe = "fcvtl.2s 0", .args = &.{ .{ .d = 0xc00000003fc00000 } }, .want = &.{ .{ .bits = .{ 128, 0xc0000000000000003ff8000000000000 } } } },
    .{ .name = "vcvt_high_f32_f64", .recipe = "fcvtn.4s 0 1", .args = &.{ .{ .d = 0x400000003f800000 }, .{ .q = 0xc010000000000000400c000000000000 } }, .want = &.{ .{ .bits = .{ 128, 0xc080000040600000400000003f800000 } } } },
    .{ .name = "vcvt_f16_f32", .recipe = "fcvtn.4h 0", .args = &.{ .{ .q = 0x477fe0003f000000c00000003f800000 } }, .want = &.{ .{ .bits = .{ 64, 0x7bff3800c0003c00 } } } },
    .{ .name = "vcvt_f32_f16", .recipe = "fcvtl.4h 0", .args = &.{ .{ .d = 0x44003800c0003c00 } }, .want = &.{ .{ .bits = .{ 128, 0x408000003f000000c00000003f800000 } } } },
    .{ .name = "vmulq_lane_f32", .recipe = "fmul_e.4s 0 1 2", .args = &.{ .{ .q = 0x4080000040400000400000003f800000 }, .{ .d = 0x3f00000041200000 }, .{ .n = 1 } }, .want = &.{ .{ .bits = .{ 128, 0x400000003fc000003f8000003f000000 } } } },
    .{ .name = "vfmsq_laneq_f32", .recipe = "fmls_e.4s 0 1 2 3", .args = &.{ .{ .q = 0x3f8000003f8000003f8000003f800000 }, .{ .q = 0x4080000040400000400000003f800000 }, .{ .q = 0x40000000000000000000000000000000 }, .{ .n = 3 } }, .want = &.{ .{ .bits = .{ 128, 0xc0e00000c0a00000c0400000bf800000 } } } },
    .{ .name = "vfmsd_lane_f64", .recipe = "fmls_e.d 0 1 2 3", .args = &.{ .{ .x = 0x4022000000000000 }, .{ .x = 0x4000000000000000 }, .{ .d = 0x4008000000000000 }, .{ .n = 0 } }, .want = &.{ .{ .bits = .{ 64, 0x4008000000000000 } } } },
    .{ .name = "vcmlaq_f32", .recipe = "fcmla.4s 0 1 2 #0", .args = &.{ .{ .q = 0x0 }, .{ .q = 0x3f8000003f8000004040000040000000 }, .{ .q = 0x400000003f80000040e0000040a00000 } }, .want = &.{ .{ .bits = .{ 128, 0x400000003f8000004160000041200000 } } } },
    .{ .name = "vcmlaq_rot90_f32", .recipe = "fcmla.4s 0 1 2 #90", .args = &.{ .{ .q = 0x0 }, .{ .q = 0x3f8000003f8000004040000040000000 }, .{ .q = 0x400000003f80000040e0000040a00000 } }, .want = &.{ .{ .bits = .{ 128, 0x3f800000c000000041700000c1a80000 } } } },
    .{ .name = "vcaddq_rot90_f32", .recipe = "fcadd.4s 0 1 #90", .args = &.{ .{ .q = 0x4080000040400000400000003f800000 }, .{ .q = 0x4220000041f0000041a0000041200000 } }, .want = &.{ .{ .bits = .{ 128, 0x42080000c214000041400000c1980000 } } } },
    .{ .name = "vcadd_rot270_f32", .recipe = "fcadd.2s 0 1 #270", .args = &.{ .{ .d = 0x400000003f800000 }, .{ .d = 0x41a0000041200000 } }, .want = &.{ .{ .bits = .{ 64, 0xc100000041a80000 } } } },
    .{ .name = "vaddq_f16", .recipe = "fadd.8h 0 1", .args = &.{ .{ .q = 0x3c003c003c003c003c003c003c003c00 }, .{ .q = 0x38003800380038003800380038003800 } }, .want = &.{ .{ .bits = .{ 128, 0x3e003e003e003e003e003e003e003e00 } } } },
    .{ .name = "vfmaq_n_f16", .recipe = "dup.8h 2 #0;fmla.8h 0 1 a", .args = &.{ .{ .q = 0x3c003c003c003c003c003c003c003c00 }, .{ .q = 0x40004000400040004000400040004000 }, .{ .s = 0x4200 } }, .want = &.{ .{ .bits = .{ 128, 0x47004700470047004700470047004700 } } } },
    .{ .name = "vcvth_s16_f16", .recipe = "fcvtzs.h 0", .args = &.{ .{ .s = 0xc300 } }, .want = &.{ .{ .bits = .{ 16, 0xfffd } } } },
    .{ .name = "vmulq_n_f64", .recipe = "dup.2d 1 #0;fmul.2d 0 a", .args = &.{ .{ .q = 0x40080000000000004000000000000000 }, .{ .x = 0x4010000000000000 } }, .want = &.{ .{ .bits = .{ 128, 0x40280000000000004020000000000000 } } } },
    .{ .name = "vfmlalq_low_f16", .recipe = "fmlal.4s 0 1 2", .args = &.{ .{ .q = 0x3f8000003f8000003f8000003f800000 }, .{ .q = 0x4400420040003c00 }, .{ .q = 0x40004000400040004000400040004000 } }, .want = &.{ .{ .bits = .{ 128, 0x4110000040e0000040a0000040400000 } } } },
    .{ .name = "vcgtq_f32", .recipe = "fcmgt.4s 0 1", .args = &.{ .{ .q = 0x4080000040400000400000003f800000 }, .{ .q = 0xc0800000404000003f80000040000000 } }, .want = &.{ .{ .bits = .{ 128, 0xffffffff00000000ffffffff00000000 } } } },
    .{ .name = "vcaleq_f32", .recipe = "facge.4s 1 0", .args = &.{ .{ .q = 0x4080000040400000c00000003f800000 }, .{ .q = 0xc0a00000c04000003f800000c0000000 } }, .want = &.{ .{ .bits = .{ 128, 0xffffffffffffffff00000000ffffffff } } } },
    .{ .name = "vrecpsq_f32", .recipe = "frecps.4s 0 1", .args = &.{ .{ .q = 0x3f000000400000003f800000 }, .{ .q = 0x40e000003f8000003f0000003f800000 } }, .want = &.{ .{ .bits = .{ 128, 0x400000003fc000003f8000003f800000 } } } },
    .{ .name = "vrsqrtsq_f64", .recipe = "frsqrts.2d 0 1", .args = &.{ .{ .q = 0x40000000000000003ff0000000000000 }, .{ .q = 0x3fe00000000000003ff0000000000000 } }, .want = &.{ .{ .bits = .{ 128, 0x3ff00000000000003ff0000000000000 } } } },
    .{ .name = "vabdq_f32", .recipe = "fabd.4s 0 1", .args = &.{ .{ .q = 0xc080000040400000400000003f800000 }, .{ .q = 0x40800000404000003f80000040000000 } }, .want = &.{ .{ .bits = .{ 128, 0x41000000000000003f8000003f800000 } } } },
    .{ .name = "AES, FIPS 197 appendix B, one round", .recipe = "aese.16b 0 1;aesmc.16b a;eor.16b b 2", .args = &.{ .{ .q = 0x340737e0a29831318d305a88a8f64332 }, .{ .q = 0x3c4fcf098815f7aba6d2ae2816157e2b }, .{ .q = 0x5766c2a3939a323b12c548817fefaa0 } }, .want = &.{ .{ .bits = .{ 128, 0x49506a0243ea5b6b2b359f68f27f9ca4 } } } },
    .{ .name = "AES, there and back", .recipe = "k.d 0;join.2d a a;aese.16b 0 b;aesd.16b c b", .args = &.{ .{ .q = 0xffeeddccbbaa99887766554433221100 } }, .want = &.{ .{ .bits = .{ 128, 0xffeeddccbbaa99887766554433221100 } } } },
    .{ .name = "MixColumns, there and back", .recipe = "aesmc.16b 0;aesimc.16b a", .args = &.{ .{ .q = 0xffeeddccbbaa99887766554433221100 } }, .want = &.{ .{ .bits = .{ 128, 0xffeeddccbbaa99887766554433221100 } } } },
    .{ .name = "SHA-256, four rounds of \"abc\"", .recipe = "sha256h.4s 0 1 2", .args = &.{ .{ .q = 0xa54ff53a3c6ef372bb67ae856a09e667 }, .{ .q = 0x5be0cd191f83d9ab9b05688c510e527f }, .{ .q = 0xe9b5dba5b5c0fbcf71374491a3ec9318 } }, .want = &.{ .{ .bits = .{ 128, 0x5d6aebcd5a6ad9adc8c347a7d550f666 } } } },
    .{ .name = "SHA-256, their other half", .recipe = "sha256h2.4s 1 0 2", .args = &.{ .{ .q = 0xa54ff53a3c6ef372bb67ae856a09e667 }, .{ .q = 0x5be0cd191f83d9ab9b05688c510e527f }, .{ .q = 0xe9b5dba5b5c0fbcf71374491a3ec9318 } }, .want = &.{ .{ .bits = .{ 128, 0xfa2a462278ce7989f92939eb24e00850 } } } },
    .{ .name = "SHA-256, the next four words", .recipe = "sha256su0.4s 0 1;sha256su1.4s a 2 3", .args = &.{ .{ .q = 0x0 }, .{ .q = 0x0 }, .{ .q = 0x18000000000000000000000000 }, .{ .q = 0x600003c67da86405000f000061626380 } }, .want = &.{ .{ .bits = .{ 128, 0xe2e2c38e12dcbfdb0183fc003e9d7b78 } } } },
    .{ .name = "SHA-1, rounds 0 to 3 of \"abc\"", .recipe = "sha1c.4s 0 1 2", .args = &.{ .{ .q = 0x1032547698badcfeefcdab8967452301 }, .{ .w = 0xc3d2e1f0 }, .{ .q = 0x5a8279995a8279995a827999bbe4dd19 } }, .want = &.{ .{ .bits = .{ 128, 0xc045bf0c626414dba1390f08cdd8e11b } } } },
    .{ .name = "SHA-1, the fifth number after them", .recipe = "sha1h.s 0", .args = &.{ .{ .w = 0x67452301 } }, .want = &.{ .{ .bits = .{ 32, 0x59d148c0 } } } },
    .{ .name = "SHA-1, rounds 20 to 23 of \"abc\"", .recipe = "sha1p.4s 0 1 2", .args = &.{ .{ .q = 0xd3a4960820aa99cadc64901dfd9e1d7d }, .{ .w = 0xc82f758b }, .{ .q = 0x6ed9ebd179ed07a46ed9ec016ed9eba1 } }, .want = &.{ .{ .bits = .{ 128, 0x868dec320ce88eff21283486d541f12d } } } },
    .{ .name = "SHA-1, the fifth number after them", .recipe = "sha1h.s 0", .args = &.{ .{ .w = 0xfd9e1d7d } }, .want = &.{ .{ .bits = .{ 32, 0x7f67875f } } } },
    .{ .name = "SHA-1, rounds 40 to 43 of \"abc\"", .recipe = "sha1m.4s 0 1 2", .args = &.{ .{ .q = 0x3d447f6f718e5cf4c98640532de1cba }, .{ .w = 0xf72eec32 }, .{ .q = 0x18a9c1c1ca170d558f1bcbdc61fcf5a0 } }, .want = &.{ .{ .bits = .{ 128, 0xff21f7b725c283577f193dc5ee1b1aaf } } } },
    .{ .name = "SHA-1, the fifth number after them", .recipe = "sha1h.s 0", .args = &.{ .{ .w = 0x32de1cba } }, .want = &.{ .{ .bits = .{ 32, 0x8cb7872e } } } },
    .{ .name = "SHA-1, the next four words", .recipe = "sha1su0.4s 0 1 2;sha1su1.4s a 3", .args = &.{ .{ .q = 0x0 }, .{ .q = 0x0 }, .{ .q = 0x18000000000000000000000000 }, .{ .q = 0x85898e010000003000000000c2c4c700 } }, .want = &.{ .{ .bits = .{ 128, 0x300b131c030000006000000000 } } } },
    .{ .name = "SHA-512, two rounds of \"abc\"", .recipe = "ext.2d 4 4 #1;add.2d a 3;ext.2d 2 3 #1;ext.2d 1 2 #1;sha512h.2d b c d;sha512h2.2d e 1 0;add.2d 1 e;-> f g", .args = &.{ .{ .q = 0xbb67ae8584caa73b6a09e667f3bcc908 }, .{ .q = 0xa54ff53a5f1d36f13c6ef372fe94f82b }, .{ .q = 0x9b05688c2b3e6c1f510e527fade682d1 }, .{ .q = 0x5be0cd19137e21791f83d9abfb41bd6b }, .{ .q = 0x7137449123ef65cda3ec9318d728ae22 } }, .want = &.{ .{ .bits = .{ 128, 0xf6afceb8bcfcddf51320f8c9fb872cc0 } }, .{ .bits = .{ 128, 0x58cb02347ab51f91c3d4ebfd48650ffa } } } },
    .{ .name = "SHA-512, the next two words", .recipe = "ext.2d 2 3 #1;sha512su0.2d 0 1;sha512su1.2d b 4 a", .args = &.{ .{ .q = 0x6162638000000000 }, .{ .q = 0x0 }, .{ .q = 0x0 }, .{ .q = 0x0 }, .{ .q = 0x180000000000000000 } }, .want = &.{ .{ .bits = .{ 128, 0x30000000000c06162638000000000 } } } },
    .{ .name = "veor3q_u8", .recipe = "eor3.16b 0 1 2", .args = &.{ .{ .q = 0x53ff1711bf00c5ff2386d15c20450186 }, .{ .q = 0xc441d9577f319514ff051d7fc9adfffc }, .{ .q = 0x4ba8dd3f560180007f48b5faf3008dff } }, .want = &.{ .{ .bits = .{ 128, 0xdc1613799630d0eba3cb79d91ae87385 } } } },
    .{ .name = "veor3q_u8", .recipe = "eor3.16b 0 1 2", .args = &.{ .{ .q = 0x8a682800ffc806ff160a94ba227f0700 }, .{ .q = 0x80ff9c1ea07feb8087cc018dff808051 }, .{ .q = 0x8ddc875aff7fffcf74015fff00e18000 } }, .want = &.{ .{ .bits = .{ 128, 0x874b3344a0c812b0e5c7cac8dd1e0751 } } } },
    .{ .name = "vbcaxq_u64", .recipe = "bcax.16b 0 1 2", .args = &.{ .{ .q = 0x730c73585ccd2fca }, .{ .q = 0x1a0df9f8e4e1f396b }, .{ .q = 0x7fffffffffffffff0a0994db6e3a3491 } }, .want = &.{ .{ .bits = .{ 128, 0xd3da785c5cc826a0 } } } },
    .{ .name = "vbcaxq_u64", .recipe = "bcax.16b 0 1 2", .args = &.{ .{ .q = 0x7fffffffffffffff7fffffffffffffff }, .{ .q = 0x1eb7a54c02222189a }, .{ .q = 0xb14eadc7d45e39e3a40c46da712d0b54 } }, .want = &.{ .{ .bits = .{ 128, 0x7fffffffffffffff348deffffdfdef75 } } } },
    .{ .name = "vrax1q_u64", .recipe = "rax1.2d 0 1", .args = &.{ .{ .q = 0x1 }, .{ .q = 0x880076b4609e3a42c766270fc10b7384 } }, .want = &.{ .{ .bits = .{ 128, 0x1000ed68c13c74858ecc4e1f8216e708 } } } },
    .{ .name = "vrax1q_u64", .recipe = "rax1.2d 0 1", .args = &.{ .{ .q = 0xe697ba72dba7ca9c28007dd32630bf60 }, .{ .q = 0x4721ca9acf13423065e175e6937f754a } }, .want = &.{ .{ .bits = .{ 128, 0x68d42f4745814efce3c2961e00ce55f4 } } } },
    .{ .name = "vxarq_u64", .recipe = "xar.2d 0 1 2", .args = &.{ .{ .q = 0x8f1825ac4ddfd46a0000000000000001 }, .{ .q = 0x6fa91e1b5d254dcbec9916ce7c9c0d74 }, .{ .n = 13 } }, .want = &.{ .{ .bits = .{ 128, 0xcd0f0589ddb887d46baf64c8b673e4e0 } } } },
    .{ .name = "vxarq_u64", .recipe = "xar.2d 0 1 2", .args = &.{ .{ .q = 0x997a3206900f6e5f9f9ce40eaf451db4 }, .{ .q = 0xb63b95f801d8b29554d2137f8775947a }, .{ .n = 13 } }, .want = &.{ .{ .bits = .{ 128, 0xe6517a0d3ff48ebe4e765a77bb894184 } } } },
    .{ .name = "CRC-32 of \"123456789\"", .recipe = "crc32x.x 0 1;crc32b.w a 2", .args = &.{ .{ .w = 0xffffffff }, .{ .x = 0x3837363534333231 }, .{ .w = 0x39 } }, .want = &.{ .{ .bits = .{ 32, 0x340bc6d9 } } } },
    .{ .name = "CRC-32C of \"123456789\"", .recipe = "crc32cx.x 0 1;crc32cb.w a 2", .args = &.{ .{ .w = 0xffffffff }, .{ .x = 0x3837363534333231 }, .{ .w = 0x39 } }, .want = &.{ .{ .bits = .{ 32, 0x1cf96d7c } } } },
};
