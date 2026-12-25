//! Shape of a Moonshine Streaming model. Every size below is known at comptime;
//! loading checks each tensor of the file against it.

/// Encoder attention span in 20 ms steps: `left` counts the step itself,
/// `right` is exclusive, as in the published config (16, 4 sees 15 back, 3 ahead).
pub const Window = struct { left: usize, right: usize };

pub const Config = struct {
    hidden: usize,
    heads: usize,
    feed_forward: usize,
    encoder_layers: usize,
    decoder_layers: usize,
    vocabulary: usize,
    /// Rows of the learned position table: the longest audio, in 20 ms steps.
    positions: usize,
    /// Leading part of each head that rotary positions turn.
    rotary: usize,
    rope_theta: f64 = 10000,
    windows: []const Window,
    /// Samples of one 5 ms frame; four frames make one step.
    frame: usize = 80,
    kernel: usize = 5,
    sample_rate: usize = 16000,
    bos: u32 = 1,
    eos: u32 = 2,
    /// The reference stops a transcript at this many tokens per second.
    tokens_per_second: f64 = 6.5,

    pub fn headSize(comptime self: Config) usize {
        return self.hidden / self.heads;
    }
    pub fn step(comptime self: Config) usize {
        return self.frame * 4;
    }
    /// Steps an output waits for because of the layers that look ahead.
    pub fn lookahead(comptime self: Config) usize {
        var sum: usize = 0;
        for (self.windows) |window| sum += window.right -| 1;
        return sum;
    }
    pub fn check(comptime self: Config) void {
        if (self.hidden % self.heads != 0 or self.hidden % 32 != 0 or self.feed_forward % 32 != 0 or
            self.headSize() % 8 != 0 or self.frame % 16 != 0 or self.rotary % 2 != 0 or
            self.rotary > self.headSize() or self.windows.len != self.encoder_layers or
            self.encoder_layers > 99 or self.decoder_layers > 99)
            @compileError("unsupported Moonshine shape");
        for (self.windows) |window| if (window.left == 0) @compileError("a window must hold its own step");
    }
};

/// moonshine-ai/moonshine-streaming-tiny (config.json, revision f8e9dfd8).
pub const tiny = Config{
    .hidden = 320,
    .heads = 8,
    .feed_forward = 1280,
    .encoder_layers = 6,
    .decoder_layers = 6,
    .vocabulary = 32768,
    .positions = 4096,
    .rotary = 32,
    .windows = &.{
        .{ .left = 16, .right = 4 }, .{ .left = 16, .right = 4 },
        .{ .left = 16, .right = 0 }, .{ .left = 16, .right = 0 },
        .{ .left = 16, .right = 4 }, .{ .left = 16, .right = 4 },
    },
};
