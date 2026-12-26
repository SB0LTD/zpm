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
