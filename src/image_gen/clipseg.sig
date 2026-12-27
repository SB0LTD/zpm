//! Finds in a picture what words name: CLIPSeg (Lüddecke and Ecker, "Image
//! Segmentation Using Text and Image Prompts", 2022; the model
//! CIDAS/clipseg-rd64-refined, Apache-2.0), on the processor.
//!
//! CLIP's picture encoder reads the picture once. For each thing CLIP's text
//! encoder makes one line of numbers of the words, and three small layers
//! say for each place whether it is that thing.
const std = @import("std");
const plain = @import("plain.sig");
const words = @import("clip_words.sig");
const Worker = plain.Worker;
const Map = plain.Map;
const File = plain.File;
const Error = plain.Error;

/// The net sees a square with this side, whatever shape the picture has.
pub const side = 352;
pub const places = side * side;
pub const work_bytes = 256 << 20;
/// What `Worker.told` counts to.
pub fn layers(things: usize) u32 {
    return @intCast(10 + things * (12 + 4));
}

const patch = 16;
const cells = side / patch;
const wide = 768;
const text_wide = 512;
const few = 64;
/// Layers whose results the decoder reads, the last first.
const read = [3]usize{ 9, 6, 3 };

pub const Seen = struct { maps: [read.len]Map };

/// `image` [352][352][3] as `plain.normalised` gives it.
pub fn see(w: *Worker, file: *const File, image: Map) Error!Seen {
    std.debug.assert(image.h == side and image.w == side and image.c == 3);
    var out: Seen = undefined;
    const n = 1 + cells * cells;
    for (&out.maps) |*m| m.* = try w.map(1, n, wide);
    const mark = w.used;
    defer w.used = mark;
    const x = try w.map(1, n, wide);
    const own = "clip.vision_model.embeddings.";
    @memcpy(x.x[0..wide], try w.numbers(file, &.{wide}, own ++ "class_embedding", .{}));
    const tiles: Map = .{ .h = cells, .w = cells, .c = wide, .x = x.x[wide..] };
    try w.conv(file, image, tiles, .{ .k = patch, .stride = patch, .biased = false }, own ++ "patch_embedding", .{});
    const spots = try w.numbers(file, &.{ 1 + 14 * 14, wide }, own ++ "position_embedding.weight", .{});
    plain.add(x.x[0..wide], spots[0..wide], 1);
    addSpots(spots[wide..], 14, tiles);
    try w.layerNorm(file, x, 1e-5, "clip.vision_model.pre_layrnorm", .{});
    w.show("seen", x);
    for (0..read[0] + 1) |i| {
        try layer(w, file, x, .{ .heads = 12, .inner = 3072, .kind = .quick_gelu }, "clip.vision_model.encoder.layers.{d}", .{i});
        for (read, out.maps) |r, m| if (r == i) @memcpy(m.x, x.x);
    }
    for (out.maps, [_][]const u8{ "layer9", "layer6", "layer3" }) |m, name| w.show(name, m);
    return out;
}

/// The places' numbers, learnt for `from` x `from` places, for more of them:
/// cubic with a = -0.75, the border repeated, as PyTorch's `interpolate`.
fn addSpots(in: []const f32, from: usize, to: Map) void {
    for (0..to.h) |y| {
        const down: Four = .of(y, from, to.h);
        for (0..to.w) |x| {
            const across: Four = .of(x, from, to.w);
            for (down.at, down.share) |v, a| for (across.at, across.share) |u, b| {
                plain.add(to.at(y, x), in[(v * from + u) * to.c ..][0..to.c], a * b);
            };
        }
    }
}
const Four = struct {
    at: [4]usize,
    share: [4]f32,

    fn of(i: usize, in: usize, out: usize) Four {
        const x = (@as(f64, @floatFromInt(i)) + 0.5) * @as(f64, @floatFromInt(in)) / @as(f64, @floatFromInt(out)) - 0.5;
        const low = @floor(x);
        var f: Four = undefined;
        for (0..4) |k| {
            const spot = low - 1 + @as(f64, @floatFromInt(k));
            f.at[k] = @intFromFloat(std.math.clamp(spot, 0, @as(f64, @floatFromInt(in - 1))));
            f.share[k] = @floatCast(cubic(@abs(x - spot)));
        }
        return f;
    }
    fn cubic(d: f64) f64 {
        const a = -0.75;
        if (d < 1) return ((a + 2) * d - (a + 3)) * d * d + 1;
        return if (d < 2) ((a * d - 5 * a) * d + 8 * a) * d - 4 * a else 0;
    }
};

pub const Meaning = [text_wide]f32;
/// What the words `ids` stand for, `words.begin` and `words.end` included.
pub fn understand(w: *Worker, file: *const File, ids: []const u32, out: *Meaning) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const x = try w.map(1, ids.len, text_wide);
    const all = try file.tensor("clip.text_model.embeddings.token_embedding.weight", &.{ words.end + 1, text_wide });
    for (ids, 0..) |id, i| all.read(@as(u64, id) * text_wide, x.at(0, i));
    const spots = try w.numbers(file, &.{ words.max_tokens, text_wide }, "clip.text_model.embeddings.position_embedding.weight", .{});
    plain.add(x.x, spots[0..x.x.len], 1);
    for (0..12) |i| try layer(w, file, x, .{ .heads = 8, .inner = 2048, .kind = .quick_gelu, .back_only = true }, "clip.text_model.encoder.layers.{d}", .{i});
    try w.layerNorm(file, x, 1e-5, "clip.text_model.final_layer_norm", .{});
    // All of it is at the end of the text.
    const last: Map = .{ .h = 1, .w = 1, .c = text_wide, .x = x.at(0, ids.len - 1) };
    const to: Map = .{ .h = 1, .w = 1, .c = text_wide, .x = out };
    try w.linear(file, last, to, false, "clip.text_projection", .{});
    w.show("meaning", to);
}

/// How sure each place is what is meant, 0 to 1: [352][352] in `out`.
pub fn find(w: *Worker, file: *const File, seen: *const Seen, meaning: *const Meaning, out: []f32) Error!void {
    std.debug.assert(out.len == places);
    const mark = w.used;
    defer w.used = mark;
    const n = 1 + cells * cells;
    const x = try w.map(1, n, few);
    @memset(x.x, 0);
    for (seen.maps, 0..) |m, i| {
        const some = try w.map(1, n, few);
        try w.linear(file, m, some, true, "decoder.reduces.{d}", .{i});
        plain.add(x.x, some.x, 1);
        if (i == 0) {
            const given: Map = .{ .h = 1, .w = 1, .c = text_wide, .x = try w.take(text_wide) };
            @memcpy(given.x, meaning);
            const by = try w.map(1, 1, few);
            const more = try w.map(1, 1, few);
            try w.linear(file, given, by, true, "decoder.film_mul", .{});
            try w.linear(file, given, more, true, "decoder.film_add", .{});
            for (0..n) |t| for (x.at(0, t), by.x, more.x) |*v, a, b| {
                v.* = v.* * a + b;
            };
        }
        try layer(w, file, x, .{ .heads = 4, .inner = 2048, .kind = .relu, .norm_after = true }, "decoder.layers.{d}", .{i});
    }
    w.show("decoded", x);
    const grid: Map = .{ .h = cells, .w = cells, .c = few, .x = x.x[few..] };
    const one = try w.map(cells, cells, few);
    try w.conv(file, grid, one, .{ .k = 3, .pad = 1 }, "decoder.transposed_convolution.0", .{});
    try w.bend(one.x, .relu);
    const two = try w.map(cells * 4, cells * 4, few / 2);
    try w.unfold(file, one, two, 4, "decoder.transposed_convolution.2", .{});
    try w.bend(two.x, .relu);
    const result: Map = .{ .h = side, .w = side, .c = 1, .x = out };
    try w.unfold(file, two, result, 4, "decoder.transposed_convolution.4", .{});
    w.show("logits", result);
    try w.bend(out, .sigmoid);
    try w.told();
}

const Way = struct {
    heads: usize,
    inner: usize,
    kind: Worker.Bend,
    /// A token sees only those before it.
    back_only: bool = false,
    /// Evened out after each part, not before.
    norm_after: bool = false,
};

/// One layer of a transformer: `x` becomes what comes out of it.
fn layer(w: *Worker, file: *const File, x: Map, way: Way, comptime name: []const u8, args: anytype) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const y = try w.map(x.h, x.w, x.c);
    @memcpy(y.x, x.x);
    if (!way.norm_after) try w.layerNorm(file, y, 1e-5, name ++ ".layer_norm1", args);
    {
        const inner = w.used;
        defer w.used = inner;
        var lists: [3]Map = undefined;
        inline for (&lists, .{ "q", "k", "v" }) |*list, own| {
            list.* = try w.map(x.h, x.w, x.c);
            try w.linear(file, y, list.*, true, name ++ ".self_attn." ++ own ++ "_proj", args);
        }
        const mixed = try w.map(x.h, x.w, x.c);
        const Head = struct {
            n: usize,
            c: usize,
            wide_: usize,
            qkv: [3][]const f32,
            out: []f32,
            back_only: bool,
            pub fn run(j: *const @This(), h: usize, scratch: []f32) void {
                plain.attendOne(j.n, j.c, j.wide_, h, j.qkv, j.out, scratch, j);
            }
            pub fn bias(j: *const @This(), _: usize, scores: []f32) void {
                if (j.back_only) for (0..j.n) |i| @memset(scores[i * j.n + i + 1 .. (i + 1) * j.n], -std.math.floatMax(f32));
            }
        };
        const own = x.c / way.heads;
        const job: Head = .{ .n = x.w, .c = x.c, .wide_ = own, .qkv = .{ lists[0].x, lists[1].x, lists[2].x }, .out = mixed.x, .back_only = way.back_only };
        try w.share(way.heads, plain.attendRoom(x.w, own), &job);
        const back = try w.map(x.h, x.w, x.c);
        try w.linear(file, mixed, back, true, name ++ ".self_attn.out_proj", args);
        plain.add(x.x, back.x, 1);
    }
    if (way.norm_after) try w.layerNorm(file, x, 1e-5, name ++ ".layer_norm1", args);
    @memcpy(y.x, x.x);
    if (!way.norm_after) try w.layerNorm(file, y, 1e-5, name ++ ".layer_norm2", args);
    try w.feed(file, y, x, way.inner, way.kind, name ++ ".mlp", args);
    if (way.norm_after) try w.layerNorm(file, x, 1e-5, name ++ ".layer_norm2", args);
    try w.told();
}

// ── Things ──────────────────────────────────────────────────────────────────

pub const max_things = 16;
pub const Thing = struct {
    text: []const u8,
    /// So many of its places at most; 0: all.
    most: u32 = 0,
};

/// "sofa, red lamp: 2" as things. Null: too many of them.
pub fn split(text: []const u8, room: *[max_things]Thing) ?[]Thing {
    var n: usize = 0;
    var parts = std.mem.tokenizeAny(u8, text, ",\r\n");
    while (parts.next()) |raw| {
        var t: Thing = .{ .text = std.mem.trim(u8, raw, " \t") };
        if (std.mem.lastIndexOfScalar(u8, t.text, ':')) |at| {
            if (std.fmt.parseInt(u16, std.mem.trim(u8, t.text[at + 1 ..], " \t"), 10)) |most| {
                t = .{ .text = std.mem.trim(u8, t.text[0..at], " \t"), .most = most };
            } else |_| {}
        }
        if (t.text.len == 0) continue;
        if (n == room.len) return null;
        room[n] = t;
        n += 1;
    }
    return room[0..n];
}

/// Less than this is a speck: 8 x 8 of the net's own pixels.
const least = 64;
const max_areas = 256;

/// Keeps in `sure` [352][352] the areas that are at least `limit` sure, and
/// of them at most `most` (0: all), those with the most in them. What is
/// left out becomes 0. Returns how many areas there are, and how many stay.
pub fn keepAreas(sure: []f32, limit: f32, most: u32, w: *Worker) Error!struct { found: usize, kept: usize } {
    const mark = w.used;
    defer w.used = mark;
    const of = try w.takeOf(u16, places);
    @memset(of, 0);
    const queue = try w.takeOf(u32, places);
    var sums: [max_areas + 1]f64 = @splat(0);
    var count: usize = 0;
    const speck = std.math.maxInt(u16);
    for (0..places) |first| {
        if (of[first] != 0 or sure[first] < limit) continue;
        // Beyond the last number all is one area, far from any picture.
        const own: u16 = @intCast(@min(max_areas, count + 1));
        var sum: f64 = 0;
        var done: usize = 0;
        var known: usize = 1;
        queue[0] = @intCast(first);
        of[first] = own;
        while (done < known) : (done += 1) {
            const i: usize = queue[done];
            sum += sure[i];
            const x = i % side;
            const around = [4]?usize{ if (x == 0) null else i - 1, if (x == side - 1) null else i + 1, if (i < side) null else i - side, if (i + side >= places) null else i + side };
            for (around) |other| if (other) |o| if (of[o] == 0 and sure[o] >= limit) {
                of[o] = own;
                queue[known] = @intCast(o);
                known += 1;
            };
        }
        if (known < least) {
            for (queue[0..known]) |i| of[i] = speck;
        } else {
            sums[own] += sum;
            count = own;
        }
    }
    var stays: [max_areas + 1]bool = @splat(true);
    var kept = count;
    if (most != 0) while (kept > most) : (kept -= 1) {
        var weakest: usize = 0;
        for (1..count + 1) |a| if (stays[a] and (weakest == 0 or sums[a] < sums[weakest])) {
            weakest = a;
        };
        stays[weakest] = false;
    };
    for (of, sure) |a, *s| if (a == speck or (a != 0 and !stays[a])) {
        s.* = 0;
    };
    return .{ .found = count, .kept = kept };
}

test "things and their counts" {
    var room: [max_things]Thing = undefined;
    const some = split(" sofa , red lamp:2,, 3: 4 \n time 10:x", &room).?;
    try std.testing.expectEqual(4, some.len);
    try std.testing.expectEqualStrings("sofa", some[0].text);
    try std.testing.expectEqualStrings("red lamp", some[1].text);
    try std.testing.expectEqual(2, some[1].most);
    try std.testing.expectEqualStrings("3", some[2].text);
    try std.testing.expectEqualStrings("time 10:x", some[3].text);
    try std.testing.expectEqual(null, split("a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q", &room));
}

test "areas, the strongest of them, and specks" {
    const Pool = @import("task_pool").Pool;
    const S = struct {
        var pool: Pool = .{};
        var memory: [1 << 20]u8 align(4096) = undefined;
        var sure: [places]f32 = undefined;
        fn box(x: usize, y: usize, n: usize, v: f32) void {
            for (0..n) |i| @memset(sure[(y + i) * side + x ..][0..n], v);
        }
    };
    var w: Worker = .{ .pool = &S.pool, .memory = &S.memory };
    @memset(&S.sure, 0.1);
    S.box(0, 0, 10, 0.9);
    S.box(20, 0, 20, 0.6);
    S.box(side - 9, side - 9, 9, 0.7);
    S.box(100, 100, 5, 1);
    const r = try keepAreas(&S.sure, 0.5, 2, &w);
    try std.testing.expectEqual(3, r.found);
    try std.testing.expectEqual(2, r.kept);
    try std.testing.expectEqual(0.9, S.sure[0]);
    try std.testing.expectEqual(0.6, S.sure[20]);
    // The least of the three, and the speck.
    try std.testing.expectEqual(0, S.sure[places - 1]);
    try std.testing.expectEqual(0, S.sure[100 * side + 100]);
    try std.testing.expectEqual(0.1, S.sure[50 * side]);
}

test "between learnt places" {
    // The same count changes nothing; the shares are always one in all.
    const same: Four = .of(3, 14, 14);
    try std.testing.expectEqual(3, same.at[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 1), same.share[1], 1e-6);
    for (0..22) |i| {
        const f: Four = .of(i, 14, 22);
        try std.testing.expectApproxEqAbs(@as(f32, 1), f.share[0] + f.share[1] + f.share[2] + f.share[3], 1e-6);
    }
}
