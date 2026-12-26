//! Sizes and positions of a picture for Qwen3.5 (Qwen3.5-9B).
//!
//! Sources:
//!   huggingface.co/Qwen/Qwen3.5-9B config.json: vision patch_size 16,
//!     spatial_merge_size 2, num_position_embeddings 2304 (48 x 48);
//!     text rope_parameters mrope_section [11, 11, 10], mrope_interleaved,
//!     rope_theta 1e7, partial_rotary_factor 0.25 of head_dim 256.
//!   the same, preprocessor_config.json: shortest_edge 65536 and
//!     longest_edge 16777216 are numbers of pixels.
//!   transformers 5.3.0 models/qwen2_vl/image_processing_qwen2_vl.py
//!     `smart_resize`; models/qwen3_5/modeling_qwen3_5.py `get_rope_index`,
//!     `get_vision_position_ids`, `apply_interleaved_mrope`.
const std = @import("std");

pub const patch = 16;
pub const merge = 2;
/// A picture token covers this many pixels each way.
pub const cell = patch * merge;
pub const min_pixels = 65536;
pub const max_pixels = 16_777_216;
pub const max_aspect = 200;

pub const Size = struct {
    width: usize,
    height: usize,

    pub fn across(self: Size) usize {
        return self.width / cell;
    }
    pub fn down(self: Size) usize {
        return self.height / cell;
    }
    pub fn tokens(self: Size) usize {
        return self.across() * self.down();
    }
    /// Positions the picture takes in the text (get_rope_index: the next
    /// text starts one past the largest position so far).
    pub fn extent(self: Size) usize {
        return @max(self.across(), self.down());
    }
};

/// The size a picture is resized to: both sides multiples of 32, the pixels
/// between the model's minimum and `most`. Null: too long and thin.
pub fn fit(width: usize, height: usize, most: usize) ?Size {
    if (width == 0 or height == 0) return null;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    if (@max(w, h) / @min(w, h) > max_aspect) return null;
    const f: f64 = cell;
    var tall = halfEven(h / f) * f;
    var wide = halfEven(w / f) * f;
    const top: f64 = @floatFromInt(@min(most, max_pixels));
    if (tall * wide > top) {
        const beta = @sqrt(h * w / top);
        tall = @max(f, @floor(h / beta / f) * f);
        wide = @max(f, @floor(w / beta / f) * f);
    } else if (tall * wide < min_pixels) {
        const beta = @sqrt(min_pixels / (h * w));
        tall = @ceil(h * beta / f) * f;
        wide = @ceil(w * beta / f) * f;
    }
    return .{ .width = @intFromFloat(wide), .height = @intFromFloat(tall) };
}

/// Python's round.
fn halfEven(x: f64) f64 {
    const low = @floor(x);
    const rest = x - low;
    if (rest != 0.5) return @floor(x + 0.5);
    return if (@mod(low, 2) == 0) low else low + 1;
}

/// Time, row and column of picture token `index` when the picture begins at
/// text position `start`.
pub fn position(start: usize, across: usize, index: usize) [3]i32 {
    return .{ @intCast(start), @intCast(start + index / across), @intCast(start + index % across) };
}

/// Which of the three turns pair `pair` of a head's 32 rotated pairs.
/// `apply_interleaved_mrope`: time everywhere, then rows at 1, 4, .. 31 and
/// columns at 2, 5, .. 29, so 11, 11 and 10 of them.
pub fn axis(pair: usize) usize {
    return pair % 3;
}

test "sizes by hand" {
    try std.testing.expectEqual(Size{ .width = 896, .height = 416 }, fit(900, 420, max_pixels).?);
    try std.testing.expectEqual(null, fit(4000, 19, max_pixels));
    // 80 / 32 = 2.5 rounds to the even 2.
    try std.testing.expectEqual(Size{ .width = 1280, .height = 64 }, fit(1280, 80, max_pixels).?);
}
