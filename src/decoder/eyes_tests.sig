//! A tiny made-up vision file: found beside a model, and what its network
//! gives for a picture against sums written down from the formulas.
const std = @import("std");
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const eyes = @import("eyes.sig");
const testing = std.testing;

const hidden = 16;
const heads = 2;
const head = hidden / heads;
const inner = 32;
const layers = 2;
const side = 4;
const joined = 4 * hidden;
const out_width = 32;
const patch = 768;
const picture_width = 320;
const picture_height = 224;
const across = picture_width / 32;
const tokens = across * picture_height / 32;
const patches = 4 * tokens;

const File = struct {
    var bytes: [1 << 18]u8 align(64) = undefined;
    var len: usize = 0;
    var header: [1 << 14]u8 = undefined;
    var names: [1 << 13]u8 = undefined;
    var data: [1 << 16]f32 = undefined;
    var used: usize = 0;
    const Place = struct { name: []const u8, at: usize, len: usize };
    var list: [64]Place = undefined;
    var count: usize = 0;

    fn of(comptime format: []const u8, args: anytype) []const f32 {
        var b: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&b, format, args) catch unreachable;
        for (list[0..count]) |x| if (std.mem.eql(u8, x.name, name)) return data[x.at..][0..x.len];
        unreachable;
    }
    fn make() !void {
        used = 0;
        count = 0;
        var b: exported.gguf.Builder = .init(&header);
        var space: exported.Storage = .init(&names);
        var random = std.Random.DefaultPrng.init(11);
        b.string("general.architecture", "clip");
        b.number("clip.vision.block_count", u32, layers);
        b.number("clip.vision.embedding_length", u32, hidden);
        b.number("clip.vision.feed_forward_length", u32, inner);
        b.number("clip.vision.attention.head_count", u32, heads);
        b.number("clip.vision.patch_size", u32, 16);
        b.number("clip.vision.spatial_merge_size", u32, 2);
        const S = struct {
            fn add(builder: *exported.gguf.Builder, room: *exported.Storage, r: std.Random, comptime format: []const u8, args: anytype, cols: usize, rows: usize, middle: f32, wide: f32) !void {
                const name = try room.print(format, args);
                builder.tensor(&.{ .name = name, .n_dims = if (rows == 1) 1 else 2, .dims = .{ cols, rows, 1, 1 }, .type = .f32, .offset = 4 * used });
                list[count] = .{ .name = name, .at = used, .len = cols * rows };
                count += 1;
                for (data[used..][0 .. cols * rows]) |*v| v.* = middle + wide * r.floatNorm(f32);
                used += std.mem.alignForward(usize, cols * rows, 16);
            }
        };
        @memset(&data, 0);
        const r = random.random();
        for ([_][]const u8{ "v.patch_embd.weight", "v.patch_embd.weight.1" }) |name| try S.add(&b, &space, r, "{s}", .{name}, patch, hidden, 0, 0.03);
        try S.add(&b, &space, r, "v.patch_embd.bias", .{}, hidden, 1, 0, 0.2);
        try S.add(&b, &space, r, "v.position_embd.weight", .{}, hidden, side * side, 0, 0.5);
        for (0..layers) |i| {
            for ([_][]const u8{ "ln1", "ln2" }) |name| {
                try S.add(&b, &space, r, "v.blk.{d}.{s}.weight", .{ i, name }, hidden, 1, 1, 0.1);
                try S.add(&b, &space, r, "v.blk.{d}.{s}.bias", .{ i, name }, hidden, 1, 0, 0.1);
            }
            for ([_][]const u8{ "attn_qkv", "attn_out", "ffn_up", "ffn_down" }, [_]usize{ hidden, hidden, hidden, inner }, [_]usize{ 3 * hidden, hidden, inner, hidden }) |name, in, out| {
                try S.add(&b, &space, r, "v.blk.{d}.{s}.weight", .{ i, name }, in, out, 0, 0.25);
                try S.add(&b, &space, r, "v.blk.{d}.{s}.bias", .{ i, name }, out, 1, 0, 0.1);
            }
        }
        try S.add(&b, &space, r, "v.post_ln.weight", .{}, hidden, 1, 1, 0.1);
        try S.add(&b, &space, r, "v.post_ln.bias", .{}, hidden, 1, 0, 0.1);
        try S.add(&b, &space, r, "mm.0.weight", .{}, joined, joined, 0, 0.12);
        try S.add(&b, &space, r, "mm.0.bias", .{}, joined, 1, 0, 0.1);
        try S.add(&b, &space, r, "mm.2.weight", .{}, joined, out_width, 0, 0.12);
        try S.add(&b, &space, r, "mm.2.bias", .{}, out_width, 1, 0, 0.1);
        const top = try b.finish();
        @memcpy(bytes[0..top.len], top);
        const all = std.mem.sliceAsBytes(data[0..used]);
        @memcpy(bytes[top.len..][0..all.len], all);
        len = top.len + all.len;
    }
};

/// One picture through the network, in f64 and without any haste.
const Plain = struct {
    var x: [patches][hidden]f64 = undefined;
    var ask: [patches][3 * hidden]f64 = undefined;
    var seen: [patches][hidden]f64 = undefined;
    var merged: [tokens][joined]f64 = undefined;
    var out: [tokens][out_width]f64 = undefined;

    fn times(weight: []const f32, bias: []const f32, in: []const f64, to: []f64) void {
        for (to, bias, 0..) |*o, b, r| {
            o.* = b;
            for (in, weight[r * in.len ..][0..in.len]) |v, w| o.* += v * w;
        }
    }
    fn norm(in: *const [hidden]f64, gain: []const f32, bias: []const f32) [hidden]f64 {
        var mean: f64 = 0;
        for (in) |v| mean += v / hidden;
        var wide: f64 = 0;
        for (in) |v| wide += (v - mean) * (v - mean) / hidden;
        var to: [hidden]f64 = undefined;
        for (&to, in, gain, bias) |*o, v, g, b| o.* = (v - mean) / @sqrt(wide + 1e-6) * g + b;
        return to;
    }
    fn geluTanh(v: f64) f64 {
        return 0.5 * v * (1 + std.math.tanh(@sqrt(2.0 / std.math.pi) * (v + 0.044715 * v * v * v)));
    }
    /// With the series of erf, which is exact enough for what comes here.
    fn gelu(v: f64) f64 {
        const z = v / @sqrt(2.0);
        var sum: f64 = 0;
        var part: f64 = z;
        for (0..80) |n| {
            sum += part / @as(f64, @floatFromInt(2 * n + 1));
            part *= -z * z / @as(f64, @floatFromInt(n + 1));
        }
        return 0.5 * v * (1 + 2.0 / @sqrt(std.math.pi) * sum);
    }
    fn placeOf(i: usize) [2]usize {
        const cell = i / 4;
        return .{ 2 * (cell / across) + (i % 4) / 2, 2 * (cell % across) + i % 2 };
    }
    fn turn(v: []f64, i: usize) void {
        // Of a head's four pairs two turn by the row and two by the column.
        for (0..4) |p| {
            const a = @as(f64, @floatFromInt(placeOf(i)[p / 2])) * ([2]f64{ 1, 0.01 })[p % 2];
            const one = v[p];
            const two = v[p + 4];
            v[p] = one * @cos(a) - two * @sin(a);
            v[p + 4] = two * @cos(a) + one * @sin(a);
        }
    }
    fn run() void {
        const weights = [2][]const f32{ File.of("v.patch_embd.weight", .{}), File.of("v.patch_embd.weight.1", .{}) };
        const bias = File.of("v.patch_embd.bias", .{});
        const table = File.of("v.position_embd.weight", .{});
        for (&x, 0..) |*to, i| {
            const row, const column = placeOf(i);
            const y = @as(f64, @floatFromInt(row * (side - 1))) / (picture_height / 16 - 1);
            const z = @as(f64, @floatFromInt(column * (side - 1))) / (picture_width / 16 - 1);
            for (to, 0..) |*o, k| {
                o.* = bias[k];
                for (0..3) |c| for (0..16) |down| for (0..16) |right| {
                    const v = @as(f64, @floatFromInt(colorOf(16 * column + right, 16 * row + down, c))) / 127.5 - 1;
                    const at = k * patch + (c * 16 + down) * 16 + right;
                    o.* += v * (@as(f64, weights[0][at]) + weights[1][at]);
                };
                for (0..side) |r| for (0..side) |s| {
                    const near = @max(0, 1 - @abs(y - @as(f64, @floatFromInt(r)))) * @max(0, 1 - @abs(z - @as(f64, @floatFromInt(s))));
                    o.* += near * table[(r * side + s) * hidden + k];
                };
            }
        }
        for (0..layers) |l| {
            for (&x, &ask, 0..) |*v, *to, i| {
                const n = norm(v, File.of("v.blk.{d}.ln1.weight", .{l}), File.of("v.blk.{d}.ln1.bias", .{l}));
                times(File.of("v.blk.{d}.attn_qkv.weight", .{l}), File.of("v.blk.{d}.attn_qkv.bias", .{l}), &n, to);
                for (0..2 * heads) |h| turn(to[h * head ..][0..head], i);
            }
            for (&seen, &ask) |*to, *q| for (0..heads) |h| {
                var shares: [patches]f64 = undefined;
                var sum: f64 = 0;
                for (&shares, &ask) |*share, *k| {
                    var score: f64 = 0;
                    for (q[h * head ..][0..head], k[hidden + h * head ..][0..head]) |a, b| score += a * b;
                    share.* = @exp(score / @sqrt(@as(f64, head)));
                    sum += share.*;
                }
                for (to[h * head ..][0..head], 0..) |*o, c| {
                    o.* = 0;
                    for (&shares, &ask) |share, *k| o.* += share / sum * k[2 * hidden + h * head + c];
                }
            };
            for (&x, &seen) |*v, *s| {
                var more: [hidden]f64 = undefined;
                times(File.of("v.blk.{d}.attn_out.weight", .{l}), File.of("v.blk.{d}.attn_out.bias", .{l}), s, &more);
                for (v, more) |*o, m| o.* += m;
                const n = norm(v, File.of("v.blk.{d}.ln2.weight", .{l}), File.of("v.blk.{d}.ln2.bias", .{l}));
                var up: [inner]f64 = undefined;
                times(File.of("v.blk.{d}.ffn_up.weight", .{l}), File.of("v.blk.{d}.ffn_up.bias", .{l}), &n, &up);
                for (&up) |*u| u.* = geluTanh(u.*);
                times(File.of("v.blk.{d}.ffn_down.weight", .{l}), File.of("v.blk.{d}.ffn_down.bias", .{l}), &up, &more);
                for (v, more) |*o, m| o.* += m;
            }
        }
        for (&merged, &out, 0..) |*middle, *to, t| {
            var four: [joined]f64 = undefined;
            for (0..4) |k| four[k * hidden ..][0..hidden].* = norm(&x[4 * t + k], File.of("v.post_ln.weight", .{}), File.of("v.post_ln.bias", .{}));
            times(File.of("mm.0.weight", .{}), File.of("mm.0.bias", .{}), &four, middle);
            for (middle) |*v| v.* = gelu(v.*);
            times(File.of("mm.2.weight", .{}), File.of("mm.2.bias", .{}), middle, to);
        }
    }
};

/// Of a made-up picture: red, green and blue from the top left.
fn colorOf(px: usize, py: usize, c: usize) u8 {
    return @truncate(switch (c) {
        0 => px * 3 / 4,
        1 => py + px / 8,
        else => (px / 20 * 37) ^ (py / 14 * 91),
    });
}
const Bitmap = struct {
    const line = 3 * picture_width;
    var bytes: [54 + line * picture_height]u8 = @splat(0);
    var text: [std.base64.standard.Encoder.calcSize(bytes.len)]u8 = undefined;

    fn make() void {
        bytes[0..2].* = "BM".*;
        for ([_]usize{ 2, 10, 14, 18, 22, 34 }, [_]u32{ bytes.len, 54, 40, picture_width, picture_height, line * picture_height }) |at, v| std.mem.writeInt(u32, bytes[at..][0..4], v, .little);
        std.mem.writeInt(u16, bytes[26..28], 1, .little);
        std.mem.writeInt(u16, bytes[28..30], 24, .little);
        // From the bottom up, blue first.
        for (0..picture_height) |y| for (0..picture_width) |px| for (0..3) |c| {
            bytes[54 + (picture_height - 1 - y) * line + 3 * px + (2 - c)] = colorOf(px, y, c);
        };
    }
    fn encoded() []const u8 {
        return std.base64.standard.Encoder.encode(&text, &bytes);
    }
};

const Ask = struct {
    enough: bool,
    times: usize = 0,
    fn asked(raw: *anyopaque) bool {
        const a: *Ask = @ptrCast(@alignCast(raw));
        a.times += 1;
        return a.enough;
    }
    fn stop(a: *Ask) eyes.Stop {
        return .{ .context = a, .asked = &asked };
    }
};

test "a vision file beside the model gives what its formulas say" {
    const S = struct {
        var e: eyes.Eyes = undefined;
        var pool: Pool = .{};
    };
    try File.make();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "MMPROJ-tiny.gguf", .data = File.bytes[0..File.len] });
    var b: [200]u8 = undefined;
    const model = try std.fmt.bufPrint(&b, ".sig-cache/tmp/{s}/model.gguf", .{&tmp.sub_path});
    var c: [200]u8 = undefined;
    const named = try std.fmt.bufPrint(&c, ".sig-cache/tmp/{s}/MMPROJ-tiny.gguf", .{&tmp.sub_path});
    S.pool = .{};
    try S.pool.start(4);
    defer S.pool.stop();
    const e = &S.e;

    // Of another model: one that was found is passed over, one that was named
    // is an error.
    try testing.expect(!try e.open(testing.io, &S.pool, model, false, .{}, 2 * out_width, 4096));
    try testing.expect(e.passed);
    try testing.expectError(error.Unsupported, e.open(testing.io, &S.pool, model, false, .{ .path = named }, 2 * out_width, 4096));
    try testing.expectEqualStrings("it belongs to another chat model: its rows have 32 numbers and this model's 64", e.problem());

    try testing.expect(try e.open(testing.io, &S.pool, model, false, .{}, out_width, 4096));
    defer e.close();
    try testing.expectEqual(@as(usize, 1024), e.tokens);
    Bitmap.make();
    e.begin();
    const one = try e.add(.{ .data = Bitmap.encoded() });
    try testing.expect(one.size.width == picture_width and one.size.height == picture_height and one.size.tokens() == tokens);
    // Broken off, and then to the end.
    var enough: Ask = .{ .enough = true };
    try testing.expectError(error.Cancelled, e.rows(one.hash, enough.stop()));
    var go: Ask = .{ .enough = false };
    const rows = try e.rows(one.hash, go.stop());
    try testing.expect(go.times > 0 and rows.len == tokens * out_width);
    Plain.run();
    for (0..tokens) |t| for (Plain.out[t], rows[t * out_width ..][0..out_width]) |want, got| try testing.expectApproxEqAbs(want, got, 3e-3);

    // The same file again is the same picture, and its rows are still there.
    e.begin();
    try testing.expectEqual(one, try e.add(.{ .data = Bitmap.encoded() }));
    try testing.expectEqual(rows.ptr, (try e.rows(one.hash, enough.stop())).ptr);
    // One point of another colour makes another one.
    Bitmap.bytes[5000] ^= 1;
    const two = try e.add(.{ .data = Bitmap.encoded() });
    try testing.expect(two.hash != one.hash and eyes.tokenOf(two.hash, 0) != eyes.tokenOf(one.hash, 0));
    // No room for the rows of both: those of the first are made again.
    e.kept = tokens + 1;
    _ = try e.rows(two.hash, go.stop());
    try testing.expectError(error.Cancelled, e.rows(one.hash, enough.stop()));
    try testing.expectError(error.UnknownFormat, e.add(.{ .data = "bm8gcGljdHVyZQ==" }));
    try testing.expectError(error.Unreadable, e.add(.{ .data = "%%%" }));
}
