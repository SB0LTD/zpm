//! How much each expert of a model made of experts matters, as REAP has it
//! (Lasby and others, "REAP the Experts: Why Pruning Prevails for One-Shot
//! MoE Compression", arXiv 2510.13999v3, equation 9). For expert j of a layer:
//!
//!   S(j) = 1 / |X(j)| * sum over x in X(j) of g(j, x) * || f(j, x) ||
//!
//! X(j) are the tokens that the router sends to j, f(j, x) is what j answers
//! to x before its share is taken, || || the root of the sum of squares, and
//! g(j, x) the share itself. It is a mean over the tokens that j saw, so an
//! expert for a rare matter is not lost only because it is rare.
//!
//! The shares: the paper has those of a token's experts make 1. The authors'
//! program took the shares of all experts until 2026-03-11 and since then has
//! them make 1 over the chosen ones, in models that do so themselves (the
//! README of github.com/CerebrasResearch/reap; `renormalize_router_weights`).
//! That is the number which the forward pass multiplies with, so it is taken
//! from there. For Qwen2-MoE, whose shares of all experts make 1, it is that
//! smaller number, as in their program.
//!
//! An expert that saw no token has 0 and is the first to go.
pub const Scores = struct {
    experts: usize,
    /// By layer, then expert.
    sums: []f64,
    tokens: []u64,

    /// `gave`: the expert's answer to one token.
    pub fn add(s: *Scores, layer: usize, expert: usize, share: f32, gave: []const f32) void {
        var square: f64 = 0;
        for (gave) |x| square += @as(f64, x) * x;
        const at = layer * s.experts + expert;
        s.sums[at] += share * @sqrt(square);
        s.tokens[at] += 1;
    }
    pub fn of(s: *const Scores, layer: usize, expert: usize) f64 {
        const at = layer * s.experts + expert;
        return if (s.tokens[at] == 0) 0 else s.sums[at] / @as(f64, @floatFromInt(s.tokens[at]));
    }
};

test "experts: a mean over the tokens an expert saw" {
    const t = @import("std").testing;
    var sums: [4]f64 = @splat(0);
    var tokens: [4]u64 = @splat(0);
    var s: Scores = .{ .experts = 2, .sums = &sums, .tokens = &tokens };
    s.add(1, 0, 0.5, &.{ 3, 4 });
    s.add(1, 0, 0.25, &.{ 0, 2 });
    s.add(1, 1, 1, &.{ 0, 1 });
    try t.expectEqual(@as(f64, (0.5 * 5 + 0.25 * 2) / 2.0), s.of(1, 0));
    try t.expectEqual(@as(f64, 1), s.of(1, 1));
    try t.expectEqual(@as(f64, 0), s.of(0, 1));
}
