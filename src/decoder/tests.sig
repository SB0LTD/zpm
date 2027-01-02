const std = @import("std");
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const rows = @import("rows.sig");

test "products in whole numbers come near those in f32" {
    const in = 512;
    const out = 40;
    const most = 6;
    const S = struct {
        var pool: Pool = .{};
        var weights: [out * in]f32 = undefined;
        var bytes: [out * in * 4]u8 = undefined;
        var x: [most * in]f32 = undefined;
        var want: [most * out]f32 = undefined;
        var got: [most * out]f32 = undefined;
        var room: [256]rows.Engine.Room = undefined;
    };
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    for (&S.weights) |*w| w.* = r.floatNorm(f32) * 0.02;
    for (&S.x) |*w| w.* = r.floatNorm(f32) * 3;
    try S.pool.start(4);
    defer S.pool.stop();
    try std.testing.expect(rows.Engine.roomFor(most, in) <= S.room.len);
    for ([_]exported.quantize.Type{ .f32, .f16, .bf16, .q8_0, .q4_0, .q4_k, .q6_k, .q5_k }) |t| {
        const size: usize = @intCast(try t.rowBytes(in));
        for (0..out) |i| try exported.quantize.encodeRow(t, S.weights[i * in ..][0..in], S.bytes[i * size ..][0..size], null, null);
        const m: @import("model.sig").Matrix = .{ .type = t, .bytes = S.bytes[0 .. out * size], .out = out, .in = in };
        const bias: [out]f32 = @splat(1);
        for ([_]usize{ 1, most }) |count| {
            var e: rows.Engine = .{ .pool = &S.pool, .room = &S.room, .exact = true };
            e.product(&m, count, S.x[0 .. count * in], &bias, S.want[0 .. count * out]);
            // Of the plain sum, with the weights as they are stored.
            var line: [in]f32 = undefined;
            try exported.quantize.decodeRow(t, m.row(7), &line);
            var sum: f64 = 1;
            for (line, S.x[0..in]) |a, b| sum += @as(f64, a) * b;
            try std.testing.expectApproxEqAbs(sum, S.want[7], 1e-5);
            e.exact = false;
            e.product(&m, count, S.x[0 .. count * in], &bias, S.got[0 .. count * out]);
            for (S.got[0 .. count * out], S.want[0 .. count * out]) |a, b| try std.testing.expectApproxEqAbs(b, a, 0.05);
        }
    }
}

test "the card's kernels open packed weights as the processor does" {
    const kernels = @import("card_kernels.sig");
    const in = 512;
    var random = std.Random.DefaultPrng.init(4);
    var x: [in]f32 = undefined;
    for (&x) |*w| w.* = random.random().floatNorm(f32) * 0.02;
    inline for (.{ .{ .f16, .f16 }, .{ .bf16, .bf16 }, .{ .q8_0, .q8_0 }, .{ .q4_0, .q4_0 }, .{ .q4_k, .q4_k }, .{ .q6_k, .q6_k }, .{ .q5_k, .q5_k }, .{ .q3_k, .f16 } }) |pair| {
        const t: exported.quantize.Type = pair[0];
        const kind: kernels.Kind = pair[1];
        var row: [in * 4]u8 = undefined;
        var line: [in * 4]u8 align(16) = undefined;
        var want: [in]f32 = undefined;
        const size: usize = @intCast(try t.rowBytes(in));
        try exported.quantize.encodeRow(t, &x, row[0..size], null, null);
        try exported.quantize.decodeRow(t, row[0..size], &want);
        @import("card.sig").layRow(kind, t, row[0..size], in, line[0..kernels.lineBytes(kind, in)]);
        for (0..in / 64) |u| {
            const k: u32 = @intCast(u * 64);
            const raw = kernels.fetch(kind, @intFromPtr(&line), in, k);
            for (kernels.open(kind, &raw, k), want[k..][0..64]) |a, b| try std.testing.expectApproxEqAbs(b, a, 2e-5);
        }
    }
}

test "the card chooses experts by their scores and adds their answers by their shares" {
    const kernels = @import("card_kernels.sig");
    // Of two that are alike the first comes first.
    var scores = [_]f32{ 1, 3, -2, 3, 0, -1, -4, -1, -9, -1 };
    var chosen: [6]u32 = undefined;
    var shares: [6]f32 = undefined;
    var a: kernels.Args = .{};
    a.p[0..3].* = .{ @intFromPtr(&scores), @intFromPtr(&chosen), @intFromPtr(&shares) };
    a.n[0..2].* = .{ 5, 3 };
    for (0..2) |row| kernels.list.choose(@intCast(row), a);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3, 0, 0, 2, 4 }, &chosen);
    const low = @exp(@as(f32, -2));
    for ([_]f32{ 1, 1, low }, shares[0..3], shares[3..6]) |want, first, second| {
        try std.testing.expectApproxEqAbs(want / (2 + low), first, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), second, 1e-6);
    }
    // The answers of the second row's experts, two numbers each, lie turned.
    var answers = [_]f32{ 1, 2, 3, 4, 5, 6, 90, 9, 60, 6, 30, 3 };
    var places = [_]u32{ 0, 1, 2, 5, 4, 3 };
    var even: [6]f32 = .{ 1, 0, 0, 0.5, 0, 0.5 };
    var out: [4]f32 = undefined;
    a.p[0..4].* = .{ @intFromPtr(&answers), @intFromPtr(&places), @intFromPtr(&even), @intFromPtr(&out) };
    a.n[0] = 2;
    for (0..4) |i| kernels.list.blend(@intCast(i), a);
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 60, 6 }, &out);
}

test "what goes into the matrices of a model with experts, written and read as an importance matrix" {
    const t = std.testing;
    const model = @import("model.sig");
    const Inputs = @import("inputs.sig").Inputs;
    const S = struct {
        var work: [1 << 20]u8 align(64) = undefined;
        var layers: [2]model.Layer = undefined;
        var m: model.Model = undefined;
    };
    const family: model.Family = .{ .name = "qwen3moe", .experts = true };
    for (&S.layers, 0..) |*l, i| {
        // The first layer is a plain one.
        const crowded = i == 1;
        l.o = .{ .in = 6, .out = 4 };
        l.down = .{ .in = if (crowded) 3 else 5, .out = 4 };
        l.router = .{ .in = 4, .out = if (crowded) 2 else 0 };
        l.shared_down = .{};
        l.shared_router = .{};
        l.mixed = .{};
    }
    S.m.family = &family;
    S.m.width = 4;
    S.m.heads = 2;
    S.m.head = 3;
    S.m.inner = 5;
    S.m.experts = 2;
    S.m.layers = &S.layers;
    var space: exported.Storage = .init(&S.work);
    var s = try Inputs.init(&S.m, &space);
    s.add(0, .attention, 0, 2, &.{ 1, 2, 0, -3, 1, 0, 0, 1 });
    s.add(0, .attention, 0, 1, &.{ 0, 0, 5, 0 });
    s.add(1, .down, 1, 1, &.{ 1, -7, 2 });
    s.add(1, .forward, 0, 1, &.{ 1, 1, 1, 1 });
    const bytes = try s.write("some.txt", 3, 64, &space);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [200]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".sig-cache/tmp/{s}/x.gguf", .{&tmp.sub_path});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "x.gguf", .data = bytes });
    var matrix: exported.imatrix.Matrix = .{};
    try matrix.open(path, &space);
    defer matrix.close();
    try t.expect(matrix.hasLargest());
    var four: [4]f32 = undefined;
    // The mean of the squares, over three tokens.
    const mean = (try matrix.get("blk.0.attn_k.weight", &four)).?;
    for ([_]f32{ 2.0 / 3.0, 4.0 / 3.0, 25.0 / 3.0, 10.0 / 3.0 }, mean) |want, got| try t.expectApproxEqAbs(want, got, 1e-5);
    try t.expectEqualSlices(f32, &.{5}, (try matrix.largest("blk.0.attn_q.weight", &space)).?);
    try t.expectEqualSlices(f32, &.{ 0, 7 }, (try matrix.largest("blk.1.ffn_down_exps.weight", &space)).?);
    try t.expect((try matrix.largest("blk.1.ffn_down.weight", &space)) == null);
}
