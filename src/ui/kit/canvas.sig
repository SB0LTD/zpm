//! The kit's canvas: drawing calls recorded into a fixed-capacity display
//! list, replayed by a back end (canvas_soft.sig into an RGBA buffer,
//! canvas_gl.sig through OpenGL). Both follow the shading rules written here
//! (see `Kind`), so one list gives one picture.
//!
//! Coordinates are logical pixels from the top left, y down. `scale` (screen
//! DPI times zoom) turns them into device pixels as they are recorded; the
//! list itself holds device pixels only. Colours are straight (not
//! premultiplied) RGBA from 0 to 1, as render/materials has them.
//!
//! Nothing allocates and nothing is dropped quietly: a full list, clip stack
//! or atlas is an error, and `overflowed` stays set until the next `begin`.
//! What lies wholly outside the clip is not recorded.

const std = @import("std");
pub const space = @import("canvas_scene.sig");

/// render/materials' colour: r, g, b, a from 0 to 1, straight alpha.
pub const Color = [4]f32;
pub const Vec2 = struct { x: f32, y: f32 };

pub const Error = error{
    /// The list holds no more commands, glyphs, points or clips.
    ListFull,
    /// Clips or alphas nested deeper than MAX_NEST.
    TooDeep,
    /// popClip or popAlpha without its push, or a push left open at `end`.
    Unbalanced,
    /// An image handle that is not registered (any more).
    BadImage,
    /// No free image slot, or pixels that do not match the size.
    ImagesFull,
    BadPixels,
    /// More glyphs in one frame than the atlas holds.
    AtlasFull,
};

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn init(x: f32, y: f32, w: f32, h: f32) Rect {
        return .{ .x = x, .y = y, .w = w, .h = h };
    }
    pub fn right(r: Rect) f32 {
        return r.x + r.w;
    }
    pub fn bottom(r: Rect) f32 {
        return r.y + r.h;
    }
    pub fn contains(r: Rect, x: f32, y: f32) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }
    /// The common part; w or h is 0 when there is none.
    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }
    /// Shrunk by `d` on every side (grown when negative).
    pub fn inset(r: Rect, d: f32) Rect {
        return .{ .x = r.x + d, .y = r.y + d, .w = @max(0, r.w - 2 * d), .h = @max(0, r.h - 2 * d) };
    }
};

/// Corner radii: top left, top right, bottom right, bottom left.
pub const Radii = [4]f32;

pub fn same(r: f32) Radii {
    return .{ r, r, r, r };
}

pub fn withAlpha(c: Color, a: f32) Color {
    return .{ c[0], c[1], c[2], a };
}

/// 0xRRGGBB, opaque.
pub fn rgb(hex: u24) Color {
    return .{
        @as(f32, @floatFromInt(hex >> 16)) / 255,
        @as(f32, @floatFromInt((hex >> 8) & 0xFF)) / 255,
        @as(f32, @floatFromInt(hex & 0xFF)) / 255,
        1,
    };
}

pub fn mix(a: Color, b: Color, t: f32) Color {
    const k = std.math.clamp(t, 0, 1);
    var out: Color = undefined;
    for (&out, a, b) |*o, x, y| o.* = x + (y - x) * k;
    return out;
}

/// WCAG contrast ratio of `fg` over `bg` (both taken as opaque).
pub fn contrast(fg: Color, bg: Color) f32 {
    const a = luminance(fg);
    const b = luminance(bg);
    return (@max(a, b) + 0.05) / (@min(a, b) + 0.05);
}

fn luminance(c: Color) f32 {
    var l: [3]f32 = undefined;
    for (&l, c[0..3]) |*o, v| o.* = if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
    return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2];
}

// ── Commands ────────────────────────────────────────────────────────────────

/// What a command draws. In the rules, p is a pixel centre, `d` the signed
/// distance from p to the command's rounded box (negative inside), and
/// "cover" how much of the pixel the box covers:
///   cover(box, radii) = overlap of the pixel with the plain box, and with
///   rounded corners at most clamp(0.5 - d, 0, 1).
/// Colours are mixed and blended premultiplied: out = src + dst * (1 - a).
pub const Kind = enum(u8) {
    /// cover(box, radii) in c0, or a gradient c0 -> c1 along `axis`
    /// (x0, y0, x1, y1) when `gradient` is set.
    fill = 0,
    /// cover(box, radii) - cover(box shrunk by `width`): a line inside the box.
    outline = 1,
    /// Outside the rounded box `axis` (x0, y0, x1, y1; radius `width`) only:
    /// s(0.5 - d / (2 * soft)), s(t) = t * t * (3 - 2 * t), t in 0..1.
    shadow = 2,
    /// Outside the box: clamp(1 - d / soft, 0, 1) squared.
    glow = 3,
    /// c0 at the box's centre to c1 at the ellipse it bounds: s(length).
    radial = 4,
    /// One segment per point pair of `points[first..][0..count]`, round ends
    /// and joins, `width` thick; a pixel belongs to the nearest of a segment
    /// and its two neighbours, so a translucent joint is drawn once.
    polyline = 5,
    /// The triangle points[first..][0..3].
    triangle = 6,
    /// `image`, its part `axis` (u0, v0, u1, v1 from 0 to 1) over the box,
    /// bilinear, times c0, within cover(box, radii).
    image = 7,
    /// glyphs[first..][0..count]: masks in c0, colour glyphs with c0's alpha.
    glyphs = 8,
    /// scenes[first], drawn into the box as a picture of its own that hides
    /// what is under it, within cover(box, radii). See canvas_scene.sig.
    scene = 9,
};

pub const Cmd = struct {
    kind: Kind,
    gradient: bool = false,
    /// Multiplies everything the command draws.
    alpha: f32,
    /// Index into the list's clips.
    clip: u16,
    /// Device pixels.
    box: Rect = .{},
    radii: Radii = .{ 0, 0, 0, 0 },
    width: f32 = 0,
    soft: f32 = 0,
    c0: Color = .{ 0, 0, 0, 0 },
    c1: Color = .{ 0, 0, 0, 0 },
    axis: [4]f32 = .{ 0, 0, 0, 0 },
    image: ImageId = .none,
    first: u32 = 0,
    count: u32 = 0,
    /// What it moves with when the list is turned round (0: turned itself).
    island: u16 = 0,
};

/// A clip as commands refer to it: whole device pixels, and the innermost
/// rounded box (radius 0: none).
pub const Clip = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
    round: Rect = .{},
    radius: f32 = 0,
    island: u16 = 0,

    pub fn empty(c: Clip) bool {
        return c.x1 <= c.x0 or c.y1 <= c.y0;
    }
};

/// A cached glyph on whole device pixels: a w x h part of an atlas page at
/// (u, v). `gen` is the page's generation when it was recorded.
pub const Glyph = struct {
    x: i32,
    y: i32,
    u: u16,
    v: u16,
    w: u16,
    h: u16,
    gen: u32,
    page: u8,
    color: bool,
};

pub const MAX_NEST = 48;
/// Coordinates are kept inside this range, so no size overflows a pixel index.
const LIMIT: f32 = 1_000_000;

/// The arrays a list records into. `Storage(.{})` is what one window needs;
/// keep it in static storage.
pub const Caps = struct { cmds: usize = 16384, glyphs: usize = 65536, points: usize = 32768, clips: usize = 2048, islands: usize = 4096, beams: usize = 20480, scenes: usize = 4 };

pub fn Storage(comptime caps: Caps) type {
    return struct {
        cmds: [caps.cmds]Cmd = undefined,
        glyphs: [caps.glyphs]Glyph = undefined,
        points: [caps.points]Vec2 = undefined,
        clips: [caps.clips]Clip = undefined,
        islands: [caps.islands][2]f32 = undefined,
        beams: [caps.beams]space.Beam = undefined,
        scenes: [caps.scenes]space.Scene = undefined,

        /// A list over this storage; call `begin` on it before drawing.
        pub fn list(s: *@This()) List {
            return .{ .cmds = &s.cmds, .glyphs = &s.glyphs, .points = &s.points, .clips = &s.clips, .islands = &s.islands, .beams = &s.beams, .scenes = &s.scenes };
        }
    };
}

pub const List = struct {
    cmds: []Cmd,
    glyphs: []Glyph,
    points: []Vec2,
    clips: []Clip,
    /// From where to where each island reaches, in device pixels.
    islands: [][2]f32 = &.{},
    n_islands: usize = 0,
    beams: []space.Beam = &.{},
    scenes: []space.Scene = &.{},
    n_beams: usize = 0,
    n_scenes: usize = 0,
    /// The one that is drawn on now; 0: none.
    island: u16 = 0,
    /// It will be turned round (left to right) when it is finished: for
    /// interfaces in Arabic, Hebrew and Persian.
    mirror: bool = false,
    n_cmds: usize = 0,
    n_glyphs: usize = 0,
    n_points: usize = 0,
    n_clips: usize = 0,
    /// Device pixels per logical pixel.
    scale: f32 = 1,
    /// The target, in device pixels.
    width: u32 = 0,
    height: u32 = 0,
    /// Boxes and outlines go on whole device pixels (sharp edges). Switch it
    /// off while something moves slowly.
    snap: bool = true,
    /// Something did not fit since `begin`.
    overflowed: bool = false,
    alpha: f32 = 1,
    clip_stack: [MAX_NEST]u16 = undefined,
    clip_depth: usize = 0,
    alpha_stack: [MAX_NEST]f32 = undefined,
    alpha_depth: usize = 0,

    /// Start a frame of `w` x `h` device pixels at `scale`.
    pub fn begin(l: *List, w: u32, h: u32, scale: f32) Error!void {
        l.n_cmds = 0;
        l.n_glyphs = 0;
        l.n_points = 0;
        l.n_clips = 0;
        l.n_beams = 0;
        l.n_scenes = 0;
        // (number 0 stands for no island)
        l.n_islands = 0;
        l.island = 0;
        l.mirror = false;
        l.scale = if (scale > 0) scale else 1;
        l.width = w;
        l.height = h;
        l.overflowed = false;
        l.alpha = 1;
        l.alpha_depth = 0;
        l.clip_depth = 0;
        l.clip_stack[0] = try l.addClip(.{ .x0 = 0, .y0 = 0, .x1 = @intCast(@min(w, 1_000_000)), .y1 = @intCast(@min(h, 1_000_000)) });
    }

    /// Check a finished frame: every push has its pop, nothing overflowed.
    pub fn end(l: *const List) Error!void {
        if (l.overflowed) return error.ListFull;
        if (l.clip_depth != 0 or l.alpha_depth != 0) return error.Unbalanced;
    }

    pub fn commands(l: *const List) []const Cmd {
        return l.cmds[0..l.n_cmds];
    }

    /// The target in logical pixels.
    pub fn size(l: *const List) Vec2 {
        return .{ .x = @as(f32, @floatFromInt(l.width)) / l.scale, .y = @as(f32, @floatFromInt(l.height)) / l.scale };
    }

    // ── From right to left ──────────────────────────────────────────────────

    /// What is drawn from here to `leaveIsland` keeps its left and right when
    /// the list is turned round, and moves as a whole: the letters of a
    /// line, a picture's parts, a curve. True: it began here. Inside another
    /// one, and in a list that is not turned, nothing happens.
    pub fn enterIsland(l: *List, x: f32, w: f32) bool {
        if (!l.mirror or l.island != 0 or l.n_islands + 1 >= l.islands.len) return false;
        l.n_islands += 1;
        l.islands[l.n_islands] = .{ clampDev(x * l.scale), clampDev((x + w) * l.scale) };
        l.island = @intCast(l.n_islands);
        return true;
    }
    pub fn leaveIsland(l: *List, entered: bool) void {
        if (entered) l.island = 0;
    }
    /// How far an island moves, in whole device pixels.
    pub fn driftOf(l: *const List, island: u16) f32 {
        const a = l.islands[island];
        return @round(@as(f32, @floatFromInt(l.width)) - a[0] - a[1]);
    }
    /// Left to right, all that was recorded. Lines of text move and are not
    /// turned; so do the islands.
    pub fn turnRound(l: *List) void {
        const wide: f32 = @floatFromInt(l.width);
        for (l.clips[0..l.n_clips]) |*c| {
            if (c.island != 0) {
                const by = l.driftOf(c.island);
                c.x0 += @intFromFloat(by);
                c.x1 += @intFromFloat(by);
                c.round.x += by;
                continue;
            }
            const x0 = c.x0;
            const w: i32 = @intFromFloat(@min(wide, 1_000_000));
            c.x0 = w - c.x1;
            c.x1 = w - x0;
            c.round.x = wide - c.round.x - c.round.w;
        }
        for (l.cmds[0..l.n_cmds]) |*c| {
            if (c.island != 0 or c.kind == .glyphs) {
                const by = if (c.island != 0) l.driftOf(c.island) else @round(wide - 2 * c.box.x - c.box.w);
                c.box.x += by;
                switch (c.kind) {
                    .glyphs => for (l.glyphs[c.first..][0..c.count]) |*g| {
                        g.x += @intFromFloat(by);
                    },
                    .polyline, .triangle => for (l.points[c.first..][0..if (c.kind == .triangle) 3 else c.count]) |*p| {
                        p.x += by;
                    },
                    .image, .scene => {},
                    else => {
                        c.axis[0] += by;
                        c.axis[2] += by;
                    },
                }
                continue;
            }
            c.box.x = wide - c.box.x - c.box.w;
            const round = c.radii;
            c.radii = .{ round[1], round[0], round[3], round[2] };
            switch (c.kind) {
                .polyline, .triangle => for (l.points[c.first..][0..if (c.kind == .triangle) 3 else c.count]) |*p| {
                    p.x = wide - p.x;
                },
                // (a part of the picture, not a place)
                .image, .scene => {},
                // The box that throws it: from left to right again.
                .shadow => {
                    const x0 = c.axis[0];
                    c.axis[0] = wide - c.axis[2];
                    c.axis[2] = wide - x0;
                },
                else => {
                    c.axis[0] = wide - c.axis[0];
                    c.axis[2] = wide - c.axis[2];
                },
            }
        }
        l.mirror = false;
    }

    // ── Clips and alpha ─────────────────────────────────────────────────────

    fn addClip(l: *List, c: Clip) Error!u16 {
        if (l.n_clips == l.clips.len or l.n_clips == std.math.maxInt(u16)) return l.full();
        l.clips[l.n_clips] = c;
        l.n_clips += 1;
        return @intCast(l.n_clips - 1);
    }

    fn full(l: *List) Error {
        l.overflowed = true;
        return error.ListFull;
    }

    fn currentClip(l: *const List) Clip {
        return l.clips[l.clip_stack[l.clip_depth]];
    }

    /// Clip to `r` as well, until popClip. Edges go on whole device pixels.
    pub fn pushClip(l: *List, r: Rect) Error!void {
        return l.pushRoundClip(r, 0);
    }

    /// Clip to `r` with round corners. Of nested round clips the innermost
    /// one's corners count; the others still clip to their boxes.
    pub fn pushRoundClip(l: *List, r: Rect, radius: f32) Error!void {
        if (l.clip_depth + 1 == MAX_NEST) return error.TooDeep;
        const d = l.dev(r);
        const outer = l.currentClip();
        var c = Clip{
            .x0 = @max(outer.x0, @as(i32, @intFromFloat(@round(d.x)))),
            .y0 = @max(outer.y0, @as(i32, @intFromFloat(@round(d.y)))),
            .x1 = @min(outer.x1, @as(i32, @intFromFloat(@round(d.x + d.w)))),
            .y1 = @min(outer.y1, @as(i32, @intFromFloat(@round(d.y + d.h)))),
            .round = outer.round,
            .radius = outer.radius,
            .island = l.island,
        };
        if (radius > 0) {
            c.round = snapBox(d);
            c.radius = limitRadius(radius * l.scale, d);
        }
        const id = try l.addClip(c);
        l.clip_depth += 1;
        l.clip_stack[l.clip_depth] = id;
    }

    /// Clip to the whole target whatever the clips around, until popClip:
    /// menus and dialogs drawn from inside a scrolled page.
    pub fn pushWindowClip(l: *List) Error!void {
        if (l.clip_depth + 1 == MAX_NEST) return error.TooDeep;
        l.clip_depth += 1;
        l.clip_stack[l.clip_depth] = l.clip_stack[0];
    }

    pub fn popClip(l: *List) Error!void {
        if (l.clip_depth == 0) return error.Unbalanced;
        l.clip_depth -= 1;
    }

    /// The current clip in logical pixels: what is worth drawing.
    pub fn clipRect(l: *const List) Rect {
        const c = l.currentClip();
        const k = 1 / l.scale;
        return .{
            .x = @as(f32, @floatFromInt(c.x0)) * k,
            .y = @as(f32, @floatFromInt(c.y0)) * k,
            .w = @as(f32, @floatFromInt(@max(0, c.x1 - c.x0))) * k,
            .h = @as(f32, @floatFromInt(@max(0, c.y1 - c.y0))) * k,
        };
    }

    /// Whether any of `r` can show.
    pub fn visible(l: *const List, r: Rect) bool {
        return !l.outside(l.dev(r), 1);
    }

    /// Multiply the alpha of what follows by `a`, until popAlpha.
    pub fn pushAlpha(l: *List, a: f32) Error!void {
        if (l.alpha_depth == MAX_NEST) return error.TooDeep;
        l.alpha_stack[l.alpha_depth] = l.alpha;
        l.alpha_depth += 1;
        l.alpha *= std.math.clamp(a, 0, 1);
    }

    pub fn popAlpha(l: *List) Error!void {
        if (l.alpha_depth == 0) return error.Unbalanced;
        l.alpha_depth -= 1;
        l.alpha = l.alpha_stack[l.alpha_depth];
    }

    // ── Shapes ──────────────────────────────────────────────────────────────

    pub fn rect(l: *List, r: Rect, c: Color) Error!void {
        return l.add(.{ .kind = .fill, .alpha = 0, .clip = 0, .box = l.box(r), .c0 = c }, 0);
    }

    pub fn roundRect(l: *List, r: Rect, radius: f32, c: Color) Error!void {
        return l.roundRectEx(r, same(radius), c);
    }

    /// A radius for each corner.
    pub fn roundRectEx(l: *List, r: Rect, radii: Radii, c: Color) Error!void {
        const b = l.box(r);
        return l.add(.{ .kind = .fill, .alpha = 0, .clip = 0, .box = b, .radii = l.devRadii(radii, b), .c0 = c }, 0);
    }

    pub fn circle(l: *List, cx: f32, cy: f32, radius: f32, c: Color) Error!void {
        const b = l.dev(.{ .x = cx - radius, .y = cy - radius, .w = radius * 2, .h = radius * 2 });
        return l.add(.{ .kind = .fill, .alpha = 0, .clip = 0, .box = b, .radii = same(b.w / 2), .c0 = c }, 0);
    }

    /// A line `width` thick just inside the edge of `r` (at least one device
    /// pixel, whole device pixels while `snap` is on).
    pub fn outline(l: *List, r: Rect, radius: f32, width: f32, c: Color) Error!void {
        const b = l.box(r);
        var w = @max(1, width * l.scale);
        if (l.snap) w = @round(w);
        return l.add(.{ .kind = .outline, .alpha = 0, .clip = 0, .box = b, .radii = l.devRadii(same(radius), b), .width = w, .c0 = c }, 0);
    }

    pub const Direction = enum { down, right, diagonal };

    /// A box (rounded if radius > 0) from colour `from` to `to`.
    pub fn gradient(l: *List, r: Rect, radius: f32, from: Color, to: Color, dir: Direction) Error!void {
        const p1: Vec2 = switch (dir) {
            .down => .{ .x = r.x, .y = r.y + r.h },
            .right => .{ .x = r.x + r.w, .y = r.y },
            .diagonal => .{ .x = r.x + r.w, .y = r.y + r.h },
        };
        return l.gradientEx(r, same(radius), from, to, .{ .x = r.x, .y = r.y }, p1);
    }

    /// `from` at p0 to `to` at p1 and on beyond both, over the box `r`.
    pub fn gradientEx(l: *List, r: Rect, radii: Radii, from: Color, to: Color, p0: Vec2, p1: Vec2) Error!void {
        const b = l.box(r);
        const s = l.scale;
        return l.add(.{
            .kind = .fill,
            .gradient = true,
            .alpha = 0,
            .clip = 0,
            .box = b,
            .radii = l.devRadii(radii, b),
            .c0 = from,
            .c1 = to,
            .axis = .{ p0.x * s, p0.y * s, p1.x * s, p1.y * s },
        }, 0);
    }

    /// The shadow of the box `r`: moved by (dx, dy), its edge softened over
    /// `blur` each way. Nothing is drawn under the box itself, so a
    /// translucent panel is not darkened by its own shadow.
    pub fn shadow(l: *List, r: Rect, radius: f32, blur: f32, dx: f32, dy: f32, c: Color) Error!void {
        const from = l.box(r);
        const s = l.scale;
        const soft = @max(0.5, blur * s);
        const b = Rect{ .x = from.x + dx * s, .y = from.y + dy * s, .w = from.w, .h = from.h };
        // (softer corners than the box's: a blurred corner is rounder)
        const rr = limitRadius(radius * s + soft * 0.6, b);
        return l.add(.{
            .kind = .shadow,
            .alpha = 0,
            .clip = 0,
            .box = b,
            .radii = same(rr),
            .width = limitRadius(radius * s, from),
            .soft = soft,
            .c0 = c,
            .axis = .{ from.x, from.y, from.x + from.w, from.y + from.h },
        }, soft);
    }

    /// Light around the box `r`, fading out over `spread`.
    pub fn glow(l: *List, r: Rect, radius: f32, spread: f32, c: Color) Error!void {
        const b = l.box(r);
        const soft = @max(1, spread * l.scale);
        return l.add(.{ .kind = .glow, .alpha = 0, .clip = 0, .box = b, .radii = l.devRadii(same(radius), b), .soft = soft, .c0 = c }, soft);
    }

    /// A soft ellipse filling `r`: `center` in the middle to `edge` at the rim.
    pub fn radial(l: *List, r: Rect, center: Color, edge: Color) Error!void {
        return l.add(.{ .kind = .radial, .alpha = 0, .clip = 0, .box = l.dev(r), .c0 = center, .c1 = edge }, 0);
    }

    pub fn line(l: *List, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, c: Color) Error!void {
        return l.polyline(&.{ .{ .x = x0, .y = y0 }, .{ .x = x1, .y = y1 } }, width, c);
    }

    /// Connected lines with round ends and joins. Where a translucent line
    /// crosses itself away from a joint, the crossing is darker.
    pub fn polyline(l: *List, pts: []const Vec2, width: f32, c: Color) Error!void {
        if (pts.len == 0) return;
        const first = l.n_points;
        const n = @max(2, pts.len);
        if (l.points.len - l.n_points < n) return l.full();
        var lo = Vec2{ .x = LIMIT, .y = LIMIT };
        var hi = Vec2{ .x = -LIMIT, .y = -LIMIT };
        for (0..n) |i| {
            const p = l.devPoint(pts[@min(i, pts.len - 1)]);
            l.points[first + i] = p;
            lo = .{ .x = @min(lo.x, p.x), .y = @min(lo.y, p.y) };
            hi = .{ .x = @max(hi.x, p.x), .y = @max(hi.y, p.y) };
        }
        // Thinner than a pixel: one pixel, fainter.
        const w = width * l.scale;
        var col = c;
        col[3] *= std.math.clamp(w, 0, 1);
        const before = l.n_cmds;
        try l.add(.{
            .kind = .polyline,
            .alpha = 0,
            .clip = 0,
            .box = .{ .x = lo.x, .y = lo.y, .w = hi.x - lo.x, .h = hi.y - lo.y },
            .width = @max(1, w),
            .c0 = col,
            .first = @intCast(first),
            .count = @intCast(n),
        }, @max(1, w));
        if (l.n_cmds != before) l.n_points += n;
    }

    /// Part of a circle's rim from angle `a0` to `a1` (radians, clockwise
    /// from the right), as a polyline: spinners, gauges.
    pub fn arc(l: *List, cx: f32, cy: f32, radius: f32, a0: f32, a1: f32, width: f32, c: Color) Error!void {
        var pts: [97]Vec2 = undefined;
        const steps: usize = @intFromFloat(std.math.clamp(@ceil(@abs(a1 - a0) * @sqrt(@max(1, radius * l.scale)) * 1.6), 2, 96));
        for (0..steps + 1) |i| {
            const t = a0 + (a1 - a0) * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            pts[i] = .{ .x = cx + @cos(t) * radius, .y = cy + @sin(t) * radius };
        }
        return l.polyline(pts[0 .. steps + 1], width, c);
    }

    /// One more beam of the scene that is drawn next.
    pub fn beam(l: *List, b: space.Beam) Error!void {
        if (l.n_beams == l.beams.len) return l.full();
        l.beams[l.n_beams] = b;
        l.n_beams += 1;
    }

    /// All beams since the last scene, as `camera` sees them in `r`, on the
    /// colour `ground`. Its left and right stay in every language.
    pub fn scene(l: *List, r: Rect, radius: f32, camera: space.Camera, ground: Color, fog: f32) Error!void {
        const first = if (l.n_scenes == 0) 0 else l.scenes[l.n_scenes - 1].first + l.scenes[l.n_scenes - 1].count;
        if (l.n_scenes == l.scenes.len) return l.full();
        const b = snapBox(l.dev(r));
        if (b.w < 1 or b.h < 1) {
            l.n_beams = first;
            return;
        }
        const before = l.n_cmds;
        try l.add(.{ .kind = .scene, .alpha = 0, .clip = 0, .box = b, .radii = l.devRadii(same(radius), b), .c0 = .{ 1, 1, 1, 1 }, .first = @intCast(l.n_scenes) }, 0);
        if (l.n_cmds == before) {
            l.n_beams = first;
            return;
        }
        l.scenes[l.n_scenes] = .{ .view = camera.view(b.w, b.h), .ground = ground[0..3].*, .fog = fog, .first = first, .count = @intCast(l.n_beams - first) };
        l.n_scenes += 1;
    }

    pub fn triangle(l: *List, a: Vec2, b: Vec2, c: Vec2, color: Color) Error!void {
        if (l.points.len - l.n_points < 3) return l.full();
        const first = l.n_points;
        const p = [3]Vec2{ l.devPoint(a), l.devPoint(b), l.devPoint(c) };
        @memcpy(l.points[first..][0..3], &p);
        const x0 = @min(p[0].x, @min(p[1].x, p[2].x));
        const y0 = @min(p[0].y, @min(p[1].y, p[2].y));
        const x1 = @max(p[0].x, @max(p[1].x, p[2].x));
        const y1 = @max(p[0].y, @max(p[1].y, p[2].y));
        const before = l.n_cmds;
        try l.add(.{
            .kind = .triangle,
            .alpha = 0,
            .clip = 0,
            .box = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 },
            .c0 = color,
            .first = @intCast(first),
            .count = 3,
        }, 1);
        if (l.n_cmds != before) l.n_points += 3;
    }

    pub const ImageOptions = struct {
        radius: f32 = 0,
        /// The part of the image to show, from 0 to 1.
        u0: f32 = 0,
        v0: f32 = 0,
        u1: f32 = 1,
        v1: f32 = 1,
        /// Multiplies the image's colours and alpha.
        tint: Color = .{ 1, 1, 1, 1 },
    };

    /// An image over `r`. Drawn much smaller than it is, it looks rough:
    /// shrink it first with `shrink`.
    pub fn image(l: *List, id: ImageId, r: Rect, o: ImageOptions) Error!void {
        if (id == .none) return error.BadImage;
        const b = l.box(r);
        return l.add(.{
            .kind = .image,
            .alpha = 0,
            .clip = 0,
            .box = b,
            .radii = l.devRadii(same(o.radius), b),
            .c0 = o.tint,
            .axis = .{ o.u0, o.v0, o.u1, o.v1 },
            .image = id,
        }, 0);
    }

    /// Glyph quads, already in device pixels (the text layer calls this).
    /// All of them or none are recorded.
    pub fn glyphRun(l: *List, quads: []const Glyph, c: Color) Error!void {
        if (quads.len == 0) return;
        if (l.glyphs.len - l.n_glyphs < quads.len) return l.full();
        var x0: i32 = std.math.maxInt(i32);
        var y0: i32 = std.math.maxInt(i32);
        var x1: i32 = std.math.minInt(i32);
        var y1: i32 = std.math.minInt(i32);
        for (quads) |q| {
            x0 = @min(x0, q.x);
            y0 = @min(y0, q.y);
            x1 = @max(x1, q.x + q.w);
            y1 = @max(y1, q.y + q.h);
        }
        const b = Rect{
            .x = @floatFromInt(x0),
            .y = @floatFromInt(y0),
            .w = @floatFromInt(x1 - x0),
            .h = @floatFromInt(y1 - y0),
        };
        const before = l.n_cmds;
        try l.add(.{ .kind = .glyphs, .alpha = 0, .clip = 0, .box = b, .c0 = c, .first = @intCast(l.n_glyphs), .count = @intCast(quads.len) }, 0);
        if (l.n_cmds == before) return;
        @memcpy(l.glyphs[l.n_glyphs..][0..quads.len], quads);
        l.n_glyphs += quads.len;
    }

    // ── Recording ───────────────────────────────────────────────────────────

    /// `spill`: how far outside its box the command draws.
    fn add(l: *List, cmd: Cmd, spill: f32) Error!void {
        const a = l.alpha;
        if (a <= 0 or (cmd.c0[3] <= 0 and cmd.c1[3] <= 0)) return;
        if (l.outside(cmd.box, spill + 1)) return;
        if (l.n_cmds == l.cmds.len) return l.full();
        l.cmds[l.n_cmds] = cmd;
        l.cmds[l.n_cmds].alpha = a;
        l.cmds[l.n_cmds].clip = l.clip_stack[l.clip_depth];
        l.cmds[l.n_cmds].island = l.island;
        l.n_cmds += 1;
    }

    fn outside(l: *const List, b: Rect, spill: f32) bool {
        const c = l.currentClip();
        if (c.empty()) return true;
        return b.x - spill >= @as(f32, @floatFromInt(c.x1)) or b.y - spill >= @as(f32, @floatFromInt(c.y1)) or
            b.x + b.w + spill <= @as(f32, @floatFromInt(c.x0)) or b.y + b.h + spill <= @as(f32, @floatFromInt(c.y0));
    }

    fn dev(l: *const List, r: Rect) Rect {
        const s = l.scale;
        const x = clampDev(r.x * s);
        const y = clampDev(r.y * s);
        return .{ .x = x, .y = y, .w = @max(0, clampDev((r.x + r.w) * s) - x), .h = @max(0, clampDev((r.y + r.h) * s) - y) };
    }

    fn devPoint(l: *const List, p: Vec2) Vec2 {
        return .{ .x = clampDev(p.x * l.scale), .y = clampDev(p.y * l.scale) };
    }

    fn box(l: *const List, r: Rect) Rect {
        const d = l.dev(r);
        return if (l.snap) snapBox(d) else d;
    }

    fn devRadii(l: *const List, radii: Radii, b: Rect) Radii {
        var out: Radii = undefined;
        for (&out, radii) |*o, r| o.* = limitRadius(r * l.scale, b);
        return out;
    }
};

fn clampDev(v: f32) f32 {
    // (not a number: 0, so that a bad layout shows instead of trapping)
    if (v != v) return 0;
    return std.math.clamp(v, -LIMIT, LIMIT);
}

fn limitRadius(r: f32, b: Rect) f32 {
    return std.math.clamp(r, 0, @max(0, @min(b.w, b.h) / 2));
}

/// Edges on whole pixels; what was visible stays at least a pixel.
fn snapBox(d: Rect) Rect {
    const x0 = @round(d.x);
    const y0 = @round(d.y);
    var x1 = @round(d.x + d.w);
    var y1 = @round(d.y + d.h);
    if (x1 == x0 and d.w > 0.05) x1 = x0 + 1;
    if (y1 == y0 and d.h > 0.05) y1 = y0 + 1;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

// ── Images ──────────────────────────────────────────────────────────────────

/// A registered image: slot and generation, so a removed image's handle
/// never shows another picture.
pub const ImageId = enum(u32) { none = 0, _ };

pub const MAX_IMAGES = 1024;
pub const MAX_IMAGE_SIDE = 8192;

pub const Image = struct {
    /// RGBA8, rows top to bottom, no padding. Stays the caller's, and must
    /// stay in place while registered.
    pixels: []const u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    premultiplied: bool = false,
    gen: u16 = 0,
    used: bool = false,
    /// Moves when the pixels change: a back end uploads them again.
    version: u32 = 0,
};

/// The images a list's handles name. One registry serves every window.
pub const Images = struct {
    slots: [MAX_IMAGES]Image = @splat(.{}),

    pub fn add(im: *Images, pixels: []const u8, w: u32, h: u32, premultiplied: bool) Error!ImageId {
        if (w == 0 or h == 0 or w > MAX_IMAGE_SIDE or h > MAX_IMAGE_SIDE or pixels.len != @as(usize, w) * h * 4) return error.BadPixels;
        for (&im.slots, 0..) |*s, i| {
            if (s.used) continue;
            s.* = .{ .pixels = pixels, .w = w, .h = h, .premultiplied = premultiplied, .gen = s.gen +% 1, .used = true, .version = s.version +% 1 };
            return @enumFromInt((@as(u32, s.gen) << 16) | @as(u32, @intCast(i + 1)));
        }
        return error.ImagesFull;
    }

    /// The pixels changed in place.
    pub fn touch(im: *Images, id: ImageId) Error!void {
        im.slots[try im.slotOf(id)].version +%= 1;
    }

    pub fn remove(im: *Images, id: ImageId) Error!void {
        const s = &im.slots[try im.slotOf(id)];
        s.* = .{ .gen = s.gen, .version = s.version };
    }

    pub fn get(im: *const Images, id: ImageId) Error!*const Image {
        return &im.slots[try im.slotOf(id)];
    }

    pub fn slotOf(im: *const Images, id: ImageId) Error!usize {
        const v = @intFromEnum(id);
        const slot = v & 0xFFFF;
        if (slot == 0 or slot > MAX_IMAGES) return error.BadImage;
        const s = &im.slots[slot - 1];
        if (!s.used or s.gen != v >> 16) return error.BadImage;
        return slot - 1;
    }
};

/// Shrink an RGBA8 image (straight alpha) by averaging: thumbnails. `out`
/// takes dw * dh * 4 bytes; dw <= w and dh <= h.
pub fn shrink(src: []const u8, w: u32, h: u32, out: []u8, dw: u32, dh: u32) Error!void {
    if (dw == 0 or dh == 0 or dw > w or dh > h or src.len < @as(usize, w) * h * 4 or out.len < @as(usize, dw) * dh * 4) return error.BadPixels;
    for (0..dh) |y| {
        const y0 = y * h / dh;
        const y1 = @max(y0 + 1, (y + 1) * h / dh);
        for (0..dw) |x| {
            const x0 = x * w / dw;
            const x1 = @max(x0 + 1, (x + 1) * w / dw);
            var sum = [4]u64{ 0, 0, 0, 0 };
            for (y0..y1) |sy| {
                for (x0..x1) |sx| {
                    const p = src[(sy * w + sx) * 4 ..][0..4];
                    for (0..3) |c| sum[c] += @as(u64, p[c]) * p[3];
                    sum[3] += p[3];
                }
            }
            const n = (y1 - y0) * (x1 - x0);
            const o = out[(y * dw + x) * 4 ..][0..4];
            for (0..3) |c| o[c] = if (sum[3] == 0) 0 else @intCast((sum[c] + sum[3] / 2) / sum[3]);
            o[3] = @intCast((sum[3] + n / 2) / n);
        }
    }
}

// ── The glyph atlas ─────────────────────────────────────────────────────────

pub const PAGE = 1024;
pub const MASK_PAGES = 8;
pub const COLOR_PAGES = 3;
/// A page is uploaded again in bands of this many rows.
pub const BAND = 64;
pub const BANDS = PAGE / BAND;
const SHELVES = 96;

pub const Slot = struct { page: u8, gen: u32, u: u16, v: u16 };

pub const Page = struct {
    /// Moves when the page is emptied: glyphs recorded before are gone.
    gen: u32 = 1,
    last_used: u64 = 0,
    shelves: [SHELVES]Shelf = undefined,
    n_shelves: usize = 0,
    /// Rows below this are free.
    top: u32 = 0,
    /// When each band last changed (Atlas.clock).
    band_version: [BANDS]u64 = @splat(0),

    const Shelf = struct { y: u16, h: u16, x: u16 };

    fn place(p: *Page, w: u32, h: u32) ?[2]u16 {
        // The lowest shelf that fits without much waste.
        var best: ?usize = null;
        for (p.shelves[0..p.n_shelves], 0..) |s, i| {
            if (s.h < h or s.h > h + h / 4 + 4 or PAGE - @as(u32, s.x) < w) continue;
            if (best == null or s.h < p.shelves[best.?].h) best = i;
        }
        if (best == null) {
            if (p.n_shelves == SHELVES or PAGE - p.top < h) {
                // (no room for a shelf of its own: any that is tall enough)
                for (p.shelves[0..p.n_shelves], 0..) |s, i| {
                    if (s.h >= h and PAGE - @as(u32, s.x) >= w) {
                        best = i;
                        break;
                    }
                }
                if (best == null) return null;
            } else {
                p.shelves[p.n_shelves] = .{ .y = @intCast(p.top), .h = @intCast(h), .x = 0 };
                p.top += h;
                best = p.n_shelves;
                p.n_shelves += 1;
            }
        }
        const s = &p.shelves[best.?];
        const at = [2]u16{ s.x, s.y };
        s.x += @intCast(w);
        return at;
    }
};

/// The rasterised glyphs of every window: pages of 8-bit masks and pages of
/// premultiplied RGBA (colour emoji). When all pages of a kind are full, the
/// one unused for longest is emptied; a page the current frame draws from
/// never is (AtlasFull instead). About 20 MB: static storage.
pub const Atlas = struct {
    mask: [MASK_PAGES][PAGE * PAGE]u8 = undefined,
    color: [COLOR_PAGES][PAGE * PAGE * 4]u8 = undefined,
    mask_pages: [MASK_PAGES]Page = @splat(.{}),
    color_pages: [COLOR_PAGES]Page = @splat(.{}),
    frame: u64 = 1,
    clock: u64 = 0,
    evictions: u64 = 0,

    /// Start a frame: glyphs of the lists recorded before may go now.
    pub fn beginFrame(a: *Atlas) void {
        a.frame += 1;
    }

    pub fn pageOf(a: *Atlas, color: bool, page: u8) *Page {
        return if (color) &a.color_pages[page] else &a.mask_pages[page];
    }

    /// Whether a glyph recorded with this page and generation is still there.
    pub fn alive(a: *const Atlas, color: bool, page: u8, gen: u32) bool {
        const p = if (color) &a.color_pages[page] else &a.mask_pages[page];
        return p.gen == gen;
    }

    /// Room for a w x h glyph (a clear pixel is kept right and below).
    pub fn alloc(a: *Atlas, color: bool, w: u32, h: u32) Error!Slot {
        if (w + 1 > PAGE or h + 1 > PAGE) return error.AtlasFull;
        const pages: []Page = if (color) &a.color_pages else &a.mask_pages;
        for (pages, 0..) |*p, i| {
            if (p.place(w + 1, h + 1)) |at| return a.took(p, i, at, h);
        }
        var oldest: ?usize = null;
        for (pages, 0..) |*p, i| {
            if (p.last_used == a.frame) continue;
            if (oldest == null or p.last_used < pages[oldest.?].last_used) oldest = i;
        }
        const i = oldest orelse return error.AtlasFull;
        const p = &pages[i];
        p.* = .{ .gen = p.gen +% 1, .band_version = p.band_version };
        a.evictions += 1;
        const at = p.place(w + 1, h + 1) orelse return error.AtlasFull;
        return a.took(p, i, at, h);
    }

    fn took(a: *Atlas, p: *Page, i: usize, at: [2]u16, h: u32) Slot {
        a.clock += 1;
        p.last_used = a.frame;
        for (at[1] / BAND..(at[1] + h) / BAND + 1) |b| {
            if (b < BANDS) p.band_version[b] = a.clock;
        }
        return .{ .page = @intCast(i), .gen = p.gen, .u = at[0], .v = at[1] };
    }

    /// Copy a mask (w bytes a row) or premultiplied RGBA pixels (4w bytes a
    /// row) into the slot.
    pub fn write(a: *Atlas, color: bool, s: Slot, w: u32, h: u32, src: []const u8) void {
        const bpp: usize = if (color) 4 else 1;
        const dst: []u8 = if (color) &a.color[s.page] else &a.mask[s.page];
        for (0..h) |y| {
            const from = src[y * w * bpp ..][0 .. w * bpp];
            @memcpy(dst[((s.v + y) * PAGE + s.u) * bpp ..][0 .. w * bpp], from);
        }
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const TestStorage = Storage(.{ .cmds = 8, .glyphs = 4, .points = 6, .clips = 5 });

test "nested clips intersect and pop back; what is outside is not recorded" {
    var st: TestStorage = .{};
    var l = st.list();
    try l.begin(200, 100, 2);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 100, .h = 50 }, l.clipRect());
    try l.pushClip(Rect.init(10, 10, 40, 40));
    try l.pushClip(Rect.init(30, 0, 100, 20));
    try testing.expectEqual(Rect{ .x = 30, .y = 10, .w = 20, .h = 10 }, l.clipRect());
    try l.rect(Rect.init(0, 0, 20, 20), rgb(0xFF0000));
    try testing.expectEqual(@as(usize, 0), l.n_cmds);
    try l.rect(Rect.init(35, 12, 5, 5), rgb(0xFF0000));
    try testing.expectEqual(@as(usize, 1), l.n_cmds);
    const c = l.clips[l.cmds[0].clip];
    try testing.expectEqual([4]i32{ 60, 20, 100, 40 }, [4]i32{ c.x0, c.y0, c.x1, c.y1 });
    // An empty intersection draws nothing.
    try l.pushClip(Rect.init(0, 0, 5, 5));
    try l.rect(Rect.init(0, 0, 100, 100), rgb(0xFF0000));
    try testing.expectEqual(@as(usize, 1), l.n_cmds);
    try testing.expectError(error.Unbalanced, l.end());
    try l.popClip();
    try l.popClip();
    try testing.expectEqual(Rect{ .x = 10, .y = 10, .w = 40, .h = 40 }, l.clipRect());
    try l.popClip();
    try testing.expectError(error.Unbalanced, l.popClip());
    try l.end();
}

test "a full list is an error and stays marked" {
    var st: TestStorage = .{};
    var l = st.list();
    try l.begin(100, 100, 1);
    for (0..8) |_| try l.rect(Rect.init(0, 0, 10, 10), rgb(0xFFFFFF));
    try testing.expectError(error.ListFull, l.rect(Rect.init(0, 0, 10, 10), rgb(0xFFFFFF)));
    try testing.expectError(error.ListFull, l.end());
    try l.begin(100, 100, 1);
    try l.end();
    // Points, glyphs and clips too.
    const pts = [_]Vec2{.{ .x = 1, .y = 1 }} ** 7;
    try testing.expectError(error.ListFull, l.polyline(&pts, 1, rgb(0xFFFFFF)));
    const g = Glyph{ .x = 0, .y = 0, .u = 0, .v = 0, .w = 4, .h = 4, .gen = 1, .page = 0, .color = false };
    try testing.expectError(error.ListFull, l.glyphRun(&([_]Glyph{g} ** 5), rgb(0xFFFFFF)));
    try testing.expectEqual(@as(usize, 0), l.n_cmds);
    try l.glyphRun(&([_]Glyph{g} ** 4), rgb(0xFFFFFF));
    for (0..4) |_| try l.pushClip(Rect.init(0, 0, 50, 50));
    try testing.expectError(error.ListFull, l.pushClip(Rect.init(0, 0, 50, 50)));
}

test "alpha nests and multiplies; an invisible command is left out" {
    var st: TestStorage = .{};
    var l = st.list();
    try l.begin(100, 100, 1);
    try l.pushAlpha(0.5);
    try l.pushAlpha(0.5);
    try l.rect(Rect.init(0, 0, 10, 10), rgb(0xFFFFFF));
    try testing.expectApproxEqAbs(@as(f32, 0.25), l.cmds[0].alpha, 1e-6);
    try l.pushAlpha(0);
    try l.rect(Rect.init(0, 0, 10, 10), rgb(0xFFFFFF));
    try testing.expectEqual(@as(usize, 1), l.n_cmds);
    for (0..3) |_| try l.popAlpha();
    try testing.expectError(error.Unbalanced, l.popAlpha());
}

test "edges snap to device pixels and hairlines stay visible" {
    var st: TestStorage = .{};
    var l = st.list();
    try l.begin(100, 100, 1.25);
    try l.rect(Rect.init(1, 1, 10, 0.2), rgb(0xFFFFFF));
    try testing.expectEqual(Rect{ .x = 1, .y = 1, .w = 13, .h = 1 }, l.cmds[0].box);
    try l.rect(.{ .x = std.math.nan(f32), .y = 0, .w = 5, .h = 5 }, rgb(0xFFFFFF));
    try l.rect(Rect.init(-1e30, -1e30, 2e30, 2e30), rgb(0xFFFFFF));
    try testing.expect(l.cmds[l.n_cmds - 1].box.w >= 100);
}

test "a removed image's handle is refused, also after its slot is used again" {
    const S = struct {
        var images: Images = .{};
    };
    const px = [_]u8{255} ** 16;
    const a = try S.images.add(&px, 2, 2, false);
    try testing.expectEqual(@as(u32, 2), (try S.images.get(a)).w);
    try S.images.remove(a);
    try testing.expectError(error.BadImage, S.images.get(a));
    const b = try S.images.add(&px, 2, 2, false);
    try testing.expectError(error.BadImage, S.images.get(a));
    _ = try S.images.get(b);
    try testing.expectError(error.BadPixels, S.images.add(&px, 3, 2, false));
}

test "shrink averages by alpha" {
    // Opaque red beside clear green: half-clear red, no green.
    const src = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 0 };
    var out: [4]u8 = undefined;
    try shrink(&src, 2, 1, &out, 1, 1);
    try testing.expectEqual([4]u8{ 255, 0, 0, 128 }, out);
}

var test_atlas: Atlas = .{};

test "the atlas evicts the page unused for longest, never one of this frame" {
    const a = &test_atlas;
    // Big glyphs: one to a page.
    var slots: [MASK_PAGES]Slot = undefined;
    for (&slots) |*s| {
        a.beginFrame();
        s.* = try a.alloc(false, 900, 900);
    }
    try testing.expectEqual(@as(u64, 0), a.evictions);
    a.beginFrame();
    a.pageOf(false, slots[0].page).last_used = a.frame; // drawn again
    const next = try a.alloc(false, 900, 900);
    try testing.expectEqual(slots[1].page, next.page);
    try testing.expect(a.alive(false, slots[0].page, slots[0].gen));
    try testing.expect(!a.alive(false, slots[1].page, slots[1].gen));
    // All pages drawn from in this frame: an error.
    for (0..MASK_PAGES - 2) |_| _ = try a.alloc(false, 900, 900);
    try testing.expectError(error.AtlasFull, a.alloc(false, 900, 900));
}

test "contrast" {
    try testing.expectApproxEqAbs(@as(f32, 21), contrast(rgb(0xFFFFFF), rgb(0)), 0.01);
}
