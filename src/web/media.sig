//! Pixels that belong to an element: a picture, a canvas, a drawing.
const v = @import("vector");

pub const Media = struct {
    kind: enum { picture, canvas, drawing, sound } = .picture,
    state: enum { loading, ready, broken } = .loading,
    w: u32 = 0,
    h: u32 = 0,
    /// The size it has in the page.
    nat_w: f32 = 0,
    nat_h: f32 = 0,
    /// Pictures: straight red, green, blue, alpha. Canvases: premultiplied
    /// blue, green, red, alpha.
    px: []u8 = &.{},
    /// Smaller versions for showing it small: half, a quarter, …
    halves: [6]?[]u8 = @splat(null),
    /// Text of an SVG picture; it is drawn at the size it is shown.
    svg: []const u8 = "",
    drawn_w: u32 = 0,
    drawn_h: u32 = 0,
    used: u64 = 0,
    /// Of a picture that moves; its next frame waits until this one was seen.
    movie: ?*@import("gif.sig").Movie = null,
    seen: bool = false,
    /// What the strip of an <audio controls> shows: whether it plays, where,
    /// how many seconds it has, how loud.
    plays: bool = false,
    at: f32 = 0,
    long: f32 = 0,
    loud: f32 = 1,
};
