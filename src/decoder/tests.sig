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
