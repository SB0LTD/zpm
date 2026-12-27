//! The 8-bit form of the optimizer's memories, for the processor and the card
//! alike: (code / 127)^4 of a block's scale for the direction, (code / 255)^8
//! for the size.
pub const block = 256;

pub inline fn direction(c: i8) f32 {
    const x = @as(f64, @floatFromInt(c)) / 127;
    return @floatCast(x * x * x * if (c < 0) -x else x);
}
pub inline fn size(c: u8) f32 {
    const x = @as(f64, @floatFromInt(c)) / 255;
    const y = x * x;
    return @floatCast(y * y * y * y);
}
/// The power of two that is `x` or the next one above; 1 for nothing.
pub inline fn above(x: f32) f32 {
    if (!(x > 0)) return 1;
    const b: u32 = @bitCast(x);
    return if (b & 0x7fffff == 0) x else @bitCast((b & 0x7f800000) + 0x800000);
}
/// One of the two codes around `x`, of 0 to 1, by a chance that keeps the
/// mean right.
pub inline fn pick(x: f32, comptime top: comptime_int, comptime value: fn (u32) callconv(.@"inline") f32, chance: u32) u32 {
    var root = @sqrt(@sqrt(x));
    if (top == 255) root = @sqrt(root);
    var c: u32 = @intFromFloat(@min(top, root * top));
    // The root is rounded: find the true neighbour.
    if (c < top and value(c + 1) <= x) c += 1;
    if (c > 0 and value(c) > x) c -= 1;
    if (c == top) return top;
    const share = (x - value(c)) / (value(c + 1) - value(c));
    return c + @intFromBool(@as(f64, @floatFromInt(chance)) * 0x1p-32 < share);
}
