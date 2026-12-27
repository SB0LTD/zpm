//! The files of a voice changer: PyTorch files whose filters are kept as a
//! direction and a length, under the names that ../voices/hand.sig asks for.
//! And what the numbers of a voice's file say about its network.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const files = @import("../singing/files.sig");
const wrong = gen.weights.wrong;
const Name = gen.weights.Name;
pub const Error = hand.Error;
const Info = std.meta.Elem(@FieldType(@FieldType(hand.File, "index"), "tensors"));

pub const max_stages = 5;

/// Names that were made longer, one file after the other in turn.
pub const Names = struct { bytes: [96 << 10]u8 = undefined };

/// PyTorch called them `weight_g` and `weight_v` before it had
/// `parametrizations`; both kinds of files are around.
const other_names = [_][2][]const u8{
    .{ ".weight_g", ".parametrizations.weight.original0" },
    .{ ".weight_v", ".parametrizations.weight.original1" },
};
/// The bytes and the names stay where they are as long as `out` is used.
pub fn open(bytes: []const u8, names: *Names, out: *hand.File) Error!void {
    try files.open(bytes, out);
    var used: usize = 0;
    for (out.storage[0..out.index.tensors.len]) |*t| t.name = try renamed(t.name, names, &used);
}
fn renamed(name: []const u8, names: *Names, used: *usize) Error![]const u8 {
    for (other_names) |x| if (std.mem.endsWith(u8, name, x[0])) {
        const stem = name[0 .. name.len - x[0].len];
        if (stem.len + x[1].len > names.bytes.len - used.*) return wrong("too many long names", .{});
        const to = names.bytes[used.*..][0 .. stem.len + x[1].len];
        @memcpy(to[0..stem.len], stem);
        @memcpy(to[stem.len..], x[1]);
        used.* += to.len;
        return to;
    };
    return name;
}

/// What differs between voices.
pub const Form = struct {
    /// Numbers in a row of what is said: 256 in files of version 1, else 768.
    said: u64,
    /// Whether it is told how high to speak.
    pitched: bool,
    stages: usize,
    /// How many times finer each stage is, and the places of its filter.
    steps: [max_stages]u64,
    reaches: [max_stages]u64,
    speakers: u64,

    /// Samples of a row, of which there are 100 a second.
    pub fn hop(f: *const Form) u64 {
        var n: u64 = 1;
        for (f.steps[0..f.stages]) |s| n *= s;
        return n;
    }
    pub fn rate(f: *const Form) u32 {
        return @intCast(f.hop() * 100);
    }
};
/// The forms of the makers' own settings: rate, the first filter's places.
pub const known = [_]struct { rate: u32, reach: u64, steps: []const u64 }{
    .{ .rate = 40_000, .reach = 16, .steps = &.{ 10, 10, 2, 2 } },
    .{ .rate = 32_000, .reach = 20, .steps = &.{ 10, 8, 2, 2 } },
    .{ .rate = 48_000, .reach = 24, .steps = &.{ 12, 10, 2, 2 } },
    .{ .rate = 48_000, .reach = 16, .steps = &.{ 10, 6, 2, 2, 2 } },
    .{ .rate = 32_000, .reach = 16, .steps = &.{ 10, 4, 2, 2, 2 } },
};

fn find(f: *const hand.File, name: []const u8) ?*const Info {
    for (f.index.tensors) |*t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}
/// `rate`: what the file says itself, 0: nothing.
pub fn formOf(f: *const hand.File, rate: u32) Error!Form {
    const words = find(f, "enc_p.emb_phone.weight") orelse return wrong("this is no voice of RVC", .{});
    const speakers = find(f, "emb_g.weight") orelse return wrong("this voice has no speaker", .{});
    if (words.n_dims != 2 or (words.shape[1] != 256 and words.shape[1] != 768)) return wrong("what is said has {d} numbers", .{words.shape[1]});
    if (speakers.n_dims != 2 or speakers.shape[0] == 0) return wrong("this voice has no speaker", .{});
    var out: Form = .{
        .said = words.shape[1],
        .pitched = find(f, "enc_p.emb_pitch.weight") != null,
        .stages = 0,
        .steps = @splat(1),
        .reaches = @splat(1),
        .speakers = speakers.shape[0],
    };
    var name: Name = .{};
    while (find(f, try name.of("dec.ups.{d}.parametrizations.weight.original1", .{out.stages}))) |t| {
        if (out.stages == max_stages or t.n_dims != 3) return wrong("its generator has a form of its own", .{});
        out.reaches[out.stages] = t.shape[2];
        out.stages += 1;
    }
    if (out.stages < 2) return wrong("its generator is not that of HiFi-GAN", .{});
    if (out.pitched) {
        // Each stage hears the tone through a filter twice as long as what
        // is still to come: from those lengths follow the steps.
        var left: [max_stages]u64 = @splat(1);
        for (0..out.stages - 1) |i| {
            const t = find(f, try name.of("dec.noise_convs.{d}.weight", .{i})) orelse return wrong("its generator hears no tone", .{});
            if (t.n_dims != 3 or t.shape[2] % 2 != 0) return wrong("its generator has a form of its own", .{});
            left[i] = t.shape[2] / 2;
        }
        for (1..out.stages) |i| {
            if (left[i] == 0 or left[i - 1] % left[i] != 0) return wrong("its generator has a form of its own", .{});
            out.steps[i] = left[i - 1] / left[i];
        }
        out.steps[0] = for (known) |k| {
            var rest: u64 = 1;
            for (k.steps[1..]) |s| rest *= s;
            if (k.steps.len == out.stages and rest == left[0] and k.reach == out.reaches[0]) break k.steps[0];
        } else return wrong("its generator's steps are not known", .{});
    } else {
        const k = for (&known) |*x| {
            if (x.steps.len == out.stages and x.reach == out.reaches[0] and (rate == 0 or rate == x.rate)) break x;
        } else return wrong("its generator's steps are not known", .{});
        @memcpy(out.steps[0..out.stages], k.steps);
    }
    for (out.steps[0..out.stages], out.reaches[0..out.stages]) |s, r| {
        if (r < s or (r - s) % 2 != 0 or r > 32) return wrong("its generator has a form of its own", .{});
    }
    return out;
}

test "rvc: names of both kinds" {
    const t = std.testing;
    const S = struct {
        var names: Names = .{};
    };
    var used: usize = 0;
    const g = try renamed("dec.ups.0.weight_g", &S.names, &used);
    const v = try renamed("dec.ups.0.weight_v", &S.names, &used);
    try t.expectEqualStrings("dec.ups.0.parametrizations.weight.original0", g);
    try t.expectEqualStrings("dec.ups.0.parametrizations.weight.original1", v);
    try t.expectEqualStrings("dec.ups.0.bias", try renamed("dec.ups.0.bias", &S.names, &used));
    try t.expectEqual(g.len + v.len, used);
}
test "rvc: the makers' settings give a hundredth of a second" {
    for (known) |k| {
        var n: u64 = 1;
        for (k.steps) |s| n *= s;
        try std.testing.expectEqual(@as(u64, k.rate), n * 100);
        // Rate and length of the first filter tell two with as many stages apart.
        for (known) |x| if (x.steps.ptr != k.steps.ptr and x.steps.len == k.steps.len) {
            try std.testing.expect(x.reach != k.reach or x.rate != k.rate);
        };
    }
}
