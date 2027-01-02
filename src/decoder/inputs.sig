//! What goes into the matrices of a model while it reads a text: for every
//! number of a token's row the sum of its squares, which is how much a column
//! of the matrix mattered (an importance matrix), and the largest number,
//! which files in 8 and 4 bits need for their input scales.
//!
//! The names and the sums are those of llama.cpp's importance matrices
//! (tools/imatrix, MIT License, Copyright (c) 2023-2026 The ggml authors):
//! NAME.in_sum2 with a row for each expert, and NAME.counts, how many tokens
//! each saw. `NAME.in_max`, the largest of each, is our own; other programs
//! pass over it.
const std = @import("std");
const exported = @import("model_export");
const model = @import("model.sig");
const Storage = exported.Storage;

pub const Part = enum {
    /// Queries, keys and values.
    attention,
    /// What attention gave, all heads side by side.
    heads,
    /// The forward part of a plain layer, or each expert's own.
    forward,
    down,
    /// The router and the expert that all share.
    all,
    shared_down,
};
const parts = std.enums.values(Part).len;

pub const Inputs = struct {
    m: *const model.Model,
    /// The longest row of all.
    wide: usize,
    /// Experts of a layer, or 1.
    each: usize,
    /// By layer, part and expert; the sums also by place in the row.
    sums: []f64,
    counts: []u64,
    most: []f32,

    pub fn init(m: *const model.Model, space: *Storage) error{WorkspaceFull}!Inputs {
        var wide = @max(m.width, m.heads * m.head, m.inner);
        for (m.layers) |*l| wide = @max(wide, l.o.in, l.down.in, l.shared_down.in);
        const each = @max(1, m.experts);
        // Only the forward part is there for each expert.
        const places = m.layers.len * (parts + 2 * (each - 1));
        const s: Inputs = .{ .m = m, .wide = wide, .each = each, .sums = try space.take(f64, places * wide), .counts = try space.take(u64, places), .most = try space.take(f32, places) };
        @memset(s.sums, 0);
        @memset(s.counts, 0);
        @memset(s.most, 0);
        return s;
    }
    fn place(s: *const Inputs, layer: usize, part: Part, expert: usize) usize {
        const first = layer * (parts + 2 * (s.each - 1));
        return first + switch (part) {
            .attention => @as(usize, 0),
            .heads => 1,
            .all => 2,
            .shared_down => 3,
            .forward => 4 + expert,
            .down => 4 + s.each + expert,
        };
    }
    /// `x`: a row for each token.
    pub fn add(s: *Inputs, layer: usize, part: Part, expert: usize, count: usize, x: []const f32) void {
        const at = s.place(layer, part, expert);
        const cols = x.len / count;
        const sums = s.sums[at * s.wide ..][0..cols];
        var most = s.most[at];
        for (0..count) |i| for (sums, x[i * cols ..][0..cols]) |*sum, v| {
            sum.* += @as(f64, v) * v;
            most = @max(most, @abs(v));
        };
        s.most[at] = most;
        s.counts[at] += count;
    }

    const Name = struct { []const u8, Part };
    const plain = [_]Name{ .{ "ffn_gate", .forward }, .{ "ffn_up", .forward }, .{ "ffn_down", .down } };
    const crowd = [_]Name{ .{ "ffn_gate_inp", .all }, .{ "ffn_gate_exps", .forward }, .{ "ffn_up_exps", .forward }, .{ "ffn_down_exps", .down } };
    const common = [_]Name{ .{ "ffn_gate_shexp", .all }, .{ "ffn_up_shexp", .all }, .{ "ffn_down_shexp", .shared_down }, .{ "ffn_gate_inp_shexp", .all } };
    const apart = [_]Name{ .{ "attn_q", .attention }, .{ "attn_k", .attention }, .{ "attn_v", .attention }, .{ "attn_output", .heads } };
    const stateful = [_]Name{ .{ "attn_qkv", .attention }, .{ "attn_gate", .attention }, .{ "ssm_alpha", .attention }, .{ "ssm_beta", .attention }, .{ "ssm_out", .heads } };
    const joined = [_]Name{ .{ "attn_qkv", .attention }, .{ "attn_output", .heads } };

    /// The file, as GGUF. `chunks`: how many samples there were.
    pub fn write(s: *const Inputs, texts: []const u8, chunks: u32, length: u32, space: *Storage) (exported.gguf.WriteError || error{ WorkspaceFull, BrokenNumbers })![]const u8 {
        const Entry = struct { layer: usize, name: []const u8, part: Part, cols: usize, experts: usize };
        const list = try space.take(Entry, s.m.layers.len * 14);
        var n: usize = 0;
        for (s.m.layers, 0..) |*l, i| {
            const attention: []const Name = if (s.m.carries(i)) &stateful else if (s.m.family.joined) &joined else &apart;
            const forward: []const Name = if (l.router.out > 0) &crowd else if (s.m.family.joined_gate) plain[1..] else &plain;
            const shared: []const Name = if (l.shared_router.out > 0) &common else &.{};
            for ([_][]const Name{ attention, forward, shared }) |some| for (some) |name| {
                // A tensor that no token ever went into has nothing to say.
                const own = l.router.out > 0 and (name[1] == .forward or name[1] == .down);
                list[n] = .{ .layer = i, .name = try space.print("blk.{d}.{s}.weight", .{ i, name[0] }), .part = name[1], .experts = if (own) s.each else 1, .cols = switch (name[1]) {
                    .attention, .forward, .all => s.m.width,
                    .heads => l.o.in,
                    .down => l.down.in,
                    .shared_down => l.shared_down.in,
                } };
                n += 1;
            };
        }
        var bytes: u64 = 0;
        for (list[0..n]) |*e| bytes += 3 * 32 + 4 * (e.experts * (e.cols + 2));
        const room = try space.take(u8, std.math.cast(usize, bytes + 4096 + n * 3 * 160 + texts.len) orelse return error.WorkspaceFull);
        var b = exported.gguf.Builder.init(room);
        b.string("general.type", "imatrix");
        b.array("imatrix.datasets", .string, 1);
        b.text(if (texts.len > 0) texts else "written by the model itself");
        b.number("imatrix.chunk_count", u32, chunks);
        b.number("imatrix.chunk_size", u32, length);
        const Kind = enum { in_sum2, counts, in_max };
        const kinds = [_]Kind{ .in_sum2, .counts, .in_max };
        var at: u64 = 0;
        for (list[0..n]) |*e| for (kinds) |kind| {
            const cols: u64 = if (kind == .in_sum2) e.cols else 1;
            b.tensor(&.{ .name = try space.print("{s}.{s}", .{ e.name, @tagName(kind) }), .n_dims = 2, .dims = .{ cols, e.experts, 1, 1 }, .type = .f32, .offset = at });
            at = std.mem.alignForward(u64, at + 4 * cols * e.experts, b.alignment);
        };
        const head = try b.finish();
        const all = room[0..std.math.cast(usize, head.len + at) orelse return error.WorkspaceFull];
        @memset(all[head.len..], 0);
        var to: usize = head.len;
        for (list[0..n]) |*e| for (kinds) |kind| {
            for (0..e.experts) |expert| {
                const from = s.place(e.layer, e.part, expert);
                const cols = if (kind == .in_sum2) e.cols else 1;
                for (0..cols) |c| {
                    const x: f32 = switch (kind) {
                        .in_sum2 => @floatCast(s.sums[from * s.wide + c]),
                        .counts => @floatFromInt(s.counts[from]),
                        .in_max => s.most[from],
                    };
                    if (!std.math.isFinite(x)) return error.BrokenNumbers;
                    std.mem.writeInt(u32, all[to..][0..4], @bitCast(x), .little);
                    to += 4;
                }
            }
            to = head.len + std.mem.alignForward(usize, to - head.len, b.alignment);
        };
        return all;
    }
};
