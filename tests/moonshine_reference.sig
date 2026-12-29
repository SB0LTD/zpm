//! Comparison with tensors of the transformers implementation, shared by the
//! two Moonshine contracts. A model cut after n layers still ends in the final
//! norm, so running every n checks each layer's output without probes inside.
const ms = @import("moonshine");

pub fn Reference(comptime cfg: ms.Config, comptime step_stride: usize, comptime word_stride: usize) type {
    return struct {
        pub var memory: [ms.Engine(cfg).stateBytes(2)]u8 align(64) = undefined;
        const Rows = struct {
            values: [2 * 50 * cfg.hidden]f32 = undefined,
            len: usize = 0,
            pub fn steps(self: *Rows, more: []const f32) void {
                @memcpy(self.values[self.len..][0..more.len], more);
                self.len += more.len;
            }
        };
        var rows: Rows = .{};
        pub var checked: usize = 0;

        /// Largest error over all layers, relative to each layer's largest value.
        pub fn compare(file: []const u8, pcm: []const f32, forced: []const u32, reference: []align(1) const f32) !f32 {
            var rest = reference;
            var worst: f32 = 0;
            const steps = (pcm.len + 319) / 320;
            inline for (0..cfg.encoder_layers + 1) |n| {
                comptime var cut = cfg;
                cut.encoder_layers = n;
                cut.decoder_layers = 0;
                cut.windows = cfg.windows[0..n];
                const weights = try ms.WeightsOf(cut).fromSafetensors(file);
                var engine = try ms.Engine(cut).init(&weights, null, &memory, .{ .max_seconds = 2 });
                rows.len = 0;
                engine.state.encoder.feed(&weights, .{}, pcm, &rows);
                engine.state.encoder.finish(&weights, .{}, &rows);
                if (rows.len != steps * cfg.hidden) return error.WrongStepCount;
                const kept = (steps + step_stride - 1) / step_stride;
                var actual: [100 * cfg.hidden]f32 = undefined;
                for (0..kept) |i| @memcpy(actual[i * cfg.hidden ..][0..cfg.hidden], rows.values[i * step_stride * cfg.hidden ..][0..cfg.hidden]);
                worst = @max(worst, difference(actual[0 .. kept * cfg.hidden], rest[0 .. kept * cfg.hidden]));
                rest = rest[kept * cfg.hidden ..];
            }
            // `rows` now holds the full encoder's output.
            inline for (0..cfg.decoder_layers + 1) |n| {
                comptime var cut = cfg;
                cut.encoder_layers = 0;
                cut.windows = &.{};
                cut.decoder_layers = n;
                const weights = try ms.WeightsOf(cut).fromSafetensors(file);
                var engine = try ms.Engine(cut).init(&weights, null, &memory, .{ .max_seconds = 2 });
                engine.state.decoder.append(&weights, .{}, rows.values[0..rows.len]);
                for (0..forced.len + 1) |i| {
                    const token = if (i == 0) cfg.bos else forced[i - 1];
                    const logits = engine.state.decoder.forward(&weights, .{}, &.{token}, i);
                    const kept = cfg.vocabulary / word_stride;
                    var actual: [kept]f32 = undefined;
                    for (&actual, 0..) |*x, w| x.* = logits[w * word_stride];
                    worst = @max(worst, difference(&actual, rest[0..kept]));
                    rest = rest[kept..];
                }
            }
            if (rest.len != 0) return error.ReferenceNotUsedUp;
            return worst;
        }

        fn difference(actual: []const f32, expected: []align(1) const f32) f32 {
            var most: f32 = 0;
            var error_: f32 = 0;
            for (actual, expected) |a, e| {
                most = @max(most, @abs(e));
                // NaN must not pass as equal.
                error_ = if (@abs(a - e) <= 1e9) @max(error_, @abs(a - e)) else 1e9;
            }
            checked += actual.len;
            return error_ / most;
        }
    };
}

/// Runs ranges out of order and in uneven parts, as a thread pool may.
pub const Shuffled = struct {
    var calls: usize = 0;
    var context: u8 = 0;
    pub fn parallel() ms.Parallel {
        return .{ .context = &context, .dispatch = &dispatch };
    }
    fn dispatch(_: *anyopaque, task: *const ms.Task) void {
        calls += 1;
        const a = task.count / 5;
        const b = task.count / 2;
        task.execute(task.context, b, task.count);
        if (a > 0) task.execute(task.context, 0, a);
        if (b > a) task.execute(task.context, a, b);
    }
    pub fn used() bool {
        return calls > 0;
    }
};

pub fn samples(bytes: []const u8, output: []f32) []f32 {
    const n = bytes.len / 2;
    for (output[0..n], 0..) |*to, i| {
        const x: i16 = @bitCast(@as(u16, bytes[2 * i]) | (@as(u16, bytes[2 * i + 1]) << 8));
        to.* = @as(f32, @floatFromInt(x)) / 32768;
    }
    return output[0..n];
}
pub fn sameWords(a: []const u32, b: []align(1) const u32) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}
pub fn view(comptime T: type, bytes: []const u8) []align(1) const T {
    return @ptrCast(@alignCast(bytes));
}
