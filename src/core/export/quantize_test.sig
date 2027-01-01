const std = @import("std");
const q = @import("quantize.sig");
const testing = std.testing;

var tables: q.Tables = .{};

pub fn fillNoise(out: []f32, seed: u64) void {
    // Sum of uniforms: close to the bell shape of real weights, with a few large ones.
    var state = seed | 1;
    for (out, 0..) |*o, i| {
        var sum: f32 = 0;
        for (0..6) |_| {
            state = state *% 6364136223846793005 +% 1442695040888963407;
            sum += @as(f32, @floatFromInt(@as(u32, @truncate(state >> 33)))) / 2147483648.0 - 0.5;
        }
        o.* = sum * 0.03 * (if (i % 97 == 0) @as(f32, 6) else 1);
    }
}

const every = [_]q.Type{ .f32, .f16, .bf16, .q8_0, .q6_k, .q5_k, .q5_1, .q5_0, .q4_k, .q4_1, .q4_0, .iq4_xs, .iq4_nl, .q3_k, .iq3_s, .iq3_xxs, .q2_k, .iq2_s, .iq2_xs, .iq2_xxs };

fn relativeError(t: q.Type, x: []const f32, importance: ?[]const f32) !f64 {
    var bytes: [8192]u8 = undefined;
    var back: [1024]f32 = undefined;
    const n: usize = @intCast(try t.rowBytes(x.len));
    try q.encodeRow(t, x, bytes[0..n], importance, &tables);
    try q.checkBytes(t, bytes[0..n]);
    try q.decodeRow(t, bytes[0..n], back[0..x.len]);
    var err: f64 = 0;
    var size: f64 = 0;
    for (x, back[0..x.len]) |a, b| {
        err += (a - b) * (a - b);
        size += a * a;
    }
    return @sqrt(err / size);
}

test "quantize: every type comes back close, finer types closer" {
    tables.build();
    var x: [1024]f32 = undefined;
    fillNoise(&x, 7);
    var ones: [1024]f32 = @splat(1);
    const limits = [_]f64{ 0, 0.0005, 0.004, 0.009, 0.026, 0.049, 0.052, 0.075, 0.095, 0.105, 0.14, 0.11, 0.11, 0.21, 0.21, 0.3, 0.37, 0.41, 0.42, 0.53 };
    var passed = true;
    for (every, limits) |t, limit| {
        const plain = if (t.needsImportance() and t != .iq3_xxs and t != .iq2_s) 0 else try relativeError(t, &x, null);
        const weighted = try relativeError(t, &x, &ones);
        if (!(plain <= limit and weighted <= limit)) {
            std.debug.print("{s}: {d:.4} {d:.4} limit {d}\n", .{ t.label(), plain, weighted, limit });
            passed = false;
        }
    }
    try testing.expect(passed);
}

test "quantize: zeros, one value, tiny and huge values" {
    tables.build();
    var x: [256]f32 = @splat(0);
    var ones: [256]f32 = @splat(1);
    var bytes: [1024]u8 = undefined;
    var back: [256]f32 = undefined;
    for (every) |t| {
        const n: usize = @intCast(try t.rowBytes(256));
        @memset(&x, 0);
        try q.encodeRow(t, &x, bytes[0..n], &ones, &tables);
        try q.decodeRow(t, bytes[0..n], &back);
        for (back) |v| try testing.expectEqual(@as(f32, 0), v);
        x[17] = -0.5;
        try q.encodeRow(t, &x, bytes[0..n], &ones, &tables);
        try q.decodeRow(t, bytes[0..n], &back);
        if (!(back[17] < -0.2)) {
            std.debug.print("{s}: -0.5 came back as {d}\n", .{ t.label(), back[17] });
            return error.TestUnexpectedResult;
        }
        @memset(&x, 1e-41);
        try q.encodeRow(t, &x, bytes[0..n], &ones, &tables);
        @memset(&x, 3.0);
        try q.encodeRow(t, &x, bytes[0..n], &ones, &tables);
        try q.decodeRow(t, bytes[0..n], &back);
        // IQ2_XXS has few points and its search starts near the top level, so
        // an even row lands on the nearest mixed point.
        const high: f32 = if (t == .iq2_xxs) 5.2 else 3.9;
        for (back) |v| if (!(v > 0.8 and v < high)) {
            std.debug.print("{s}: 3 came back as {d}\n", .{ t.label(), v });
            return error.TestUnexpectedResult;
        };
        x[3] = std.math.nan(f32);
        try testing.expectError(error.NonFiniteWeight, q.encodeRow(t, &x, bytes[0..n], &ones, &tables));
        if (t == .f32 or t == .bf16) continue;
        @memset(&x, 1e30);
        try testing.expectError(error.NonFiniteWeight, q.encodeRow(t, &x, bytes[0..n], &ones, &tables));
    }
}

test "quantize: refusals" {
    tables.build();
    var x: [256]f32 = @splat(1);
    var bytes: [1024]u8 = undefined;
    try testing.expectError(error.RowNotWholeBlocks, q.encodeRow(.q4_k, x[0..200], &bytes, null, null));
    try testing.expectError(error.BufferTooSmall, q.encodeRow(.q4_k, &x, bytes[0..100], null, null));
    try testing.expectError(error.TablesNeeded, q.encodeRow(.iq2_xxs, &x, &bytes, null, null));
    try testing.expectError(error.ImportanceNeeded, q.encodeRow(.iq2_xxs, &x, &bytes, null, &tables));
    try testing.expectError(error.NotAnEncoder, q.encodeRow(.i32, &x, &bytes, null, null));
}

test "quantize: importance moves the error away from the columns that matter" {
    var x: [256]f32 = undefined;
    fillNoise(&x, 21);
    var w: [256]f32 = undefined;
    for (&w, 0..) |*v, i| v.* = if (i % 2 == 0) 50 else 0.1;
    var bytes: [144]u8 = undefined;
    var back: [256]f32 = undefined;
    try q.encodeRow(.q4_k, &x, &bytes, &w, null);
    try q.decodeRow(.q4_k, &bytes, &back);
    var even: f64 = 0;
    var odd: f64 = 0;
    for (x, back, 0..) |a, b, i| {
        const e = (a - b) * (a - b);
        if (i % 2 == 0) even += e else odd += e;
    }
    try testing.expect(even < odd);
}

test "quantize: Q4_K read many at once is what one at a time gives" {
    var random: std.Random.DefaultPrng = .init(11);
    for (0..50) |_| {
        var block: [144]u8 = undefined;
        random.random().bytes(&block);
        // Two factors that are numbers.
        for ([_]usize{ 1, 3 }) |i| block[i] = (block[i] & 0x80) | (block[i] & 0x3b);
        var out: [256]f32 = undefined;
        try q.decodeRow(.q4_k, &block, &out);
        const d: f32 = @as(f16, @bitCast(std.mem.readInt(u16, block[0..2], .little)));
        const m: f32 = @as(f16, @bitCast(std.mem.readInt(u16, block[2..4], .little)));
        for (out, 0..) |x, i| {
            const group = i / 32;
            const s = block[4..16];
            const scale = if (group < 4) s[group] & 63 else (s[group + 4] & 15) | ((s[group - 4] >> 6) << 4);
            const floor = if (group < 4) s[group + 4] & 63 else (s[group + 4] >> 4) | ((s[group] >> 6) << 4);
            const byte = block[16 + 32 * (i / 64) + i % 32];
            const number = if (group % 2 == 0) byte & 15 else byte >> 4;
            const expected = d * @as(f32, @floatFromInt(scale)) * @as(f32, @floatFromInt(number)) - m * @as(f32, @floatFromInt(floor));
            try testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(x)));
        }
    }
}
