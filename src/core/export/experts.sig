//! Leaving experts out of a model made of experts: how many stay, which, and
//! the report that says so. How much each matters is measured by
//! src/decoder/experts.sig; the cut itself is in export_job.sig.
const std = @import("std");
const pull = @import("json_pull");
const json = @import("json_view.sig");
const storage = @import("storage.sig");

pub const Error = error{ExpertReport} || storage.Error;

/// The kinds of models whose experts can go: each layer has one router and
/// three matrices with all of its experts, one after the other.
pub const families = [_][]const u8{ "llama", "qwen2moe", "qwen3moe", "granitemoe" };
pub fn knows(architecture: []const u8) bool {
    return for (families) |f| {
        if (std.mem.eql(u8, f, architecture)) break true;
    } else false;
}

/// How many experts stay in a layer when so many of 100 go. As in the
/// authors' program, a part of an expert is not taken. Null: nothing would
/// go, or a token would no longer find as many experts as it is sent to.
pub fn staying(all: usize, used: usize, percent: usize) ?usize {
    if (percent >= 100) return null;
    const gone = all * percent / 100;
    return if (gone == 0 or all - gone < used) null else all - gone;
}

/// The experts with the highest scores, in their old order. Of two that are
/// alike the one with more tokens stays, then the first.
pub fn choose(scores: []const f64, tokens: []const u64, out: []u32) void {
    var n: usize = 0;
    for (scores, tokens, 0..) |s, t, i| {
        var ahead: usize = 0;
        for (scores, tokens, 0..) |s2, t2, k| {
            const before = if (s2 != s) s2 > s else if (t2 != t) t2 > t else k < i;
            ahead += @intFromBool(before);
        }
        if (ahead >= out.len) continue;
        out[n] = @intCast(i);
        n += 1;
    }
    std.debug.assert(n == out.len);
}

const Part = enum { router, experts };
/// What a tensor has to do with the experts of its layer.
pub fn partOf(name: []const u8) ?Part {
    if (!std.mem.startsWith(u8, name, "blk.")) return null;
    const at = std.mem.indexOfScalarPos(u8, name, 4, '.') orelse return null;
    const end = name[at + 1 ..];
    if (std.mem.eql(u8, end, "ffn_gate_inp.weight")) return .router;
    return for ([_][]const u8{ "ffn_gate_exps.weight", "ffn_up_exps.weight", "ffn_down_exps.weight" }) |x| {
        if (std.mem.eql(u8, end, x)) break .experts;
    } else null;
}
/// The same for a tensor of an importance matrix, which has the sums and
/// counts of what goes into each weight. All experts get the same from the
/// router's side, so that has one row and stays.
pub fn partOfMatrix(name: []const u8) ?Part {
    for ([_][]const u8{ ".in_sum2", ".counts", ".in_max" }) |end| {
        if (!std.mem.endsWith(u8, name, end)) continue;
        const part = partOf(name[0 .. name.len - end.len]) orelse return null;
        return if (part == .experts) part else null;
    }
    return null;
}

/// What the scores were measured with: the same again gives the same.
pub const Made = struct {
    model: []const u8 = "",
    /// Of all of its files.
    bytes: u64 = 0,
    /// The file of texts; empty when the model wrote them itself.
    from: []const u8 = "",
    from_bytes: u64 = 0,
    samples: u32 = 0,
    /// The most tokens of a sample.
    length: u32 = 0,
    seed: u32 = 0,

    pub fn same(a: *const Made, b: *const Made) bool {
        return std.mem.eql(u8, a.model, b.model) and std.mem.eql(u8, a.from, b.from) and a.bytes == b.bytes and a.from_bytes == b.from_bytes and a.samples == b.samples and a.length == b.length and a.seed == b.seed;
    }
};
pub const Layer = struct {
    layer: u32,
    kept: []u32,
    /// Of every expert.
    scores: []f64,
    tokens: []u64,
};
pub const Report = struct {
    made: Made = .{},
    experts: u32,
    used: u32,
    stay: u32,
    /// Those that have experts, in order.
    layers: []Layer,

    pub fn of(r: *const Report, layer: i64) ?*const Layer {
        return for (r.layers) |*l| {
            if (l.layer == layer) break l;
        } else null;
    }
    pub fn write(r: *const Report, space: *storage.Storage) Error![]const u8 {
        var w = pull.Writer.init(try space.take(u8, 16384 + r.layers.len * (200 + @as(usize, r.experts) * 80)));
        w.beginObject();
        w.field("model", r.made.model);
        w.key("model_bytes");
        w.int(@intCast(r.made.bytes));
        w.field("texts", r.made.from);
        w.key("texts_bytes");
        w.int(@intCast(r.made.from_bytes));
        inline for (.{ .{ "samples", r.made.samples }, .{ "length", r.made.length }, .{ "seed", r.made.seed }, .{ "experts", r.experts }, .{ "used", r.used }, .{ "stay", r.stay } }) |x| {
            w.key(x[0]);
            w.int(x[1]);
        }
        w.key("layers");
        w.beginArray();
        for (r.layers) |*l| {
            w.beginObject();
            w.key("layer");
            w.int(l.layer);
            w.key("kept");
            w.beginArray();
            for (l.kept) |e| w.int(e);
            w.endArray();
            w.key("scores");
            w.beginArray();
            for (l.scores) |s| {
                var b: [64]u8 = undefined;
                w.raw(std.fmt.bufPrint(&b, "{e}", .{s}) catch unreachable);
            }
            w.endArray();
            w.key("tokens");
            w.beginArray();
            for (l.tokens) |t| w.int(@intCast(t));
            w.endArray();
            w.endObject();
        }
        w.endArray();
        w.endObject();
        return if (w.overflow) error.WorkspaceFull else w.bytes();
    }
};

/// Reads a report and makes sure that it can be followed.
pub fn read(text: []const u8, space: *storage.Storage) Error!Report {
    const v = json.Value.parse(text) orelse return error.ExpertReport;
    var r: Report = .{
        .made = .{
            .model = try word(v, "model", space),
            .bytes = try number(v, "model_bytes"),
            .from = try word(v, "texts", space),
            .from_bytes = try number(v, "texts_bytes"),
            .samples = try small(v, "samples"),
            .length = try small(v, "length"),
            .seed = try small(v, "seed"),
        },
        .experts = try small(v, "experts"),
        .used = try small(v, "used"),
        .stay = try small(v, "stay"),
        .layers = &.{},
    };
    if (r.stay == 0 or r.stay > r.experts or r.experts > 4096) return error.ExpertReport;
    const list = v.get("layers") orelse return error.ExpertReport;
    r.layers = try space.take(Layer, list.count());
    var it = list.items();
    for (r.layers, 0..) |*l, i| {
        const x = it.next() orelse return error.ExpertReport;
        l.* = .{ .layer = try small(x, "layer"), .kept = try space.take(u32, r.stay), .scores = try space.take(f64, r.experts), .tokens = try space.take(u64, r.experts) };
        if (i > 0 and l.layer <= r.layers[i - 1].layer) return error.ExpertReport;
        try whole(x, "kept", u32, l.kept);
        try whole(x, "tokens", u64, l.tokens);
        for (l.kept, 0..) |e, k| if (e >= r.experts or (k > 0 and e <= l.kept[k - 1])) return error.ExpertReport;
        var scores = (x.get("scores") orelse return error.ExpertReport).items();
        for (l.scores) |*s| {
            s.* = (scores.next() orelse return error.ExpertReport).float() orelse return error.ExpertReport;
            if (!std.math.isFinite(s.*)) return error.ExpertReport;
        }
        if (scores.next() != null) return error.ExpertReport;
    }
    return r;
}
fn whole(v: json.Value, name: []const u8, comptime T: type, out: []T) error{ExpertReport}!void {
    var it = (v.get(name) orelse return error.ExpertReport).items();
    for (out) |*x| x.* = std.math.cast(T, (it.next() orelse return error.ExpertReport).int() orelse return error.ExpertReport) orelse return error.ExpertReport;
    if (it.next() != null) return error.ExpertReport;
}
fn number(v: json.Value, name: []const u8) error{ExpertReport}!u64 {
    const x = v.get(name) orelse return error.ExpertReport;
    return std.math.cast(u64, x.int() orelse return error.ExpertReport) orelse error.ExpertReport;
}
fn small(v: json.Value, name: []const u8) error{ExpertReport}!u32 {
    return std.math.cast(u32, try number(v, name)) orelse error.ExpertReport;
}
fn word(v: json.Value, name: []const u8, space: *storage.Storage) Error![]const u8 {
    const x = v.get(name) orelse return error.ExpertReport;
    return x.str(space) catch |err| return if (err == error.WorkspaceFull) error.WorkspaceFull else error.ExpertReport;
}

test "experts: how many stay" {
    const t = std.testing;
    try t.expectEqual(@as(?usize, 48), staying(64, 8, 25));
    try t.expectEqual(@as(?usize, 24), staying(32, 8, 25));
    try t.expectEqual(@as(?usize, 16), staying(32, 8, 50));
    // Half of an expert stays.
    try t.expectEqual(@as(?usize, 46), staying(61, 8, 25));
    // Eight for each token are not there any more, or nothing would go.
    try t.expectEqual(@as(?usize, null), staying(8, 8, 25));
    try t.expectEqual(@as(?usize, 8), staying(16, 8, 50));
    try t.expectEqual(@as(?usize, null), staying(3, 1, 25));
    try t.expectEqual(@as(?usize, null), staying(8, 1, 100));
}
test "experts: 48 of 64 by made-up scores" {
    var scores: [64]f64 = undefined;
    var tokens: [64]u64 = @splat(10);
    // 7 and 64 have no common divisor: every number from 0 to 63 once.
    for (&scores, 0..) |*s, i| s.* = @floatFromInt((i * 7) % 64);
    var kept: [48]u32 = undefined;
    choose(&scores, &tokens, &kept);
    for (kept, 0..) |e, i| {
        try std.testing.expect((e * 7) % 64 >= 16);
        if (i > 0) try std.testing.expect(e > kept[i - 1]);
    }
    // All alike but one that had more tokens.
    scores = @splat(1);
    tokens[63] = 11;
    choose(&scores, &tokens, &kept);
    try std.testing.expect(kept[0] == 0 and kept[46] == 46 and kept[47] == 63);
}
test "experts: tensors of a layer" {
    const t = std.testing;
    try t.expect(partOf("blk.3.ffn_gate_inp.weight").? == .router);
    try t.expect(partOf("blk.13.ffn_down_exps.weight").? == .experts);
    for ([_][]const u8{ "blk.3.ffn_gate_inp_shexp.weight", "blk.3.ffn_gate.weight", "blk.3.ffn_up_shexp.weight", "output.weight", "ffn_gate_inp.weight" }) |x| try t.expect(partOf(x) == null);
    try t.expect(partOfMatrix("blk.3.ffn_up_exps.weight.in_sum2").? == .experts and partOfMatrix("blk.3.ffn_up_exps.weight.counts").? == .experts);
    for ([_][]const u8{ "blk.3.ffn_gate_inp.weight.in_sum2", "blk.3.ffn_up_exps.weight", "blk.3.ffn_up.weight.counts", ".counts" }) |x| try t.expect(partOfMatrix(x) == null);
}
test "experts: a report comes back, a wrong one is refused" {
    const t = std.testing;
    var bytes: [128 << 10]u8 = undefined;
    var space = storage.Storage.init(&bytes);
    var kept = [_]u32{ 0, 2 };
    var scores = [_]f64{ 1.25, 1e-9, 0.1 };
    var tokens = [_]u64{ 5, 0, 1 << 40 };
    var layers = [_]Layer{.{ .layer = 4, .kept = &kept, .scores = &scores, .tokens = &tokens }};
    var r: Report = .{ .made = .{ .model = "a \"b\".gguf", .bytes = 1 << 40, .from = "C:\\x.jsonl", .samples = 128, .length = 256 }, .experts = 3, .used = 1, .stay = 2, .layers = &layers };
    const back = try read(try r.write(&space), &space);
    try t.expect(back.made.same(&r.made) and back.used == 1 and back.of(3) == null);
    const l = back.of(4).?;
    try t.expectEqualSlices(u32, &kept, l.kept);
    try t.expectEqualSlices(f64, &scores, l.scores);
    try t.expectEqualSlices(u64, &tokens, l.tokens);
    kept = .{ 2, 0 };
    try t.expectError(error.ExpertReport, read(try r.write(&space), &space));
    kept = .{ 0, 3 };
    try t.expectError(error.ExpertReport, read(try r.write(&space), &space));
    kept = .{ 0, 2 };
    r.stay = 1;
    try t.expectError(error.ExpertReport, read(try r.write(&space), &space));
    try t.expectError(error.ExpertReport, read("{}", &space));
}
