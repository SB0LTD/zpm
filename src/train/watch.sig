//! Notices when a run goes wrong, and keeps gradients of 16-bit numbers in
//! range. From Forge's train.sig and mixed_precision.sig.
const std = @import("std");

/// What to do with a step.
pub const Verdict = enum {
    fine,
    /// The gradient is not a number: leave the weights as they are.
    skip,
    /// It does not get better by itself.
    stop,
};
pub const Watch = struct {
    /// So many bad steps in a row end the run.
    patience: u32 = 5,
    bad: u32 = 0,
    skipped: u64 = 0,
    /// The loss at the pace of the last steps; a run that began well and is
    /// far above it for long has come apart.
    slow: f64 = 0,
    lowest: f64 = std.math.inf(f64),
    steps: u64 = 0,
    /// A model that works does not lose more than this: words cannot be
    /// guessed worse.
    high: f64 = 50,

    pub fn look(w: *Watch, loss: f64, gradient: f64) Verdict {
        if (!std.math.isFinite(loss) or !std.math.isFinite(gradient)) {
            w.bad += 1;
            w.skipped += 1;
            return if (w.bad >= w.patience) .stop else .skip;
        }
        w.bad = 0;
        w.steps += 1;
        w.slow = if (w.steps == 1) loss else w.slow * 0.9 + loss * 0.1;
        w.lowest = @min(w.lowest, w.slow);
        if (w.steps > 20 and w.slow > w.high and w.slow > 10 * w.lowest) return .stop;
        return .fine;
    }
};

/// The factor on the loss while gradients are 16-bit numbers: halved when
/// one runs over, doubled after many good steps.
pub const Scaler = struct {
    scale: f64 = 65536,
    every: u32 = 2000,
    good: u32 = 0,

    /// True: the step counts. False: do it again with the smaller scale.
    pub fn after(s: *Scaler, over: bool) bool {
        if (over) {
            s.scale = @max(1, s.scale * 0.5);
            s.good = 0;
            return false;
        }
        s.good += 1;
        if (s.good >= s.every) {
            s.scale = @min(0x1p24, s.scale * 2);
            s.good = 0;
        }
        return true;
    }
};

test "watch: a bad step is skipped, many end the run, so does a loss that flies away" {
    const t = std.testing;
    const nan = std.math.nan(f64);
    var w: Watch = .{ .patience = 3 };
    try t.expectEqual(.fine, w.look(2, 1));
    try t.expectEqual(.skip, w.look(nan, 1));
    try t.expectEqual(.skip, w.look(2, std.math.inf(f64)));
    try t.expectEqual(.fine, w.look(2, 1));
    try t.expectEqual(.skip, w.look(nan, 1));
    try t.expectEqual(.skip, w.look(nan, 1));
    try t.expectEqual(.stop, w.look(nan, 1));
    w = .{};
    for (0..30) |_| try t.expectEqual(.fine, w.look(2, 1));
    // One wild step is no reason.
    try t.expectEqual(.fine, w.look(300, 1));
    var ended = false;
    for (0..40) |_| ended = ended or w.look(400, 1) == .stop;
    try t.expect(ended);
}
test "scaler: down at once, up slowly, within limits" {
    var s: Scaler = .{ .every = 3 };
    try std.testing.expect(!s.after(true) and s.scale == 32768);
    for (0..3) |_| try std.testing.expect(s.after(false));
    try std.testing.expectEqual(65536, s.scale);
    for (0..100) |_| _ = s.after(true);
    try std.testing.expectEqual(1, s.scale);
}
